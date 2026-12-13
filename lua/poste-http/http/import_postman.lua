local M = {}
local import_parser = require("poste-http.http.import_parser")

local function resolve_postman_var(value, vars)
  if not value then return "" end
  if type(value) == "string" then
    -- Parens drop gsub's count: the contract is "returns a string".
    return (value:gsub("{{([^}]+)}}", function(name)
      local resolved = vars[name]
      if resolved == nil then return "{{" .. name .. "}}" end
      -- A table value is a legal Postman variable; returning it directly
      -- makes gsub raise "invalid replacement value (a table)".
      return import_parser.var_value_string(resolved)
    end))
  end
  return tostring(value)
end

local function parse_url(request_url, vars)
  if not request_url then return "", {} end
  if type(request_url) == "string" then
    return resolve_postman_var(request_url, vars), {}
  end
  local raw = resolve_postman_var(request_url.raw or "", vars)
  local query_parts = {}
  local query = request_url.query
  if type(query) == "table" then
    for _, q in ipairs(query) do
      -- `disabled` params are off in Postman's UI: exporting them into the
      -- .http request line would silently send what the collection author
      -- switched off.
      if type(q) == "table" and not q.disabled then
        -- A value with a space / `&` / `#` used to inject itself into the
        -- request line verbatim, changing the query or the fragment. Encode
        -- the components; `{{var}}` stays literal so the runtime resolver
        -- draws it per run instead of one baked-in value.
        local key = import_parser.encode_query_value(q.key or "")
        local value = import_parser.encode_query_value(q.value or "")
        table.insert(query_parts, key .. "=" .. value)
      end
    end
  end
  if #query_parts > 0 then
    local sep = raw:find("?") and "&" or "?"
    return raw .. sep .. table.concat(query_parts, "&"), query_parts
  end
  return raw, {}
end

