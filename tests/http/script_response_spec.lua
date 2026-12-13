local script_response = require("poste-http.http.script_response")

describe("script_response.wrap", function()
  it("keeps JSON false and zero as values", function()
    assert.is_false(script_response.wrap({ body = "false" }).body)
    assert.equals(0, script_response.wrap({ body = "0" }).body)
  end)

  it("normalises JSON null to nil and stops re-decoding", function()
    local resp = script_response.wrap({ body = "null" })
    assert.is_nil(resp.body)
    assert.is_nil(resp.body)
  end)

  it("keeps a non-JSON body as the raw string", function()
    assert.equals("plain text", script_response.wrap({ body = "plain text" }).body)
  end)

  it("reads headers case-insensitively and tolerates odd keys", function()
    local resp = script_response.wrap({
      headers = {
        { "Content-Type", "application/json" },
        { "X-Retry", 0 },
        "broken",
        42,
      },
    })
    assert.equals("application/json", resp.headers["content-type"])
    assert.equals("application/json", resp.headers["CONTENT-TYPE"])
    assert.equals(0, resp.headers["x-retry"])
    assert.is_nil(resp.headers[nil])
    assert.is_nil(resp.headers[42])
  end)
end)
