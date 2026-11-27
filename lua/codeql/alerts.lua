-- Navigating the alerts of the results panel.
--
-- An alert is a raw result row or a problem, and its locations are its
-- primary location followed by the other locations of its active path or
-- row.  Moving between alerts follows the order of the panel, and moving
-- between the locations of an alert wraps around.

local util = require "codeql.util"

local M = {}

-- the alert visited last: { panel = bufnr, alert = issue, location = index }
M.current = nil

local function location_key(node)
  local url = node.url or {}
  return table.concat(
    { node.filename or "", url.startLine or "", url.startColumn or "", url.endLine or "", url.endColumn or "" },
    ":"
  )
end

-- returns the visitable locations of ISSUE, its primary location first
function M.locations(issue)
  local locations, seen = {}, {}
  local function add(node)
    if node and node.visitable and node.url then
      local key = location_key(node)
      if not seen[key] then
        seen[key] = true
        table.insert(locations, node)
      end
    end
  end
  add(issue.node)
  for _, node in ipairs(issue.paths[issue.active_path or 1] or {}) do
    add(node)
  end
  return locations
end

local function alert_text(issue)
  local path = issue.paths[issue.active_path or 1] or {}
  local last = path[#path]
  local text = last and last.mark == "≔" and last.label or (issue.node and issue.node.label) or ""
  return (string.gsub(tostring(text), "%s*\n%s*", " "))
end

-- remembers that NODE of ISSUE in the panel BUFNR was visited
function M.note_visit(bufnr, issue, node)
  local index = 1
  for i, location in ipairs(M.locations(issue)) do
    if location == node or location_key(location) == location_key(node) then
      index = i
      break
    end
  end
  M.current = { panel = bufnr, alert = issue, location = index }
end

local function panel_alerts()
  local panel = require "codeql.panel"
  local bufnr = panel.get_panel_bufnr()
  if not bufnr then
    util.err_message "No CodeQL results"
    return
  end
  return bufnr, panel.get_issues(bufnr)
end

-- echoes TEXT, cut short to fit the command line rather than wait for a key
local function echo(text)
  -- after a prompt such as the inputlist() of vim.ui.select, the message
  -- would otherwise scroll past it and wait for a key all the same
  vim.cmd "redraw"
  local space = vim.v.echospace
  local shown = text
  local chars = math.min(vim.fn.strchars(text), space)
  while vim.api.nvim_strwidth(shown) > space and chars > 0 do
    chars = chars - 1
    shown = vim.fn.strcharpart(text, 0, chars) .. "…"
  end
  vim.api.nvim_echo({ { shown } }, false, {})
end

local function visit(bufnr, alerts, index, location)
  local panel = require "codeql.panel"
  local issue = alerts[index]
  local locations = M.locations(issue)
  M.current = { panel = bufnr, alert = issue, location = location }
  panel.focus_issue(bufnr, issue)
  local node = locations[location]
  local text = alert_text(issue)
  if node then
    panel.jump_to_node(node, { target_winid = panel.get_main_window() })
  end
  local where = #locations > 1 and string.format(", location %d/%d", node and location or 0, #locations) or ""
  echo(string.format("Alert %d/%d%s: %s", index, #alerts, where, text))
end

local function current_index(bufnr, alerts)
  if M.current and M.current.panel == bufnr then
    for i, issue in ipairs(alerts) do
      if issue == M.current.alert then
        return i
      end
    end
  end
  -- otherwise start from the alert under the cursor of the panel
  if vim.api.nvim_get_current_buf() == bufnr then
    local issue = require("codeql.panel").get_current_issue(bufnr)
    for i, alert in ipairs(alerts) do
      if alert == issue then
        return i
      end
    end
  end
end

-- visits the alert DELTA alerts away from the current one
function M.goto_alert(delta)
  local bufnr, alerts = panel_alerts()
  if not bufnr then
    return
  end
  if #alerts == 0 then
    util.err_message "No alerts on this page"
    return
  end
  local index = current_index(bufnr, alerts)
  if not index then
    index = delta > 0 and 1 or #alerts
  else
    index = index + delta
  end
  if index < 1 or index > #alerts then
    util.err_message(
      string.format(
        "No %s alert on this page, see the %s page",
        delta > 0 and "next" or "previous",
        delta > 0 and "next" or "previous"
      )
    )
    return
  end
  visit(bufnr, alerts, index, 1)
end

-- visits the location DELTA locations away from the current one of the alert
function M.goto_location(delta)
  local bufnr, alerts = panel_alerts()
  if not bufnr then
    return
  end
  local index = current_index(bufnr, alerts)
  if not index then
    M.goto_alert(delta)
    return
  end
  local locations = M.locations(alerts[index])
  if #locations == 0 then
    util.err_message "This alert has no locations"
    return
  end
  local location = M.current and M.current.alert == alerts[index] and M.current.location or 0
  location = ((location - 1 + delta) % #locations) + 1
  visit(bufnr, alerts, index, location)
end

function M.next_alert()
  M.goto_alert(1)
end

function M.prev_alert()
  M.goto_alert(-1)
end

function M.next_location()
  M.goto_location(1)
end

function M.prev_location()
  M.goto_location(-1)
end

-- returns a location candidate of the picker for each location on the page
function M.location_candidates(alerts)
  local candidates, seen = {}, {}
  for index, issue in ipairs(alerts) do
    local text = alert_text(issue)
    for location, node in ipairs(M.locations(issue)) do
      local url = node.url
      local position = (url.startLine or 0) > 0 and string.format(":%d:%d", url.startLine, url.startColumn or 0) or ""
      local label = string.gsub(tostring(node.label or ""), "%s*\n%s*", " ")
      local display = string.format("%s%s  %s", vim.fn.fnamemodify(node.filename, ":~:."), position, label)
      if label ~= text and text ~= "" then
        display = display .. "  (" .. text .. ")"
      end
      if not seen[display] then
        seen[display] = true
        table.insert(candidates, { display = display, alert = index, location = location, node = node })
      end
    end
  end
  return candidates
end

-- picks one of the locations of the current page of results and visits it
function M.pick_location()
  local bufnr, alerts = panel_alerts()
  if not bufnr then
    return
  end
  local candidates = M.location_candidates(alerts)
  if #candidates == 0 then
    util.err_message "No result locations on this page"
    return
  end
  vim.ui.select(candidates, {
    prompt = "Go to result location",
    kind = "codeql_location",
    format_item = function(item)
      return item.display
    end,
  }, function(choice)
    if choice then
      visit(bufnr, alerts, choice.alert, choice.location)
    end
  end)
end

-- copies the location of the alert visited last as FILE:LINE:COLUMN
function M.copy_location()
  local current = M.current
  local node = current and M.locations(current.alert)[current.location]
  if not node then
    util.err_message "No alert visited"
    return
  end
  local text = node.filename
  if node.url and (node.url.startLine or 0) > 0 then
    text = string.format("%s:%d:%d", text, node.url.startLine, node.url.startColumn or 0)
  end
  vim.fn.setreg("+", text)
  vim.fn.setreg('"', text)
  util.message("Copied " .. text)
end

return M
