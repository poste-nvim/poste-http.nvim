local timestamp = require("poste-http.http.timestamp")
local util = require("poste-http.util")

local M = {}

--- Show the epoch timestamp under the cursor as local time.
--- @return boolean  true when a timestamp was found and a preview opened
function M.show_at_cursor()
  local ts = timestamp.find_at(vim.fn.getline("."), vim.fn.col(".") - 1)
  if not ts then return false end

  util.open_doc_preview(timestamp.describe(ts), { title = " Timestamp " })
  return true
end

return M
