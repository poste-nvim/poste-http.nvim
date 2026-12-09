-- Tests for the winbar tab-row builder (poste-http.ui.winbar).
--
-- Replaces the duplicated TabLineSel/TabLine concatenation in
-- http/buffer.lua (response window) and http/history.lua (detail window).

local winbar = require("poste-http.ui.winbar")
local env_mod = require("poste-http.http.env")
local state = require("poste-http.state")

describe("poste-http.ui.winbar", function()
  local tabs = {
    { id = "body", label = "Body [B]" },
    { id = "verbose", label = "Verb [E]" },
    { id = "asserts", label = "Asserts [A]" },
  }

  it("marks the active tab with TabLineSel and others with TabLine", function()
    local out = winbar.render_tabs(tabs, "verbose")
    assert.equals("%#TabLine# Body [B] %*%#TabLineSel# Verb [E] %*%#TabLine# Asserts [A] %*", out)
  end)

  it("treats a nil active id as none-selected", function()
    local out = winbar.render_tabs(tabs, nil)
    assert.is_nil(out:find("TabLineSel", 1, true))
    assert.equals(3, select(2, out:gsub("%%#TabLine#", "")))
  end)

  it("returns an empty string for no tabs", function()
    assert.equals("", winbar.render_tabs({}, "body"))
    assert.equals("", winbar.render_tabs(nil, "body"))
  end)

  it("escapes % in dynamic labels (jq queries, request names)", function()
    -- A literal % in a label is a statusline flag: "50%" mangles the bar,
    -- "%*" ends the highlight run early (same bug poste-mq fixed in its
    -- winbars on 2026-09-17).
    local out = winbar.render_tabs({ { id = "body", label = "jq: .p | 100%" } }, "body")
    assert.equals("%#TabLineSel# jq: .p | 100%% %*", out)
  end)

  describe("tab_label", function()
    local orig = state.config.keymaps.http_response
    after_each(function()
      state.config.keymaps.http_response = orig
    end)

    it("renders the name and bound key", function()
      state.config.keymaps.http_response = vim.tbl_deep_extend(
        "force", vim.deepcopy(orig), { view_body = "B", view_verbose = "<Tab>" })
      assert.equals("Body [B]", winbar.tab_label("body"))
      assert.equals("Verb [Tab]", winbar.tab_label("verbose"))
    end)

    it("drops the bracket for a disabled key", function()
      state.config.keymaps.http_response = vim.tbl_deep_extend(
        "force", vim.deepcopy(orig), { view_body = false })
      assert.equals("Body", winbar.tab_label("body"))
    end)

    it("appends a suffix after the key hint", function()
      state.config.keymaps.http_response = vim.tbl_deep_extend(
        "force", vim.deepcopy(orig), { view_body = "B" })
      assert.equals("Body [B] | jq: .a", winbar.tab_label("body", " | jq: .a"))
    end)
  end)

  describe("escape", function()
    it("doubles % signs and passes plain text through", function()
      -- Lua literals need no % escaping: "a%b" is the 3-char string with
      -- one %, doubled to a%%b (two %) for statusline use.
      assert.equals("a%%b", winbar.escape("a%b"))
      assert.equals("plain", winbar.escape("plain"))
      assert.equals("", winbar.escape(nil))
    end)

    it("strips NUL bytes before the string reaches vim.fn", function()
      -- A NUL becomes a Vim Blob in string functions (E976); winbar text
      -- comes from user data (request names, jq queries, env names).
      assert.equals("ab", winbar.escape("a\0b"))
      assert.equals("ab", winbar.escape("a\0\0b"))
    end)

    it("keeps dynamic labels on one line", function()
      assert.equals("a b", winbar.escape("a\nb"))
    end)
  end)

  describe("cycle", function()
    it("advances forward and wraps", function()
      assert.equals("verbose", winbar.cycle(tabs, "body", 1))
      assert.equals("asserts", winbar.cycle(tabs, "verbose", 1))
      assert.equals("body", winbar.cycle(tabs, "asserts", 1))
    end)

    it("steps backward and wraps", function()
      assert.equals("body", winbar.cycle(tabs, "verbose", -1))
      assert.equals("asserts", winbar.cycle(tabs, "body", -1))
    end)

    it("defaults direction to forward and tolerates unknown ids", function()
      assert.equals("verbose", winbar.cycle(tabs, "unknown", nil))
    end)

    it("returns nil for empty tab lists", function()
      assert.is_nil(winbar.cycle({}, "body", 1))
      assert.is_nil(winbar.cycle(nil, "body", 1))
    end)
  end)

  describe("http_env", function()
    it("renders the env name on the left and the help hint on the right", function()
      assert.equals("%#PosteMeta# Env: dev %=%#PosteMetaDim# g? help ",
        winbar.http_env("dev"))
    end)

    it("matches what http/env.lua builds byte for byte", function()
      -- The builder moved here from http/env.lua (REVIEW-2026-09-06: winbar
      -- strings belong in ui/winbar); the shape is load-bearing for
      -- env.sync_winbar's clear-if-ours comparison.
      assert.equals(winbar.http_env(require("poste-http.state").current_env),
        env_mod.build_http_winbar())
    end)
  end)

  describe("live_session_hint", function()
    it("renders the send/close keys right-aligned and dimmed", function()
      local out = winbar.live_session_hint({ "s send", "c close" })
      assert.equals("%=%*%#PosteMetaDim#ws s send · c close ", out)
    end)

    it("escapes % in resolved keymaps", function()
      -- A keymap of "50%" would otherwise read as a statusline flag.
      local out = winbar.live_session_hint({ "50% send" })
      assert.is_truthy(out:find("50%%%% send", 1, false))
    end)

    it("renders nothing without keys (action disabled in config)", function()
      assert.equals("", winbar.live_session_hint({}))
      assert.equals("", winbar.live_session_hint(nil))
    end)
  end)
end)