--- @return string body
--- @return string|nil content_type  injected when the caller set no header
local function parse_body(request_body)
  -- A Postman request with `"body": null` reaches here as vim.NIL (userdata,
  -- truthy in Lua): indexing it raised "attempt to index a userdata value".
  if type(request_body) ~= "table" then return "", nil end
  local mode = request_body.mode or ""
  if mode == "raw" then
    -- Raw is a string by spec; a drifted table/number would flow into
    -- generate_http_block and crash its line concat.
    local raw = request_body.raw
    return (type(raw) == "string") and raw or "", nil
  elseif mode == "urlencoded" then
    local parts = {}
    local entries = request_body.urlencoded
    for _, p in ipairs(type(entries) == "table" and entries or {}) do
      if type(p) == "table" and not p.disabled then
        -- Table-valued params are legal Postman data; concatenating one
        -- raised "attempt to concatenate a table value" and aborted the
        -- import.
        local key = import_parser.encode_query_value(p.key or "")
        local value = import_parser.encode_query_value(p.value or "")
        table.insert(parts, key .. "=" .. value)
      end
    end
    return table.concat(parts, "&"), "application/x-www-form-urlencoded"
  elseif mode == "formdata" then
    -- A multipart body needs delimiters that match its Content-Type; a bare
    -- `a=1` line under multipart/form-data (what the old import produced) is
    -- sent as opaque text and no server parses it as form fields.
    local boundary = string.format("----PosteBoundary%08x%04x",
      os.time(), math.floor(os.clock() * 65536) % 65536)
    local parts = { "--" .. boundary }
    local function add_part(p)
      local name = import_parser.var_value_string(p.key or ""):gsub('"', "'")
      local srcs = p.src
      if type(srcs) ~= "table" then srcs = { srcs } end
      local files = {}
      for _, src in ipairs(srcs) do
        if type(src) == "string" and src ~= "" then files[#files + 1] = src end
      end
      if #files > 0 then
        for _, src in ipairs(files) do
          local filename = vim.fn.fnamemodify(src, ":t"):gsub('"', "'")
          table.insert(parts, string.format(
            'Content-Disposition: form-data; name="%s"; filename="%s"', name, filename))
          table.insert(parts, "")
          table.insert(parts, "< " .. src)
          table.insert(parts, "--" .. boundary)
        end
      else
        table.insert(parts, string.format('Content-Disposition: form-data; name="%s"', name))
        table.insert(parts, "")
        table.insert(parts, import_parser.var_value_string(p.value or ""))
        table.insert(parts, "--" .. boundary)
      end
    end
    local entries = request_body.formdata
    for _, p in ipairs(type(entries) == "table" and entries or {}) do
      if type(p) == "table" and not p.disabled then
        -- Postman v2.1 gives multi-file uploads src as an ARRAY of paths;
        -- a bare `(p.src or "")` concatenated the table and crashed. Text
        -- values are raw content, not URL components: stringify (tables as
        -- JSON) but do not percent-encode.
        add_part(p)
      end
    end
    parts[#parts] = "--" .. boundary .. "--"
    return table.concat(parts, "\n"), "multipart/form-data; boundary=" .. boundary
  elseif mode == "file" then
    return "< " .. (request_body.file and request_body.file.src or ""), nil
  end
  return "", nil
end

local function parse_item(item, vars, collection_vars)
  -- Total on any entry shape: callers outside the read_spec boundary (the
  -- _test_parse_item hook, future import paths) may hand through a
  -- vim.NIL/scalar that clean_nil never saw.
  if type(item) ~= "table" then return nil end

  -- A folder's item list must be a table; a drifted scalar has no
  -- representable children and imports as an empty folder.
  if type(item.item) == "table" then
    local blocks = {}
    for _, sub in ipairs(item.item) do
      local result = type(sub) == "table" and parse_item(sub, vars, collection_vars) or nil
      if result then
        for _, b in ipairs(result) do
          table.insert(blocks, b)
        end
      end
    end
    return blocks
  end

  if not item.request or type(item.request) ~= "table" then return nil end

  local req = item.request
  local method = (type(req.method) == "string" and req.method ~= "") and req.method or "GET"
  local name = item.name or (method .. " Request")

  local url, _ = parse_url(req.url, vars)

  local headers = {}
  local header_list = req.header
  for _, h in ipairs(type(header_list) == "table" and header_list or {}) do
    -- type check on key: a numeric key passes `h.key ~= ""` but crashes
    -- generate_http_block's h.key:lower() downstream.
    if type(h) == "table" and type(h.key) == "string" and h.key ~= "" and not h.disabled then
      local value = resolve_postman_var(h.value, vars)
      table.insert(headers, { key = h.key, value = value })
    end
  end

  local body, body_content_type = parse_body(req.body)

  local block = import_parser.generate_http_block(name, method, url, headers, body, nil, body_content_type)
  if not block then return nil end
  return { block }
end

local function collect_variables(collection)
  local vars = {}
  local collection_vars = collection.variable
  for _, v in ipairs(type(collection_vars) == "table" and collection_vars or {}) do
    -- A drifted scalar entry carries no key/value pair; skipping it beats
    -- indexing userdata mid-import.
    if type(v) == "table" then
      -- Only a string key can become an @var line / env key: a drifted
      -- numeric key poisoned the file-level table.sort below (compare
      -- across types raised, aborting the whole import).
      local key = v.key or v.name
      if type(key) == "string" and key ~= "" then
        vars[key] = v.value or ""
      end
    end
  end
  return vars
end

function M.import_spec(spec_path, out_dir)
  local collection, err = import_parser.read_spec(spec_path)
  if not collection then return nil, err end

  if collection.info == nil then
    return nil, "Not a Postman Collection (missing 'info' field)"
  end

  local vars = collect_variables(collection)
  local title = (collection.info and collection.info.name) or "collection"
  local filename = import_parser.make_filename(title)

  -- Sorted: the generated file is committed and reviewed, so its order must
  -- be a pure function of the collection (pairs() hash order is not).
  local file_vars = {}
  local var_names = {}
  for k in pairs(vars) do
    table.insert(var_names, k)
  end
  table.sort(var_names)
  for _, k in ipairs(var_names) do
    table.insert(file_vars, { name = k, value = vars[k] })
  end

  local blocks = {}
  -- Same total-shape rule as collection.variable/item.request below: a
  -- hand-edited collection may carry a scalar (or null) item list.
  local items = type(collection.item) == "table" and collection.item or {}
  for _, item in ipairs(items) do
    local result = parse_item(item, vars, vars)
    if result then
      for _, b in ipairs(result) do
        table.insert(blocks, b)
      end
    end
  end

  local file_vars_str = import_parser.generate_file_vars(file_vars)
  local http_content = file_vars_str .. table.concat(blocks, "\n")
  local env_vars = {}
  for k, v in pairs(vars) do
    if type(v) == "string" then
      env_vars[k] = v:gsub("^\"(.*)\"$", "%1")
    else
      -- Postman variables may hold objects/arrays/numbers/booleans. The old
      -- tostring() wrote `table: 0x...` into env.json, making the imported
      -- environment unusable; env.json is JSON, so preserve the value shape.
      env_vars[k] = v
    end
  end
  local env_json = import_parser.generate_env_json("dev", env_vars)

  local ok, write_err = import_parser.write_output(out_dir, http_content, env_json, filename)
  if not ok then
    return nil, write_err
  end

  return { filename = filename, block_count = #blocks }
end

-- Exposed for tests (family _test convention): one item/folder → blocks.
M._test_parse_item = parse_item

function M.run()
  import_parser.run_importer({
    mode = "file",
    extensions = { "json" },
    title = "Postman",
    import_fn = function(spec_path, out_dir)
      return M.import_spec(spec_path, out_dir)
    end,
  })
end

return M
