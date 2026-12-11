local state = require("poste-http.state")
local format = require("poste-http.http.format")
local buffer = require("poste-http.http.buffer")
local columns = require("poste-http.ui.columns")
local semantics = require("poste-http.ui.semantics")
local render = require("poste-http.ui.render")
local winbar = require("poste-http.ui.winbar")
local float = require("poste-http.ui.float")
local keymaps = require("poste-http.ui.keymaps")
local notify = require("poste-http.ui.notify").notify

local M = {}

local list_buf = nil
local list_win = nil
-- method (8) + name (18) + status (3) + gap (1) + elapsed (9) + gap (2) + ts (12, HH:MM:SS.mmm).
local list_width = 53
local detail_buf = nil
local detail_win = nil
local current_index = nil
local DEFAULT_DETAIL_VIEW = "verbose"
local detail_view = DEFAULT_DETAIL_VIEW
local hiding = false
local list_ns = vim.api.nvim_create_namespace("poste_history_list")

local MAX_BODY_SAVE = 100 * 1024

local METHOD_WIDTH = 8
local STATUS_WIDTH = 3
local ELAPSED_WIDTH = 9
-- method (8) | name (stretch) | status (3) | gap (1) | elapsed (9) | gap (2) | timestamp (natural).
-- Name and status sit flush against method (no gaps), matching the classic list layout.
local LIST_COLS = {
  { width = METHOD_WIDTH, ellipsis = false },
  { flex = true, lead = 0 },
  { width = STATUS_WIDTH, lead = 0 },
  { lead = 1, width = ELAPSED_WIDTH },
  { lead = 2 },
}

--- Shrink the oversized string fields of one response value in place.
---
--- Truncation (not copying) is the point: a multi-MB body must not be
--- duplicated before it is cut. `cap_field` handles one field and is the
--- single place the "[truncated N bytes]" wording is produced.
local function cap_field(tbl, key)
  local v = tbl[key]
  if type(v) == "string" and #v > MAX_BODY_SAVE then
    tbl[key] = v:sub(1, MAX_BODY_SAVE) .. "\n... [truncated " .. #v .. " bytes]"
  end
end

--- History-safe copy of one response.
--
-- Render caches are derived views of the body and metadata. They can be as
-- large as the response itself, so they are dropped at this boundary.
local RESPONSE_RENDER_CACHE_FIELDS = {
  "_cached_body", "_cached_verbose", "_sep_lines", "_section_lines",
  "_fmt_width", "_fmt_method", "_fmt_method_line",
}

local function clear_render_caches(resp)
  if type(resp) ~= "table" then return end
  for _, key in ipairs(RESPONSE_RENDER_CACHE_FIELDS) do
    resp[key] = nil
  end
end

---
--- Trims the three fields that can carry a whole body BEFORE the copy, so a
--- large response is copied once at its final size instead of being
--- deep-copied at full size and then cut (the entry only ever needs the
--- capped values, and every later persist re-encodes them).
local function truncate_response(response)
  if not response or type(response) ~= "table" then return response end

  -- Copy the shallow level by hand so the (possibly huge) string fields can
  -- be capped first; nested tables still get a real deep copy, which is what
  -- keeps later edits of the original out of the history.
  local r = {}
  for k, v in pairs(response) do r[k] = v end
  cap_field(r, "body")
  clear_render_caches(r)

  if type(response.metadata) == "table" then
    local m = {}
    for k, v in pairs(response.metadata) do m[k] = v end
    -- metadata.request_body/request_headers mirror the FULL expanded request
    -- (run.lua stamps pending_request.body there); without the same cap a
    -- multi-MB body rode inside every history entry and was re-encoded on
    -- every subsequent persist (O(entries x body) bytes written per
    -- batch).
    cap_field(m, "request_body")
    cap_field(m, "request_headers")
    r.metadata = m
  end

  return vim.deepcopy(r, true)
end

local function now()
  if vim.uv and vim.uv.gettimeofday then
    local sec, usec = vim.uv.gettimeofday()
    if sec then return sec, usec or 0 end
  end
  return os.time(), 0
end

local function history_file()
  return state.config.history_file or (vim.fn.stdpath("data") .. "/poste-http/history.json")
end

--- Whether a file:write call succeeded. Lua 5.1 raises on quota but returns
--- nil, err on disk-full, so both shapes have to be treated as failures.
--- Exported for the persistence spec; no state, no I/O.
--- @param ok boolean  pcall flag
--- @param result any  pcall's first return
--- @param err any  pcall's second return
--- @return boolean ok
--- @return string|nil reason
local function write_succeeded(ok, result, err)
  if not ok then return false, tostring(result) end
  if result == nil then return false, tostring(err) end
  return true, nil
end
M._write_succeeded = write_succeeded

