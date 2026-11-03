--- Lua data-import subsystem for HTTP files.
---
--- Split out of import.lua (2026-11-03 review, SRP): `import ./x.lua` loads
--- a Lua table and resolves `{{alias.keypath}}` / `@var = alias.keypath`
--- references against it. Loads are cached by file mtime so re-indexing —
--- every `#` completion — does not re-execute the same file.
local state = require("poste-http.state")
local uv = vim.uv or vim.loop
local import_common = require("poste-http.http.import_common")

-- Locals bound to the shared module: the extracted bodies call these by
-- their old bare names. Dispatch for stub-ability is not required here —
-- import_common's functions are pure and tested directly.
local parse_import_line = import_common.parse_import_line
local resolve_path = import_common.resolve_path
local value_to_http_string = import_common.value_to_http_string

local M = {}

--- Resolve a dot-separated keypath against an exports table.
--- Supports: "key", "key.subkey", "key[1]", "key[1].subkey"
--- @param exports table  Lua module exports table
--- @param keypath string  Dot-separated path, e.g. "person.name" or "tags[1]"
--- @return any|nil  Resolved value, or nil if not found
function M.resolve_path_for_export(exports, keypath)
  if not exports or not keypath then return nil end

  local segments = {}
  local i = 1
  while i <= #keypath do
    if keypath:sub(i, i) == "." then
      i = i + 1
    else
      local start = i
      while i <= #keypath do
        local c = keypath:sub(i, i)
        if c == "." then
          break
        end
        i = i + 1
      end
      table.insert(segments, keypath:sub(start, i - 1))
    end
  end

  local current = exports
  for _, seg in ipairs(segments) do
    if type(current) ~= "table" then return nil end
    -- Handle array index: "key[1]" or "key[2]"
    local name, idx = seg:match("^(%w+)%[(%d+)%]$")
    if name then
      current = current[name]
      if type(current) == "table" then
        current = current[tonumber(idx)]
      else
        return nil
      end
    else
      current = current[seg]
    end
    if current == nil then return nil end
  end

  return current
end

-- Cache for loaded Lua modules: resolved_path → { mtime = key, exports = table, err = string|nil }.
-- Keyed by the file's mtime so editing the imported data file invalidates it
-- (same discipline as graphql_schema/grpc_proto), instead of living forever.
-- The load error is cached alongside the (empty) exports: a rebuild — every
-- `#` completion — must re-report "Cannot load/execute Lua import", not
-- silently index a module it failed to load.
local lua_module_cache = {}

local function mtime_key(path)
  local st = uv.fs_stat(path)
  local mt = st and st.mtime or nil
  return mt and (mt.sec .. "." .. mt.nsec) or "missing"
end

--- Load (or fetch from cache) the exports of a Lua import file.
--- @param file_path string  Resolved absolute path
--- @param imp_path string  As written in the import line (for log messages)
--- @param log_warn boolean  Log read/load/exec failures (status-style callers)
--- @return table exports  Empty when the file is unusable
--- @return string|nil err  Full failure message for callers that surface
---   errors themselves (build_import_index); nil on success
function M.cached_lua_exports(file_path, imp_path, log_warn)
  local key = mtime_key(file_path)
  local cached = lua_module_cache[file_path]
  if cached and cached.mtime == key then
    -- Re-surface the cached load error too: swallowing it made the first
    -- build report the failure and every later rebuild report success.
    return cached.exports, cached.err
  end

  local exports, load_err = {}, nil
  local f, err = io.open(file_path, "r")
  if not f then
    load_err = string.format("Cannot read Lua import '%s': %s", imp_path, err or "unknown")
  else
    local src = f:read("*a")
    f:close()
    local fn, l_err = load(src, "@" .. file_path)
    if not fn then
      load_err = string.format("Cannot load Lua import '%s': %s", imp_path, l_err)
    else
      local ok, result = pcall(fn)
      if not ok then
        load_err = string.format("Cannot execute Lua import '%s': %s", imp_path, result)
      else
        exports = result or {}
      end
    end
  end

  if load_err and log_warn then
    state.log("WARN", load_err)
  end
  lua_module_cache[file_path] = { mtime = key, exports = exports, err = load_err }
  return exports, load_err
