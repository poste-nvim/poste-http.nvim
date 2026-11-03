--- Execution engine for import/run directives.
---
--- Split out of import.lua (2026-11-03 review, SRP): running the requests an
--- import resolves to (curl execution, pre/post scripts, batch runs, @var
--- override injection). Parsing and reference resolution live in import.lua,
--- Lua data imports in import_lua.lua — this module depends only on
--- import_common plus the request pipeline (resolve/scripts/curl_exec).
local state = require("poste-http.state")
local util = require("poste-http.util")
local uv = vim.uv or vim.loop
local notify = require("poste-http.ui.notify").notify
local import_common = require("poste-http.http.import_common")
local request_vars = require("poste-http.http.request_vars")
local resolve = require("poste-http.http.resolve")
local curl_exec = require("poste-http.http.curl_exec")
local describe = require("poste-http.http.describe")
local vars = require("poste-http.http.vars")
local global_headers = require("poste-http.http.global_headers")

local M = {}

--- Find the end line of a request block in content.
--- @param content string  Full file content
--- @param block_start number  ### marker line (1-indexed)
--- @return number  End line of the block
local function find_block_end(content, block_start)
  local lines = vim.split(content, "\n", { plain = true })
  for i = block_start + 1, #lines do
    if lines[i]:match("^%s*###") then
      return i - 1
    end
  end
  return #lines
end

--- Lines-array variant of find_block_end: a caller that already holds the
--- file split into lines re-uses one split instead of re-splitting the whole
--- file per request (execute_all_requests paid O(requests × lines) that way).
local function find_block_end_in_lines(lines, block_start)
  for i = block_start + 1, #lines do
    if lines[i]:match("^%s*###") then
      return i - 1
    end
  end
  return #lines
end

--- Resolve imported content through the shared async pipeline.
--- Creates a scratch buffer so prompt handling has a stable buffer context.
local function resolve_import_content(content, block_start, file_path, env_name, mode, on_complete)
  local buf = vim.api.nvim_create_buf(false, true)
  pcall(vim.api.nvim_set_option_value, "buftype", "nofile", { buf = buf })
  local lines = vim.split(content, "\n", { plain = true })
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)

  resolve.resolve(content, {
    mode = mode or "import",
    buf = buf,
    cursor_line = block_start,
    block_line = block_start,
    file = file_path,
    env_name = env_name,
  }, function(resolved_content)
    pcall(vim.api.nvim_buf_delete, buf, { force = true })
    if resolved_content then
      on_complete(resolved_content)
    else
      state.log("WARN", "Import target prompt cancelled by user")
      on_complete(nil)
    end
  end)
end

--- Execute an import request block via curl (replaces poste CLI binary).
--- callback(response) on success; callback(nil, reason) on failure so the
--- caller can surface WHY (parse failure, no URL, curl error) instead of a
--- generic "request failed". Exposed for tests and import.lua's re-export.
function M.execute_import_via_curl(resolved_content, file_path, block_line, env_name, callback)
  local blocks = describe.describe_content(resolved_content, file_path)
  local meta = blocks and describe.block_at_line(blocks, block_line)
  if not meta then
    vim.schedule(function()
      notify("Could not parse request block", vim.log.levels.ERROR)
      if callback then callback(nil, "Could not parse request block") end
    end)
    return
  end

  local method = meta.method or "GET"
  local url = meta.path or ""
  local headers = meta.headers or {}
  local body = meta.body or ""

  if not url or url == "" then
    vim.schedule(function()
      notify("Import request has no URL", vim.log.levels.ERROR)
      if callback then callback(nil, "Import request has no URL") end
    end)
    return
  end

  local resolver = vars.build_resolver_from_state({
    lines = vim.split(resolved_content, "\n", { plain = true }),
    file_path = file_path,
    block_start = block_line,
    block_end = meta.end_line or block_line,
    env_name = env_name,
  })

  url = resolver:substitute(url)
  local resolved_headers = {}
  for _, h in ipairs(headers) do
    table.insert(resolved_headers, { h[1], resolver:substitute(h[2]) })
  end
  if body ~= "" then
    body = resolver:substitute(body)
  end

  local buf_dir = file_path ~= "" and vim.fn.fnamemodify(file_path, ":h") or vim.fn.getcwd()

  local merged_headers = global_headers.merge(resolved_headers, resolver)
  local h_parts = {}
  for _, h in ipairs(merged_headers) do
    table.insert(h_parts, h[1] .. ": " .. h[2])
  end
  local headers_str = #h_parts > 0 and table.concat(h_parts, "\n") or ""
  local timestamp = util.timestamp()
  local req_env = env_name or state.current_env
  state.set_pending_request({
    method = method,
    url = url,
    headers_str = headers_str,
    body = body,
    name = meta.name or "",
    env = req_env,
    timestamp = timestamp,
    start_hires = uv.hrtime(),
  })

  curl_exec.execute({
    method = method,
    url = url,
    headers = merged_headers,
    body = body,
    buf_dir = buf_dir,
    timeout = state.config.timeout,
  }, function(response)
    if response.error then
      vim.schedule(function()
        notify("Import request failed: " .. response.error, vim.log.levels.ERROR)
        if callback then callback(nil, "Import request failed: " .. response.error) end
      end)
      return
    end
    -- Attach the resolved request details to the response so views render
    -- request name/headers/body even when there is no pending_request context
    -- (multi-response chains, orchestration client.run calls).
    if response then
      response.metadata = response.metadata or {}
      local md = response.metadata
      if not md.method or md.method == "" then md.method = method end
      if not md.request_headers then md.request_headers = headers_str end
      if not md.request_body then md.request_body = body end
      if not md.timestamp then md.timestamp = timestamp end
      if not md.env then md.env = req_env end
      if not response.request_name or response.request_name == "" then
        response.request_name = meta.name or ""
      end
    end
    if callback then callback(response) end
  end)