--- Write the full history to disk (synchronous). Bounded, not small: up to
--- http_history_max (default 100) entries with body/request_body/
--- request_headers each truncated to MAX_BODY_SAVE — worst case tens of MB
--- to json.encode + write on the main loop. If a run's add_entry bursts
--- (orchestration chains) start showing up in startup profiles, debounce
--- or move the encode to a uv.new_work thread before shrinking either
--- bound.
local function persist()
  if not state.config.persist_history then return end
  -- _jq is transient UI state (jq filter result + original lines up to 2x
  -- the body size); it must not reach disk. Nil it out around the encode —
  -- persist runs synchronously on the main loop, so nothing re-enters.
  local saved_jq = {}
  local saved_caches = {}
  for i, entry in ipairs(state.http_history) do
    saved_jq[i] = entry._jq
    entry._jq = nil
    if entry.response then
      local saved = {}
      for _, key in ipairs(RESPONSE_RENDER_CACHE_FIELDS) do
        saved[key] = entry.response[key]
        entry.response[key] = nil
      end
      saved_caches[i] = saved
    end
  end
  local ok, payload = pcall(vim.json.encode, state.http_history)
  for i, entry in ipairs(state.http_history) do
    entry._jq = saved_jq[i]
    if entry.response then
      for key, value in pairs(saved_caches[i] or {}) do
        entry.response[key] = value
      end
    end
  end
  if not ok or not payload then
    -- Silent return froze the file with zero signal (every later add_entry
    -- retried the same failing encode); say what broke.
    if state.log then state.log("WARN", "history persist failed: " .. tostring(payload)) end
    return
  end
  local file = history_file()
  local ok_dir, _ = pcall(vim.fn.mkdir, vim.fn.fnamemodify(file, ":h"), "p")
  if not ok_dir then return end
  -- Write to a sibling temp file and rename over the target: opening the
  -- live file with "w" truncates it before the write, so a disk-full or
  -- quota failure used to destroy the last good history.
  local tmp = file .. ".tmp"
  local fd, err = io.open(tmp, "w")
  if not fd then
    if state.log then state.log("WARN", "history persist failed: " .. tostring(err)) end
    return
  end
  -- file:write can either raise (quota) or return nil, err (disk full), and
  -- add_entry runs on keymap paths with no outer pcall. Check both shapes —
  -- the old code only looked at the pcall flag, so a nil return was silent.
  local write_ok, w_err = write_succeeded(pcall(fd.write, fd, payload))
  local close_ok = pcall(fd.close, fd)
  if not (write_ok and close_ok) then
    pcall(os.remove, tmp)
    if state.log then
      state.log("WARN", "history persist failed: " .. tostring(w_err or "close failed"))
    end
    return
  end
  local rename_ok = os.rename(tmp, file)
  if not rename_ok then
    pcall(os.remove, tmp)
    if state.log then state.log("WARN", "history persist failed: cannot replace " .. file) end
  end
end