end

--- Resolve Lua import references in content.
--- Finds `import ./path.lua as alias` lines, loads the Lua files,
--- and replaces:
---   - {{alias.keypath}}  → resolved value
---   - @var = alias.keypath → @var = <json_value>
--- Also strips import lines for .lua files from the content.
--- @param content string  Full buffer content
--- @param buf_dir string  Directory of the current buffer (for resolving relative paths)
--- @return string  Modified content with Lua imports resolved
function M.resolve_lua_imports(content, buf_dir)
  if not content or not buf_dir then return content end

  -- Collect Lua import directives and build result lines (import lines → blank)
  local lua_imports = {}
  local lines = vim.split(content, "\n", { plain = true })
  local result_lines = {}
  for _, line in ipairs(lines) do
    local imp = parse_import_line(line)
    if imp and imp.path:match("%.lua$") then
      table.insert(lua_imports, imp)
      table.insert(result_lines, "")
    else
      table.insert(result_lines, line)
    end
  end

  if #lua_imports == 0 then return content end

  -- Load Lua modules
  local alias_exports = {}
  for _, imp in ipairs(lua_imports) do
    local file_path = resolve_path(imp.path, buf_dir)
    local cached = M.cached_lua_exports(file_path, imp.path, true)
    if imp.type == "aliased" and imp.alias then
      alias_exports[imp.alias] = cached
    end
  end

  if not next(alias_exports) then
    return table.concat(result_lines, "\n")
  end

  for i, line in ipairs(result_lines) do
    local processed = line

    -- Replace @var = alias.keypath (iterate aliases since Lua patterns lack alternation)
    for alias, exports in pairs(alias_exports) do
      local prefix = alias .. "."
      local var_name, suffix = processed:match("^%s*@(%w[%w_]*)%s*=%s*(.+)%s*$")
      if var_name and suffix and suffix:sub(1, #prefix) == prefix then
        local keypath = suffix:sub(#prefix + 1)
        local resolved = M.resolve_path_for_export(exports, keypath)
        if resolved ~= nil then
          local line_start = processed:match("^(%s*)")
          processed = (line_start or "") .. "@" .. var_name .. " = " .. value_to_http_string(resolved)
        end
        break
      end
    end

    -- Replace {{alias.keypath}} references
    processed = processed:gsub("{{([^}]+)}}", function(match)
      for alias, exports in pairs(alias_exports) do
        local prefix = alias .. "."
        if match:sub(1, #prefix) == prefix then
          local keypath = match:sub(#prefix + 1)
          local resolved = M.resolve_path_for_export(exports, keypath)
          if resolved ~= nil then
            return value_to_http_string(resolved)
          end
          break
        end
      end
      return "{{" .. match .. "}}"
    end)

    result_lines[i] = processed
  end

  return table.concat(result_lines, "\n")
end

--- Resolve a single `alias.keypath` reference against Lua imports.
--- Parses import lines from content, loads Lua modules, and resolves the keypath.
--- @param keypath string  e.g. "m.person.age" or "m.tags[1]"
--- @param content string  Full buffer content (to find import directives)
--- @param buf_dir string  Directory of the current buffer
--- @return string|nil  Resolved value as string, or nil if unresolvable
function M.resolve_lua_keypath(keypath, content, buf_dir)
  if not keypath or not content or not buf_dir then return nil end

  local alias = keypath:match("^(%w+)%.")
  if not alias then return nil end

  for line in content:gmatch("[^\n]+") do
    local imp = parse_import_line(line)
    if imp and imp.type == "aliased" and imp.alias == alias then
      local file_path = resolve_path(imp.path, buf_dir)
      local cached = M.cached_lua_exports(file_path, imp.path, false)
      local inner_keypath = keypath:match("^%w+%.(.+)$")
      if inner_keypath then
        local resolved = M.resolve_path_for_export(cached, inner_keypath)
        if resolved ~= nil then
          return value_to_http_string(resolved)
        end
      end
      return nil
    end
  end
  return nil
end

return M
