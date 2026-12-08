local state = require("poste-http.state")
local _ = require("poste-http.indicators")
local M = {}

local fileref_ns = vim.api.nvim_create_namespace("poste_fileref")

function M.setup_buffer_keymaps(buf)
  -- 0 = current-buffer sentinel (plugin/poste.lua passes it from BufRead).
  -- Resolve now: closures below pass `buf` to nvim_buf_*/sign_* APIs that
  -- reject 0 (sign_unplace(buffer=0) raises E158).
  if buf == 0 then buf = vim.api.nvim_get_current_buf() end
  local nav_ok = pcall(require, "poste-http.http.nav")
  local run_ok, run = pcall(require, "poste-http.http.run")

  local specs = {
    { action = "quickfix_next", default = "]q", handler = function() vim.cmd("cnext") end },
    { action = "quickfix_prev", default = "[q", handler = function() vim.cmd("cprev") end },
    { action = "paste_curl", default = "<leader>rp", handler = function()
      require("poste-http.http.curl").paste_curl("+")
    end },
    { action = "copy_as_curl", default = "<leader>rc", handler = function()
      require("poste-http.http.copy").copy_to_clipboard("+")
    end },
    { action = "toggle_outline", default = "gs", handler = function()
      require("poste-http.http.symbols").show_symbols()
    end },
    { action = "pick_env", default = "<leader>vv", handler = function()
      require("poste-http.http.env").pick_env()
    end },
    { action = "show_history", default = "<leader>l", handler = function()
      require("poste-http.http.history").show()
    end },
    { action = "help", default = "g?", handler = function() require("poste-http.help").open() end },
    { action = "ask_ai", default = "ga", opts = { modes = { "n", "x" } }, handler = function()
      require("poste-http.ai").ask_request()
    end },
  }

  if run_ok and run.run_request then
    table.insert(specs, 1, {
      action = "run_hsplit", default = "<M-CR>", handler = function()
        state._split_override = "horizontal"
        run.run_request()  -- every exit clears it via state.finish_run()
      end,
    })
    table.insert(specs, 1, { action = "run", default = "<CR>", handler = function()
      run.run_request()
    end })
  end

  -- Insert-mode <Tab> expands the > / < script-block snippet (buffer-local:
  -- the plugin-wide insert-mode map used to shadow the user's own <Tab>).
  table.insert(specs, {
    action = "script_snippet_expand", default = "<Tab>",
    opts = { modes = "i", expr = true },
    handler = function()
      if require("poste-http.http.script_snippet").expand() then
        return ""
      end
      return "<Tab>"
    end,
  })

  if nav_ok then
    local nav_specs = {
      { action = "jump_next", default = "]]", handler = function()
        require("poste-http.http.nav").jump_next()
      end },
      { action = "jump_prev", default = "[[", handler = function()
        require("poste-http.http.nav").jump_prev()
      end },
      { action = "goto_definition", default = "gd", handler = function()
        require("poste-http.http.nav").goto_definition()
      end },
      { action = "goto_references", default = "grr", handler = function()
        require("poste-http.http.nav").goto_references()
      end },
      { action = "show_var_value", default = "K", handler = function()
        require("poste-http.http.nav").show_var_value()
      end },
      { action = "show_variable_inspector", default = "gi", handler = function()
        require("poste-http.http.variable_inspector").show_inspector()
      end },
    }
    for i = #nav_specs, 1, -1 do
      table.insert(specs, 1, nav_specs[i])
    end
  end

  -- Text objects (visual mode): vaR / viB … over the tree nodes.
  -- buffer-local <Plug> aliases ride along for explicit mappings. Not
  -- mapped in operator-pending mode: an operator consumes exactly one
  -- motion and these ranges are a two-motion walk (see textobj.lua).
  local textobj_ok, textobj = pcall(require, "poste-http.http.textobj")
  if textobj_ok then
    local plug = {
      { plug = "<Plug>(PosteHttpSelectBlock)", handler = function() textobj.select_request_block() end },
      { plug = "<Plug>(PosteHttpSelectHeaders)", handler = function() textobj.select_headers() end },
      { plug = "<Plug>(PosteHttpSelectBody)", handler = function() textobj.select_body() end },
      { plug = "<Plug>(PosteHttpSelectScript)", handler = function() textobj.select_script() end },
    }
    for _, entry in ipairs(plug) do
      pcall(vim.keymap.set, "x", entry.plug, entry.handler,
        { buffer = buf, noremap = true, silent = true, desc = "poste-http text object" })
    end
    local textobj_specs = {
      { action = "textobj_block", default = "aR", handler = function() textobj.select_request_block() end },
      { action = "textobj_headers", default = "iH", handler = function() textobj.select_headers() end },
      { action = "textobj_body", default = "iB", handler = function() textobj.select_body() end },
      { action = "textobj_script", default = "iS", handler = function() textobj.select_script() end },
    }
    for _, spec in ipairs(textobj_specs) do
      spec.opts = { modes = "x" }
      table.insert(specs, 1, spec)
    end
  end

  require("poste-http.ui.keymaps").register_all(buf, "http_source", specs)

  local group = vim.api.nvim_create_augroup("PosteClearIndicators_" .. buf, { clear = true })
  vim.api.nvim_create_autocmd("TextChanged", {
    group = group, buffer = buf,
    callback = function()
      -- clear signs + spinner timers too (the namespace wipe alone left
      -- stale timer bookkeeping behind)
      require("poste-http.indicators").clear_all(buf)
    end,
  })
  -- BufWipeout, not BufDelete (see indicators.lua's note): nvim_buf_delete
  -- on an unloaded scratch buffer fires only BufWipeout.
  vim.api.nvim_create_autocmd("BufWipeout", {
    group = group, buffer = buf,
    callback = function()
      pcall(vim.api.nvim_del_augroup_by_name, "PosteClearIndicators_" .. buf)
    end,
  })

  local function refresh_fileref_marks()
    if not vim.api.nvim_buf_is_valid(buf) then return end
    vim.api.nvim_buf_clear_namespace(buf, fileref_ns, 0, -1)
    local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    for i, line in ipairs(lines) do
      if line:match("^%s*[<>]%s+%S") and not line:find("{%", 1, true) then
        local path_start = line:match("^%s*[<>]%s+()")
        if path_start then
          vim.api.nvim_buf_set_extmark(buf, fileref_ns, i - 1, path_start - 1, {
            end_col = #line, hl_group = "PosteFileRef",
          })
        end
      end
    end
  end
  refresh_fileref_marks()
  local frg = vim.api.nvim_create_augroup("PosteFileref_" .. buf, { clear = true })
  local fileref_debounce
  vim.api.nvim_create_autocmd("TextChanged", {
    group = frg, buffer = buf,
    callback = function()
      if fileref_debounce then fileref_debounce:stop() end
      fileref_debounce = vim.defer_fn(refresh_fileref_marks, require("poste-http.constants").SYNTAX_REFRESH_DEBOUNCE_MS)
    end,
  })
  -- BufWipeout, not BufDelete (see indicators.lua's note).
  vim.api.nvim_create_autocmd("BufWipeout", {
    group = frg, buffer = buf,
    callback = function()
      pcall(vim.api.nvim_del_augroup_by_name, "PosteFileref_" .. buf)
    end,
  })
end

--- Attach the boundary-indicator autocmds for an .http/.rest buffer:
--- CursorMoved refreshes the request-block highlight, BufWipeout removes the
--- per-buffer augroup. Extracted from plugin/poste.lua, which needed the
--- same pair for both its BufRead hook and its already-loaded-buffers loop.
function M.attach_boundary(buf)
  if buf == 0 then buf = vim.api.nvim_get_current_buf() end
  local bg = vim.api.nvim_create_augroup("PosteHttpBoundary_" .. buf, { clear = true })
  vim.api.nvim_create_autocmd("CursorMoved", {
    group = bg, buffer = buf,
    callback = function()
      require("poste-http.http.boundary_indicator").refresh(buf, vim.fn.line("."))
    end,
  })
  -- BufWipeout, not BufDelete (see indicators.lua's note). The docstring
  -- above still names the event family, not the literal autocmd event.
  vim.api.nvim_create_autocmd("BufWipeout", {
    group = bg, buffer = buf,
    callback = function()
      pcall(vim.api.nvim_del_augroup_by_name, "PosteHttpBoundary_" .. buf)
    end,
  })
end

return M
