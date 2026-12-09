--- Scratch-buffer line writer.
---
--- "Make modifiable → write lines → lock again" used to be hand-rolled in
--- history.lua / view.lua / buffer.lua / json.lua / outline.lua; the
--- http/history-empty-list bug (empty branch skipping the write) came from
--- exactly that repetition.

local M = {}

--- Split any embedded newline so the buffer write never fails on one bad
--- caller-supplied row. Rows are display lines by contract; a formatter that
--- concatenated scripted or persisted text can still hand us one.
--- @param lines string[]
--- @return string[]
local function split_embedded_newlines(lines)
  local out = {}
  for _, line in ipairs(lines or {}) do
    local s = tostring(line)
    if s:find("[\r\n]") then
      local normalized = (s:gsub("\r\n", "\n")):gsub("\r", "\n")
      for _, part in ipairs(vim.split(normalized, "\n", { plain = true })) do
        out[#out + 1] = part
      end
    else
      out[#out + 1] = s
    end
  end
  return out
end

--- Replace the full contents of buf with lines, toggling modifiable around
--- the write so locked scratch buffers stay writable from code only.
---
--- The unlock is restored even when the write raises: a buffer left
--- modifiable silently swallows the next render (and lets the user type into
--- a scratch pane whose edits the next render then discards).
--- @param buf number
--- @param lines string[]
--- @param opts table|nil  { filetype = string, modifiable = boolean }
---   `modifiable = true` leaves the buffer writable for an editable host
---   (the picker's search line) instead of re-locking it.
function M.set_lines(buf, lines, opts)
  if not buf or not vim.api.nvim_buf_is_valid(buf) then return end
  opts = opts or {}
  lines = split_embedded_newlines(lines)
  vim.api.nvim_set_option_value("modifiable", true, { buf = buf })
  local ok, err = pcall(vim.api.nvim_buf_set_lines, buf, 0, -1, false, lines)
  -- Restore first: the lock must not depend on the write having succeeded.
  if not opts.modifiable then
    pcall(vim.api.nvim_set_option_value, "modifiable", false, { buf = buf })
  end
  if not ok then
    error(err, 0)
  end
  if opts.filetype then
    vim.bo[buf].filetype = opts.filetype
  end
end

return M
