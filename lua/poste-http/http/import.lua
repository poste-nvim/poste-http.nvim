--- Import/run cross-file reference resolution for HTTP requests.
---
--- Syntax:
---   import ./auth.http                    # bare import, requests merged into global scope
---   import ./orders.http as orders        # aliased import, namespace isolation
---   run #Login                            # execute bare imported request
---   run #orders.ListOrders                # execute aliased request
---   run #Login (@token=xyz)               # execute with variable overrides
---   run ./batch.http                      # execute all requests in file
---
--- Alias rules:
---   - Aliases must be unique (duplicate alias → error)
---   - Aliased requests only accessible via #alias.Name, not bare #Name
---   - Bare import name collisions: later overrides earlier (warning)

--- 2026-11-03 review split (SRP): this module keeps the directive parsing
--- and reference resolution core. The execution engine (curl runs, scripts,
--- batch, @var overrides) lives in import_exec.lua, the Lua data-import
--- subsystem in import_lua.lua, shared parsing primitives in
--- import_common.lua. The full public surface is preserved here via the
--- re-exports at the bottom — run.lua / orchestration.lua / nav.lua / tests
--- keep requiring THIS module.
local import_common = require("poste-http.http.import_common")
local import_lua = require("poste-http.http.import_lua")
local import_exec = require("poste-http.http.import_exec")

local M = {}

--- Collect all imports and run directives from a buffer's content.
--- Imports are collected from anywhere in the file (top-level or between blocks).
--- @param buf_content string  Full buffer content
--- @return { imports = table[], runs = table[] }
function M.collect_directives(buf_content)
  local imports = {}
  local runs = {}

  for line in buf_content:gmatch("[^\n]+") do
    local imp = import_common.parse_import_line(line)
    if imp then
      table.insert(imports, imp)
    else
      local run = import_common.parse_run_line(line)
      if run then
        table.insert(runs, run)
      end
    end
  end

  return { imports = imports, runs = runs }
end

--- Build an import index from a list of import directives.
--- Reads each imported file and extracts its request names.
--- @param imports table[]  List of import directives
--- @param buf_dir string   Directory of the current buffer (for resolving relative paths)
--- @return { bare = { path: string, requests: {name: string, line: number}[] }[],
---           aliased = { [alias]: { path: string, requests: table[] } },
---           errors = string[],
---           warnings = string[] }
function M.build_import_index(imports, buf_dir)
  local index = { bare = {}, aliased = {}, errors = {}, warnings = {} }
  local seen_aliases = {}
  -- Cumulative bare-name owner (request name → most recent declaring path):
  -- rebuilding the map from ALL previous entries per import was O(B²·R).
  local bare_name_owner = {}

  for _, imp in ipairs(imports) do
    local file_path = import_common.resolve_path(imp.path, buf_dir)
    if file_path:match("%.lua$") then
      -- Lua module import: load and execute through the cached loader.
      -- Rebuilding the index (cache.collect_import_index runs on every `#`
      -- completion) used to bare-load and EXECUTE the file each time —
      -- side effects stacked up per keystroke, and the mtime cache below
      -- was bypassed entirely on this path.
      local exports, lua_err = import_lua.cached_lua_exports(file_path, imp.path, false)
      if lua_err then
        table.insert(index.errors, lua_err)
      else
        exports = exports or {}
        local entry = { path = file_path, exports = exports, is_lua = true }
        if imp.type == "aliased" then
          if seen_aliases[imp.alias] then
            table.insert(index.errors, string.format("Duplicate alias '%s': %s and %s",
              imp.alias, seen_aliases[imp.alias], imp.path))
          else
            seen_aliases[imp.alias] = imp.path
            index.aliased[imp.alias] = entry
          end
        else
          table.insert(index.bare, entry)
        end
      end
    else
      local content, err = import_common.read_file(file_path)
      if not content then
        table.insert(index.errors, string.format("Cannot read import '%s': %s", imp.path, err or "unknown error"))
      else
        local requests = import_common.extract_request_names(content)
        if imp.type == "aliased" then
          if seen_aliases[imp.alias] then
            table.insert(index.errors, string.format("Duplicate alias '%s': %s and %s",
              imp.alias, seen_aliases[imp.alias], imp.path))
          else
            seen_aliases[imp.alias] = imp.path
            index.aliased[imp.alias] = { path = file_path, requests = requests, content = content }
          end
        else
          -- Name collisions with earlier bare imports. resolve_reference scans
          -- bare entries in REVERSE, so this later import really does override
          -- the older one — the warning matches the lookup direction.
          for _, req in ipairs(requests) do
            if bare_name_owner[req.name] then
              table.insert(index.warnings,
                string.format("Warning: request '%s' in %s overrides same name in %s",
                  req.name, imp.path, bare_name_owner[req.name]))
            end
          end
          table.insert(index.bare, { path = file_path, requests = requests, content = content })
          for _, req in ipairs(requests) do
            bare_name_owner[req.name] = imp.path
          end
        end
      end
    end
  end

  return index
end

