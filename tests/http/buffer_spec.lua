-- Tests for buffer.sanitize_lines
--
-- Characterization test: documents the current behavior of sanitize_lines.
-- The function splits lines containing embedded \n or \r into separate
-- buffer entries (required because nvim_buf_set_lines rejects strings with
-- embedded newlines). It does NOT trim trailing whitespace.
--
-- Use: require("poste-http.http.buffer")  →  M.sanitize_lines(lines)

local buffer = require("poste-http.http.buffer")

describe("sanitize_lines", function()
  ---------------------------------------------------------------------------
  -- Normal lines (no trailing whitespace, no embedded newlines)
  ---------------------------------------------------------------------------
  describe("with normal lines", function()
    it("preserves a single line", function()
      local result = buffer.sanitize_lines({ "hello" })
      assert.equals(1, #result)
      assert.equals("hello", result[1])
    end)

    it("preserves multiple lines", function()
      local result = buffer.sanitize_lines({ "line1", "line2", "line3" })
      assert.equals(3, #result)
      assert.equals("line1", result[1])
      assert.equals("line2", result[2])
      assert.equals("line3", result[3])
    end)

    it("preserves lines with special characters", function()
      local result = buffer.sanitize_lines({ "GET /api/v1/users HTTP/1.1", "Host: example.com", "Content-Type: application/json" })
      assert.equals(3, #result)
      assert.equals("GET /api/v1/users HTTP/1.1", result[1])
      assert.equals("Host: example.com", result[2])
      assert.equals("Content-Type: application/json", result[3])
    end)
  end)

  ---------------------------------------------------------------------------
  -- Lines with trailing whitespace (currently NOT trimmed)
  ---------------------------------------------------------------------------
  describe("with lines containing trailing whitespace", function()
    it("preserves trailing spaces (not trimmed)", function()
      local result = buffer.sanitize_lines({ "hello   " })
      assert.equals(1, #result)
      assert.equals("hello   ", result[1])
    end)

    it("preserves trailing tabs (not trimmed)", function()
      local result = buffer.sanitize_lines({ "hello\t\t" })
      assert.equals(1, #result)
      assert.equals("hello\t\t", result[1])
    end)

    it("preserves leading whitespace (not trimmed)", function()
      local result = buffer.sanitize_lines({ "   hello" })
      assert.equals(1, #result)
      assert.equals("   hello", result[1])
    end)

    it("preserves both leading and trailing whitespace (not trimmed)", function()
      local result = buffer.sanitize_lines({ "  hello world  " })
      assert.equals(1, #result)
      assert.equals("  hello world  ", result[1])
    end)
  end)

  ---------------------------------------------------------------------------
  -- Empty lines
  ---------------------------------------------------------------------------
  describe("with empty lines", function()
    it("preserves a single empty line", function()
      local result = buffer.sanitize_lines({ "" })
      assert.equals(1, #result)
      assert.equals("", result[1])
    end)

    it("preserves empty lines among content", function()
      local result = buffer.sanitize_lines({ "a", "", "b" })
      assert.equals(3, #result)
      assert.equals("a", result[1])
      assert.equals("", result[2])
      assert.equals("b", result[3])
    end)

    it("preserves multiple consecutive empty lines", function()
      local result = buffer.sanitize_lines({ "a", "", "", "", "b" })
      assert.equals(5, #result)
      assert.equals("a", result[1])
      assert.equals("", result[2])
      assert.equals("", result[3])
      assert.equals("", result[4])
      assert.equals("b", result[5])
    end)
  end)

  ---------------------------------------------------------------------------
  -- Lines with only whitespace (currently NOT trimmed)
  ---------------------------------------------------------------------------
  describe("with whitespace-only lines", function()
    it("preserves a line of spaces", function()
      local result = buffer.sanitize_lines({ "   " })
      assert.equals(1, #result)
      assert.equals("   ", result[1])
    end)

    it("preserves a line of tabs", function()
      local result = buffer.sanitize_lines({ "\t\t\t" })
      assert.equals(1, #result)
      assert.equals("\t\t\t", result[1])
    end)

    it("preserves a line of mixed whitespace", function()
      local result = buffer.sanitize_lines({ " \t  \t " })
      assert.equals(1, #result)
      assert.equals(" \t  \t ", result[1])
    end)
  end)

  ---------------------------------------------------------------------------
  -- Lines with embedded newlines (split into separate entries)
  ---------------------------------------------------------------------------
  describe("with lines containing embedded newlines", function()
    it("splits a line with embedded \\n", function()
      local result = buffer.sanitize_lines({ "line1\nline2" })
      assert.equals(2, #result)
      assert.equals("line1", result[1])
      assert.equals("line2", result[2])
    end)

    it("splits a line with embedded \\r\\n", function()
      local result = buffer.sanitize_lines({ "line1\r\nline2" })
      assert.equals(2, #result)
      assert.equals("line1", result[1])
      assert.equals("line2", result[2])
    end)

    it("splits a line with embedded \\r", function()
      local result = buffer.sanitize_lines({ "line1\rline2" })
      assert.equals(2, #result)
      assert.equals("line1", result[1])
      assert.equals("line2", result[2])
    end)

    it("splits multiple lines each with embedded newlines", function()
      local result = buffer.sanitize_lines({ "a\nb", "c\nd" })
      assert.equals(4, #result)
      assert.equals("a", result[1])
      assert.equals("b", result[2])
      assert.equals("c", result[3])
      assert.equals("d", result[4])
    end)

    it("handles multiple embedded newlines in one line", function()
      local result = buffer.sanitize_lines({ "a\nb\nc" })
      assert.equals(3, #result)
      assert.equals("a", result[1])
      assert.equals("b", result[2])
      assert.equals("c", result[3])
    end)

    it("handles trailing newline (empty final segment)", function()
      -- vim.split preserves the trailing empty segment.
      local result = buffer.sanitize_lines({ "hello\n" })
      assert.equals(2, #result)
      assert.equals("hello", result[1])
      assert.equals("", result[2])
    end)

    it("handles leading newline (empty first segment)", function()
      local result = buffer.sanitize_lines({ "\nworld" })
      assert.equals(2, #result)
      assert.equals("", result[1])
      assert.equals("world", result[2])
    end)

    it("handles mixed \\n and \\r\\n in the same line", function()
      local result = buffer.sanitize_lines({ "a\nb\r\nc" })
      assert.equals(3, #result)
      assert.equals("a", result[1])
      assert.equals("b", result[2])
      assert.equals("c", result[3])
    end)
  end)

  ---------------------------------------------------------------------------
  -- Mixed content
  ---------------------------------------------------------------------------
  describe("with mixed content", function()
    it("handles normal, empty, and embedded-newline lines together", function()
      local result = buffer.sanitize_lines({ "normal", "", "multi\nsplit", "  spaced  " })
      assert.equals(5, #result)
      assert.equals("normal", result[1])
      assert.equals("", result[2])
      assert.equals("multi", result[3])
      assert.equals("split", result[4])
      assert.equals("  spaced  ", result[5])
    end)

    it("handles whitespace-only, empty, and embedded-newline lines", function()
      local result = buffer.sanitize_lines({ "   ", "", "\t\r\nline" })
      -- "\t\r\nline" splits into "\t" and "line" (2 lines)
      assert.equals(4, #result)
      assert.equals("   ", result[1])
      assert.equals("", result[2])
      assert.equals("\t", result[3])
      assert.equals("line", result[4])
    end)
  end)

  ---------------------------------------------------------------------------
  -- Edge cases
  ---------------------------------------------------------------------------
  describe("with edge cases", function()
    it("returns empty table for empty input table", function()
      local result = buffer.sanitize_lines({})
      assert.equals(0, #result)
    end)

    it("preserves a single entry with only a newline", function()
      -- vim.split preserves empty segments: "\n" → { "", "" }
      local result = buffer.sanitize_lines({ "\n" })
      assert.equals(2, #result)
    end)

    it("preserves a single entry with only carriage return", function()
      local result = buffer.sanitize_lines({ "\r" })
      assert.equals(2, #result)
    end)

    it("preserves a single entry with only \\r\\n", function()
      local result = buffer.sanitize_lines({ "\r\n" })
      assert.equals(2, #result)
    end)
  end)

  ---------------------------------------------------------------------------
  -- Nil input (ipairs on nil errors)
  ---------------------------------------------------------------------------
  describe("with nil input", function()
    it("errors when called with nil", function()
      -- ipairs(nil) raises: "bad argument #1 to 'ipairs' (table expected, got nil)"
      local ok, err = pcall(buffer.sanitize_lines, nil)
      assert.is_false(ok)
      assert.is_true(err:find("table expected") ~= nil)
    end)
  end)

  ---------------------------------------------------------------------------
  -- Non-string entries (converge through tostring)
  ---------------------------------------------------------------------------
  describe("with non-string entries", function()
    it("renders a number entry through tostring", function()
      local result = buffer.sanitize_lines({ "a", 42, "b" })
      assert.equals(3, #result)
      assert.equals("42", result[2])
    end)

    it("a number with embedded-newline text splits like a string", function()
      -- tostring first, then the newline split applies uniformly
      local result = buffer.sanitize_lines({ 12 })
      assert.equals("12", result[1])
    end)
  end)
end)

describe("response keymaps", function()
  local buffer_mod = require("poste-http.http.buffer")
  local state = require("poste-http.state")
  local buf

  before_each(function()
    buf = vim.api.nvim_create_buf(false, true)
  end)

  after_each(function()
    state.config.keymaps.http_response.open_file = nil
    pcall(vim.api.nvim_buf_delete, buf, { force = true })
  end)

  local function has_lhs(lhs)
    for _, m in ipairs(vim.api.nvim_buf_get_keymap(buf, "n")) do
      if m.lhs == lhs then return true end
    end
    return false
  end

  -- Regression: `gd` was a hand-rolled vim.keymap.set, so unlike every other
  -- response key it ignored the keymaps.http_response config (it could be
  -- neither remapped nor disabled).
  it("maps open_file to gd by default", function()
    buffer_mod.setup_keymaps(buf)
    assert.is_true(has_lhs("gd"))
  end)

  it("honours a remapped open_file key", function()
    state.config.keymaps.http_response.open_file = "gF"
    buffer_mod.setup_keymaps(buf)
    assert.is_true(has_lhs("gF"))
    assert.is_false(has_lhs("gd"))
  end)

  it("drops open_file entirely when disabled", function()
    state.config.keymaps.http_response.open_file = false
    buffer_mod.setup_keymaps(buf)
    assert.is_false(has_lhs("gd"))
    assert.is_false(has_lhs("gF"))
  end)
end)

describe("rerun keymap", function()
  local buffer_mod = require("poste-http.http.buffer")
  local state = require("poste-http.state")
  local bufs = {}

  before_each(function()
    bufs = {}
  end)

  after_each(function()
    for _, b in ipairs(bufs) do pcall(vim.api.nvim_buf_delete, b, { force = true }) end
    state.last_request = nil
  end)

  --- Run the buffer-local `r` mapping's callback (nvim_buf_get_keymap does
  --- not expose Lua callbacks, so drive the handler captured at setup).
  local function press_rerun(buf)
    local captured
    local keymaps = require("poste-http.ui.keymaps")
    local orig = keymaps.register
    keymaps.register = function(bufnr, section, action, default, handler, opts)
      if section == "http_response" and action == "rerun" then captured = handler end
      return orig(bufnr, section, action, default, handler, opts)
    end
    buffer_mod.setup_keymaps(buf)
    keymaps.register = orig
    assert.is_not_nil(captured, "rerun must be registered through ui/keymaps")
    return captured
  end

  -- Regression: the recorded line was applied with a pcall that swallowed the
  -- out-of-range error, so after deleting lines above the request `r` re-ran
  -- whatever request sat under the (unchanged) cursor instead of this one.
  it("clamps a stale line number instead of leaving the cursor elsewhere", function()
    local src = vim.api.nvim_create_buf(false, true)
    bufs[#bufs + 1] = src
    vim.api.nvim_buf_set_lines(src, 0, -1, false, {
      "### a", "GET https://example.com/a", "### b", "GET https://example.com/b",
    })
    vim.api.nvim_set_current_buf(src)

    local resp = vim.api.nvim_create_buf(false, true)
    bufs[#bufs + 1] = resp
    local rerun = press_rerun(resp)
    state.last_request = { buf = src, line = 4 }

    -- Two lines disappear above the recorded position, so line 4 is past EOF.
    vim.api.nvim_buf_set_lines(src, 0, 2, false, {})

    local moved_to
    local http = require("poste-http")
    local orig_run = http.run_request
    http.run_request = function() moved_to = vim.api.nvim_win_get_cursor(0)[1] end
    local ok, err = pcall(rerun)
    http.run_request = orig_run

    assert.is_true(ok, tostring(err))
    assert.is_not_nil(moved_to, "r must still re-run")
    -- The stale 4 must become the last existing line, not silently stay 1
    -- (which is what the swallowing pcall used to leave behind).
    assert.equals(vim.api.nvim_buf_line_count(src), moved_to)
  end)
end)

describe("sanitize_lines fast path", function()
  local buffer_mod = require("poste-http.http.buffer")

  -- The clean-line probe switched from the pattern "[\n\r]" to plain finds
  -- (Lua recompiles a pattern on every call). The split semantics must be
  -- unchanged: an empty entry, a bare "\n", and CRLF all still split.
  it("keeps an empty string as one empty line", function()
    assert.same({ "" }, buffer_mod.sanitize_lines({ "" }))
  end)

  it("splits a bare newline into two empty lines", function()
    assert.same({ "", "" }, buffer_mod.sanitize_lines({ "\n" }))
  end)

  it("splits a trailing newline without inventing an extra entry", function()
    assert.same({ "a", "b", "" }, buffer_mod.sanitize_lines({ "a\nb\n" }))
  end)

  it("normalizes CRLF and lone CR", function()
    assert.same({ "a", "b", "c" }, buffer_mod.sanitize_lines({ "a\r\nb\rc" }))
  end)

  it("leaves clean lines untouched and unaliased", function()
    local lines = { "one", "two" }
    local out = buffer_mod.sanitize_lines(lines)
    assert.same(lines, out)
    assert.are_not.equal(lines, out, "must build a new table")
  end)

  it("keeps a wide (CJK) line intact on the fast path", function()
    assert.same({ "中文内容" }, buffer_mod.sanitize_lines({ "中文内容" }))
  end)
end)

describe("render_buffer cursor handling", function()
  local buffer_mod = require("poste-http.http.buffer")

  after_each(function()
    -- Close the split render_buffer opened, so later specs are unaffected.
    local win = buffer_mod.get_response_win()
    if win then pcall(vim.api.nvim_win_close, win, true) end
  end)

  -- Regression: every render jumped to line 1, so paging through a long
  -- verbose/body view and pressing a tab key (which re-renders) lost the
  -- reading position.
  it("keeps the cursor position when re-rendering the same buffer", function()
    local lines = {}
    for i = 1, 200 do lines[i] = "line " .. i end
    buffer_mod.render_buffer(lines, "text")
    local win = buffer_mod.get_response_win()
    assert.is_not_nil(win)

    vim.api.nvim_win_set_cursor(win, { 120, 0 })
    buffer_mod.render_buffer(lines, "text")
    assert.equals(120, vim.api.nvim_win_get_cursor(win)[1],
      "re-rendering must not rewind the reading position")
  end)

  it("starts at the top for a fresh response buffer", function()
    buffer_mod.render_buffer({ "a", "b", "c" }, "text")
    local win = buffer_mod.get_response_win()
    assert.equals(1, vim.api.nvim_win_get_cursor(win)[1])
  end)
end)