--- Strings-only fields on a persisted response. `format_view` concatenates,
--- `:sub`s and `:gmatch`s every one of them, so a non-string is dropped
--- (the renderer's own fallback then applies) instead of raising mid-render.
local RESPONSE_STRING_FIELDS = {
  "status_text", "url", "content_type", "protocol", "body",
}

--- Same idea for `response.metadata`: every one of these is printed or
--- `:gmatch`ed by the Verbose / Request tabs.
local METADATA_STRING_FIELDS = {
  "method", "request_headers", "request_body", "timestamp", "env",
  "file_path", "file_content_type", "error", "exit_code", "verbose",
}

--- Coerce a value to a finite number, or nil when it is not one.
--- Non-finite (a hand-edited `"time": 1e999` decodes to math.huge) must not
--- survive: vim.json.encode raises on inf, and the swallowed error froze the
--- whole history file at its last good state.
local function as_number(v)
  if type(v) == "number" then
    if v ~= v or v == math.huge or v == -math.huge then return nil end
    return v
  end
  local n = tonumber(v)
  if n ~= n or n == math.huge or n == -math.huge then return nil end
  return n
end

--- Persisted display strings must stay one physical line: history rows and
--- winbar labels are written through nvim_buf_set_lines / winbar strings,
--- which cannot carry embedded newlines. Normalize once at the load boundary
--- so every consumer does not need its own guard.
--- @param v any
--- @return string
local function single_line(v)
  if type(v) ~= "string" then return "" end
  return (v:gsub("%c", " "))
end

--- @param m any
--- @return table|nil
local function sanitize_metadata(m)
  if type(m) ~= "table" then return nil end
  for _, k in ipairs(METADATA_STRING_FIELDS) do
    if m[k] ~= nil then
      if type(m[k]) ~= "string" then
        m[k] = nil
      else
        m[k] = single_line(m[k])
      end
    end
  end
  if m.file_size ~= nil then m.file_size = as_number(m.file_size) end
  -- `frames` is the WebSocket transcript: the Messages view iterates it.
  if m.frames ~= nil and type(m.frames) ~= "table" then m.frames = nil end
  if type(m.frames) == "table" then
    for _, key in ipairs({ "sent", "received" }) do
      local entries = m.frames[key]
      if type(entries) ~= "table" then
        m.frames[key] = {}
      else
        local kept = {}
        for _, f in ipairs(entries) do
          if type(f) == "table" then
            if f.data == nil or type(f.data) == "string" then
              kept[#kept + 1] = f
            end
          elseif type(f) == "string" then
            kept[#kept + 1] = f
          end
        end
        m.frames[key] = kept
      end
    end
  end
  return m
end

--- Drop every field the list / detail renderers index with the wrong type.
---
--- "The field is a table" is not the same claim as "its entries are
--- well-formed", and neither covers the SCALARS next to it: a hand-edited or
--- older-format `"time": "abc"`, `"latency_ms": "slow"` or `"url": {}` used
--- to raise inside format_list_line / format_view and kill the whole
--- browser. One drifted field costs one field, never the entry or the file.
--- @param r any
--- @return table|nil
local function sanitize_response(r)
  if type(r) ~= "table" then return nil end
  for _, k in ipairs(RESPONSE_STRING_FIELDS) do
    if r[k] ~= nil and type(r[k]) ~= "string" then r[k] = nil end
  end
  if r.status ~= nil then r.status = as_number(r.status) end
  if r.latency_ms ~= nil then r.latency_ms = as_number(r.latency_ms) end
  if r.ok ~= nil and type(r.ok) ~= "boolean" then r.ok = nil end
  if r.cookies ~= nil and type(r.cookies) ~= "table" then r.cookies = nil end
  if type(r.headers) == "table" then
    -- Each header must be a {name, value} string pair. Checking only the
    -- container let `"headers": [[42, "x"]]` through to several consumers
    -- that index both halves as strings: has_attachment_disposition /
    -- extract_disposition_filename (`h[1]:lower()`) and verbose's
    -- format_response_size (`#h[1]`), all of which raised mid-render.
    local kept = {}
    for _, h in ipairs(r.headers) do
      if type(h) == "table" and type(h[1]) == "string" and type(h[2]) == "string" then
        kept[#kept + 1] = h
      end
    end
    r.headers = kept
  elseif r.headers ~= nil then
    r.headers = nil
  end
  r.metadata = sanitize_metadata(r.metadata)
  return r
end

--- @param a any
--- @return table|nil
local function sanitize_assertion_results(a)
  if type(a) ~= "table" then return nil end
  if a.tests ~= nil and type(a.tests) ~= "table" then a.tests = {} end
  if a.logs ~= nil and type(a.logs) ~= "table" then a.logs = {} end
  for _, k in ipairs({ "total", "passed", "failed" }) do
    if a[k] ~= nil then a[k] = as_number(a[k]) end
  end
  if a.error ~= nil and type(a.error) ~= "string" then a.error = nil end
  return a
end

--- Drop only the values `vim.json.encode` cannot represent (NaN / ±inf),
--- recursing into nested tables.
---
--- The live add_entry path is not a load boundary: its field TYPES are
--- whatever the executor produced, and a legitimate `metadata.exit_code = 0`
--- or `file_size = 123` must not be deleted just because a string-only
--- sanitizer ran. Persisted history re-reads through the strict
--- sanitize_response/sanitize_metadata below; this only keeps a bad number
--- from freezing the whole file.
--- @param value any
--- @return any
local function strip_non_finite(value)
  if type(value) == "number" then
    if value ~= value or value == math.huge or value == -math.huge then
      return nil
    end
    return value
  end
  if type(value) ~= "table" then return value end
  for k, v in pairs(value) do
    value[k] = strip_non_finite(v)
  end
  return value
end

--- Load persisted history at startup (idempotent).
function M.load()
  if not state.config.persist_history then return end
  local file = history_file()
  if vim.fn.filereadable(file) == 0 then return end
  local fd = io.open(file, "r")
  if not fd then return end
  local content = fd:read("*a")
  fd:close()
  if not content or content == "" then return end
  local ok, entries = pcall(vim.json.decode, content)
  if not ok or type(entries) ~= "table" then
    if state.log then state.log("WARN", "history load failed: invalid JSON in " .. file) end
    return
  end
  local loaded = {}
  local max_id = 0
  for _, e in ipairs(entries) do
    -- type(e.id) == "number": one corrupt id ("abc" from a hand-edited
    -- file) threw on `e.id > max_id` and the wrapping pcall silently
    -- dropped EVERY entry from that point on.
    -- `1e999` in a hand-edited file decodes to math.huge, which is still a
    -- "number": it survived the old type check and became the id counter,
    -- after which every encode failed and the file froze permanently.
    local id = e and type(e) == "table" and as_number(e.id) or nil
    if id and id > 0 and id == math.floor(id) then
      e.id = id
      -- The inner fields also came from disk (hand-editable, written by
      -- older versions): the detail views index them as tables/strings
      -- (response.headers ipairs, response.body length, metadata table,
      -- #script_logs, assertions shape). A drifted field is dropped here —
      -- the entry keeps its name/time in the list — instead of raising
      -- mid-render in format_view / format_list_line.
      e.name = single_line(e.name)
      e.source_file = single_line(e.source_file)
      -- `time`/`time_usec` feed os.date and integer division: a string
      -- there raised "bad argument #2 to 'date'" on the very first row.
      if e.time ~= nil then e.time = as_number(e.time) end
      if e.time_usec ~= nil then e.time_usec = as_number(e.time_usec) end
      e.response = sanitize_response(e.response)
      e.assertion_results = sanitize_assertion_results(e.assertion_results)
      if e.script_logs ~= nil then
        if type(e.script_logs) ~= "table" then
          e.script_logs = nil
        else
          local logs = {}
          for _, msg in ipairs(e.script_logs) do
            if type(msg) == "string" then logs[#logs + 1] = msg end
          end
          e.script_logs = logs
        end
      end
      table.insert(loaded, e)
      if e.id > max_id then max_id = e.id end
    end
  end
  if #loaded > 0 then
    state.http_history = loaded
    local max = state.config.http_history_max or state.http_history_max
    if #state.http_history > max then
      for _ = 1, #state.http_history - max do
        table.remove(state.http_history)
      end
    end
    state.http_history_id_counter = max_id
  end
end

-- { [entry_id] = { [view_name] = { row, col }, ... }, ... } — declared before
-- add_entry/delete_entry reference it (a local read before its declaration
-- line resolves to a nil GLOBAL, the family shadowing pitfall).
local _detail_cursor = {}

function M.add_entry(name, response, assertion_results, script_logs, source_file)
  -- Self-heal a counter poisoned by an old build (or a stub): an infinite
  -- counter would make every subsequent encode fail.
  if not as_number(state.http_history_id_counter) then
    state.http_history_id_counter = 0
  end
  state.http_history_id_counter = math.floor(state.http_history_id_counter) + 1
  local sec, usec = now()
  local entry = {
    id = state.http_history_id_counter,
    name = single_line(name),
    time = sec,
    time_usec = usec,
    source_file = source_file or "",
    -- The response is live (not read from disk), but latency/status can
    -- still arrive as inf/NaN from a stubbed or exotic executor, and
    -- vim.json.encode raises on those.
    response = strip_non_finite(truncate_response(response)),
    assertion_results = assertion_results and vim.deepcopy(assertion_results) or nil,
    script_logs = script_logs and vim.deepcopy(script_logs) or nil,
  }
  entry.assertion_results = strip_non_finite(entry.assertion_results)
  table.insert(state.http_history, 1, entry)
  local max = state.config.http_history_max or state.http_history_max
  if #state.http_history > max then
    local evicted = table.remove(state.http_history)
    -- the evicted entry's cursor memory is dead weight from here on
    _detail_cursor[evicted.id] = nil
  end
  persist()
end

function M.delete_entry(id)
  for i, entry in ipairs(state.http_history) do
    if entry.id == id then
      table.remove(state.http_history, i)
      _detail_cursor[id] = nil
      persist()
      return
    end
  end
end

--- Render "HH:MM:SS.mmm". Total by contract: `time`/`time_usec` come from
--- persisted JSON, and `os.date` raises on a non-number second argument —
--- the load boundary normalises them, this keeps a stubbed/legacy entry
--- from taking the list window down anyway.
local function format_timestamp(time, usec)
  if type(time) ~= "number" then return "" end
  local ms = 0
  if as_number(usec) then ms = math.floor(usec / 1000) end
  -- os.date returns nil (it does not raise) for a finite but out-of-range
  -- epoch such as 1e300; "%s.%03d" then rendered the literal "nil.000".
  local stamp = os.date("%H:%M:%S", time)
  if not stamp then return "" end
  return string.format("%s.%03d", stamp, ms)
end

local function entry_method(entry)
  if not entry then return "" end
  local m = entry.method
  if (m == nil or m == "") and entry.response and entry.response.metadata then
    m = entry.response.metadata.method
  end
  if type(m) ~= "string" then return "" end
  return vim.trim(m):upper()
end

local function format_elapsed(ms)
  if type(ms) ~= "number" then return "-" end
  if ms >= 1000 then
    return string.format("%.2f s", ms / 1000)
  end
  return string.format("%.2f ms", ms)
end

--- Build the five display cells for one history entry (method, name, status,
--- elapsed, timestamp). Also returns the raw status for highlight mapping.
local function build_row(entry)
  local status = entry.response and entry.response.status
  local method = entry_method(entry)
  if method == "" then method = "-" end
  local status_text = (tonumber(status) or 0) > 0 and tostring(status) or "-"
  return {
    method,
    entry.name or "",
    status_text,
    format_elapsed(entry.response and entry.response.latency_ms),
    format_timestamp(entry.time, entry.time_usec),
  }, status
end

--- Attach highlight groups and byte ranges to the rendered cells of one row.
local function entry_info(cells, status)
  return {
    method = cells[1].text,
    method_hl = semantics.method_hl(cells[1].text),
    method_col = cells[1].col,
    method_end = cells[1].end_col,
    status = cells[3].text,
    status_hl = semantics.status_hl(status),
    status_col = cells[3].col,
    status_end = cells[3].end_col,
    elapsed_col = cells[4].col,
    elapsed_end = cells[4].end_col,
    ts_col = cells[5].col,
  }
end

--- Build the display line for one history entry.
--- Returns the line text plus column metadata used for extmark highlighting.
--- `width` is the total list width (defaults to the current list window width).
local function format_list_line(entry, width)
  local row, status = build_row(entry)
  local lines, cells = columns.render({ row }, LIST_COLS, { width = width or list_width })
  return lines[1], entry_info(cells[1], status)
end

local function get_active_tabs()
  local entry = state.http_history[current_index]
  if not entry then return {} end
  local body_suffix
  if entry._jq and entry._jq.query then
    body_suffix = " | jq: " .. entry._jq.query
  end
  local tabs = {
    { id = "body", label = winbar.tab_label("body", body_suffix) },
  }
  local r = entry.response
  if r and r.metadata and r.metadata.request_body and r.metadata.request_body ~= "" then
    table.insert(tabs, { id = "request", label = winbar.tab_label("request") })
  end
  table.insert(tabs, { id = "verbose", label = winbar.tab_label("verbose") })
  if entry.assertion_results then
    table.insert(tabs, { id = "assertions", label = winbar.tab_label("assertions") })
  end
  if entry.script_logs and #entry.script_logs > 0 then
    table.insert(tabs, { id = "script_logs", label = winbar.tab_label("script_logs") })
  end
  return tabs
end

local function update_winbar()
  if not detail_win or not vim.api.nvim_win_is_valid(detail_win) then return end
  vim.wo[detail_win].winbar = winbar.render_tabs(get_active_tabs(), detail_view)
end

local function render_detail()
  if not detail_buf or not vim.api.nvim_buf_is_valid(detail_buf) then return end

  -- Save cursor for the current entry+view before re-rendering
  local entry = state.http_history[current_index]
  if entry and detail_win and vim.api.nvim_win_is_valid(detail_win) then
    local pos = vim.api.nvim_win_get_cursor(detail_win)
    _detail_cursor[entry.id] = _detail_cursor[entry.id] or {}
    _detail_cursor[entry.id][detail_view] = pos
  end

  entry = state.http_history[current_index]
  if not entry then
    render.set_lines(detail_buf, { "(no history)" }, { filetype = "text" })
    update_winbar()
    return
  end

  local r = entry.response
  local jq_lines = nil
  if detail_view == "body" and entry._jq and entry._jq.is_filtered then
    jq_lines = entry._jq.lines
  end

  local opts = {
    pending_request = nil,
    assertion_results = entry.assertion_results,
    script_logs = entry.script_logs,
    jq_lines = jq_lines,
  }
  local lines, filetype = format.format_view(detail_view, r, opts)

  lines = buffer.sanitize_lines(lines)

  render.set_lines(detail_buf, lines, { filetype = filetype or "text" })

  local saved = _detail_cursor[entry.id] and _detail_cursor[entry.id][detail_view]
  if saved then
    local max_line = vim.api.nvim_buf_line_count(detail_buf)
    if saved[1] <= max_line then
      pcall(vim.api.nvim_win_set_cursor, detail_win, saved)
    else
      pcall(vim.api.nvim_win_set_cursor, detail_win, { max_line, 0 })
    end
  else
    pcall(vim.api.nvim_win_set_cursor, detail_win, { 1, 0 })
  end
  update_winbar()

  if filetype == "json" then
    if detail_win and vim.api.nvim_win_is_valid(detail_win) then
      vim.wo[detail_win].foldmethod = "indent"
      vim.wo[detail_win].foldlevel = 99
      vim.wo[detail_win].foldcolumn = "0"
    end
  end

  format.apply_view_highlights(detail_buf, detail_view, lines, r)
end

--- Run jq and report failure the way json.apply_filter does: vim.fn.system
--- only captures stdout, so a bad query exits non-zero with empty output —
--- treating that as success silently wiped the detail pane.
--- Exposed for specs (vim.v.shell_error cannot be forced in headless runs).
function M._run_jq(query, body)
  local ok, output = pcall(vim.fn.system, { "jq", query, "-r" }, body)
  if ok and vim.v.shell_error == 0 then
    return true, output
  end
  return false, output
end

--- Apply a jq query to one history entry's response body and render the
--- result into the detail pane buffer. The <leader>j keymap resolves the
--- current entry; specs call this directly with a stub entry.
--- Returns true when the filter was applied.
function M.apply_jq_filter(entry, query, pane_buf)
  if not entry or not entry.response or not entry.response.body then return false end

  if not entry._jq then entry._jq = {} end
  if not entry._jq.original_lines then
    entry._jq.original_lines = vim.api.nvim_buf_get_lines(pane_buf, 0, -1, false)
  end

  local result
  if vim.fn.executable("jq") == 1 then
    local ok, output = M._run_jq(query, entry.response.body)
    if not ok then
      notify("jq error: " .. (output or "unknown"), vim.log.levels.ERROR)
      return false
    end
    result = format.pretty_body(output, "application/json")
  else
    local json = require("poste-http.http.json")
    result = json._jsonpath_query(entry.response.body, query)
  end

  if not result then return false end

  local lines = vim.split(result, "\n")
  entry._jq.query = query
  entry._jq.is_filtered = true
  entry._jq.lines = lines

  render.set_lines(pane_buf, buffer.sanitize_lines(lines))

  if detail_win and vim.api.nvim_win_is_valid(detail_win) then
    vim.wo[detail_win].foldmethod = "indent"
    vim.wo[detail_win].foldlevel = 99
    vim.wo[detail_win].foldcolumn = "0"
  end

  update_winbar()
  return true
end

local function history_jq_filter(query)
  M.apply_jq_filter(state.http_history[current_index], query, detail_buf)
end

local function history_jq_restore()
  local entry = state.http_history[current_index]
  if not entry or not entry._jq or not entry._jq.original_lines then return end

  render.set_lines(detail_buf, buffer.sanitize_lines(entry._jq.original_lines))

  entry._jq = nil

  local ft = "text"
  if entry.response and entry.response.content_type then
    ft = format.detect_filetype(entry.response.content_type)
  end
  vim.bo[detail_buf].filetype = ft
  update_winbar()
end

local function render_list()
  if not list_buf or not vim.api.nvim_buf_is_valid(list_buf) then return end
  vim.api.nvim_buf_clear_namespace(list_buf, list_ns, 0, -1)

  local lines = { "(no history)" }
  local line_info = {}

  if #state.http_history > 0 then
    local rows = {}
    local statuses = {}
    for i, entry in ipairs(state.http_history) do
      rows[i], statuses[i] = build_row(entry)
    end
    local rendered, cells = columns.render(rows, LIST_COLS, { width = list_width })
    lines = rendered
    for i = 1, #rows do
      line_info[i] = entry_info(cells[i], statuses[i])
    end
  end

  render.set_lines(list_buf, lines, { filetype = "poste_history_list" })

  -- Colored method, elapsed, and gray timestamp via extmarks
  for i, line in ipairs(lines) do
    local info = line_info[i]
    if info then
      vim.api.nvim_buf_set_extmark(list_buf, list_ns, i - 1, info.method_col, {
        end_col = info.method_end,
        hl_group = info.method_hl,
        priority = 100,
      })
      vim.api.nvim_buf_set_extmark(list_buf, list_ns, i - 1, info.status_col, {
        end_col = info.status_end,
        hl_group = info.status_hl,
        priority = 100,
      })
      vim.api.nvim_buf_set_extmark(list_buf, list_ns, i - 1, info.elapsed_col, {
        end_col = info.elapsed_end,
        hl_group = "PosteLatency",
        priority = 100,
      })
      if info.ts_col <= #line then
        vim.api.nvim_buf_set_extmark(list_buf, list_ns, i - 1, info.ts_col, {
          end_col = #line,
          hl_group = "Comment",
          priority = 100,
        })
      end
    end
  end

  if current_index == nil and #state.http_history > 0 then
    current_index = 1
  end

  if current_index and current_index <= #state.http_history then
    pcall(vim.api.nvim_win_set_cursor, list_win, { current_index, 0 })
  end
end

-- Double-press guard for the destructive clear-all: the first D arms and
-- announces the count, a second D within 3s executes. Stale arming never
-- outlives the browser window.
local clear_armed_since = nil

local function hide()
  if hiding then return end
  hiding = true
  if list_win and vim.api.nvim_win_is_valid(list_win) then
    pcall(vim.api.nvim_win_close, list_win, true)
  end
  if detail_win and vim.api.nvim_win_is_valid(detail_win) then
    pcall(vim.api.nvim_win_close, detail_win, true)
  end
  list_buf = nil
  list_win = nil
  detail_buf = nil
  detail_win = nil
  current_index = nil
  detail_view = DEFAULT_DETAIL_VIEW
  clear_armed_since = nil
  -- Per-entry cursor memory only matters while the browser is open; keeping
  -- it across closes just accumulates dead rows for evicted entries
  -- (REVIEW-2026-09-13 follow-up).
  _detail_cursor = {}
  hiding = false
end

local function navigate_list(direction)
  if #state.http_history == 0 then return end
  -- The real cursor is authoritative: native motions (gg, G, <C-d>, ...) move
  -- it without touching current_index. Resync first so j/k are anchored to
  -- where the cursor actually is, not a stale baseline (history ghost-cursor
  -- bug: gg/G then j/k landed one line past the visual position).
  local pos = vim.api.nvim_win_get_cursor(list_win)
  if pos and pos[1] and pos[1] >= 1 and pos[1] <= #state.http_history then
    current_index = pos[1]
  end
  if current_index == nil then
    current_index = direction > 0 and 1 or #state.http_history
  else
    current_index = current_index + direction
    if current_index < 1 then current_index = #state.http_history
    elseif current_index > #state.http_history then current_index = 1 end
  end
  pcall(vim.api.nvim_win_set_cursor, list_win, { current_index, 0 })
  render_detail()
end

--- Jump the list cursor to a history index (gg / G): syncs current_index,
--- the buffer cursor, and the detail pane in one step.
local function jump_to(index)
  if #state.http_history == 0 then return end
  if index < 1 then index = 1
  elseif index > #state.http_history then index = #state.http_history end
  current_index = index
  pcall(vim.api.nvim_win_set_cursor, list_win, { current_index, 0 })
  render_detail()
end

local function delete_at_cursor()
  if #state.http_history == 0 or not current_index then return end
  local entry = state.http_history[current_index]
  M.delete_entry(entry.id)
  -- `current_index` must stay a VALID index or nil: clamping to
  -- `#state.http_history` after removing the last entry left it at 0, which
  -- is not a valid buffer line (render_list's set_cursor pcall swallowed the
  -- error) and not a nil the `current_index == nil` bootstrap can repair.
  if #state.http_history == 0 then
    current_index = nil
  elseif current_index > #state.http_history then
    current_index = #state.http_history
  end
  render_list()
  render_detail()
end

--- Wipe every history entry (in-memory ring + the persisted file) and
--- re-render the browser. Also exposed as M.clear for specs/commands.
function M.clear()
  state.http_history = {}
  state.http_history_id_counter = 0
  _detail_cursor = {}
  current_index = nil
  clear_armed_since = nil
  pcall(os.remove, history_file())
  render_list()
  render_detail()
end

local function clear_all()
  if #state.http_history == 0 then return end
  local armed_at = os.time()
  if clear_armed_since and armed_at - clear_armed_since <= 3 then
    M.clear()
    return
  end
  clear_armed_since = armed_at
  notify(
    string.format("Press D again within 3s to clear all %d history entries", #state.http_history),
    vim.log.levels.WARN)
end

local function switch_tab(tab_id)
  detail_view = tab_id
  render_detail()
end

local function cycle_tab(direction)
  detail_view = winbar.cycle(get_active_tabs(), detail_view, direction) or detail_view
  render_detail()
end

local function focus_detail()
  if detail_win and vim.api.nvim_win_is_valid(detail_win) then
    vim.api.nvim_set_current_win(detail_win)
  end
end

local function wincmd_list()
  if list_win and vim.api.nvim_win_is_valid(list_win) then
    vim.api.nvim_set_current_win(list_win)
  end
end

local function wincmd_detail()
  if detail_win and vim.api.nvim_win_is_valid(detail_win) then
    vim.api.nvim_set_current_win(detail_win)
  end
end

local function setup_detail_keymaps()
  keymaps.register_all(detail_buf, "http_response", {
    { action = "close", default = "q", handler = hide },
    { action = "view_body", default = "B", handler = function() switch_tab("body") end },
    { action = "view_request", default = "R", handler = function() switch_tab("request") end },
    { action = "view_verbose", default = "E", handler = function() switch_tab("verbose") end },
    { action = "view_assertions", default = "A", handler = function() switch_tab("assertions") end },
    { action = "view_script_logs", default = "S", handler = function() switch_tab("script_logs") end },
    { action = "next_tab", default = "<Tab>", handler = function() cycle_tab(1) end },
    { action = "prev_tab", default = "<S-Tab>", handler = function() cycle_tab(-1) end },
    { action = "json_filter", default = "<leader>j", handler = function()
      if vim.bo[detail_buf].filetype ~= "json" then return end
      local entry = state.http_history[current_index]
      if not entry then return end
      local saved_response = state.last_response
      state.last_response = entry.response
      local json = require("poste-http.http.json")
      -- Restore on BOTH paths: get_key_paths raising used to leave
      -- state.last_response pointing at the history entry for good, and
      -- every later response render then showed stale history data.
      local ok, paths = pcall(json.get_key_paths)
      state.last_response = saved_response
      paths = ok and paths or {}
      if #paths > 0 then
        vim.ui.select(paths, {
          prompt = "jq filter",
          format_item = function(item) return item end,
        }, function(choice)
          if choice then history_jq_filter(choice) end
        end)
      else
        local hist_entry = state.http_history[current_index]
        local default_q = (hist_entry and hist_entry._jq and hist_entry._jq.query) or ""
        vim.ui.input({ prompt = "jq> ", default = default_q }, function(q)
          if q and q ~= "" then history_jq_filter(q) end
        end)
      end
    end },
    { action = "json_restore", default = "<leader>jc", handler = history_jq_restore },
  })

  vim.keymap.set("n", "<C-h>", wincmd_list, { buffer = detail_buf, noremap = true, silent = true, nowait = true })

  -- Family float convention: <Esc> mirrors the configured close key (q) on
  -- both panes (util.open_doc_preview / poste-mq result panel precedent).
  vim.keymap.set("n", "<Esc>", hide, { buffer = detail_buf, noremap = true, silent = true, nowait = true })
end

local function setup_list_keymaps()
  keymaps.register_all(list_buf, "http_history", {
    { action = "close", default = "q", handler = hide },
    { action = "delete_entry", default = "dd", handler = delete_at_cursor },
    { action = "clear_all", default = "D", handler = clear_all },
    { action = "focus_detail", default = "<CR>", handler = focus_detail },
  })
  vim.keymap.set("n", "<Esc>", hide, { buffer = list_buf, noremap = true, silent = true, nowait = true })

  vim.keymap.set("n", "j", function() navigate_list(1) end, { buffer = list_buf, noremap = true, silent = true })
  vim.keymap.set("n", "k", function() navigate_list(-1) end, { buffer = list_buf, noremap = true, silent = true })
  vim.keymap.set("n", "gg", function()
    local c = vim.v.count
    jump_to(c > 0 and c or 1)
  end, { buffer = list_buf, noremap = true, silent = true })
  vim.keymap.set("n", "G", function()
    local c = vim.v.count
    jump_to(c > 0 and c or #state.http_history)
  end, { buffer = list_buf, noremap = true, silent = true })
  vim.keymap.set("n", "<C-l>", wincmd_detail, { buffer = list_buf, noremap = true, silent = true, nowait = true })

  vim.api.nvim_buf_attach(list_buf, false, {
    on_detach = function()
      hide()
    end,
  })
end

--- Pure: list/detail pane widths for `avail_width` editor columns.
--- On a normal editor the list keeps its full 53 columns; on a narrow one
--- the list shrinks first (columns.render truncates cells to whatever width
--- it is given) and the detail pane is clamped to a positive floor —
--- nvim_open_win rejects width < 1, which used to make :PosteHttpHistory
--- close itself instantly on terminals under ~56 columns.
function M._layout_widths(avail_width)
  local gap = 1
  local MIN_DETAIL = 20
  local list = 53
  if avail_width < list + gap + 1 + MIN_DETAIL then
    list = math.max(24, avail_width - gap - 1 - MIN_DETAIL)
  end
  local detail = math.max(MIN_DETAIL, avail_width - list - gap - 1)
  return list, detail
end

function M.show()

  if list_win and vim.api.nvim_win_is_valid(list_win) then
    pcall(vim.api.nvim_set_current_win, list_win)
    return
  end

  local editor_width = vim.o.columns
  local editor_height = vim.o.lines
  local total_width = math.floor(editor_width * 0.92)
  local total_height = math.floor(editor_height * 0.88)
  local top = math.floor((editor_height - total_height) / 2)
  local left = math.floor((editor_width - total_width) / 2)
  local gap = 1

  local list_w, detail_width = M._layout_widths(total_width)
  list_width = list_w

  -- close_keys = {}: the list/detail keymaps below own "q" (hide closes both
  -- windows), so the float primitive must not map its own close keys.
  list_buf, list_win = float.open({
    width = list_width,
    height = total_height,
    row = top,
    col = left,
    border = "single",
    title = " Poste HTTP History ",
    cursorline = true,
    close_keys = {},
  })
  if not list_win then return end

  detail_buf, detail_win = float.open({
    width = detail_width,
    height = total_height,
    row = top,
    col = left + list_width + gap,
    border = "single",
    focus = false,
    close_keys = {},
  })
  if not detail_win then
    hide()
    return
  end

  current_index = nil
  detail_view = DEFAULT_DETAIL_VIEW

  setup_list_keymaps()
  setup_detail_keymaps()

  render_list()
  render_detail()

  pcall(vim.api.nvim_set_current_win, list_win)
end

--- Build the history list line for an entry (pure, window-free).
--- @param entry table
--- @param width number  Available display width
--- @return string, table  rendered line, extmark info (method/status/elapsed/ts columns + hl groups)
function M.format_list_line(entry, width)
  return format_list_line(entry, width)
end

return M
