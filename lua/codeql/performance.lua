-- Where the time of a query run went, from its evaluator log.
--
-- `codeql generate log-summary --format=predicates` turns the evaluator log
-- of a run into one event per evaluated predicate.  The computed ones have
-- the milliseconds they took, the tuples they produced and their relational
-- algebra.

local util = require "codeql.util"
local config = require "codeql.config"

local M = {}

-- returns the JSON objects concatenated in TEXT
function M.parse_events(text)
  local events = {}
  local depth, start, in_string, i = 0, nil, false, 1
  local len = #text
  while i <= len do
    local c = string.sub(text, i, i)
    if in_string then
      if c == "\\" then
        i = i + 1
      elseif c == '"' then
        in_string = false
      end
    elseif c == '"' then
      in_string = true
    elseif c == "{" then
      if depth == 0 then
        start = i
      end
      depth = depth + 1
    elseif c == "}" then
      depth = depth - 1
      if depth == 0 and start then
        local ok, event =
          pcall(vim.json.decode, string.sub(text, start, i), { luanil = { object = true, array = true } })
        if ok then
          table.insert(events, event)
        end
        start = nil
      end
    end
    -- skip ahead to the next character that matters
    local next_i = string.find(text, in_string and '["\\]' or '[{}"]', i + 1)
    i = next_i or (len + 1)
  end
  return events
end

local strategies = {
  COMPUTE_SIMPLE = "simple",
  COMPUTE_RECURSIVE = "recursive",
  COMPUTED_EXTENSIONAL = "extensional",
  EXTENSIONAL = "extensional",
  CACHE_HIT = "cache hit",
  SENTINEL_EMPTY = "empty",
}

function M.strategy(event)
  return strategies[event.evaluationStrategy] or string.lower(event.evaluationStrategy or "?")
end

