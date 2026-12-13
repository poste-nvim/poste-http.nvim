--- Typed response objects exposed to user scripts.
---
--- Assertion scripts (`> {% ... %}`), pre/post scripts and orchestration
--- scripts all read the response through the same contract:
---   * header names are case-insensitive,
---   * `body` is decoded from JSON on first access,
---   * JSON `false` / `0` survive as values, JSON `null` becomes nil.
---
--- This module owns that contract once. The two original implementations
--- (assertions.lua and orchestration.lua) drifted: using the decoded value
--- itself as the "not decoded yet" sentinel made a legitimate `null` body
--- fall back to the raw string "null" on every access.
local util = require("poste-http.util")

local M = {}

--- Build the lazy `body` reader. `decoded` has a separate `have_decoded`
--- flag because the decoded result may legitimately be nil (JSON null).
--- @param raw_body any
--- @return fun(): any
local function body_reader(raw_body)
  local decoded
  local have_decoded = false
  return function()
    if not have_decoded then
      have_decoded = true
      local ok, parsed = pcall(vim.json.decode, raw_body)
      -- A JSON literal false/null makes decode return a falsy value; only
      -- the pcall status tells a decode failure from a valid falsy body.
      if ok then
        decoded = util.json_to_table(parsed)
      else
        decoded = raw_body
      end
    end
    return decoded
  end
end

--- Case-insensitive, defensive header lookup table.
--- Non-string keys return nil instead of calling `:lower()` on them, and
--- malformed entries (a bare string, a number) are skipped. Only the NAME
--- has to be a string: a numeric/null value from a hand-built response is
--- still the value that header was sent with.
--- @param headers table|nil  { { name, value }, ... }
--- @return table
function M.headers(headers)
  local by_name = {}
  if type(headers) == "table" then
    for _, pair in ipairs(headers) do
      if type(pair) == "table"
        and type(pair[1]) == "string" then
        by_name[pair[1]:lower()] = pair[2]
      end
    end
  end
  return setmetatable(by_name, {
    __index = function(t, key)
      if type(key) ~= "string" then return nil end
      return rawget(t, key:lower())
    end,
  })
end

--- Wrap a raw response into the typed script-facing response object.
--- @param raw table
--- @return table
function M.wrap(raw)
  raw = type(raw) == "table" and raw or {}
  local read_body = body_reader(raw.body)
  return setmetatable({
    status = raw.status,
    status_text = raw.status_text,
    headers = M.headers(raw.headers),
    latency_ms = raw.latency_ms,
    content_type = raw.content_type,
    url = raw.url,
    cookies = raw.cookies,
    protocol = raw.protocol,
    ok = raw.ok,
    metadata = raw.metadata,
  }, {
    __index = function(t, key)
      if key == "body" then return read_body() end
      return rawget(t, key)
    end,
  })
end

return M
