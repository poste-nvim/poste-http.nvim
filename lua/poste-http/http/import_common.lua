--- Shared primitives for the import/run modules.
---
--- Split out of import.lua (2026-11-03 review): directive-line parsing and
--- the pure file/value helpers are used by import.lua (index building),
--- import_lua.lua (Lua data imports) and import_exec.lua (execution), so
--- they live in one dependency-free module. Pure functions, no state.
local M = {}

--- Parse a single line for import directive.
--- @param line string
--- @return table|nil  { type = "bare"|"aliased", path = string, alias = string|nil }
function M.parse_import_line(line)
  local trimmed = vim.trim(line)
  -- Guard accepts any whitespace: the extractors below match %s+, so a
  -- tab-separated "import\t./path" must not fall through unrecognized.
  if not trimmed:match("^import%s") then return nil end

  -- import ./path as alias
  local path, alias = trimmed:match("^import%s+(%S+)%s+as%s+(%S+)")
  if path and alias then
    alias = vim.trim(alias)
    return { type = "aliased", path = vim.trim(path), alias = alias }
  end

  -- import ./path
  local bare_path = trimmed:match("^import%s+(%S+)")
  if bare_path then
    return { type = "bare", path = vim.trim(bare_path) }
  end

  return nil
end

--- Parse a single line for run directive.
--- @param line string
--- @return table|nil  { type = "by_name"|"by_alias"|"by_path",
---                      name = string|nil, alias = string|nil, path = string|nil,
---                      vars = { string: string } }
function M.parse_run_line(line)
  local trimmed = vim.trim(line)
  -- Same %s guard as parse_import_line: "run\t#Name" is a run line too.
  if not trimmed:lower():match("^run%s") then return nil end

  local rest = trimmed:match("^[Rr][Uu][Nn]%s+(.+)")
  if not rest then return nil end

  -- Extract optional inline variables: (@key=val, ...)
  local target, vars_str = rest:match("^(.+)%s*%((.+)%)%s*$")
  if not target then
    target = rest
    vars_str = nil
  end

  -- `var_map` avoids shadowing the poste-http.http.vars module upvalue.
  local var_map = {}
  if vars_str then
    for pair in vars_str:gmatch("[^,]+") do
      pair = vim.trim(pair)
      local key, value = pair:match("^@?(%w[%w_]*)%s*=%s*(.+)%s*$")
      if key then
        var_map[key] = vim.trim(value)
      end
    end
  end

  target = vim.trim(target)

  -- run #alias.Name
  local alias_name, req_name = target:match("^#([^%.]+)%.(.+)$")
  if alias_name and req_name then
    return { type = "by_alias", alias = alias_name, name = vim.trim(req_name), vars = var_map }
  end

  -- run #Name
  local name = target:match("^#(.+)$")
  if name then
    return { type = "by_name", name = vim.trim(name), vars = var_map }
  end

  -- run ./path
  return { type = "by_path", path = target, vars = var_map }
end

--- Resolve a relative or absolute path against the current buffer's directory.
--- @param path string
--- @param buf_dir string|nil  Directory of the current .http file
--- @return string  Resolved absolute path
function M.resolve_path(path, buf_dir)
  if path:sub(1, 1) == "/" then
    return path
  end
  if path:sub(1, 1) == "~" then
    return vim.fn.expand(path)
  end
  if buf_dir and buf_dir ~= "" then
    return vim.fn.simplify(buf_dir .. "/" .. path)
  end
  return path
end

--- Extract all named request blocks from file content.
--- Returns list of { name = string, line = number }
--- @param content string
--- @return table[]
function M.extract_request_names(content)
  local requests = {}
  local lines = vim.split(content, "\n", { plain = true })
  for i, line in ipairs(lines) do
    local name = line:match("^%s*###%s+(%S.*)$")
    if name then
      name = vim.trim(name)
      if name ~= "" then
        table.insert(requests, { name = name, line = i })
      end
    end
  end
  return requests
end

--- Read a file and return its content.
--- @param path string
--- @return string|nil, string|nil  content, error
function M.read_file(path)
  local f, err = io.open(path, "r")
  if not f then
    return nil, err
  end
  local content = f:read("*a")
  f:close()
  return content, nil
end

--- Convert a Lua value to an HTTP string representation.
--- Numbers → tostring, strings → as-is, tables → JSON, booleans → tostring, nil → ""
--- @param val any
--- @return string
function M.value_to_http_string(val)
  local t = type(val)
  if t == "string" then
    return val
  elseif t == "number" or t == "boolean" then
    return tostring(val)
  elseif t == "table" then
    local ok, encoded = pcall(vim.json.encode, val)
    if ok then return encoded end
    return ""
  else
    return ""
  end
end

return M
