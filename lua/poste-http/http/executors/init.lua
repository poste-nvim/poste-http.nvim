--- Protocol executor dispatch.
---
--- Executors own the subprocess for one protocol and share the canonical
--- response contract (docs/dev/multi-protocol-design.md):
---
---   M.run(req, callback)
---     req      = { method, url, headers, body, buf_dir, timeout, name }
---     callback = function(canonical_response)
---
--- The canonical response carries the protocol-aware `ok` flag stamped by
--- each executor; see lua/poste-http/http/response.lua.

local M = {}

-- Request-line methods with a dedicated executor. Everything else (plain
-- HTTP verbs, unknown methods) falls back to the HTTP executor.
-- WS / WSS are spelling aliases of WEBSOCKET: TLS is decided by the URL
-- scheme (ws:// vs wss://), never by the keyword.
local registry = {
  ["GRAPHQL"] = "poste-http.http.executors.graphql",
  ["GRPC"] = "poste-http.http.executors.grpc",
  ["WEBSOCKET"] = "poste-http.http.executors.websocket",
  ["WS"] = "poste-http.http.executors.websocket",
  ["WSS"] = "poste-http.http.executors.websocket",
}

--- Resolve the executor module for a request-line method.
--- Unknown methods fall back to the HTTP executor.
function M.get(method)
  local name = registry[method and string.upper(method) or ""]
  if not name then
    return require("poste-http.http.executors.http")
  end
  return require(name)
end

--- Run a request through its protocol executor.
function M.run(req, callback)
  M.get(req.method).run(req, callback)
end

-- Install hint per external binary, phrased once. websocat backs both the
-- batch (WEBSOCKET) and interactive (ws_session) paths, so the two used to
-- carry the same sentence verbatim; a changed hint (a new package manager, a
-- corrected command) had to be edited in two places or they drifted.
local INSTALL_HINTS = {
  grpcurl = "`go install github.com/fullstorydev/grpcurl/cmd/grpcurl@latest` or `brew install grpcurl`",
  websocat = "`brew install websocat` or `cargo install websocat`",
}

--- User-facing reason line for a missing external binary.
--- @param bin string  executable name, e.g. "grpcurl"
--- @param protocol string  request-line protocol that needs it
--- @return string
function M.missing_binary_message(bin, protocol)
  local hint = INSTALL_HINTS[bin] or ("install `" .. bin .. "`")
  return string.format("%s executable not found — install it (e.g. %s) to run %s requests",
    bin, hint, protocol)
end

--- Whether `bin` is on PATH, plus the reason line to show when it is not.
--- @param bin string
--- @param protocol string
--- @return boolean ok, string|nil message
function M.check_binary(bin, protocol)
  if vim.fn.executable(bin) == 1 then return true, nil end
  return false, M.missing_binary_message(bin, protocol)
end

return M
