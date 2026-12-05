-- Tests for poste-http.ai.actions — confirm heuristics, append_header rules
-- and target-dir resolution (pure seams).

local actions = require("poste-http.ai.actions")

describe("ai.actions.is_readonly", function()
  it("accepts GET/HEAD/OPTIONS", function()
    assert.is_true(actions.is_readonly("### X\nGET /users\n"))
    assert.is_true(actions.is_readonly("head /x\n"))
    assert.is_true(actions.is_readonly("### X\n# c\nOPTIONS /x\n"))
  end)

  it("rejects mutating methods and scripts", function()
    assert.is_false(actions.is_readonly("### X\nPOST /users\n{}"))
    assert.is_false(actions.is_readonly("### X\nDELETE /users/1\n"))
    assert.is_false(actions.is_readonly("SCRIPT\n> {% %}\n"))
    assert.is_false(actions.is_readonly("# nothing"))
  end)

  it("requires confirmation for ambiguous multiple methods", function()
    assert.is_false(actions.is_readonly("### X\nGET /users\nPOST /users\n"))
    assert.is_false(actions.is_readonly("### X\nGET /users\n# comment\npost /users\n"))
  end)

  it("allows repeated occurrences of one read-only method", function()
    assert.is_true(actions.is_readonly("### X\nGET /users\nGET /health\n"))
    assert.is_true(actions.is_readonly("### X\nGET /users\n# GET /again\n"))
  end)
end)

describe("ai.actions.execute_http completion", function()
  local state = require("poste-http.state")

  local function stub_timer(poll)
    local uv = vim.uv or vim.loop
    local original = uv.new_timer
    uv.new_timer = function()
      return {
        start = function(_, _, _, callback) poll.callback = callback end,
        stop = function() end,
        close = function() end,
        is_closing = function() return false end,
      }
    end
    return function() uv.new_timer = original end
  end

  local function execute_and_poll(response)
    local poll = {}
    local restore_timer = stub_timer(poll)
    local orig_vsplit = vim.cmd.vsplit
    local orig_run_request = require("poste-http.http.run").run_request
    local orig_clear = state.clear_request_scoped
    local orig_window = vim.api.nvim_get_current_win()
    local scratch
    local result

    vim.cmd.vsplit = function() end
    state.clear_request_scoped = function()
      orig_clear()
      scratch = vim.api.nvim_create_buf(false, true)
      vim.api.nvim_win_set_buf(vim.api.nvim_get_current_win(), scratch)
    end
    require("poste-http.http.run").run_request = function()
      state.clear_request_scoped()
      state.set_response(response)
      state.finish_run()
    end

    actions.execute_http("GET /x", {}, function(err, note)
      result = { err = err, note = note }
    end)
    assert.is_function(poll.callback)
    poll.callback()
    vim.wait(100, function() return result ~= nil end)

    restore_timer()
    vim.cmd.vsplit = orig_vsplit
    state.clear_request_scoped = orig_clear
    require("poste-http.http.run").run_request = orig_run_request
    if vim.api.nvim_win_is_valid(orig_window) then
      pcall(vim.api.nvim_set_current_win, orig_window)
    end
    if scratch and vim.api.nvim_buf_is_valid(scratch) then
      vim.api.nvim_buf_delete(scratch, { force = true })
    end
    return result
  end

  it("accepts a successful gRPC status 0 as a completed run", function()
    local saved = state.last_response
    local result = execute_and_poll({
      protocol = "grpc", status = 0, status_text = "OK",
      url = "localhost:50051/pkg.Svc/Echo", body = '{"ok":true}',
      headers = {}, ok = true,
    })
    state.last_response = saved

    assert.truthy(result)
    assert.is_nil(result.err)
    assert.matches("✓ ran", result.note or "")
    assert.matches("0 OK", result.note or "")
  end)

  it("rejects a seeded last_response after a no-result run", function()
    local saved_last_response = state.last_response
    local uv = vim.uv or vim.loop
    local original_new_timer = uv.new_timer
    local original_vsplit = vim.cmd.vsplit
    local original_run_request = require("poste-http.http.run").run_request
    local original_clear_request_scoped = state.clear_request_scoped
    local original_finish_run = state.finish_run
    local original_window = vim.api.nvim_get_current_win()
    local poll_callback
    local schedule_original = vim.schedule_wrap
    local scratch
    local result

    vim.cmd.vsplit = function() end
    vim.schedule_wrap = function(fn) return fn end
    uv.new_timer = function()
      return {
        start = function(_, _, _, callback) poll_callback = callback end,
        stop = function() end,
        close = function() end,
        is_closing = function() return false end,
      }
    end
    require("poste-http.http.run").run_request = function()
      state.clear_request_scoped()
      state.finish_run()
    end
    state.clear_request_scoped = function()
      original_clear_request_scoped()
      scratch = vim.api.nvim_create_buf(false, true)
      vim.api.nvim_win_set_buf(vim.api.nvim_get_current_win(), scratch)
    end
    state.finish_run = function()
      original_finish_run()
    end
    state.last_response = { status = 200, url = "https://stale.invalid" }

    actions.execute_http("GET /x", {}, function(err, note)
      result = { err = err, note = note }
    end)
    assert.is_function(poll_callback)
    poll_callback()
    -- Direct writes to legacy state fields do not bump the generation; a
    -- seeded response from before run start must still be rejected.
    state.last_response = { status = 200, url = "https://stale.invalid" }
    vim.wait(100, function() return result ~= nil end)

    assert.truthy(result)

    uv.new_timer = original_new_timer
    vim.schedule_wrap = schedule_original
    vim.cmd.vsplit = original_vsplit
    state.finish_run = original_finish_run
    state.clear_request_scoped = original_clear_request_scoped
    require("poste-http.http.run").run_request = original_run_request
    if vim.api.nvim_win_is_valid(original_window) then
      pcall(vim.api.nvim_set_current_win, original_window)
    end
    if vim.api.nvim_buf_is_valid(scratch) then
      vim.api.nvim_buf_delete(scratch, { force = true })
    end
    state.last_response = saved_last_response

    assert.matches("no fresh result", result.err or "")
  end)
end)

