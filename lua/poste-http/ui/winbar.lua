--- Winbar rendering shared by the response window, history detail, and the
--- request buffer's env bar.
---
--- All winbar string assembly lives here: only this module may build
--- %#highlight#/%= winbar strings (docs/dev/agent-guardrails.md §1).

local state = require("poste-http.state") -- keymap display names for the env bar
local text = require("poste-http.ui.text")

local M = {}

--- Tab id → label stem and the response keymap action that reveals it.
--- Both the live response panel and the history detail panel render the same
--- tab row; keeping the names/actions here prevents the two lists drifting
--- (history used to hand-build labels and showed "Body []" when unmapped).
local TAB_META = {
  body        = { name = "Body",    action = "view_body" },
  request     = { name = "Rqst",    action = "view_request" },
  verbose     = { name = "Verb",    action = "view_verbose" },
  assertions  = { name = "Asserts", action = "view_assertions" },
  messages    = { name = "Msgs",    action = "view_messages" },
  script_logs = { name = "Script",  action = "view_script_logs" },
  errors      = { name = "Error",   action = "view_errors" },
}

--- Label for one response tab, e.g. "Body [B]" or "Verb [Tab]". A disabled
--- key (`false`) drops the bracket instead of rendering "Body []".
--- @param tab_id string
--- @param suffix string|nil  appended after the key hint (e.g. " | jq: .a")
--- @return string
function M.tab_label(tab_id, suffix)
  local meta = TAB_META[tab_id]
  if not meta then return tab_id end
  local key = state.format_keymap("http_response", meta.action)
  local label = key ~= "" and (meta.name .. " [" .. key .. "]") or meta.name
  if suffix then label = label .. suffix end
  return label
end

--- Escape dynamic text for a winbar string (request names, jq queries,
--- env names): a literal "%" would otherwise be read as a statusline flag
--- ("50%" mangles the rest of the bar, "%*" ends highlight runs early).
function M.escape(s)
  -- Labels can come from persisted history names. Keep the winbar a single
  -- physical row (control characters, including newlines, become spaces)
  -- before escaping statusline flags.
  local one_line = text.strip_nul(tostring(s or "")):gsub("%c", " ")
  return (one_line:gsub("%%", "%%%%"))
end

--- Render the request-buffer env bar: env name on the left, help hint on
--- the right. Moved here from http/env.lua so the exact shape is defined
--- once — env.sync_winbar compares against this string to decide whether a
--- window's current winbar is ours and should be restored.
--- @param env_name string
--- @return string
function M.http_env(env_name)
  local left = string.format(" Env: %s ", M.escape(env_name))
  -- The help key is user-configurable (http_source.help); the old literal
  -- "g?" went stale the moment someone remapped it. An unbound key drops
  -- the hint segment instead of promising a key that does nothing.
  local help_key = state.format_keymap("http_source", "help")
  local right = help_key ~= "" and (" " .. help_key .. " help ") or ""
  return "%#PosteMeta#" .. left .. "%=" .. "%#PosteMetaDim#" .. right
end

--- Render tab descriptors into a winbar string.
--- @param tabs table[]  array of { id = string, label = string }
--- @param active_id string|nil  id of the highlighted tab
--- @return string
function M.render_tabs(tabs, active_id)
  local parts = {}
  for _, tab in ipairs(tabs or {}) do
    -- labels carry user data (jq queries, request names) — escape here so
    -- every caller is covered by one choke point
    local label = M.escape(tab.label)
    if tab.id == active_id then
      parts[#parts + 1] = "%#TabLineSel# " .. label .. " %*"
    else
      parts[#parts + 1] = "%#TabLine# " .. label .. " %*"
    end
  end
  return table.concat(parts)
end

--- Right-aligned hint appended to the response-panel winbar while an
--- interactive WebSocket session is live: without it the `s`/`c` keys are
--- discoverable only through the help. keys = preassembled "key action"
--- strings, already keymap-resolved; empty/nil → "" (no hint segment).
--- @param keys string[]|nil
--- @return string
function M.live_session_hint(keys)
  if not keys or #keys == 0 then return "" end
  return "%=%*%#PosteMetaDim#ws " .. M.escape(table.concat(keys, " · ")) .. " "
end

--- Id of the tab after stepping direction (-1/+1) from current_id, wrapping
--- around the ends. Unknown ids start from the first tab.
--- @param tabs table[]  array of { id = string }
--- @param current_id string|nil
--- @param direction number|nil  default 1
--- @return string|nil  next tab id, or nil when there are no tabs
function M.cycle(tabs, current_id, direction)
  if not tabs or #tabs == 0 then return nil end
  local idx = 1
  for i, tab in ipairs(tabs) do
    if tab.id == current_id then idx = i end
  end
  local next_idx = ((idx - 1 + (direction or 1)) % #tabs) + 1
  return tabs[next_idx].id
end

return M
