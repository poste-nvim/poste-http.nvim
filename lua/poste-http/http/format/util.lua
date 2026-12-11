--- Shared utilities for response formatters.
local state = require("poste-http.state")

local M = {}

--- Split a body into lines, optionally stopping after `limit` lines.
---
--- Large-response previews only render a handful of lines but used to split
--- the whole body first, allocating one string per line for a payload that
--- may be many MB. `limit` must count the same way `#split_lines(body)` does
--- (empty input has zero lines; "a\nb\n" has two, not three).
--- @param str any
--- @param limit integer|nil  maximum number of lines to return
--- @return string[]
function M.split_lines(str, limit)
  if type(str) ~= "string" or str == "" then return {} end
  local lines = {}
  local idx = 1
  while idx <= #str do
    if limit and limit > 0 and #lines >= limit then break end
    local next_idx = str:find("\n", idx)
    if not next_idx then
      table.insert(lines, str:sub(idx))
      break
    end
    table.insert(lines, str:sub(idx, next_idx - 1))
    idx = next_idx + 1
  end
  return lines
end

--- Count lines with split_lines' contract, without building the line array.
--- @param str string
--- @return integer
function M.count_lines(str)
  if type(str) ~= "string" or str == "" then return 0 end
  local count = 0
  local idx = 1
  while idx <= #str do
    count = count + 1
    local next_idx = str:find("\n", idx, true)
    if not next_idx then break end
    idx = next_idx + 1
  end
  return count
end

--- Human-readable byte size, e.g. "1.5 KB".
---
--- Total by contract: `bytes` reaches here from response metadata, which is
--- re-rendered from persisted history (a hand-edited / older-format
--- `"file_size": "big"` is legal JSON). `math.abs` on that string raised
--- "bad argument #1 to 'abs' (number expected, got string)" and took the
--- whole Verbose/Body tab with it, so a non-number degrades to "0 B"
--- instead of raising. `image_meta.human_size` deliberately keeps its own
--- copy (it returns "?" and must not require state.lua / vim.* — see its
--- module header); this one is the response-rendering contract.
--- @param bytes any
--- @return string
function M.human_size(bytes)
  if type(bytes) ~= "number" then return "0 B" end
  -- Below one byte math.log is negative and the unit index wraps
  -- (0.5 rendered as "512.0 TB"); the integer branch also floors it to 0.
  if bytes < 1 then return "0 B" end
  -- Non-finite (1e999 decodes to math.huge): log(inf) is inf, so the unit
  -- lookup would miss and `%.1f` would print "inf"/"nan". Clamp to the
  -- largest unit with a sane value instead.
  if bytes ~= bytes or bytes == math.huge or bytes == -math.huge or bytes < 0 then
    return "0 B"
  end
  local units = { "B", "KB", "MB", "GB", "TB" }
  local magnitude = math.floor(math.log(bytes, 1024))
  local unit = units[magnitude + 1] or "TB"
  local value = bytes / (1024 ^ magnitude)
  if magnitude == 0 then
    return string.format("%d %s", bytes, unit)
  end
  return string.format("%.1f %s", value, unit)
end

--- @param body any
--- @return boolean
function M.is_large_body(body)
  if type(body) ~= "string" then return false end
  local cfg = state.config or {}
  local max_size = cfg.max_body_preview_size or (1024 * 1024)
  return #body > max_size
end

--- Write body to path, reporting both writer failure shapes: file:write
--- raises on quota but returns nil, err on a full disk. A nil return used
--- to leave metadata.file_path pointing at an empty/partial file.
--- @param path string
--- @param body string
--- @return boolean ok, string|nil err
local function write_file(path, body)
  local fd, open_err = io.open(path, "wb")
  if not fd then return false, open_err end
  local ok, res, err = pcall(fd.write, fd, body)
  pcall(fd.close, fd)
  if not ok or res == nil then
    -- Do not leave a truncated file behind for metadata.file_path to point at.
    pcall(os.remove, path)
    return false, tostring(not ok and res or err)
  end
  return true, nil
end

