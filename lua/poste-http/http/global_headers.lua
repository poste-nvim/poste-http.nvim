local state = require("poste-http.state")

local M = {}

--- Merge global headers into per-request headers.
--- Per-request headers with the same name (case-insensitive) override global ones.
--- Global header values are resolved through the provided resolver at call time.
--- @param per_req_headers table  { { "Key", "Value" }, ... }
--- @param resolver table|nil  VarResolver instance for {{var}} substitution
--- @return table  merged { { "Key", "Value" }, ... }
function M.merge(per_req_headers, resolver)
  if not state.global_headers or not next(state.global_headers) then
    return per_req_headers or {}
  end

  local merged = {}
  -- The first per-request header of a name REPLACES the global one; further
  -- duplicates in the same request are appended. A name-keyed `seen` table
  -- collapsed legal repeated headers (two Accept lines) whenever any global
  -- header existed, while the no-globals fast path kept both.
  local replaced = {}

  for name, raw_value in pairs(state.global_headers) do
    local resolved = raw_value
    if resolver and resolver.substitute then
      resolved = resolver:substitute(raw_value)
    end
    table.insert(merged, { name, resolved })
    replaced[name:lower()] = #merged
  end

  for _, h in ipairs(per_req_headers or {}) do
    -- Header pairs reach here from the parser, but also from scripts and
    -- persisted history; a non-table or non-string name used to raise
    -- "attempt to index a number value" and abort the whole request.
    if type(h) ~= "table" or type(h[1]) ~= "string" then
      goto continue
    end
    local key = h[1]:lower()
    if replaced[key] then
      merged[replaced[key]] = h
      replaced[key] = nil
    else
      table.insert(merged, h)
    end
    ::continue::
  end

  return merged
end

return M
