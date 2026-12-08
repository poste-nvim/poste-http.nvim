--- Request metadata shared by the direct-run and import/run pipelines.
---
--- The pending-request snapshot drives the Verbose tab while a request is in
--- flight; history and typed script responses read the same fields back out of
--- `response.metadata`. Both entry points must produce the same shape.

local state = require("poste-http.state")
local util = require("poste-http.util")

local M = {}

--- Render header pairs as the `Name: value` lines shown in the Verbose tab.
--- @param headers table[]
--- @return string
function M.headers_str(headers)
  local parts = {}
  for _, h in ipairs(headers or {}) do
    parts[#parts + 1] = (h[1] or "") .. ": " .. (h[2] or "")
  end
  return table.concat(parts, "\n")
end

--- Snapshot the outgoing request for the pending Verbose view.
--- @param opts table { method, url, headers, body, name, env, start_hires }
--- @return table
function M.pending(opts)
  return {
    method = opts.method,
    url = opts.url,
    headers_str = M.headers_str(opts.headers),
    body = opts.body or "",
    name = opts.name or "",
    env = opts.env or state.current_env,
    timestamp = util.timestamp(),
    start_hires = opts.start_hires,
  }
end

local function metadata_for(response)
  if type(response.metadata) ~= "table" then
    response.metadata = {}
  end
  return response.metadata
end

--- Fill the response's request-side metadata for consumers that render the
--- Request/Verbose tabs. Missing values come from the request-time snapshot,
--- never from the response's arrival time.
--- @param response table
--- @param pending table|nil
--- @param request_name string|nil
--- @return table
function M.enrich_response(response, pending, request_name)
  if type(response) ~= "table" then return response end
  if response.metadata ~= nil and type(response.metadata) ~= "table" then
    response.metadata = nil
  end
  local metadata = metadata_for(response)
  if type(pending) == "table" then
    -- Response metadata wins; the request snapshot only fills what the
    -- executor left blank.
    local inherited = {
      { target = "request_headers", source = "headers_str" },
      { target = "request_body", source = "body" },
      { target = "timestamp", source = "timestamp" },
      { target = "env", source = "env" },
      { target = "name", source = "name" },
    }
    for _, field in ipairs(inherited) do
      if not metadata[field.target] then
        metadata[field.target] = pending[field.source] or ""
      end
    end
    if not metadata.method or metadata.method == "" then
      metadata.method = pending.method or ""
    end
  end
  if request_name ~= nil and (not metadata.name or metadata.name == "") then
    metadata.name = request_name
  end
  if response.error then
    metadata.error = metadata.error or response.error
  end
  if (response.url == nil or response.url == "") and type(pending) == "table" then
    response.url = pending.url or ""
  end
  if request_name ~= nil then
    response.request_name = request_name
  end
  return response
end

--- Enrich a multi-response chain ({ { name = ..., response = ... }, ... }).
--- @param items table[]|nil
--- @param pending table|nil
function M.enrich_chain(items, pending)
  for _, item in ipairs(items or {}) do
    if type(item) == "table" then
      M.enrich_response(item.response, pending, item.name)
    end
  end
end

return M