function M.save_body_to_file(body, content_type, r)
  if type(body) ~= "string" then return { "(no body to dump)" } end
  local cfg = state.config or {}
  -- A non-positive preview budget would render no preview line at all, so
  -- the "N more lines" footer claimed nothing was hidden while the whole
  -- body was. Treat it as a floor, not a value.
  local preview_lines = math.max(1, tonumber(cfg.body_preview_lines) or 20)
  local cache_dir = cfg.response_cache_dir or vim.fn.stdpath("cache") .. "/poste_res"
  vim.fn.mkdir(cache_dir, "p")
  -- Millisecond suffix from hrtime: strftime %6N is a glibc extension and
  -- yields a literal "6N" on macOS, collapsing the name to second precision
  -- so two responses in the same second would overwrite each other.
  local uv = vim.uv or vim.loop
  local ms = math.floor((uv.hrtime() / 1e6) % 1000)
  local tmp_file = string.format("%s/res_%s_%03d.txt", cache_dir, vim.fn.strftime("%Y%m%d_%H%M%S"), ms)
  -- Keep the caller's contract (list of lines) even when the dump fails;
  -- returning nil would crash the render pipeline on ipairs().
  local ok, write_err = write_file(tmp_file, body)
  if not ok then
    return { string.format("(failed to write body dump: %s: %s)", tmp_file, tostring(write_err)) }
  end
  if not r.metadata then r.metadata = {} end
  r.metadata.file_path = tmp_file
  r.metadata.file_size = #body
  r.metadata.file_content_type = content_type
  local total_lines = M.count_lines(body)
  local truncated = {}
  local preview_count = math.min(preview_lines, total_lines)
  local lines = M.split_lines(body, preview_count)
  for _, line in ipairs(lines) do
    table.insert(truncated, line)
  end
  local remaining = total_lines - preview_count
  table.insert(truncated, string.format("...  (%d more lines, %s total)", remaining, M.human_size(#body)))
  table.insert(truncated, string.format("  File:        %s", tmp_file))
  return truncated
end

--- Escape a string as a JSON string body: backslash, quote, explicit
--- escapes for the common whitespace controls, and \u00XX for the rest.
--- @return string  parens drop gsub's substitution count (the tail call
--- would otherwise ship two values to any non-concatenating caller).
local function json_escape(s)
  return (s:gsub('\\', '\\\\')
    :gsub('"', '\\"')
    :gsub('\n', '\\n')
    :gsub('\r', '\\r')
    :gsub('\t', '\\t')
    :gsub('%c', function(c) return string.format("\\u%04x", c:byte()) end))
end

function M.json_pretty(value, indent)
  indent = indent or 0
  local indent_str = string.rep("  ", indent)
  local indent_str_inner = string.rep("  ", indent + 1)
  if type(value) == "table" then
    -- `vim.json.decode("{}")` tags the table as an empty dict while a
    -- decoded `[]` is a list. Without this the array heuristic saw
    -- #value == 0 and rewrote an empty JSON object as "[]".
    if next(value) == nil and vim.islist(value) == false then
      return "{}"
    end
    local is_array = true
    local max_idx = 0
    for k, _ in pairs(value) do
      if type(k) ~= "number" or k ~= math.floor(k) or k < 1 then
        is_array = false
        break
      end
      max_idx = math.max(max_idx, k)
    end
    is_array = is_array and max_idx == #value
    if is_array then
      if #value == 0 then return "[]" end
      local items = {}
      for _, v in ipairs(value) do
        table.insert(items, indent_str_inner .. M.json_pretty(v, indent + 1))
      end
      return "[\n" .. table.concat(items, ",\n") .. "\n" .. indent_str .. "]"
    else
      local keys = {}
      for k in pairs(value) do table.insert(keys, k) end
      -- Keys can mix types when the table was built in Lua rather than
      -- decoded from JSON (sparse arrays land here too); a bare table.sort
      -- raises "attempt to compare number with string" on that input.
      table.sort(keys, function(a, b)
        if type(a) == type(b) then return a < b end
        return type(a) == "number"
      end)
      if #keys == 0 then return "{}" end
      local items = {}
      for _, k in ipairs(keys) do
        local v = value[k]
        -- Keys are strings too: an unescaped quote/backslash in a key
        -- emitted invalid JSON that broke the json treesitter parse.
        table.insert(items, indent_str_inner .. '"' .. json_escape(tostring(k)) .. '": ' .. M.json_pretty(v, indent + 1))
      end
      return "{\n" .. table.concat(items, ",\n") .. "\n" .. indent_str .. "}"
    end
  elseif type(value) == "string" then
    return '"' .. json_escape(value) .. '"'
  elseif type(value) == "number" then
    -- vim.json.decode accepts 1e999 and hands back math.huge; tostring
    -- emitted a bare "inf"/"nan", which is invalid JSON and broke every
    -- later parse of the formatted body (jq, treesitter, filters).
    -- Non-finite encodes as null, the jq/JS convention.
    if value ~= value or value == math.huge or value == -math.huge then
      return "null"
    end
    return tostring(value)
  elseif type(value) == "boolean" then
    return value and "true" or "false"
  elseif value == nil or value == vim.NIL then
    return "null"
  else
    return tostring(value)
  end
end

--- Decode %XX escapes and '+' (space) in a urlencoded component.
--- '+' → space runs first so %2B decodes to a literal plus.
--- Exported for the verbose Query Parameters display (bug: it used to
--- decode %XX before '+', turning an encoded literal plus into a space).
--- @param s any  non-strings decode to ""
--- @return string
function M.url_decode(s)
  if type(s) ~= "string" then return "" end
  s = s:gsub("+", " ")
  -- Parens drop gsub's second return (the substitution count): a bare
  -- `return s:gsub(...)` ships two values, which corrupts any caller that
  -- consumes varargs or uses this in a table constructor.
  return (s:gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end))
end

function M.format_urlencoded_body(body)
  if type(body) ~= "string" or body == "" then return nil end
  local lines = {}
  for pair in body:gmatch("[^&]+") do
    local key, val = pair:match("^([^=]+)=(.*)$")
    if key and val ~= nil then
      key = M.url_decode(key)
      val = M.url_decode(val)
      table.insert(lines, string.format("  %s: %s", key, val))
    end
  end
  if #lines == 0 then return nil end
  return lines
end

--- Try to pretty-print JSON body; return as-is if not JSON or if already formatted
function M.pretty_body(body, content_type)
  if type(body) ~= "string" or body == "" then return "" end
  -- A trailing newline is common server framing, not proof of pretty
  -- printing: `{"a":1}\n` skipped the reformat. Only interior newlines
  -- mark a body as already formatted.
  local trimmed = vim.trim(body)
  if not trimmed:find("\n", 1, true)
      and (type(content_type) ~= "string" or content_type:find("json")
        or trimmed:sub(1, 1) == "{" or trimmed:sub(1, 1) == "[") then
    local ok, decoded = pcall(vim.json.decode, body)
    if ok and decoded then
      return M.json_pretty(decoded)
    end
  end
  return body
end

---------------------------------------------------------------------------
-- Content-type classification
---------------------------------------------------------------------------

-- Single source of truth for content-type → treesitter filetype. format.lua
-- and format/verbose.lua each used to keep a private copy that drifted.
M.content_type_map = {
  ["application/json"] = "json",
  ["application/ld+json"] = "json",
  ["application/vnd.api+json"] = "json",
  ["text/html"] = "html",
  ["application/xhtml+xml"] = "html",
  ["text/xml"] = "xml",
  ["application/xml"] = "xml",
  ["application/rss+xml"] = "xml",
  ["application/atom+xml"] = "xml",
  ["text/javascript"] = "javascript",
  ["application/javascript"] = "javascript",
  ["text/css"] = "css",
  ["text/markdown"] = "markdown",
  ["text/yaml"] = "yaml",
  ["application/x-yaml"] = "yaml",
  ["text/plain"] = "text",
}

--- Extract the bare mime (no parameters) from a Content-Type value.
--- Non-strings (a drifted `"content_type": 42` from persisted history)
--- collapse to "", which every caller already treats as "unknown".
--- @param content_type any
--- @return string
function M.mime_of(content_type)
  if type(content_type) ~= "string" then return "" end
  local mime = content_type:match("^([^;]+)") or content_type
  return vim.trim(mime):lower()
end

--- Whether a response with this Content-Type should render as text rather
--- than being dumped to a file behind a "Binary File Response" card.
---
--- The legacy test was "mime mentions text/json/xml/html", which misrouted
--- textual types whose names carry none of those markers
--- (application/x-www-form-urlencoded, application/javascript, yaml
--- variants, …) to the binary path. Those are listed explicitly; the
--- structured +json/+xml suffixes are honored too. Unknown types still
--- default to binary — dumping mojibake into the buffer is worse than the
--- card. An empty type counts as text (same behavior as before).
function M.is_text_content_type(content_type)
  local mime = M.mime_of(content_type)
  if mime == "" then return true end
  if mime:find("text") or mime:find("json") or mime:find("xml") or mime:find("html") then
    return true
  end
  if mime:match("%+json$") or mime:match("%+xml$") then return true end
  local extra_text_mimes = {
    ["application/x-www-form-urlencoded"] = true,
    ["application/javascript"] = true,
    ["application/x-yaml"] = true,
    ["application/yaml"] = true,
    ["application/toml"] = true,
    ["application/graphql"] = true,
  }
  return extra_text_mimes[mime] or false
end

local content_type_ext = {
  ["application/vnd.ms-excel"] = ".xls",
  ["application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"] = ".xlsx",
  ["application/vnd.openxmlformats-officedocument.wordprocessingml.document"] = ".docx",
  ["application/pdf"] = ".pdf",
  ["application/zip"] = ".zip",
  ["application/gzip"] = ".gz",
  ["image/png"] = ".png",
  ["image/jpeg"] = ".jpg",
  ["image/gif"] = ".gif",
  ["image/webp"] = ".webp",
  ["image/svg+xml"] = ".svg",
  ["text/csv"] = ".csv",
  ["text/plain"] = ".txt",
  ["application/json"] = ".json",
  ["application/octet-stream"] = ".bin",
}

function M.content_type_extension(content_type)
  if not content_type then return ".bin" end
  local mime = M.mime_of(content_type)
  return content_type_ext[mime] or ".bin"
end

--- A header pair is usable only when both halves are strings. `headers` can
--- come from a hand-edited / older-format history.json (history.load drops
--- malformed entries too, but these helpers are public and must stay total).
local function header_pair(h)
  if type(h) ~= "table" then return nil end
  local k, v = h[1], h[2]
  if type(k) ~= "string" or type(v) ~= "string" then return nil end
  return k, v
end

function M.extract_disposition_filename(headers)
  for _, h in ipairs(headers or {}) do
    local k, v = header_pair(h)
    if k and k:lower() == "content-disposition" then
      local val = v
      if val:lower():find("attachment") then
        local fn = val:match('filename="([^"]*)"')
        if not fn then
          fn = val:match("filename=([^;]+)")
        end
        if fn then
          fn = vim.trim(fn)
          fn = fn:gsub("[/\\]", "_")
          -- A blank name joins onto the directory itself, and a bare "." /
          -- ".." has no separator to sanitize but still resolves outside the
          -- cache directory. Neither is a usable filename.
          if fn == "" or fn == "." or fn == ".." then fn = "download" end
        end
        return fn
      end
    end
  end
  return nil
end

function M.has_attachment_disposition(headers)
  for _, h in ipairs(headers or {}) do
    local k, v = header_pair(h)
    if k and k:lower() == "content-disposition" then
      return v:lower():find("attachment") ~= nil
    end
  end
  return false
end

--- Shared body of save_binary_body / save_binary_file (the twins differed
--- by exactly one metadata flag).
local function save_binary(body, filename, content_type, r, is_attachment)
  if type(body) ~= "string" then return nil end
  local cfg = state.config or {}
  local cache_dir = cfg.response_cache_dir or vim.fn.stdpath("cache") .. "/poste_res"
  vim.fn.mkdir(cache_dir, "p")
  local file_path = cache_dir .. "/" .. filename
  if not write_file(file_path, body) then return nil end
  if not r.metadata then r.metadata = {} end
  r.metadata.file_path = file_path
  r.metadata.file_size = #body
  r.metadata.file_content_type = content_type
  r.metadata.content_disposition_attachment = is_attachment
  return file_path
end

--- Dump a binary body to the response cache dir. `body` must be a string:
--- a drifted `"body": 42` from persisted history would raise inside
--- `f:write`, so the guard keeps the caller's contract (path or nil).
function M.save_binary_body(body, filename, content_type, r)
  return save_binary(body, filename, content_type, r, true)
end

function M.save_binary_file(body, filename, content_type, r)
  return save_binary(body, filename, content_type, r, nil)
end

--- `prefix_YYYYmmdd_HHMMSS_mmm<ext>` — the generated name for a body saved to
--- disk.
---
--- Sub-second precision comes from the monotonic clock, not os.date: several
--- responses rendered in the same second must not collide on one filename.
--- A single builder keeps body.lua, verbose.lua and attachment_filename in
--- step (the `res_` prefix is the "no Content-Disposition" case, `download_`
--- the attachment one).
--- @param prefix string  "res" | "download"
--- @param ext string     extension including the dot, e.g. ".png"
--- @return string
function M.generated_filename(prefix, ext)
  local ms = math.floor(((vim.uv or vim.loop).hrtime() / 1e6) % 1000)
  return (prefix or "res") .. "_" .. os.date("%Y%m%d_%H%M%S")
    .. string.format("_%03d", ms) .. (ext or "")
end

function M.attachment_filename(r)
  local fn = M.extract_disposition_filename(r.headers)
  if fn and fn ~= "" then return fn end
  return M.generated_filename("download", M.content_type_extension(r.content_type))
end

return M
