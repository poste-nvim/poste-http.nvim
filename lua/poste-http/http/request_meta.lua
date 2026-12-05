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

return M
