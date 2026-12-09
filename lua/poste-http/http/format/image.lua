--- Image preview for response buffers.
---
--- Supports image.nvim, snacks.image, float previews, and external viewer fallback.
--- Extracted from the former format.lua god module.
---
--- URL download/caching and content-type tables live in http/image_cache.lua
--- (2026-08-30 review U6); they are re-exported here so the format.lua facade
--- and existing callers keep one import path. Preview flows call
--- M.download_image_url dynamically, so tests can still stub it on this module.
--- The float preview window and the shared one-live-preview registry live in
--- http/image_view.lua (guardrails §2: format/ holds no window code); the
--- float entry points are delegated to it at the bottom of this module.
local M = {}
local image_cache = require("poste-http.http.image_cache")
local image_view = require("poste-http.http.image_view")
local notify = require("poste-http.ui.notify").notify

local INLINE_IMAGE_PADDING_LINES = 2

-- Bumped whenever a preview starts or closes. An async callback captures the
-- value at start and only renders while it is still current; otherwise two
-- URL previews started back-to-back could finish out of order and the older
-- one would replace the newer preview.
local preview_generation = 0

local function next_preview_generation()
  preview_generation = preview_generation + 1
  return preview_generation
end

-- Re-exports from image_cache (content-type tables, download + disk cache).
M.is_image_content_type = image_cache.is_image_content_type
M.guess_image_content_type = image_cache.guess_image_content_type
M.cache_path_for_url = image_cache.cache_path_for_url
M.download_image_url = image_cache.download_image_url
M.cached_image_path = image_cache.cached_image_path
M.download_image_url_async = image_cache.download_image_url_async

--- Open an image file in the system viewer (macOS `open` / Linux `xdg-open`).
function M.open_image_external(file_path)
  if not file_path or vim.fn.filereadable(file_path) ~= 1 then
    notify("Image file not found: " .. tostring(file_path), vim.log.levels.WARN)
    return
  end
  local opener = vim.fn.has("mac") == 1 and "open" or "xdg-open"
  vim.fn.jobstart({ opener, file_path }, { detach = true })
  notify(string.format("Opening image: %s", file_path), vim.log.levels.INFO)
end

--- Close the live image preview (float window + registered preview objects).
function M.close_image_preview()
  next_preview_generation()
  return image_view.close_preview()
end

local function try_snacks_image(buf, file_path, cursor_line)
  local ok, snacks = pcall(require, "snacks")
  if not ok or type(snacks) ~= "table" then
    return false
  end
  if type(snacks.image) ~= "table" or type(snacks.image.supports) ~= "function" then
    return false
  end
  if not snacks.image.supports(file_path) then
    return false
  end
  local win = vim.fn.bufwinid(buf)
  if win < 0 then return false end

  local pos_row = (cursor_line or 1)

  M.close_image_preview()

  local placement_ok, placement = pcall(snacks.image.placement.new, buf, file_path, {
    pos = { pos_row, 0 },
    inline = true,
    conceal = false,
  })
  if not placement_ok then
    notify("snacks.image preview failed: " .. tostring(placement), vim.log.levels.WARN)
    return false
  end
  if not placement then
    return false
  end

  image_view.register_preview("snacks_placement", placement)
  vim.schedule(function()
    vim.defer_fn(function()
      if placement.img and placement.img:failed() then
        notify("snacks.image async load failed for: " .. file_path, vim.log.levels.WARN)
      end
    end, 2000)
  end)
  return true
end

local function try_image_nvim(buf, file_path, cursor_line)
  local ok, image = pcall(require, "image")
  if not ok or type(image) ~= "table" or type(image.from_file) ~= "function" then
    return false
  end

  local win = vim.fn.bufwinid(buf)
  if win < 0 then
    return false
  end

  local restore_cursor = nil
  if cursor_line and vim.api.nvim_win_is_valid(win) then
    restore_cursor = vim.api.nvim_win_get_cursor(win)
    local line_count = vim.api.nvim_buf_line_count(buf)
    local target_line = math.max(1, math.min(cursor_line, math.max(1, line_count)))
    pcall(vim.api.nvim_win_set_cursor, win, { target_line, 0 })
  end

  local opts = {
    buffer = buf,
    window = win,
    with_virtual_padding = true,
    inline = true,
    id = "poste_image_preview",
    overlap = 0,
    x = 0,
    y = cursor_line and math.max(cursor_line - 1, 0) or 0,
  }

  local image_obj
  local from_ok, from_err = pcall(function()
    image_obj = image.from_file(file_path, opts)
  end)
  if not from_ok or not image_obj then
    if restore_cursor then
      pcall(vim.api.nvim_win_set_cursor, win, restore_cursor)
    end
    return false, from_err
  end

  M.close_image_preview()
  image_view.register_preview("image", image_obj)

  if type(image_obj) == "table" then
    if type(image_obj.render) == "function" then
      local render_ok = pcall(function() image_obj:render() end)
      if render_ok then
        if restore_cursor then
          pcall(vim.api.nvim_win_set_cursor, win, restore_cursor)
        end
        return true
      end
    end
    if type(image_obj.show) == "function" then
      local show_ok = pcall(function() image_obj:show() end)
      if show_ok then
        if restore_cursor then
          pcall(vim.api.nvim_win_set_cursor, win, restore_cursor)
        end
        return true
      end
    end
  end

  image_view.register_preview("image", nil)
  if type(image.render) == "function" then
    local render_ok = pcall(function()
      image.render(image_obj)
    end)
    if render_ok then
      if restore_cursor then
        pcall(vim.api.nvim_win_set_cursor, win, restore_cursor)
      end
      return true
    end
  end

  if restore_cursor then
    pcall(vim.api.nvim_win_set_cursor, win, restore_cursor)
  end

  return false