describe("ai.actions.append_header", function()
  -- Stub package.loaded["poste-ai.state"] so the origin check is
  -- deterministic with or without poste-ai on the runtimepath.
  local buf

  local function stub_origin(filetype)
    buf = vim.api.nvim_create_buf(false, true)
    vim.bo[buf].filetype = filetype
    package.loaded["poste-ai.state"] = { origin_buf = buf }
  end

  after_each(function()
    if buf and vim.api.nvim_buf_is_valid(buf) then
      vim.api.nvim_buf_delete(buf, { force = true })
    end
    buf = nil
    package.loaded["poste-ai.state"] = nil
  end)

  it("emits a ### title separator for a .http origin", function()
    stub_origin("poste_http")
    local header = actions.append_header(nil, "GET /users\nAuthorization: Bearer {{t}}")
    assert.same({ "### GET /users" }, header)
  end)

  it("is suppressed when the block has its own ### header", function()
    stub_origin("poste_http")
    assert.is_nil(actions.append_header(nil, "### Mine\nGET /x"))
  end)

  it("returns nil for non-.http origins", function()
    stub_origin("python")
    assert.is_nil(actions.append_header(nil, "GET /x"))
  end)

  it("returns nil when the origin buffer is gone", function()
    stub_origin("poste_http")
    vim.api.nvim_buf_delete(buf, { force = true })
    assert.is_nil(actions.append_header(nil, "GET /x"))
  end)
end)

describe("ai.actions.resolve_target_dir", function()
  it("prefers the mention file over scope and cwd", function()
    local refs = { { type = "context", context = "http", data = { file = "/a/b/api.http" } } }
    assert.equals("/a/b", actions.resolve_target_dir(refs, { file = "/c/d/other.http" }))
  end)

  it("falls back to the scope file, then cwd", function()
    assert.equals("/c/d", actions.resolve_target_dir(nil, { file = "/c/d/other.http" }))
    assert.equals(vim.fn.getcwd(), actions.resolve_target_dir(nil, nil))
  end)

  it("ignores refs from other contexts", function()
    local refs = { { type = "context", context = "db", data = { file = "/x/y.http" } } }
    assert.equals(vim.fn.getcwd(), actions.resolve_target_dir(refs, nil))
  end)
end)