--- Resolve a name or alias.Name reference to a specific request.
--- First checks aliases, then bare imports.
--- @param reference string  "Name" or "alias.Name"
--- @param index table  Import index from build_import_index()
--- @return { path: string, line: number, request: {name: string, line: number} }|nil
local function resolve_reference(reference, index)
  -- Try alias.Name format first
  local alias, name = reference:match("^([^%.]+)%.(.+)$")
  if alias and name then
    local entry = index.aliased[alias]
    if entry and not entry.is_lua then
      for _, req in ipairs(entry.requests) do
        if req.name == name then
          return { path = entry.path, line = req.line, request = req }
        end
      end
    end
    -- No alias.Name hit: fall through to the bare scan. A dotted reference
    -- can be a bare import's LITERAL request name ("Get User.v2"); returning
    -- nil here made such requests unresolvable. Alias form keeps precedence.
  end

  -- Bare name lookup, LATEST import first. The build warns "overrides same
  -- name" for duplicates and docs/user/syntax.md promises the later import
  -- wins — a forward ipairs scan returned the FIRST match and silently ran
  -- the older file's request while the user was told the new one took over.
  for i = #index.bare, 1, -1 do
    local entry = index.bare[i]
    -- Lua imports index exports, not requests — nothing to resolve here.
    if not entry.is_lua then
      for _, req in ipairs(entry.requests) do
        if req.name == reference then
          return { path = entry.path, line = req.line, request = req }
        end
      end
    end
  end

  return nil
end