end

--- Process target block's pre-script: extract, run in sandbox, inject vars into content.
--- Handles both request.variables.set() and client.global.set() from pre-scripts.
--- @param content string  Target file content
--- @param block_start number  ### marker line (1-indexed)
--- @param block_end number  End line of target block
--- @param file_dir string|nil  Directory of the target .http file
--- @return string  Modified content with pre-script vars + global vars injected
--- @return number  Total number of lines injected
local function process_target_pre_script(content, block_start, block_end, file_dir)
  local scripts = require("poste-http.http.scripts")

  local modified_content, pre_code = scripts.extract_pre_script_blocks(content, block_start, block_end, file_dir)
  if not pre_code then
    -- No pre-script, but still inject any existing global vars
    return scripts.inject_global_vars(content, block_start, state.global_vars)
  end

  local script_vars = scripts.collect_script_variables(modified_content, block_start, block_end, file_dir)
  local pre_result = scripts.run_pre_script(pre_code, script_vars)

  if pre_result.error then
    state.log("ERROR", "Import pre-script error: " .. pre_result.error)
    return content, 0
  end

  if pre_result.logs and #pre_result.logs > 0 then
    state.last_script_logs = state.last_script_logs or {}
    for _, msg in ipairs(pre_result.logs) do
      table.insert(state.last_script_logs, msg)
    end
  end

  local total_injected = 0

  -- Inject request.variables.set() vars
  if pre_result.variables and next(pre_result.variables) then
    local count
    -- The returned count is LINES inserted (a multi-line value serializes as
    -- the >>>/<<< heredoc form), not variables — pairs() under-counts.
    modified_content, count = scripts.inject_pre_script_vars(modified_content, block_start, pre_result.variables)
    total_injected = total_injected + count
    block_start = block_start + count  -- so global vars go after them
  end

  -- Inject client.global.set() vars (set during run_pre_script above)
  if state.global_vars and next(state.global_vars) then
    local gcount
    modified_content, gcount = scripts.inject_global_vars(modified_content, block_start, state.global_vars)
    -- inject_global_vars always returns a numeric count; no `or 0` fallback
    -- (an `a + b or 0` chain would only mask a nil, not survive it).
    total_injected = total_injected + gcount
  end

  return modified_content, total_injected
end

--- Process target block's post-script: extract and run assertion code.
--- This enables client.global.set() calls from the target block to persist
--- (e.g., setting a token) for subsequent requests in the calling file.
--- @param response table  Parsed response data
--- @param content string  Target file content (original, before pre-script injection)
--- @param block_start number  ### marker line (1-indexed)
--- @param block_end number  End line
--- @param file_dir string|nil  Directory of the target .http file
local function process_target_post_script(response, content, block_start, block_end, file_dir)
  local assertions = require("poste-http.http.assertions")
  local scripts = require("poste-http.http.scripts")

  local _, assertion_code = assertions.extract_assertion_blocks(content, block_start, block_end, file_dir)
  if not assertion_code then return end

  local script_vars = scripts.collect_script_variables(content, block_start, block_end, file_dir)
  local results = assertions.run_assertions(response, assertion_code, script_vars)

  if results and results.logs and #results.logs > 0 then
    state.last_script_logs = state.last_script_logs or {}
    for _, msg in ipairs(results.logs) do
      table.insert(state.last_script_logs, msg)
    end
  end
