local state = require("poste-http.state")
local ts_query = require("poste-http.http.ts_query")
local harness = require("helpers.gui_harness")

describe("outline", function()
  before_each(function()
    harness.setup()
    package.loaded["poste-http.http.outline"] = nil
  end)

  after_each(function()
    harness.teardown()
  end)

  it("open creates a floating window", function()
    local outline = require("poste-http.http.outline")
    outline.open()

    local wins = harness.get_wins()
    local win_count = 0
    for _, w in pairs(wins) do
      if w.valid ~= false then win_count = win_count + 1 end
    end
    assert.is_true(win_count >= 2, "should create a floating window")
  end)

  it("close removes the floating window", function()
    local outline = require("poste-http.http.outline")
    outline.open()
    outline.close()

    local wins = harness.get_wins()
    local valid_count = 0
    for _, w in pairs(wins) do
      if w.valid ~= false then valid_count = valid_count + 1 end
    end
    assert.equals(1, valid_count, "should restore to single window")
  end)

  it("falls back to the Lua scan when the parser is unavailable", function()
    -- Config alone said "use tree-sitter", but query_nodes then returned no
    -- matches and the outline showed a single blank row.
    state.config.use_treesitter = { outline = true }
    local orig = ts_query.is_available
    ts_query.is_available = function() return false end
    local buf = vim.api.nvim_create_buf(true, false)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, {
      "### Get users",
      "GET /api/users",
    })
    vim.bo[buf].filetype = "poste_http"
    vim.api.nvim_set_current_buf(buf)

    local outline = require("poste-http.http.outline")
    outline.open()
    local out_buf
    for _, win in pairs(harness.get_wins()) do
      if win.valid ~= false and win.buf ~= buf then out_buf = win.buf end
    end
    local lines = vim.api.nvim_buf_get_lines(out_buf, 0, -1, false)

    ts_query.is_available = orig
    outline.close()
    vim.api.nvim_buf_delete(buf, { force = true })
    state.config.use_treesitter = { outline = false }

    assert.equals(1, #lines)
    assert.matches("GET %s+/api/users", lines[1])
    assert.matches("Get users", lines[1])
  end)
end)

describe("outline tree-sitter path with a focused float", function()
  it("reads source buffer text even after the float takes focus", function()
    -- Harness's nvim_open_win stub does not switch the current buffer; this
    -- spec uses real Neovim windows so float.open's focus=true actually
    -- makes buf 0 the empty outline buffer during render(). node_text
    -- without an explicit buf then read from it and rows collapsed to "  -".
    local orig_ts = state.config.use_treesitter
    state.config.use_treesitter = true
    local buf = vim.api.nvim_create_buf(true, false)
    vim.api.nvim_buf_set_name(buf, vim.fn.tempname() .. ".http")
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, {
      "### Get users",
      "GET /api/users",
    })
    vim.bo[buf].filetype = "poste_http"
    vim.api.nvim_set_current_buf(buf)

    local outline = require("poste-http.http.outline")
    outline.open()
    local out_buf
    for _, win in ipairs(vim.api.nvim_list_wins()) do
      local candidate = vim.api.nvim_win_get_buf(win)
      if candidate ~= buf and vim.api.nvim_buf_get_name(candidate) == "poste://outline" then
        out_buf = candidate
      end
    end
    local lines = out_buf and vim.api.nvim_buf_get_lines(out_buf, 0, -1, false) or {}

    outline.close()
    vim.api.nvim_buf_delete(buf, { force = true })
    state.config.use_treesitter = orig_ts

    assert.equals(1, #lines)
    assert.matches("GET %s+/api/users", lines[1])
    assert.matches("Get users", lines[1])
    assert.is_false(lines[1] == "  -", "outline row must not collapse to bare dashes")
  end)
end)

describe("outline <CR> jump", function()
  it("closes the outline float after jumping to the selected request", function()
    local buf = vim.api.nvim_create_buf(true, false)
    vim.api.nvim_buf_set_name(buf, vim.fn.tempname() .. ".http")
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, {
      "### Get users",
      "GET /api/users",
      "",
      "### Create user",
      "POST /api/users",
    })
    vim.bo[buf].filetype = "poste_http"
    vim.api.nvim_set_current_buf(buf)

    local outline = require("poste-http.http.outline")
    outline.open()
    local out_win
    for _, win in ipairs(vim.api.nvim_list_wins()) do
      if vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(win)) == "poste://outline" then
        out_win = win
      end
    end
    assert.is_not_nil(out_win, "outline float should be open")

    vim.api.nvim_win_set_cursor(out_win, { 2, 0 })
    vim.api.nvim_set_current_win(out_win)
    local cr_map
    for _, map in ipairs(vim.api.nvim_buf_get_keymap(vim.api.nvim_win_get_buf(out_win), "n")) do
      if map.lhs == "<CR>" or map.lhsraw == "\r" then cr_map = map break end
    end
    assert.is_not_nil(cr_map, "<CR> mapping should exist in outline buffer")
    cr_map.callback()

    assert.is_false(vim.api.nvim_win_is_valid(out_win), "outline float should close after <CR>")
    assert.equals(buf, vim.api.nvim_get_current_buf(), "source buffer should be focused")
    local cursor = vim.api.nvim_win_get_cursor(0)
    assert.equals(4, cursor[1], "cursor should land on the selected request's ### line")

    pcall(vim.api.nvim_buf_delete, buf, { force = true })
  end)
end)
