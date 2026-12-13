local M = {}
local state = require("poste-http.state")
local util = require("poste-http.util")
local block_boundary = require("poste-http.http.block_boundary")

local VarResolver = {}
VarResolver.__index = VarResolver

function VarResolver.new()
  return setmetatable({
    import_params = {},
    request_vars = {},
    file_vars = {},
    session_vars = {},
    script_vars = {},
    env = {},
  }, VarResolver)
end

-- Resolution priority: import params > request vars > file vars > session
-- (client.global) > script variables > env.json > magic. Layer membership is
-- checked with explicit `v ~= nil`, NOT an `or` chain: `or` reads a `false`
-- value as "missing", so env.json's `"flag": false` fell through every layer
-- to the magic resolver and `{{flag}}` stayed unresolved instead of
-- substituting "false" (poste-mq's resolve_expr checks `~= nil` too).
local RESOLVE_LAYERS = {
  "import_params", "request_vars", "file_vars", "session_vars", "script_vars", "env",
}

function VarResolver:_lookup_raw(name)
  for _, layer in ipairs(RESOLVE_LAYERS) do
    local v = self[layer][name]
    if v ~= nil then return v, true end
  end
  return nil, false
end

function VarResolver:resolve(name)
  local v, found = self:_lookup_raw(name)
  if found then return v end
  return self:_resolve_magic(name)
end

--- Fully expand one variable definition: nested `{{ref}}`s resolve through
--- the same priority layers, so env values and magic (`{{$timestamp}}`) are
--- expanded too. `memo` is shared across a collection pass, so a chain
--- (`@now = {{$timestamp}}`, `@img = ...?t={{now}}`) resolves once,
--- regardless of definition order, and both see the same magic draw.
--- Cycles stay literal instead of looping.
--- @param name string
--- @param memo table|nil  shared { name = expanded_value }
--- @param seen table|nil  cycle guard
--- @return any
function VarResolver:resolve_deep(name, memo, seen)
  memo = memo or {}
  seen = seen or {}
  if memo[name] ~= nil then return memo[name] end
  if seen[name] then return nil end

  local raw, found = self:_lookup_raw(name)
  if not found then
    local magic = self:_resolve_magic(name)
    memo[name] = magic
    return magic
  end
  if type(raw) ~= "string" then
    memo[name] = raw
    return raw
  end

  seen[name] = true
  local result = raw
  for _ = 1, 20 do
    -- `next_result`, not `next` — a local named `next` shadows the global.
    local next_result = result:gsub("{{([^}]+)}}", function(var_name)
      local v = self:resolve_deep(vim.trim(var_name), memo, seen)
      if v ~= nil then return M.value_to_string(v) end
      return "{{" .. var_name .. "}}"
    end)
    if next_result == result then break end
    result = next_result
  end
  seen[name] = nil
  memo[name] = result
  return result
end

--- Magic variables (`{{$uuid}}`, `{{$timestamp}}`, ...) — one implementation
--- in util.magic_var, shared with form_data's per-block substitution.
function VarResolver:_resolve_magic(name)
  if name:sub(1, 1) ~= "$" then return nil end
  return util.magic_var(name:sub(2))
end

local function value_to_string(v)
  -- vim.NIL must render empty, not `null`: it stands for "no value" at the
  -- display/inspect boundary (see vars_spec's value_to_string contract).
  if v == vim.NIL then return "" end
  return util.value_to_http_string(v)
end

-- Inspectors and renderers outside this module (nav.show_var_value) need the
-- same table→JSON / NIL→empty normalization substitute() uses.
M.value_to_string = value_to_string

--- Expand one ref, recursively. `stack` is the active expansion path: a
--- re-entered name keeps its placeholder literal, so cycles terminate
--- without poisoning independent occurrences of the same variable.
--- `blocked` is shared with substitute()'s retry loop: a name that hit a
--- cycle must stay literal across passes, or each pass expands it again.
local CYCLE = {}
local function expand_ref(resolver, name, stack, blocked)
  if stack[name] then
    blocked[name] = true
    return CYCLE
  end
  local raw, found = resolver:_lookup_raw(name)
  if not found then
    local magic = resolver:_resolve_magic(name)
    if magic ~= nil then return magic end
    return nil
  end
  if type(raw) ~= "string" then return raw end

  stack[name] = true
  local result = raw:gsub("{{([^}]+)}}", function(ref)
    local v = expand_ref(resolver, vim.trim(ref), stack, blocked)
    if v ~= nil and v ~= CYCLE then return value_to_string(v) end
    return "{{" .. ref .. "}}"
  end)
  stack[name] = nil
  return result
end

--- Replace `{{name}}` refs in `input`. Values are expanded recursively, so
--- one pass is enough; the second pass only verifies that no new placeholder
--- was produced by a magic value.
function VarResolver:substitute(input)
  -- Mirror the family contract (poste-mq vars.expand): non-string input
  -- passes through untouched instead of crashing on `result:gsub`.
  if type(input) ~= "string" then return input end
  local blocked = {}
  local result = input
  for _ = 1, 2 do
    -- `next_result`, not `next` — a local named `next` shadows the global.
    local next_result = result:gsub("{{([^}]+)}}", function(var_name)
      -- Trim the captured name: poste-mq trims inside resolve_expr, and
      -- `{{ host }}` reads the same to a human — the un-trimmed lookup made
      -- the spaced spelling silently unresolved while `{{host}}` worked.
      local name = vim.trim(var_name)
      if blocked[name] then return "{{" .. var_name .. "}}" end
      local v = expand_ref(self, name, {}, blocked)
      if v ~= nil and v ~= CYCLE then return value_to_string(v) end
      -- Unresolved refs keep their ORIGINAL text (spacing included), so the
      -- unresolved-variable gate and the error report echo what's written.
      return "{{" .. var_name .. "}}"
    end)
    if next_result == result then break end
    result = next_result
  end
  return result
end

function M.new()
  return VarResolver.new()
end

function M.resolve_var(var_name, resolver)
  return resolver:resolve(var_name)
end

function M.substitute_vars(content, resolver)
  return resolver:substitute(content)
end

--- The _with_lines variant is the ONE implementation of @var parsing; the
--- plain shape derives from it. Two hand-maintained copies had already
--- needed the same lazy-name fix twice — a third divergence was a matter of
--- time.
function M.collect_var_defs(lines, start_idx, end_idx)
  local vars = {}
  for name, def in pairs(M.collect_var_defs_with_lines(lines, start_idx, end_idx)) do
    vars[name] = def.value
  end
  return vars
end

function M.collect_var_defs_with_lines(lines, start_idx, end_idx)
  local vars = {}
  end_idx = end_idx or #lines
  local i = start_idx or 1
  while i <= end_idx do
    local line = lines[i]
    if not line then break end
    local line_num = i
    local trimmed = vim.trim(line)
    if trimmed:sub(1, 1) == "@" then
      -- `%S-` (lazy), not `%S+`: the greedy form let the LAST `=` on the
      -- line win, so the compact `@token=eyJ9.abc==` spelled its name
      -- "token=eyJ9.abc" and its value "=". The first `=` separates name
      -- from value (query URLs, base64 padding and JWTs all carry `=`).
      local name, value = trimmed:match("^@(%S-)%s*=%s*(.*)")
      if not name then
        name, value = trimmed:match("^@(%S+)%s+(.+)")
      end
      -- The lazy name may capture empty (`@=value`): an empty name is junk,
      -- not a variable.
      if name and name ~= "" and value then
        if value:match("^>>>%s*$") then
          local multiline = {}
          i = i + 1
          while i <= end_idx do
            local ml = lines[i]
            if not ml then break end
            if vim.trim(ml):match("^<<<%s*$") then
              break
            end
            table.insert(multiline, ml)
            i = i + 1
          end
          value = table.concat(multiline, "\n")
        else
          value = value:match("^'(.-)'$") or value:match('^"(.-)"$') or value
        end
        vars[name] = { value = value, line = line_num }
      end
    end
    i = i + 1
  end
  return vars
end

function M.collect_file_vars(lines)
  local first_block_line = nil
  for i, line in ipairs(lines) do
    if block_boundary.is_separator(line) then
      first_block_line = i
      break
    end
  end
  if not first_block_line then
    return M.collect_var_defs(lines, 1, #lines)
  end
  return M.collect_var_defs(lines, 1, first_block_line - 1)
end

function M.collect_block_vars(lines, block_start, block_end)
  return M.collect_var_defs(lines, block_start, block_end)
end

--- Walk up from the file's directory to find the nearest env.json.
--- @return string|nil  absolute path, or nil when none exists
local function find_env_json(file_path)
  if not file_path or file_path == "" then return nil end
  return util.find_file_upwards("env.json", util.buf_dir(file_path))
end

function M.load_env_vars(file_path, env_name)
  if not env_name or env_name == "" then return {} end
  local env_path = find_env_json(file_path)
  if not env_path then return {} end
  local f = io.open(env_path, "r")
  if not f then return {} end
  local content = f:read("*a")
  f:close()
  local ok, data = pcall(vim.json.decode, content)
  if ok and type(data) == "table" then
    -- The env SECTION must also be a table: `{"dev": 42}` (typo'd
    -- file) used to hand the raw number back, and the next
    -- `self.env[name]` index crashed the whole resolve chain —
    -- cache.collect_env_vars (completion) already guarded this way.
    local section = data[env_name]
    if type(section) == "table" then
      return section
    end
  end
  return {}
end

-- Net { minus } on one line, counting only braces OUTSIDE JSON string
-- literals. A value like "pattern": "{" is legal JSON but used to shift the
-- section boundary, leaking the next env section's keys into this one.
local function brace_delta_outside_strings(s)
  local depth, in_str, i = 0, false, 1
  while i <= #s do
    local c = s:sub(i, i)
    if in_str then
      if c == "\\" then
        i = i + 1 -- skip the escaped char
      elseif c == '"' then
        in_str = false
      end
    elseif c == '"' then
      in_str = true
    elseif c == "{" then
      depth = depth + 1
    elseif c == "}" then
      depth = depth - 1
    end
    i = i + 1
  end
  return depth
end

function M.load_env_vars_with_lines(file_path, env_name)
  local result = {}
  if not env_name or env_name == "" then return result end
  local env_path = find_env_json(file_path)
  if not env_path then return result end

  local lines = {}
  local f = io.open(env_path, "r")
  if not f then return result end
  for line in f:lines() do
    table.insert(lines, line)
  end
  f:close()

  local in_section = false
  local brace_depth = 0
  for i, line in ipairs(lines) do
    local trimmed = vim.trim(line)
    local delta = brace_delta_outside_strings(trimmed)
    if not in_section then
      if trimmed:match('^"' .. vim.pesc(env_name) .. '"%s*:') then
        in_section = true
        brace_depth = delta
        if brace_depth <= 0 then
          -- Fully inline section (`"dev": {}`) or a scalar section: the
          -- section is already over. Continuing would capture the NEXT
          -- section's keys into this one.
          break
        end
      end
    else
      -- Capture direct members only: depth 1, and the value must not open a
      -- nested container. Pretty-printed sections used to leak every nested
      -- key (`"a": 1` inside "cfg") as top-level vars and truncated the
      -- container value to its opening "{".
      if brace_depth == 1 and delta == 0 then
        local key = trimmed:match('^"([^"]+)"%s*:')
        if key then
          local value = trimmed:match('^"[^"]+"%s*:%s*(.+)')
          if value then
            value = value:gsub(",%s*$", "")
            value = value:match("^%s*'(.-)'%s*$") or value:match('^%s*"(.-)"%s*$') or value:match("^%s*(%S.-)%s*$") or value
            result[key] = { value = value, line = i }
          end
        end
      end
      brace_depth = brace_depth + delta
      if brace_depth <= 0 then
        break
      end
    end
  end
  return result
end

function M.build_resolver_from_state(opts)
  opts = opts or {}
  local resolver = VarResolver.new()

  local lines = opts.lines
  if not lines and opts.buf then
    lines = vim.api.nvim_buf_get_lines(opts.buf, 0, -1, false)
  end
  if not lines then
    lines = {}
  end

  local file_path = opts.file_path
  if not file_path and opts.buf then
    file_path = vim.api.nvim_buf_get_name(opts.buf)
  end

  resolver.file_vars = M.collect_file_vars(lines)
  for name, value in pairs(resolver.file_vars) do
    resolver.file_vars[name] = resolver:substitute(value)
  end

  if opts.block_start and opts.block_end then
    resolver.request_vars = M.collect_block_vars(lines, opts.block_start, opts.block_end)
    for name, value in pairs(resolver.request_vars) do
      resolver.request_vars[name] = resolver:substitute(value)
    end
  end

  if file_path and file_path ~= "" then
    local env_name = opts.env_name or state.current_env
    resolver.env = M.load_env_vars(file_path, env_name)
  end

  if state.global_vars then
    resolver.session_vars = vim.deepcopy(state.global_vars)
  end

  if state.script_variables then
    resolver.script_vars = vim.deepcopy(state.script_variables)
  end

  if opts.import_params then
    resolver.import_params = vim.deepcopy(opts.import_params)
  end

  return resolver
end

return M