end

function M.has_image_nvim()
  local ok, image = pcall(require, "image")
  return ok and type(image) == "table" and type(image.from_file) == "function"
end

function M.has_snacks_image()
  local ok, snacks = pcall(require, "snacks")
  if not ok or type(snacks) ~= "table" then return false end
  if type(snacks.image) ~= "table" or type(snacks.image.supports) ~= "function" then return false end
  return snacks.image.supports_terminal()
end

function M.inline_image_padding_lines()
  return INLINE_IMAGE_PADDING_LINES
end

--- Render image inline in the current response buffer/window.
function M.render_image_preview(buf, file_path, content_type, cursor_line)
  if not buf or not vim.api.nvim_buf_is_valid(buf) then return false end
  if not file_path or vim.fn.filereadable(file_path) ~= 1 then return false end
  if not M.is_image_content_type(content_type) then return false end

  -- snacks supports SVG via imagemagick conversion, try it first
  if try_snacks_image(buf, file_path, cursor_line) then
    return true
  end

  -- image.nvim doesn't support SVG, skip those
  if content_type and content_type:match("^image/svg%+xml") then return false end
  if try_image_nvim(buf, file_path, cursor_line) then
    return true
  end
  return false
end

function M.render_response_image(buf, r, cursor_line)
  if not r or not r.metadata then return false end
  local file_path = r.metadata.file_path
  local content_type = r.metadata.file_content_type or r.content_type
  return M.render_image_preview(buf, file_path, content_type, cursor_line)
end

--- Get the URL under the cursor position.
--- Returns the URL string or nil.
function M.get_url_under_cursor()
  local line = vim.fn.getline(".")
  local col = vim.fn.col(".") - 1
  local url_pattern = "https?://[^\"'%s>%)%]]+"
  local urls = {}
  for u in line:gmatch(url_pattern) do
    table.insert(urls, u)
  end
  for _, u in ipairs(urls) do
    local start_idx, end_idx = line:find(u, 1, true)
    if start_idx and col >= start_idx - 1 and col < end_idx then
      return u
    end
  end
  local expanded = vim.fn.expand("<cfile>")
  if expanded then
    expanded = expanded:match("^https?://[^\"'%s>%,%)%]]+")
  end
  if expanded then
    return expanded
  end
  return nil
end

--- Download and preview an image URL.
--- Fresh cache hits render synchronously; otherwise the "Downloading..."
--- notification is truthful because the fetch runs via jobstart and the
--- render happens from its completion callback.
---@param buf number
---@param url string
---@param cursor_line number
---@return boolean  render happened (cache hit) or the fetch was started
function M.preview_image_url(buf, url, cursor_line)
  if not buf or not vim.api.nvim_buf_is_valid(buf) then return false end
  if not url or not url:match("^https?://") then return false end
  local ct = M.guess_image_content_type(url)
  if not ct then return false end

  local generation = next_preview_generation()
  M.cleanup_url_preview()

  local cached = M.cached_image_path(url)
  if cached then
    return M.render_image_preview(buf, cached, ct, cursor_line)
  end

  notify("Downloading image...", vim.log.levels.INFO)
  return M.download_image_url_async(url, function(file_path, content_type)
    if generation ~= preview_generation then return end
    if not file_path then
      notify("Failed to download image from URL", vim.log.levels.WARN)
      return
    end
    M.render_image_preview(buf, file_path, content_type or ct, cursor_line)
  end)
end

--- Download and preview an image URL in a floating window.
--- Async like preview_image_url; the popup opens from the completion callback
--- and can be closed with Esc.
---@param url string
---@return boolean  render happened (cache hit) or the fetch was started
function M.preview_image_url_float(url)
  if not url or not url:match("^https?://") then return false end
  local ct = M.guess_image_content_type(url)
  if not ct then return false end

  M.close_image_preview()
  local generation = next_preview_generation()

  local cached = M.cached_image_path(url)
  if cached then
    return M.render_image_float(cached, ct)
  end

  notify("Downloading image...", vim.log.levels.INFO)
  return M.download_image_url_async(url, function(file_path, content_type)
    if generation ~= preview_generation then return end
    if not file_path then
      notify("Failed to download image from URL", vim.log.levels.WARN)
      return
    end
    M.render_image_float(file_path, content_type or ct)
  end)
end

--- Render an image file in a floating window (delegates to
--- http/image_view.lua, which owns the window code). Tries snacks.image,
--- then image.nvim, then falls back to file info. Closable with <Esc> or q.
---@param file_path string
---@param content_type string
---@return boolean
function M.render_image_float(file_path, content_type)
  return image_view.render_image_float(file_path, content_type)
end

--- Clean up temp files created for URL preview.
function M.cleanup_url_preview()
  image_cache.cleanup_temp_files()
end

return M
