--- Reusable column-aligned list layout component.
---
--- Formats rows of cells into display-width-aligned lines and reports
--- per-cell byte ranges so callers can place extmarks without re-deriving
--- column offsets.
---
--- Column specs (array of tables, one per column):
---   align    "left" (default) | "right"
---   width    fixed column width; cells are padded and truncated
---   max      column uses its natural width, capped at max; cells truncated
---   flex     column stretches to fill the remaining line width (requires
---            opts.width); optional min/max act as bounds on the stretched width
---   lead     leading spaces before this column (default: opts.gap, or 0 for
---            the first column) — allows non-uniform gaps between columns
---   pad      pad cells to the column width (default true; false renders the
---            visible text only, no trailing/leading spaces — use on the last
---            column to avoid trailing whitespace; column width still caps
---            truncation)
---   ellipsis truncate over-long cells with "..." (default true; false = hard cut)
---   hl      default highlight group for every cell in this column (optional;
---            per-cell override via row value `{ text, hl }` takes precedence)
---
--- opts:
---   width    total display width of each line (required when any column has
---            flex = true)
---   gap      default spaces between columns (default 1)
---   pad      pad character (default " ")
---
--- Truncation and padding are display-width aware (vim.fn.strdisplaywidth), so
--- wide characters (CJK) stay aligned and are never split.
---
--- @param rows table[]  each row is an array of cell values (string|number|nil)
--- @param cols table[]  column specs, see above
--- @param opts table|nil
--- @return string[] lines — one formatted line per row
--- @return table[][] cells — cells[row][col] = { text, col, end_col, width, hl }
---   text is the visible (truncated) cell text; col/end_col are byte offsets
---   suitable for nvim_buf_set_extmark. hl is the resolved highlight group
---   (per-cell override, or column default, or nil).
local ui_text = require("poste-http.ui.text") -- NUL-strip gate shared with ui/text

local M = {}

local function disp_width(s)
  return vim.fn.strdisplaywidth(s)
end

--- Cut text so its display width is at most max_width.
---
--- Delegates the char-walking loop to ui/text (the single truncation
--- authority) so the two lists in this plugin cannot disagree about how a
--- budget is spent. The ellipsis marker differs on purpose: a column ends
--- with "..." (three dots, the classic list look) while ui/text uses the
--- one-cell "…". The marker's own width is subtracted here, which is what
--- keeps `end_col` (a BYTE offset into the rendered cell) consistent with
--- the text actually written.
local ELLIPSIS = "..."

--- @param text string
--- @param max_width number
--- @param ellipsis boolean  append "..." when truncating
local function truncate(text, max_width, ellipsis)
  return ui_text.truncate(text, max_width, { ellipsis = ellipsis and ELLIPSIS or "" })
end

local function cell_text(v)
  if v == nil then return "", nil end
  if type(v) == "table" then
    return cell_text(v.text), v.hl
  end
  -- NUL hygiene: this module deliberately keeps its own char-part truncation
  -- (the column-layout contract), but a NUL byte handed to vim.fn
  -- strdisplaywidth/strcharpart becomes a Blob (Vim E976) and takes down the
  -- whole render — ui/text.strip_nul is the shared pre-vim.fn gate.
  local s = ui_text.strip_nul(tostring(v))
  -- Rows are buffer lines. A newline from a corrupt history name makes
  -- nvim_buf_set_lines reject the whole render; tabs also break the
  -- strdisplaywidth padding. Normalize both to a single space here so the
  -- measured width and the reported byte ranges describe the written text.
  s = s:gsub("%c", " ")
  return s, nil
end

--- @param rows table[]
--- @param cols table[]
--- @param opts table|nil
--- @return string[], table[][]
function M.render(rows, cols, opts)
  opts = opts or {}
  local gap = opts.gap or 1
  local pad = opts.pad or " "
  local ncols = #cols

  -- Normalize specs.
  local specs = {}
  for c = 1, ncols do
    local spec = cols[c] or {}
    specs[c] = {
      align = spec.align or "left",
      width = spec.width,
      max = spec.max,
      flex = spec.flex,
      min = spec.min,
      ellipsis = spec.ellipsis ~= false,
      lead = spec.lead or (c == 1 and 0 or gap),
      pad = spec.pad ~= false,
      hl = spec.hl,
    }
  end

  -- Cell natural widths.
  local natural = {}
  for c = 1, ncols do
    natural[c] = 0
  end
  for r = 1, #rows do
    local row = rows[r] or {}
    for c = 1, ncols do
      local text = cell_text(row[c])
      local w = disp_width(text)
      if w > natural[c] then natural[c] = w end
    end
  end

  -- Final column widths.
  local widths = {}
  local flex_idxs = {}
  local fixed_total = 0
  local lead_total = 0
  for c = 1, ncols do
    local spec = specs[c]
    lead_total = lead_total + spec.lead
    if spec.width then
      widths[c] = spec.width
      fixed_total = fixed_total + spec.width
    elseif spec.max then
      widths[c] = math.min(natural[c], spec.max)
      fixed_total = fixed_total + widths[c]
    elseif spec.flex then
      flex_idxs[#flex_idxs + 1] = c
      widths[c] = natural[c]
    else
      widths[c] = natural[c]
      fixed_total = fixed_total + natural[c]
    end
  end

  if #flex_idxs > 0 then
    if not opts.width then
      error("columns.render: opts.width is required when a column has flex = true", 2)
    end
    local remaining = opts.width - fixed_total - lead_total
    if remaining < 0 then remaining = 0 end
    local slice = math.floor(remaining / #flex_idxs)
    local extra = remaining % #flex_idxs
    for i, c in ipairs(flex_idxs) do
      local spec = specs[c]
      local w = slice + (i <= extra and 1 or 0)
      if spec.min then w = math.max(w, spec.min) end
      if spec.max then w = math.min(w, spec.max) end
      widths[c] = w
    end
  end

  -- Build lines and per-cell ranges.
  local lines = {}
  local cells = {}
  for r = 1, #rows do
    local segs = {}
    local row_cells = {}
    local byte_offset = 0
    for c = 1, ncols do
      local spec = specs[c]
      local w = widths[c]
      local text, cell_hl = cell_text(rows[r] and rows[r][c])
      local vis = truncate(text, w, spec.ellipsis)
      local padn = spec.pad and math.max(0, w - disp_width(vis)) or 0
      local lead_sp = string.rep(" ", spec.lead)
      local pad_sp = string.rep(pad, padn)
      local cell = { text = vis, width = w }
      cell.hl = cell_hl or spec.hl
      if spec.align == "right" then
        segs[#segs + 1] = lead_sp .. pad_sp .. vis
        cell.col = byte_offset + #lead_sp + #pad_sp
      else
        segs[#segs + 1] = lead_sp .. vis .. pad_sp
        cell.col = byte_offset + #lead_sp
      end
      cell.end_col = cell.col + #vis
      row_cells[c] = cell
      byte_offset = byte_offset + #lead_sp + #pad_sp + #vis
    end
    lines[r] = table.concat(segs)
    cells[r] = row_cells
  end

  return lines, cells
end

return M
