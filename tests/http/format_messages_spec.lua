-- Tests for the messages view formatter (WebSocket frames → lines).

local messages = require("poste-http.http.format.messages")

describe("format.messages.format_messages", function()
  it("renders sent and received sections", function()
    local lines = messages.format_messages({
      metadata = {
        frames = {
          sent = { '{"type": "ping"}' },
          received = { 'pong', '{"type": "message"}' },
        },
      },
    })
    local joined = table.concat(lines, "\n")
    assert.matches("Sent", joined)
    assert.matches("Received", joined)
    assert.matches("→ %{\"type\": \"ping\"%}", joined)
    assert.matches("← pong", joined)
    assert.matches("← %{\"type\": \"message\"%}", joined)
  end)

  it("renders a hint when nothing was received", function()
    local lines = messages.format_messages({
      metadata = { frames = { sent = {}, received = {} } },
    })
    assert.matches("no messages received", table.concat(lines, "\n"))
  end)

  it("tolerates a response without frames", function()
    local lines = messages.format_messages({ metadata = {} })
    assert.is_true(#lines > 0)
  end)

  it("normalizes table-shaped sent frames like received ones", function()
    -- ws_session send paths store plain strings today, but format_messages
    -- used to concatenate sent frames raw — a { data = ... } entry would
    -- have crashed with "attempt to concatenate a table value".
    local lines = messages.format_messages({
      metadata = {
        frames = {
          sent = { { direction = "send", data = "hello" } },
          received = {},
        },
      },
    })
    assert.matches("→ hello", table.concat(lines, "\n"))
  end)

  it("splits a multiline frame into prefixed display rows", function()
    local lines = messages.format_messages({
      metadata = {
        frames = {
          sent = { { data = "line1\nline2" } },
          received = { "ok" },
        },
      },
    })
    assert.equals("→ line1", lines[2])
    assert.equals("  line2", lines[3])
    assert.equals("← ok", lines[6])
  end)

  it("tolerates non-array frames containers", function()
    -- Persisted frames.sent/received may be scalars; ipairs over one used
    -- to raise mid-render in the Messages view.
    local lines = messages.format_messages({
      metadata = { frames = { sent = "not-an-array", received = 42 } },
    })
    assert.matches("no messages received", table.concat(lines, "\n"))
  end)
end)

describe("format.format_view messages dispatch", function()
  it("returns exactly lines and filetype", function()
    local format = require("poste-http.http.format")
    local lines, ft, extra = format.format_view("messages", {
      metadata = { frames = { sent = {}, received = { "pong" } } },
    }, {})
    assert.is_true(#lines > 0)
    assert.equals("text", ft)
    assert.is_nil(extra)
  end)
end)
