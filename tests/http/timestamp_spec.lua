-- Timestamp-under-cursor detection for the response buffer's K mapping.
--
-- K already previews image URLs in the body; the same key falls back to an
-- epoch timestamp (10-digit seconds or 13-digit milliseconds) and shows it in
-- the local timezone. False positives matter here because arbitrary numeric
-- JSON ids would otherwise render as dates, so tokens must be standalone and
-- inside a plausible 2000-2100 window.

local timestamp = require("poste-http.http.timestamp")
local timestamp_view = require("poste-http.http.timestamp_view")
local util = require("poste-http.util")

-- Cursor column convention in these tests is 0-based (nvim_win_get_cursor).
local function find(line, col)
  return timestamp.find_at(line, col)
end

local function col_of(line, needle)
  local start = line:find(needle, 1, true)
  return start and start - 1 or nil
end

describe("timestamp.find_at", function()
  it("finds a 10-digit epoch second under the cursor", function()
    local line = '{"ts": 1700000000}'
    local ts = find(line, col_of(line, "1700000000"))
    assert.is_not_nil(ts)
    assert.equals("1700000000", ts.raw)
    assert.equals("s", ts.unit)
    assert.equals(1700000000, ts.seconds)
  end)

  it("finds a 13-digit epoch millisecond under the cursor", function()
    local line = '"created_at": "1700000000123"'
    local ts = find(line, col_of(line, "1700000000123"))
    assert.is_not_nil(ts)
    assert.equals("ms", ts.unit)
    assert.equals(1700000000, ts.seconds)
  end)

  it("returns nil when the cursor is not on the token", function()
    local line = '{"ts": 1700000000}'
    assert.is_nil(find(line, 0))
  end)

  it("returns nil for digit lengths other than 10 or 13", function()
    assert.is_nil(find("12345", 0))
    assert.is_nil(find("170000000000", 0))
  end)

  it("returns nil outside the plausible 2000-2100 window", function()
    assert.is_nil(find("9999999999", 0))
  end)

  it("ignores digits embedded in a larger word", function()
    assert.is_nil(find("id1700000000", 2))
    assert.is_nil(find("1700000000abc", 0))
  end)

  it("ignores a decimal token", function()
    assert.is_nil(find("1700000000.5", 0))
  end)
end)

describe("timestamp.format", function()
  it("formats in the process timezone as YYYY-MM-DD HH:MM:SS", function()
    local seconds = 1700000000
    assert.equals(os.date("%Y-%m-%d %H:%M:%S", seconds), timestamp.format(seconds))
  end)
end)

describe("timestamp.describe", function()
  it("includes the raw value, its unit, and the local time", function()
    local ts = timestamp.find_at("1700000000", 0)
    local lines = timestamp.describe(ts)
    local text = table.concat(lines, "\n")
    assert.is_truthy(text:find("1700000000", 1, true))
    assert.is_truthy(text:find("seconds", 1, true))
    assert.is_truthy(text:find(timestamp.format(ts.seconds), 1, true))
  end)
end)

describe("timestamp_view.show_at_cursor", function()
  local buf

  before_each(function()
    buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_set_current_buf(buf)
  end)

  after_each(function()
    if buf and vim.api.nvim_buf_is_valid(buf) then
      vim.api.nvim_buf_delete(buf, { force = true })
    end
  end)

  local function place_cursor(line, needle)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { line })
    local col = col_of(line, needle)
    vim.api.nvim_win_set_cursor(0, { 1, col })
  end

  it("opens a preview float for a timestamp under the cursor", function()
    local orig = util.open_doc_preview
    local captured
    util.open_doc_preview = function(lines, opts)
      captured = { lines = lines, opts = opts }
      return 1, 1, false
    end
    local ok, err = pcall(function()
      place_cursor('{"ts": 1700000000}', "1700000000")
      assert.is_true(timestamp_view.show_at_cursor())
    end)
    util.open_doc_preview = orig
    assert(ok, err)
    assert.is_not_nil(captured)
    assert.equals(" Timestamp ", captured.opts.title)
    assert.is_truthy(table.concat(captured.lines, "\n"):find(timestamp.format(1700000000), 1, true))
  end)

  it("does nothing when the cursor is not on a timestamp", function()
    local orig = util.open_doc_preview
    local called = false
    util.open_doc_preview = function()
      called = true
      return 1, 1, false
    end
    local ok, err = pcall(function()
      place_cursor('{"name": "alice"}', "alice")
      assert.is_false(timestamp_view.show_at_cursor())
    end)
    util.open_doc_preview = orig
    assert(ok, err)
    assert.is_false(called)
  end)
end)