function M.iterations(event)
  return math.max(1, #(event.deltaSizes or {}))
end

-- returns the computed events, the slowest first
function M.computed(events)
  local computed = vim.tbl_filter(function(event)
    return event.predicateName and event.millis
  end, events)
  table.sort(computed, function(a, b)
    return a.millis > b.millis
  end)
  return computed
end

-- returns the total time and tuples of each computed predicate of EVENTS
function M.by_predicate(events)
  local totals = {}
  for _, event in ipairs(events) do
    if event.predicateName and event.millis then
      local total = totals[event.predicateName] or { millis = 0, tuples = 0 }
      total.millis = total.millis + event.millis
      total.tuples = total.tuples + (event.resultSize or 0)
      totals[event.predicateName] = total
    end
  end
  return totals
end

-- returns the rows comparing the predicates of the events FROM and TO,
-- the largest difference in time first
function M.compare_rows(from, to)
  local a, b = M.by_predicate(from), M.by_predicate(to)
  local rows = {}
  for name, _ in pairs(vim.tbl_extend("force", {}, a, b)) do
    local x = a[name] or { millis = 0, tuples = 0 }
    local y = b[name] or { millis = 0, tuples = 0 }
    table.insert(rows, {
      name = name,
      from = a[name] and x.millis,
      to = b[name] and y.millis,
      delta = y.millis - x.millis,
      tuples_delta = y.tuples - x.tuples,
    })
  end
  table.sort(rows, function(r1, r2)
    if math.abs(r1.delta) ~= math.abs(r2.delta) then
      return math.abs(r1.delta) > math.abs(r2.delta)
    end
    return r1.name < r2.name
  end)
  return rows
end

-- calls CB with the summary events of the evaluator log of a history ENTRY
local function summary_events(entry, cb)
  if not entry.log_path or not util.is_file(entry.log_path) then
    util.err_message "This query run has no evaluator log, see the `evaluator_log` option"
    return
  end
  local summary = entry.log_path .. ".summary.jsonl"
  local function read()
    local f = io.open(summary, "r")
    if not f then
      util.err_message("Cannot read " .. summary)
      return
    end
    local text = f:read "*a"
    f:close()
    cb(M.parse_events(text))
  end
  if util.is_file(summary) then
    read()
    return
  end
  require("codeql.cliserver").runAsync({
    "generate",
    "log-summary",
    "--format=predicates",
    "--minify-output",
    "--",
    entry.log_path,
    summary,
  }, function(_, err)
    if err then
      util.err_message("Could not summarize the evaluator log: " .. err)
      return
    end
    read()
  end)
end

M.summary_events = summary_events

-- returns FILE, LINE and COLUMN of a "file:line,col-line,col" position
function M.parse_position(position)
  if type(position) ~= "string" then
    return
  end
  local file, line, col = string.match(position, "^(.*):(%d+),(%d+)%-%d+,%d+$")
  if file then
    return file, tonumber(line), tonumber(col)
  end
end

local function pad(text, width, right)
  text = tostring(text)
  local fill = string.rep(" ", math.max(0, width - vim.api.nvim_strwidth(text)))
  return right and (fill .. text) or (text .. fill)
end

local function show(name, lines, rows, header_lines)
  local bufnr = vim.fn.bufnr(name)
  if bufnr == -1 then
    bufnr = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_name(bufnr, name)
  end
  vim.bo[bufnr].modifiable = true
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
  vim.bo[bufnr].modifiable = false
  vim.bo[bufnr].buftype = "nofile"
  vim.bo[bufnr].bufhidden = "hide"
  vim.bo[bufnr].swapfile = false
  vim.bo[bufnr].filetype = "codeql_performance"
  M.rows = M.rows or {}
  M.rows[bufnr] = { rows = rows, header = header_lines }

  local win = vim.fn.bufwinid(bufnr)
  if win == -1 then
    vim.cmd "botright split"
    vim.api.nvim_win_set_buf(0, bufnr)
  else
    vim.api.nvim_set_current_win(win)
  end
  vim.wo.wrap = false
  vim.api.nvim_win_set_cursor(0, { math.min(header_lines + 1, #lines), 0 })
  vim.api.nvim_buf_add_highlight(bufnr, -1, "Title", 0, 0, -1)
  if header_lines > 1 then
    vim.api.nvim_buf_add_highlight(bufnr, -1, "Comment", header_lines - 1, 0, -1)
  end

  local function row_at_cursor()
    local data = M.rows[bufnr]
    local line = vim.api.nvim_win_get_cursor(0)[1]
    return data and data.rows[line - data.header]
  end
  vim.keymap.set("n", "<CR>", function()
    local row = row_at_cursor()
    local event = row and row.event
    local file, line, col = M.parse_position(event and event.position)
    if not file then
      util.err_message "No source position for this predicate"
      return
    end
    -- in another window, keeping the table
    local win = util.other_window(bufnr)
    if win then
      vim.api.nvim_set_current_win(win)
    else
      vim.cmd "aboveleft split"
    end
    vim.cmd("edit " .. vim.fn.fnameescape(file))
    pcall(vim.api.nvim_win_set_cursor, 0, { line, math.max(col - 1, 0) })
  end, { buffer = bufnr, desc = "Go to the predicate" })
  vim.keymap.set("n", "r", function()
    local row = row_at_cursor()
    if row then
      M.show_ra(row.name)
    end
  end, { buffer = bufnr, desc = "Show the relational algebra of the predicate" })
  vim.keymap.set("n", "q", "<cmd>close<CR>", { buffer = bufnr, desc = "Close" })
end

-- the events of the last summary, for showing relational algebra
M.events = {}

-- shows where the time of a query run from the history went
function M.summary(entry)
  if not entry then
    require("codeql.history").select("Performance of", function(e)
      return e.log_path ~= nil
    end, M.summary)
    return
  end
  summary_events(entry, function(events)
    M.events = events
    local computed = M.computed(events)
    local max = config.values.performance and config.values.performance.max_predicates or 300
    local total = 0
    for _, event in ipairs(computed) do
      total = total + event.millis
    end
    local lines = {
      string.format(
        "Performance of %s: %d predicates computed in %d ms (<CR> go to predicate, r show RA, q close)",
        vim.fn.fnamemodify(entry.query, ":t"),
        #computed,
        total
      ),
      string.format(
        "%s  %s  %s  %-11s  %s",
        pad("Time (ms)", 10, true),
        pad("Tuples", 12, true),
        pad("Iterations", 10, true),
        "Strategy",
        "Predicate"
      ),
    }
    local rows = {}
    for i, event in ipairs(computed) do
      if i > max then
        break
      end
      table.insert(
        lines,
        string.format(
          "%s  %s  %s  %-11s  %s",
          pad(event.millis, 10, true),
          pad(event.resultSize or "?", 12, true),
          pad(M.iterations(event), 10, true),
          M.strategy(event),
          event.predicateName
        )
      )
      table.insert(rows, { name = event.predicateName, event = event })
    end
    if #computed > max then
      table.insert(lines, string.format("... %d more predicates", #computed - max))
    end
    show("codeql://performance", lines, rows, 2)
  end)
end

-- compares where the time of two query runs from the history went
function M.compare()
  local history = require "codeql.history"
  local function has_log(e)
    return e.log_path ~= nil
  end
  history.select("Compare the performance of", has_log, function(from)
    history.select("With the performance of", function(e)
      return has_log(e) and e ~= from
    end, function(to)
      summary_events(from, function(from_events)
        summary_events(to, function(to_events)
          M.events = vim.list_extend(vim.list_extend({}, from_events), to_events)
          local rows = M.compare_rows(from_events, to_events)
          local function total(events)
            local sum = 0
            for _, event in ipairs(events) do
              sum = sum + (event.millis or 0)
            end
            return sum
          end
          local lines = {
            string.format(
              "Performance of %s (%s, %d ms) -> %s (%s, %d ms)",
              vim.fn.fnamemodify(from.query, ":t"),
              from.time,
              total(from_events),
              vim.fn.fnamemodify(to.query, ":t"),
              to.time,
              total(to_events)
            ),
            string.format(
              "%s  %s  %s  %s  %s",
              pad("Before", 10, true),
              pad("After", 10, true),
              pad("Delta", 10, true),
              pad("Tuples Δ", 12, true),
              "Predicate"
            ),
          }
          local max = config.values.performance and config.values.performance.max_predicates or 300
          local shown = {}
          for i, row in ipairs(rows) do
            if i > max then
              break
            end
            table.insert(
              lines,
              string.format(
                "%s  %s  %s  %s  %s",
                pad(row.from or "-", 10, true),
                pad(row.to or "-", 10, true),
                pad(string.format("%+d", row.delta), 10, true),
                pad(string.format("%+d", row.tuples_delta), 12, true),
                row.name
              )
            )
            table.insert(shown, row)
          end
          show("codeql://performance-compare", lines, shown, 2)
        end)
      end)
    end)
  end)
end

-- shows the relational algebra of the predicate NAME in the last summary
function M.show_ra(name)
  local lines = {}
  for _, event in ipairs(M.events) do
    if event.predicateName == name and event.ra then
      local deltas = event.deltaSizes
      table.insert(lines, name)
      table.insert(
        lines,
        string.format(
          "  %s, %s ms, %s tuples%s",
          M.strategy(event),
          event.millis or "?",
          event.resultSize or "?",
          deltas and #deltas > 0 and string.format(", %d iterations with deltas %s", #deltas, table.concat(deltas, " "))
            or ""
        )
      )
      local pipelines = vim.tbl_keys(event.ra)
      table.sort(pipelines)
      for _, pipeline in ipairs(pipelines) do
        local counts
        for _, run in ipairs(event.pipelineRuns or {}) do
          if run.raReference == pipeline and run.counts then
            counts = run.counts
          end
        end
        table.insert(lines, "")
        table.insert(
          lines,
          string.format(
            "  pipeline %s%s:",
            pipeline,
            counts and (" (tuple counts per step: " .. table.concat(counts, " ") .. ")") or ""
          )
        )
        for _, line in ipairs(event.ra[pipeline]) do
          table.insert(lines, line)
        end
      end
      table.insert(lines, "")
    end
  end
  if #lines == 0 then
    util.err_message("No relational algebra for " .. name)
    return
  end
  local bufnr = vim.fn.bufnr "codeql://performance-ra"
  if bufnr == -1 then
    bufnr = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_name(bufnr, "codeql://performance-ra")
  end
  vim.bo[bufnr].modifiable = true
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
  vim.bo[bufnr].modifiable = false
  vim.bo[bufnr].buftype = "nofile"
  vim.bo[bufnr].bufhidden = "hide"
  vim.bo[bufnr].swapfile = false
  local win = vim.fn.bufwinid(bufnr)
  if win == -1 then
    vim.cmd "vsplit"
    vim.api.nvim_win_set_buf(0, bufnr)
  else
    vim.api.nvim_set_current_win(win)
  end
  vim.api.nvim_win_set_cursor(0, { 1, 0 })
  vim.keymap.set("n", "q", "<cmd>close<CR>", { buffer = bufnr, desc = "Close" })
end

return M
