local notify = require("poste-http.ui.notify").notify
local block_boundary = require("poste-http.http.block_boundary")
local M = {}

--- Percent-encode a query / urlencoded-form component using the strict
--- RFC 3986 unreserved set. `vim.uri_encode` leaves `&`, `=`, `+` and `/`
--- alone — each of those changes the meaning of a query component, so a
--- value containing them used to inject extra parameters.
---
--- `{{var}}` placeholders must survive verbatim (they are resolved later by
--- the plugin, not by the server), so the value is split around them and
--- only the literal segments are encoded.
--- @param value any
--- @return string
function M.encode_query_value(value)
  local s = type(value) == "string" and value or M.var_value_string(value)
  local function encode(segment)
    return (segment:gsub("[^%w%-_.~]", function(c)
      return string.format("%%%02X", c:byte())
    end))
  end
  local out = {}
  local pos = 1
  while true do
    local s_start, s_end = s:find("{{[^}]+}}", pos)
    if not s_start then
      out[#out + 1] = encode(s:sub(pos))
      break
    end
    out[#out + 1] = encode(s:sub(pos, s_start - 1))
    out[#out + 1] = s:sub(s_start, s_end)
    pos = s_end + 1
  end
  return table.concat(out)
end

-- Import sources carry free text (OpenAPI summaries, Postman names) into
-- line-oriented .http positions. A raw CR/LF in a single-line position
-- splits the line and the remainder imports as a bogus request line —
-- flatten control characters (the %c class; %r/%n are NOT pattern escapes)
-- wherever the generated file needs ONE line.
local function one_line(text)
  return (tostring(text or ""):gsub("%c+", " "))
end

--- Serialize an imported variable value for a line-oriented `@name = value`.
--- Booleans and numbers keep their printable form; tables become JSON (the
--- same shape env.json would hold) instead of an address-bearing
--- `table: 0x...`; everything else is flattened with one_line.
--- @param value any
--- @return string
function M.var_value_string(value)
  local t = type(value)
  if t == "string" then return one_line(value) end
  if t == "number" or t == "boolean" then return tostring(value) end
  if t == "table" then
    local ok, encoded = pcall(vim.json.encode, value)
    if ok and type(encoded) == "string" then return one_line(encoded) end
  end
  return one_line(value)
end

--- Render one request block.
--- @param content_type string|nil  Content-Type to inject when the caller has
---   not supplied one and the body is non-empty. Defaults to application/json
---   (the raw-body case); form importers pass their own so a urlencoded or
---   multipart body is never labelled as JSON.
function M.generate_http_block(name, method, url, headers, body, prompts, content_type)
  local lines = {}
  table.insert(lines, "### " .. one_line(name))
  for _, p in ipairs(prompts or {}) do
    table.insert(lines, "<<" .. one_line(p.name) .. " " .. one_line(p.options))
  end
  table.insert(lines, one_line(method) .. " " .. one_line(url))
  local has_content_type
  for _, h in ipairs(headers or {}) do
    -- one_line stringifies any header shape: the h.key:lower() check below
    -- must never see a raw number/table key (callers guard too, but this is
    -- a public entry point).
    local key = one_line(h.key)
    table.insert(lines, key .. ": " .. one_line(h.value))
    if key:lower() == "content-type" then
      has_content_type = true
    end
  end
  if body and body ~= "" then
    -- A body row that starts with ### would be parsed as the next request
    -- block, silently truncating this request. There is no escape in the
    -- .http grammar, so refuse the import instead of writing a broken file.
    -- `block_boundary.is_separator` accepts leading whitespace; matching only
    -- a column-zero "###" let an indented separator import and then silently
    -- split the request at run time.
    local has_separator = false
    for _, line in ipairs(vim.split(body, "\n", { plain = true })) do
      if block_boundary.is_separator(line) then
        has_separator = true
        break
      end
    end
    if has_separator then
      return nil, "request body contains a ### separator line; cannot import losslessly"
    end
    if not has_content_type then
      table.insert(lines, "Content-Type: " .. (content_type or "application/json"))
    end
    table.insert(lines, "")
    table.insert(lines, body)
  end
  table.insert(lines, "")
  return table.concat(lines, "\n")
end

function M.generate_env_json(env_name, vars)
  local env = {}
  env[env_name] = vars
  return vim.json.encode(env)
end

function M.generate_file_vars(vars)
  local lines = {}
  for _, v in ipairs(vars or {}) do
    table.insert(lines, "@" .. one_line(v.name) .. " = " .. M.var_value_string(v.value))
  end
  if #lines > 0 then
    table.insert(lines, "")
  end
  return table.concat(lines, "\n")
end

function M.resolve_ref(ref, spec)
  if not ref then return nil end
  if ref:sub(1, 2) ~= "#/" then return nil end
  local parts = vim.split(ref:sub(3), "/", { plain = true })
  local current = spec
  for _, part in ipairs(parts) do
    if current == nil then return nil end
    local decoded = part:gsub("~1", "/"):gsub("~0", "~")
    current = current[decoded]
  end
  return current
end

--- Resolve a schema through any chain of `$ref`s.
---
--- One hop was not enough: a spec whose `Pet` is itself `#/…/Animal` left
--- the caller holding another `$ref` table, so every field example came out
--- empty. Cycles are cut by tracking the refs seen in this chain (a
--- repeated ref is returned unresolved, which schema_to_example treats as
--- an empty object).
--- @param schema any
--- @param spec table|nil
--- @return any
function M.resolve_schema(schema, spec)
  -- Non-tables (a scalar parameter entry, a schema of 42) are not
  -- indexable: they used to crash on schema["$ref"]. Pass them through —
  -- schema_to_example treats a scalar as its own example.
  if type(schema) ~= "table" then return schema end
  local seen = {}
  while type(schema) == "table" and schema["$ref"] do
    local ref = schema["$ref"]
    if type(ref) ~= "string" or seen[ref] then break end
    seen[ref] = true
    local resolved = M.resolve_ref(ref, spec)
    if resolved == nil then break end
    schema = resolved
  end
  return schema
end

function M.schema_to_example(schema, spec, depth)
  depth = depth or 0
  if depth > 5 then return {} end
  if not schema then return {} end

  local resolved = M.resolve_schema(schema, spec)
  if not resolved then return {} end
  -- A $ref can legally resolve to a SCALAR (#/info/version → 42, a boolean
  -- flag): indexing it for .example crashed ("attempt to index a number").
  -- The scalar is its own example.
  if type(resolved) ~= "table" then return resolved end

  if resolved.example ~= nil then
    return resolved.example
  end

  if resolved.type == "object" or resolved.properties then
    local obj = {}
    -- properties must be a table: a hand-written spec's "properties": "junk"
    -- used to crash pairs() instead of degrading to an empty example.
    if type(resolved.properties) == "table" then
      for k, v in pairs(resolved.properties) do
        obj[k] = M.schema_to_example(v, spec, depth + 1)
      end
    end
    return obj
  end

  if resolved.type == "array" then
    return { M.schema_to_example(resolved.items, spec, depth + 1) }
  end

  if resolved.type == "string" then
    if type(resolved.enum) == "table" and #resolved.enum > 0 then
      -- A drifted enum entry (a table) is not a usable example value: the
      -- first scalar entry wins, else fall through to the format/default
      -- handling below instead of emitting a stringified table.
      for _, e in ipairs(resolved.enum) do
        if type(e) == "string" or type(e) == "number" or type(e) == "boolean" then
          return e
        end
      end
    end
    if resolved.default ~= nil then return resolved.default end
    if resolved.format == "date" then return "2024-01-01"
    elseif resolved.format == "date-time" then return "2024-01-01T00:00:00Z"
    elseif resolved.format == "email" then return "user@example.com"
    elseif resolved.format == "uri" then return "https://example.com"
    elseif resolved.format == "uuid" then return "xxxxxxxx-xxxx-4xxx-yxxx-xxxxxxxxxxxx"
    end
    return "string"
  end

  if resolved.type == "integer" then
    if resolved.default ~= nil then return resolved.default end
    return 0
  elseif resolved.type == "number" then
    if resolved.default ~= nil then return resolved.default end
    return 0.0
  elseif resolved.type == "boolean" then
    if resolved.default ~= nil then return resolved.default end
    return true
  end

  return {}
end

local function example_to_string(value)
  if type(value) == "table" then
    return vim.json.encode(value)
  end
  if type(value) == "string" then return value end
  if type(value) == "number" or type(value) == "boolean" then
    return vim.json.encode(value)
  end
  return "null"
end

function M.collect_parameters(openapi_params, path_params, spec)
  local headers = {}
  local query_parts = {}
  local url_vars = {}
  local prompts = {}
  local has_body = false

  for _, param in ipairs(openapi_params or {}) do
    local resolved = M.resolve_schema(param, spec)
    -- A scalar entry in the parameters array (hand-edited spec) used to
    -- crash on resolved.name; a scalar resolves to nothing useful.
    if type(resolved) == "table" then
      -- A drifted name (number/table) cannot become a header key, query
      -- part, or {{var}}: the header form reached generate_http_block and
      -- crashed on h.key:lower(). Skip the whole parameter.
      local name = type(resolved.name) == "string" and resolved.name ~= "" and resolved.name or nil
      if name then
        local in_location = resolved["in"] or ""
        local schema = resolved.schema or resolved
        local resolved_schema = M.resolve_schema(schema, spec)
        local example = M.schema_to_example(resolved_schema or schema, spec)
        local str_example = example_to_string(example)

        -- Check if parameter has enum values (enum must be a real table:
        -- `#("abc")` is truthy and table.concat on a string raised)
        local enum_values = nil
        if type(resolved_schema) == "table" and type(resolved_schema.items) == "table"
          and type(resolved_schema.items.enum) == "table" then
          enum_values = resolved_schema.items.enum
        elseif type(resolved_schema) == "table" and type(resolved_schema.enum) == "table" then
          enum_values = resolved_schema.enum
        end

        -- table.concat raises on table/nil entries: a drifted enum entry
        -- ({"enum": [{"a": 1}]}) degrades to the plain (non-prompt) path.
        local enum_usable = type(enum_values) == "table" and #enum_values > 0
        if enum_usable then
          for _, e in ipairs(enum_values) do
            if type(e) ~= "string" and type(e) ~= "number" then
              enum_usable = false
              break
            end
          end
        end

        if enum_usable then
          -- Add a prompt with enum values directly as options
          local options_str = "[" .. table.concat(enum_values, ", ") .. "]"
          table.insert(prompts, { name = name, options = options_str })
          -- Use {{varname}} instead of a hardcoded value wherever the
          -- parameter lands: query params go into the query string, header
          -- params into a header line. Path params already reference
          -- {{name}} via the {{param}} URL rewrite, so they need nothing
          -- here. (Header params with an enum used to emit no header at
          -- all — the prompt line existed, the request was missing it.)
          if in_location == "query" then
            table.insert(query_parts, M.encode_query_value(name) .. "={{" .. name .. "}}")
          elseif in_location == "header" then
            table.insert(headers, { key = name, value = "{{" .. name .. "}}" })
          end
        else
          if in_location == "header" then
            table.insert(headers, { key = name, value = "{{" .. name .. "}}" })
            table.insert(url_vars, { name = name, value = str_example })
          elseif in_location == "query" then
            table.insert(query_parts, M.encode_query_value(name) .. "="
              .. M.encode_query_value(str_example))
            table.insert(url_vars, { name = name, value = str_example })
          elseif in_location == "path" then
            table.insert(url_vars, { name = name, value = str_example })
          end
        end
      end
    end
  end

  return headers, query_parts, url_vars, has_body, prompts
end

--- @return table|nil  { key, value } or nil
function M.extract_auth_header(spec)
  -- Hand-edited specs reach every importer shape: `security` can be a scalar
  -- or a list of scalars, and securitySchemes can be any type. The Swagger
  -- importer's twin carries the same guards; this is the OpenAPI copy.
  local security = spec.security
  if type(security) ~= "table" then return nil end
  local components = spec.components
  local schemes = (type(components) == "table" and components.securitySchemes) or {}
  if type(schemes) ~= "table" then schemes = {} end
  for _, req in ipairs(security) do
    if type(req) == "table" then
      for name, _ in pairs(req) do
        local scheme = schemes[name]
        if type(scheme) == "table" then
          local st = scheme.type or ""
          if st == "http" and scheme.scheme == "bearer" then
            return { key = "Authorization", value = "Bearer {{token}}" }
          elseif st == "http" and scheme.scheme == "basic" then
            return { key = "Authorization", value = "Basic {{credentials}}" }
          elseif st == "apiKey" then
            if scheme["in"] == "header" then
              -- A drifted table/number name would land as a "table: 0x…"
              -- header key; only a string name passes, else the default.
              local header_name = type(scheme.name) == "string" and scheme.name or nil
              return { key = header_name or "X-API-Key", value = "{{api_key}}" }
            end
          end
        end
      end
    end
  end
  return nil
end

--- Read and parse a JSON spec file.
--- @param path string
--- @return table|nil, string|nil
function M.read_spec(path)
  local fd = io.open(path, "r")
  if not fd then return nil, "Cannot read file: " .. path end
  -- io.open succeeds on a DIRECTORY (the OpenAPI finder runs in "both" mode,
  -- so confirming a directory lands here); only the read fails, and without
  -- this guard the YAML probe below indexed the nil and crashed instead of
  -- reporting the error.
  local ok_read, content = pcall(fd.read, fd, "*a")
  fd:close()
  if not ok_read or type(content) ~= "string" then
    return nil, "Cannot read file: " .. path
  end
  local ok, spec = pcall(vim.json.decode, content)
  if not ok then
    -- A YAML spec (the other common OpenAPI format) fails JSON decode; name
    -- the actual limitation instead of a bare "Invalid JSON".
    if content:match("^%s*[%w_]+:%s") or content:match("^%s*-") then
      return nil, path .. " looks like YAML — only JSON specs are supported"
    end
    return nil, "Invalid JSON: " .. tostring(spec)
  end
  -- JSON null decodes to the vim.NIL userdata, which `== nil` checks do NOT
  -- catch: `spec.info.name` on a null info raised "attempt to index a
  -- userdata value" straight through every importer (OpenAPI happened to
  -- type-check its path items; Postman/Swagger crashed all over). Strip
  -- vim.NIL recursively at this single boundary so every importer sees
  -- plain nils.
  require("poste-http.util").clean_nil(spec)
  return spec, nil
end

--- Sanitize a title into a filename. Spec titles are free-form JSON values
--- (a number title used to raise on title:lower()).
--- @param title any
--- @return string
function M.make_filename(title)
  local stem = tostring(title or ""):lower():gsub("%s+", "_"):gsub("[^%w_]", "")
  -- A CJK or punctuation-only title sanitizes to ""; every such spec then
  -- wrote the same ".http" file and silently overwrote the previous one.
  if stem == "" then stem = "api" end
  return stem .. ".http"
end

--- Run the shared finder interaction flow for importing specs.
--- @param opts table  { extensions = string[], mode = string, import_fn = function(spec_path, out_dir), title = string }
function M.run_importer(opts)
  local ok, finder = pcall(require, "finder")
  if not ok then
    notify("beyondlex/finder plugin required for file selection", vim.log.levels.ERROR)
    return
  end
  finder.open({
    mode = opts.mode or "file",
    initial_path = vim.fn.getcwd(),
    extensions = opts.extensions or { "json" },
    on_confirm = function(spec_path)
      if not spec_path then return end
      local default_dir = vim.fn.fnamemodify(spec_path, ":h")
      vim.schedule(function()
        finder.open({
          mode = "dir",
          initial_path = default_dir,
          title = " Select output directory ",
          on_confirm = function(out_dir)
            if not out_dir then return end
            local result, err = opts.import_fn(spec_path, out_dir)
            if result then
              notify(string.format("%s: %d blocks → %s/%s",
                opts.title, result.block_count, out_dir, result.filename),
                vim.log.levels.INFO)
            else
              notify(string.format("%s import failed: %s", opts.title, err or "unknown"),
                vim.log.levels.ERROR)
            end
          end,
          on_cancel = function() end,
        })
      end)

    end,
    on_cancel = function() end,
  })
end

local AUTH_PLACEHOLDERS = { "token", "api_key", "credentials" }

--- Define any auth placeholder the generated blocks use but the spec did not
--- define. An undefined `{{token}}`/`{{api_key}}`/`{{credentials}}` fails
--- run.lua's unresolved-variable gate, so every imported secured request was
--- unusable until the user guessed the variable name.
--- @param file_vars table[]  existing { name, value } definitions
--- @param content string      generated blocks
function M.add_auth_placeholders(file_vars, content)
  local defined = {}
  for _, v in ipairs(file_vars or {}) do defined[v.name] = true end
  for _, name in ipairs(AUTH_PLACEHOLDERS) do
    if not defined[name] and content:find("{{" .. name .. "}}", 1, true) then
      table.insert(file_vars, { name = name, value = "your-" .. name .. "-here" })
    end
  end
end

--- Write the generated .http (and optional env.json) to out_dir.
--- Returns (true, nil) on success or (false, err). Callers MUST propagate the
--- failure — silently returning a block count made the success notification
--- fire while nothing was written.
--- @return boolean ok, string|nil err
function M.write_output(out_dir, http_content, env_json, filename)
  local ok_mkdir, mkdir_err = pcall(vim.fn.mkdir, out_dir, "p")
  if not ok_mkdir then
    return false, "Cannot create output directory " .. tostring(out_dir) .. ": " .. tostring(mkdir_err)
  end
  local http_path = out_dir .. "/" .. filename
  local ok_write, write_err = pcall(function()
    local fd = io.open(http_path, "w")
    if not fd then
      error("Cannot write file: " .. http_path, 0)
    end
    fd:write(http_content)
    fd:close()
    if env_json then
      local env_path = out_dir .. "/env.json"
      local env_fd = io.open(env_path, "w")
      if not env_fd then
        error("Cannot write file: " .. env_path, 0)
      end
      env_fd:write(env_json)
      env_fd:close()
    end
  end)
  if not ok_write then
    return false, tostring(write_err)
  end
  return true, nil
end

return M