--- Build import index for the current buffer and resolve a run directive.
--- @param buf number|nil  Buffer number (default: current)
--- @param cursor_line number|nil  Line number of the run directive (1-indexed)
--- @return { action: "execute"|"execute_all"|"none",
---           path: string|nil, line: number|nil, vars: table|nil,
---           error: string|nil }
function M.resolve_run_at_cursor(buf, cursor_line)
  buf = buf or vim.api.nvim_get_current_buf()
  cursor_line = cursor_line or vim.fn.line(".")

  local buf_name = vim.api.nvim_buf_get_name(buf)
  local buf_dir = buf_name ~= "" and vim.fn.fnamemodify(buf_name, ":h") or vim.fn.getcwd()
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local total = #lines

  -- Find block start (### marker above cursor), then walk forward to find `run` line
  local block_start = 0
  for i = cursor_line, 1, -1 do
    local text = (lines[i] or "")
    if text:match("^%s*###") then
      block_start = i
      break
    end
  end

  local run = nil
  local run_line = nil
  for i = block_start + 1, total do
    local text = (lines[i] or "")
    if text:match("^%s*###") then
      break
    end
    local maybe_run = import_common.parse_run_line(text)
    if maybe_run then
      run = maybe_run
      run_line = i
      break
    end
  end
  if not run then
    return { action = "none" }
  end

  if run.type == "by_path" then
    local file_path = import_common.resolve_path(run.path, buf_dir)
    local content, err = import_common.read_file(file_path)
    if not content then
      return { action = "none", error = string.format("Cannot open '%s': %s", run.path, err or "unknown") }
    end
    -- Execute all requests in the file
    return { action = "execute_all", path = file_path, content = content, vars = run.vars, run_line = run_line }
  end

  -- by_name or by_alias: need to resolve through imports
  local full_content = table.concat(lines, "\n")
  local directives = M.collect_directives(full_content)
  local index = M.build_import_index(directives.imports, buf_dir)

  if #index.errors > 0 then
    return { action = "none", error = table.concat(index.errors, "\n") }
  end

  local reference = run.type == "by_alias" and (run.alias .. "." .. run.name) or run.name
  local resolved = resolve_reference(reference, index)

  if not resolved then
    if run.type == "by_alias" then
      return { action = "none", error = string.format("Alias '%s' or request '%s' not found", run.alias, run.name) }
    else
      return { action = "none", error = string.format("Request '%s' not found in imports", run.name) }
    end
  end

  return {
    action = "execute",
    path = resolved.path,
    line = resolved.line,
    vars = run.vars,
    request_name = resolved.request.name,
    run_line = run_line,
    warnings = index.warnings,
  }
end

--- Resolve a request reference ("#Name" or "#alias.Name") against the
--- imports declared in a buffer. Used by the client.run() orchestration
--- primitive and by tests.
--- @param target string  "#Name" or "#alias.Name"
--- @param buf number|nil  Buffer whose imports define the reference
--- @return table|nil  { action = "execute", path = string, line = number,
---                      request_name = string, vars = table }
--- @return string|nil  Error message when unresolvable
function M.resolve_request_reference(target, buf)
  buf = buf or vim.api.nvim_get_current_buf()

  local buf_name = vim.api.nvim_buf_get_name(buf)
  local buf_dir = buf_name ~= "" and vim.fn.fnamemodify(buf_name, ":h") or vim.fn.getcwd()
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local full_content = table.concat(lines, "\n")

  local directives = M.collect_directives(full_content)
  local index = M.build_import_index(directives.imports, buf_dir)
  if #index.errors > 0 then
    return nil, table.concat(index.errors, "\n")
  end

  local reference = target:match("^#(.+)$") or target
  local resolved = resolve_reference(reference, index)
  if not resolved then
    return nil, string.format("Request '%s' not found in imports", reference)
  end

  return {
    action = "execute",
    path = resolved.path,
    line = resolved.line,
    vars = {},
    request_name = resolved.request.name,
  }
end

--- Execute a request by reference with typed arguments (client.run primitive).
--- Args are Lua values converted to HTTP strings: strings as-is, numbers and
--- booleans via tostring, tables as JSON, nil as empty string.
--- @param target string  "#Name" or "#alias.Name"
--- @param args table|nil  { name = value, ... }
--- @param opts table|nil  { buf = number } buffer whose imports resolve the reference
--- @param callback function|nil  (ok: boolean, response: table|nil, request_name: string|nil, error: string|nil)
function M.execute_request_reference(target, args, opts, callback)
  opts = opts or {}
  local resolved, err = M.resolve_request_reference(target, opts.buf)
  if not resolved then
    if callback then callback(false, nil, nil, err) end
    return
  end

  local var_map = {}
  if args then
    for name, value in pairs(args) do
      var_map[name] = import_common.value_to_http_string(value)
    end
  end
  resolved.vars = var_map

  -- run_err: not the resolve `err` above — this is the run's own failure
  -- reason threaded through execute_run_directive's third callback value.
  M.execute_run_directive(resolved, function(ok, response, run_err)
    if callback then callback(ok, response, resolved.request_name, run_err) end
  end)
end

--- Build and display import resolution status for the current buffer.
--- Parses import directives, builds the import index, and returns a formatted table.
--- @return string[]  Lines of status output
function M.status()
  local buf = vim.api.nvim_get_current_buf()
  local buf_name = vim.api.nvim_buf_get_name(buf)
  local buf_dir = buf_name ~= "" and vim.fn.fnamemodify(buf_name, ":h") or vim.fn.getcwd()

  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local full_content = table.concat(lines, "\n")
  local directives = M.collect_directives(full_content)
  local index = M.build_import_index(directives.imports, buf_dir)

  local out = {}
  table.insert(out, string.format("Import status for: %s", buf_name ~= "" and vim.fn.fnamemodify(buf_name, ":t") or "(unsaved)"))
  table.insert(out, "")

  -- Errors
  if #index.errors > 0 then
    table.insert(out, "Errors:")
    for _, err in ipairs(index.errors) do
      table.insert(out, "  " .. err)
    end
    table.insert(out, "")
  end

  -- Warnings
  if #index.warnings > 0 then
    table.insert(out, "Warnings:")
    for _, w in ipairs(index.warnings) do
      table.insert(out, "  " .. w)
    end
    table.insert(out, "")
  end

  -- Bare imports
  table.insert(out, string.format("Bare imports (%d):", #index.bare))
  for _, entry in ipairs(index.bare) do
    if entry.is_lua then
      table.insert(out, string.format("  %s (Lua module)", entry.path))
      for k, _ in pairs(entry.exports or {}) do
        table.insert(out, string.format("    %s", k))
      end
    else
      table.insert(out, string.format("  %s (%d requests)", entry.path, #entry.requests))
      for _, req in ipairs(entry.requests) do
        table.insert(out, string.format("    #%s  (line %d)", req.name, req.line))
      end
    end
  end
  table.insert(out, "")

  -- Aliased imports
  local alias_keys = {}
  for k in pairs(index.aliased) do table.insert(alias_keys, k) end
  table.sort(alias_keys)
  table.insert(out, string.format("Aliased imports (%d):", #alias_keys))
  for _, alias in ipairs(alias_keys) do
    local entry = index.aliased[alias]
    if entry.is_lua then
      table.insert(out, string.format("  %s → %s (Lua module)", alias, entry.path))
      for k, _ in pairs(entry.exports) do
        table.insert(out, string.format("    %s.%s", alias, k))
      end
    else
      table.insert(out, string.format("  %s → %s (%d requests)", alias, entry.path, #entry.requests))
      for _, req in ipairs(entry.requests) do
        table.insert(out, string.format("    #%s.%s  (line %d)", alias, req.name, req.line))
      end
    end
  end

  return out
end

--- Resolve a dot-separated keypath against an exports table.
--- Supports: "key", "key.subkey", "key[1]", "key[1].subkey"
--- @param exports table  Lua module exports table

M.parse_import_line = import_common.parse_import_line
M.parse_run_line = import_common.parse_run_line
M.resolve_path = import_common.resolve_path
M.extract_request_names = import_common.extract_request_names
M.resolve_reference = resolve_reference
M.value_to_http_string = import_common.value_to_http_string
M.resolve_path_for_export = import_lua.resolve_path_for_export
M.resolve_lua_imports = import_lua.resolve_lua_imports
M.resolve_lua_keypath = import_lua.resolve_lua_keypath
M.execute_run_directive = import_exec.execute_run_directive
M.execute_all_requests = import_exec.execute_all_requests
M.apply_variable_overrides = import_exec.apply_variable_overrides
M.execute_import_via_curl = import_exec.execute_import_via_curl

return M