end

--- Execute a run directive by dispatching to the curl-based strategies:
---   - run #Name / run #alias.Name → execute single request
---   - run ./path.http → execute all requests in target file
--- @param opts table  Result from resolve_run_at_cursor()
--- @param callback function  Called with (success: boolean, response: table|nil,
---   error: string|nil) — error carries the failure reason when known
---   (resolve error, unreadable file, cancelled prompt, curl failure)
function M.execute_run_directive(opts, callback)
  if opts.action == "none" then
    if callback then callback(false, nil, opts.error) end
    return
  end

  if opts.action == "execute" then
    -- Read target file content first for pre/post-script processing
    local content, read_err = import_common.read_file(opts.path)
    if not content then
      -- read_file's io.open error already carries the path ("/x: No such
      -- file or directory"); fall back to the bare path when it does not.
      local msg = "Cannot read file: " .. tostring(read_err or opts.path)
      notify(msg, vim.log.levels.ERROR)
      if callback then callback(false, nil, msg) end
      return
    end

    -- Find target block bounds
    local block_end = find_block_end(content, opts.line)
    local orig_block_start = opts.line
    local orig_block_end = block_end  -- original bounds for post-script on original content

    resolve_import_content(content, opts.line, opts.path, state.current_env, "import", function(prompt_resolved)
      if not prompt_resolved then
        state.log("WARN", string.format("Import prompt cancelled for '%s', aborting", opts.request_name))
        -- User-visible: this nil flows into run.lua's error sign, which on
        -- its own would be a silent ✘ (batch path notifies per item, so it
        -- must not double-notify via resolve_import_content).
        local msg = string.format("Import prompt cancelled for '%s'", opts.request_name)
        notify(msg, vim.log.levels.WARN)
        if callback then callback(false, nil, msg) end
        return
      end

      local file_dir = vim.fn.fnamemodify(opts.path, ":h")

      -- Process pre-script from target block (on prompt-resolved content)
      local modified_content, injected_count = process_target_pre_script(prompt_resolved, opts.line, block_end, file_dir)

      -- Apply variable overrides if specified
      if opts.vars and next(opts.vars) then
        opts.line = opts.line + injected_count
        modified_content = M.apply_variable_overrides(modified_content, opts.line, opts.vars)
      end

      M.execute_import_via_curl(modified_content, opts.path, opts.line, state.current_env, function(response, curl_err)
        if not response then
          if callback then callback(false, nil, curl_err) end
          return
        end
        -- Run target block's post-script (so client.global.set() persists)
        -- Post-script scans the ORIGINAL content, so use the original block
        -- start (opts.line may have been shifted by pre-script injection).
        process_target_post_script(response, content, orig_block_start, orig_block_end, file_dir)
        -- Cache the response for cross-request variable resolution
        request_vars.cache_response(opts.request_name, response)
        if callback then callback(true, response) end
      end)
    end)

  elseif opts.action == "execute_all" then
    -- Execute all requests in the target file
    M.execute_all_requests(opts.path, opts.content, opts.vars, callback)
  end
end

