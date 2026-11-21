--- Display-width aware text truncation helpers.
---
--- Single source of truth replacing the byte- or char-based truncation copies
--- that used to live in outline.lua, symbols.lua and variable_inspector.lua.
--- All budgets are measured in display columns (vim.fn.strdisplaywidth), so
--- wide characters (CJK) are never split mid-glyph.
---
--- The ellipsis is the single-width "…" character. columns.lua keeps its own
--- per-cell truncation ("..." suffix, column-spec driven) on purpose: there
--- the ellipsis is part of the column layout contract.

local M = {}

--- A NUL byte turns a Lua string into a Blob the moment it crosses into a
--- vim.fn string function (Vim E976), so one binary-derived character —
--- a literal \u0000 from a JSON variable, a control byte in a response
--- preview — would take down the whole render path (winbar, outline,
--- history list). NUL carries no displayable content: drop it at the door.
--- Exported for ui/columns, whose own truncation keeps the column-layout
--- contract but shares this pre-vim.fn hygiene.
local function strip_nul(s)
  if type(s) == "string" and s:find("%z") then
    return (s:gsub("%z", ""))
  end
  return s
end
M.strip_nul = strip_nul

--- Chars of s (from the start) fitting within max_w display columns.
--- Returns the prefix and the display width actually used.
local function take_prefix(s, max_w)
  local used = 0
  local n = vim.fn.strchars(s)
  for i = 0, n - 1 do
    local w = vim.fn.strdisplaywidth(vim.fn.strcharpart(s, i, 1))
    if used + w > max_w then
      return vim.fn.strcharpart(s, 0, i), used
    end
    used = used + w
  end
  return s, used
end

--- Chars of s (from the end) fitting within max_w display columns.
--- Returns the suffix and the display width actually used.
local function take_suffix(s, max_w)
  local n = vim.fn.strchars(s)
  local start_i = n
  local used = 0
  for i = n - 1, 0, -1 do
    local w = vim.fn.strdisplaywidth(vim.fn.strcharpart(s, i, 1))
    if used + w > max_w then break end
    used = used + w
    start_i = i
  end
  if start_i >= n then return "", 0 end
  return vim.fn.strcharpart(s, start_i, n - start_i), used
end

--- Truncate s to at most max display columns.
---
--- The marker defaults to a single-cell "…". Callers that need a different
--- marker pass `opts.ellipsis`; its display width is subtracted from the
--- budget automatically, and `""` means "hard cut, no marker". This is the
--- single truncation implementation for the plugin (list columns included) —
--- see the module header for the copies this replaced.
--- @param s string|nil
--- @param max number  display column budget
--- @param opts table|nil  { ellipsis = string|false }
--- @return string
function M.truncate(s, max, opts)
  if s == nil then return "" end
  s = strip_nul(tostring(s))
  max = max or 0
  if max < 1 then return "" end
  local marker = (opts and opts.ellipsis)
  if marker == nil then marker = "…" end
  if marker == false then marker = "" end
  if vim.fn.strdisplaywidth(s) <= max then return s end
  local marker_w = vim.fn.strdisplaywidth(marker)
  if marker_w >= max then
    -- The marker alone fills (or overflows) the budget. Filling exactly is
    -- still the informative answer (max 1 renders "…"); anything wider has
    -- to degrade to a hard cut.
    if marker_w == max then return marker end
    return take_prefix(s, max)
  end
  local head = take_prefix(s, max - marker_w)
  return head .. marker
end

--- Truncate s from both ends to at most max display columns, placing "…"
--- in the middle. Keeps path/file endings recognizable in narrow lists.
--- @param s string|nil
--- @param max number  display column budget
--- @return string
function M.middle(s, max)
  if s == nil then return "" end
  s = strip_nul(tostring(s))
  max = max or 0
  if max < 1 then return "" end
  if vim.fn.strdisplaywidth(s) <= max then return s end
  local half = math.floor((max - 1) / 2)
  local head = take_prefix(s, half)
  local tail = take_suffix(s, half)
  return head .. "…" .. tail
end

return M
