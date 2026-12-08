--- Single source of truth for HTTP request block boundary rules.
--- Used by both describe.lua (tree-sitter semantic blocks) and cache.lua
--- (UI block index) so the two can never diverge again.

local M = {}

local function trimmed(line)
  return vim.trim(line)
end

local function is_separator(line)
  return type(line) == "string" and line:match("^%s*###") ~= nil
end

--- A `###` separator line starts a new request block.
function M.is_separator(line)
  return is_separator(line)
end

--- A comment line (`# ...` or `-- ...`). Empty lines are not comments.
function M.is_comment(line)
  local t = trimmed(line)
  return t ~= "" and (t:match("^#") or t:match("^%-%-")) ~= nil
end

--- Content line: non-empty and not a comment.
function M.is_content(line)
  if not line then return false end
  local t = trimmed(line)
  return t ~= "" and not M.is_comment(line)
end

--- Compute a request block's range.
--- @param lines string[] 1-indexed array of buffer lines
--- @param start number 1-indexed line of the block's `###` separator
--- @return integer end_line  line before the next separator, or #lines
--- @return integer last_content_line  last non-empty, non-comment line in
---   [start, end_line]; a block with no content line at all (header-only,
---   cursor parked on the separator) falls back to `start` itself
function M.compute_block_range(lines, start)
  local end_line = M.block_end(lines, start)

  local last_content = start
  for i = end_line, start, -1 do
    if M.is_content(lines[i]) then
      last_content = i
      break
    end
  end

  return end_line, last_content
end

--- End line of the block starting at `start`: the line before the next
--- separator, or the last line. Kept separate from `compute_block_range` when
--- callers only need the boundary (no second backward scan for content).
--- @param lines string[]
--- @param start number
--- @return integer
function M.block_end(lines, start)
  local n = #lines
  for i = start + 1, n do
    if is_separator(lines[i]) then
      return i - 1
    end
  end
  return n
end

--- Name carried by a `###` separator line: everything after the three
--- hashes, trimmed. The grammar's separator token is exactly `###`, so
--- `###foo` and `### foo` both name the block `foo`.
--- @param line string|nil
--- @return string|nil
function M.request_name(line)
  if not M.is_separator(line) then return nil end
  local name = vim.trim(line:match("^%s*###(.*)") or "")
  return name ~= "" and name or nil
end

--- Named request blocks in content: `### name` headers only, each range
--- ending before the next `###` line (named or bare).
--- @param content string|nil
--- @return table[]  { { name, start_line, end_line }, ... } (1-indexed, inclusive)
function M.collect_named_blocks(content)
  local lines = vim.split(content or "", "\n", { plain = true })
  local blocks = {}
  for i, line in ipairs(lines) do
    local name = M.request_name(line)
    if name then
      local end_line = #lines
      for j = i + 1, #lines do
        if M.is_separator(lines[j]) then
          end_line = j - 1
          break
        end
      end
      blocks[#blocks + 1] = { name = name, start_line = i, end_line = end_line }
    end
  end
  return blocks
end

return M