--- Execute all named requests in a file sequentially.
--- @param file_path string
--- @param content string  File content (already read)
--- @param var_map table|nil  Variable overrides to apply to all requests
--- @param callback function
function M.execute_all_requests(file_path, content, var_map, callback)
  local requests = import_common.extract_request_names(content)
  if #requests == 0 then
    local msg = "No named requests found in " .. file_path
    notify(msg, vim.log.levels.WARN)
    if callback then callback(false, nil, msg) end
    return
  end

  local content_lines = vim.split(content, "\n", { plain = true })
  local results = {}
  local idx = 1

  local function execute_next()
    if idx > #requests then
      if callback then callback(true, results) end
      return
    end

    local req = requests[idx]
    idx = idx + 1

    resolve_import_content(content, req.line, file_path, state.current_env, "import", function(dep_resolved_content)
      if not dep_resolved_content then
        -- Prompt cancelled: record the skip and keep the batch going.
        -- dep_resolved_content is nil here, so any parsing below would crash.
        table.insert(results, { name = req.name, response = {
          status = 0, status_text = "Cancelled", body = "",
        }})
        -- Capture the ordinal now: idx is an upvalue shared with execute_next,
        -- and by the time vim.schedule fires it has already advanced to the
        -- next request (the notification showed "[2/2] <first request>").
        local pos = idx - 1
        vim.schedule(function()
          notify(string.format("[%d/%d] %s — cancelled", pos, #requests, req.name),
            vim.log.levels.WARN)
        end)
        execute_next()
        return
      end
      local block_end = find_block_end(dep_resolved_content, req.line)
      -- Post-script scans the ORIGINAL content, so its window must come from
      -- the original bounds too: prompt resolution can shift lines in the
      -- resolved copy, and a resolved-content window over the original text
      -- over-ran into the NEXT block, running other requests' assertion
      -- scripts. (The single-request path keeps original bounds for the same
      -- reason — see orig_block_end above.)
      local orig_block_end = find_block_end_in_lines(content_lines, req.line)
      local file_dir = vim.fn.fnamemodify(file_path, ":h")
      local modified_content, _ = process_target_pre_script(dep_resolved_content, req.line, block_end, file_dir)

      if var_map and next(var_map) then
        modified_content = M.apply_variable_overrides(modified_content, req.line, var_map)
      end

      M.execute_import_via_curl(modified_content, file_path, req.line, state.current_env, function(response)
        if response then
          process_target_post_script(response, content, req.line, orig_block_end, file_dir)
          request_vars.cache_response(req.name, response)
          table.insert(results, { name = req.name, response = response })
        else
          table.insert(results, { name = req.name, response = {
            status = 0, status_text = "Failed", body = "",
          }})
        end
        -- Same capture-as-local rule as the cancel branch above: idx has
        -- advanced by the time this notification is delivered.
        local pos = idx - 1
        vim.schedule(function()
          notify(string.format("[%d/%d] %s — %s", pos, #requests, req.name,
            response and (response.status .. " " .. (response.status_text or "")) or "failed"),
            vim.log.levels.INFO)
        end)
        execute_next()
      end)
    end)
  end

  execute_next()
end

--- Inject variable overrides into a request block.
--- Scans forward past existing @var defs, blanks, and entire < {% %} script blocks,
--- then inserts @var lines right before the HTTP request line. This ensures overrides
--- are processed LAST (HashMap.insert wins for same key) → highest priority.
--- @param content string  Full file content
--- @param block_line number  Line number of the ### marker (1-indexed)
--- @param var_map table  { var_name = value, ... }
--- @return string  Modified content
function M.apply_variable_overrides(content, block_line, var_map)
  if not var_map or not next(var_map) then return content end

  local lines = vim.split(content, "\n", { plain = true })

  -- Find injection point: past all @var defs, blanks, comments, and < {% %} blocks
  -- The injection point is set to the LAST line of that preamble, so injected
  -- P1 import-param @var lines come AFTER existing P2 request-level @var lines.
  -- HashMap semantics: later @var insertions overwrite earlier ones → P1 wins.
  local inject_at = block_line
  local i = block_line + 1
  while i <= #lines do
    local trimmed = vim.trim(lines[i])
    if trimmed:match("^###") then
      -- The NEXT block's separator. Never scan past it: a vars-only block
      -- (no request line) used to leak its overrides into the following
      -- request. `#`/`##` comments stay skippable below — the boundary is
      -- exactly three hashes, same rule as find_block_end.
      break
    elseif trimmed == "" or trimmed:match("^@") or trimmed:match("^%-") or trimmed:match("^#") then
      inject_at = i
      i = i + 1
      -- A `>>>` multi-line variable's body is data, not preamble: skip to
      -- the closing `<<<`. The scan used to stop at the first body line and
      -- inject the override INSIDE the variable's value.
      local _, heredoc_value = trimmed:match("^@(%S-)%s*=%s*(.*)")
      if heredoc_value and heredoc_value:match("^>>>%s*$") then
        while i <= #lines do
          local closing = vim.trim(lines[i])
          inject_at = i
          i = i + 1
          if closing:match("^<<<%s*$") then break end
        end
      end
    elseif trimmed:match("^<%s*{%%") then
      -- Skip entire pre-script block: < {% ... %}
      inject_at = i
      i = i + 1
      while i <= #lines do
        if lines[i]:find("%%}") then
          inject_at = i
          i = i + 1
          break
        end
        i = i + 1
      end
    else
      break
    end
  end

  local result = {}
  for idx, line in ipairs(lines) do
    table.insert(result, line)
    if idx == inject_at then
      for name, value in pairs(var_map) do
        table.insert(result, string.format("@%s = %s", name, value))
      end
    end
  end

  return table.concat(result, "\n")
end

return M
