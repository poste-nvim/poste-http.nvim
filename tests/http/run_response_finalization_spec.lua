--- Regression: the response finalizer must preserve request metadata on
--- transport errors, run assertions before publishing response:ready, and
--- surface the reason for a failed request without forcing the user into the
--- Verbose tab.
local state = require("poste-http.state")
local event = require("poste-http.event")

describe("run response finalization", function()
  local run
  local event_data
  local orig_execute
  local orig_unsub
  local notifications
  local orig_vim_notify

  before_each(function()
    package.loaded["poste-http.http.run"] = nil
    run = require("poste-http.http.run")
    state._busy = false
    state.set_response(nil)
    state.set_assertion_results(nil)
    state.set_script_logs(nil)
    event_data = nil
    orig_unsub = event.on("response:ready", function(data) event_data = data end)
    notifications = {}
    orig_vim_notify = vim.notify
    vim.notify = function(msg, level)
      notifications[#notifications + 1] = { msg = msg, level = level }
    end

    local executors = require("poste-http.http.executors")
    orig_execute = executors.run
  end)

  after_each(function()
    if orig_unsub then orig_unsub() end
    event.clear("response:ready")
    if orig_vim_notify then
      vim.notify = orig_vim_notify
      orig_vim_notify = nil
    end
    if orig_execute then
      require("poste-http.http.executors").run = orig_execute
      orig_execute = nil
    end
    package.loaded["poste-http.http.run"] = nil
    state._busy = false
    state.set_response(nil)
    state.set_pending_request(nil)
  end)

  local function run_request(lines, response, callback)
    local buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.api.nvim_set_current_buf(buf)
    vim.api.nvim_win_set_cursor(0, { 2, 0 })
    require("poste-http.http.executors").run = function(_, cb)
      vim.schedule(function() cb(response) end)
    end
    run.run_request()
    vim.wait(500, function()
      return state.last_response ~= nil and not state._busy and event_data ~= nil
    end)
    vim.api.nvim_buf_delete(buf, { force = true })
  end

  it("keeps executor metadata on a transport error and includes it in the ready event", function()
    run_request({
      "### broken",
      "GET http://127.0.0.1:9/missing",
    }, {
      protocol = "error",
      status = 0,
      status_text = "Failed (exit 7)",
      url = "http://127.0.0.1:9/missing",
      body = "curl: (7) Connection refused",
      ok = false,
      metadata = {
        method = "GET",
        error = "curl: (7) Connection refused",
        exit_code = "7",
        verbose = "curl: (7) Connection refused",
      },
    })

    local resp = state.last_response
    assert.truthy(resp)
    assert.equal("GET", resp.metadata.method)
    assert.equal("http://127.0.0.1:9/missing", resp.url)
    assert.equal("broken", resp.request_name)
    assert.equal("7", resp.metadata.exit_code)
    assert.truthy(resp.metadata.timestamp)
    assert.equal(resp, event_data.response)
    assert.equal("broken", event_data.request_name)
  end)

  it("does not report a successful gRPC status 0 as a transport failure", function()
    run_request({
      "### health",
      "GRPC localhost:50051/grpc.health.v1.Health/Check",
    }, {
      protocol = "grpc",
      status = 0,
      status_text = "OK",
      url = "localhost:50051/grpc.health.v1.Health/Check",
      body = '{"status":"SERVING"}',
      ok = true,
      metadata = { method = "GRPC", exit_code = "0" },
    })

    assert.is_false(require("poste-http.http.response").is_error(state.last_response))
    assert.equals(0, #notifications,
      "a successful gRPC call must not produce a 'request failed' notification")
  end)

  it("runs assertions before response:ready and publishes their results", function()
    run_request({
      "### checked",
      "GET http://127.0.0.1:8899/status",
      "> {%",
      'client.test("transport failed", function() client.assert(response.status == 0) end)',
      "%}",
    }, {
      protocol = "error",
      status = 0,
      status_text = "Failed (exit 28)",
      url = "http://127.0.0.1:8899/status",
      body = "timeout",
      ok = false,
      metadata = { method = "GET", error = "timeout", exit_code = "28" },
    })

    assert.truthy(state.last_assertion_results)
    assert.equal(1, state.last_assertion_results.total)
    assert.equal(0, state.last_assertion_results.failed)
    assert.equal(state.last_assertion_results, event_data.assertion_results)
  end)
end)
