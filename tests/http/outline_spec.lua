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
