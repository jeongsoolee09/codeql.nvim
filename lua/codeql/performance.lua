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

function M.milliseconds(ms)
  if ms < 1 then
    return "<1 ms"
  end
  return ms >= 1000 and string.format("%.1f s", ms / 1000) or string.format("%d ms", ms)
end

-- N in at most four characters, like "2.8k" or "13M"
function M.count(n)
  for _, unit in ipairs { { 1e9, "G" }, { 1e6, "M" }, { 1e3, "k" } } do
    if n >= unit[1] then
      local x = n / unit[1]
      return x < 9.95 and string.format("%.1f%s", x, unit[2]) or string.format("%d%s", math.floor(x + 0.5), unit[2])
    end
  end
  return tostring(n)
end

-- a blowup of B times, like "×2.5" or "×812"
function M.times(b)
  return b < 9.95 and string.format("×%.1f", b) or "×" .. M.count(math.floor(b + 0.5))
end

-- the blowup worth telling, that of VS Code's warnings of bad join orders
function M.threshold()
  return config.values.performance and config.values.performance.blowup or 50
end

-- the rows of each relation of EVENTS, by RA hash
function M.sizes(events)
  local sizes = {}
  for _, event in ipairs(events) do
    if event.raHash then
      sizes[event.raHash] = event.evaluationStrategy == "SENTINEL_EMPTY" and 0 or event.resultSize or 0
    end
  end
  return sizes
end

-- the rows of the largest relation EVENT reads, or of its own if larger, nil
-- if it reads none with rows: a step making many times as many tuples blows up
function M.scale(event, sizes)
  local input = 0
  for _, hash in pairs(event.dependencies or {}) do
    input = math.max(input, sizes[hash] or 0)
  end
  return input > 0 and math.max(input, event.resultSize or 0) or nil
end

-- the tuples of each step of each pipeline of EVENT, by its reference, over
-- the iterations of a recursive one; the counts skip the return lines, -1
-- being no count
function M.step_counts(event)
  local sums = {}
  for _, run in ipairs(event.pipelineRuns or {}) do
    local sum = sums[run.raReference] or {}
    for i, n in ipairs(run.counts or {}) do
      if n >= 0 then
        sum[i] = (sum[i] or 0) + n
      end
    end
    sums[run.raReference] = sum
  end
  return sums
end

-- the line of the I-th counted step of the pipeline REF of EVENT
local function step_line(event, ref, i)
  local n = 0
  for _, line in ipairs(event.ra and event.ra[ref] or {}) do
    if not vim.trim(line):match "^return" then
      n = n + 1
      if n == i then
        return line
      end
    end
  end
end

-- the name of a relation without the hashes a compile gives it, to tell it
-- in the runs of another compile of the query
function M.stable(name)
  return (name:gsub("#%x%x%x%x%x%x%x%x#", "#"):gsub("#%x%x%x%x%x%x%x%x$", ""))
end

-- the time and rows of each relation computed in EVENTS, with the step of
-- its pipelines making the most tuples, its peak, and how many times as many
-- tuples as it reads or makes that is, its blowup, after the join order
-- metric of VS Code
function M.blowups(events)
  local sizes = M.sizes(events)
  -- the relations read from the cache, by key
  local rows, by = { cached = {} }, {}
  for _, event in ipairs(events) do
    local name = event.predicateName
    if name and (event.evaluationStrategy == "CACHE_HIT" or event.evaluationStrategy == "CACHACA") then
      rows.cached[M.stable(name)] = true
    end
    if name and (event.millis or event.pipelineRuns) and event.evaluationStrategy ~= "SENTINEL_EMPTY" then
      local key = M.stable(name)
      local row = by[key]
      if not row then
        row = { name = name, key = key, event = event, millis = 0, rows = 0 }
        by[key] = row
        rows[#rows + 1] = row
      end
      row.millis = row.millis + (event.millis or 0)
      row.rows = row.rows + (event.resultSize or 0)
      local scale = M.scale(event, sizes)
      for ref, sum in pairs(M.step_counts(event)) do
        for i = 1, table.maxn(sum) do
          local n = sum[i]
          local blowup = n and scale and n / scale
          if n and ((blowup or -1) > (row.blowup or -1) or (blowup == row.blowup and n > (row.peak or -1))) then
            row.peak, row.blowup, row.event = n, blowup, event
            row.ref, row.step = ref, step_line(event, ref, i)
          end
        end
      end
    end
  end
  return rows
end

-- ROWS told the rows of the same relations in the run BEFORE, as `before`,
-- with the relations not evaluated since, as `gone`, and `cached` when read
-- from the cache
function M.against(rows, before)
  local old, seen = {}, {}
  for _, row in ipairs(before) do
    old[row.key] = row
  end
  for _, row in ipairs(rows) do
    row.before = old[row.key]
    seen[row.key] = true
  end
  for _, row in ipairs(before) do
    if not seen[row.key] then
      rows[#rows + 1] = {
        name = row.name,
        key = row.key,
        event = row.event,
        before = row,
        gone = true,
        cached = rows.cached and rows.cached[row.key] or nil,
      }
    end
  end
  return rows
end

local sorts = {
  blowup = function(row)
    return row.blowup or (row.before and row.before.blowup) or -1, row.millis or 0
  end,
  time = function(row)
    return row.millis or (row.before and row.before.millis) or 0, row.blowup or -1
  end,
  change = function(row)
    return math.abs((row.millis or 0) - (row.before and row.before.millis or 0)), row.blowup or -1
  end,
}

-- sorts ROWS by the largest blowup, time or change in time, the relations not
-- evaluated last but by the change
function M.sort(rows, by)
  local key = sorts[by]
  table.sort(rows, function(a, b)
    if by ~= "change" and (a.gone or false) ~= (b.gone or false) then
      return not a.gone
    end
    local a1, a2 = key(a)
    local b1, b2 = key(b)
    if a1 ~= b1 then
      return a1 > b1
    end
    if a2 ~= b2 then
      return a2 > b2
    end
    return a.name < b.name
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
    -- in a window showing the file, or another one, keeping the table
    local win
    for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
      if vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(w)) == file then
        win = w
      end
    end
    win = win or util.other_window(bufnr)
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

local function has_log(entry)
  return entry.log_path ~= nil and not entry.quick_eval and util.is_file(entry.log_path)
end

local function clock(entry)
  local time = entry.epoch and os.date("%H:%M:%S", entry.epoch) or entry.time or "?"
  -- a run with an empty cache, its times comparable with another one's
  return entry.cold and time .. " cold" or time
end

-- whether the history entries A and B are the same run, the data of an
-- autocommand being a copy
function M.same_run(a, b)
  return a ~= nil and b ~= nil and a.log_path ~= nil and a.log_path == b.log_path
end

-- the run pinned for the later runs of its query to be compared with
M.baseline = nil

-- pins the history ENTRY as the baseline of its query, or unpins it
function M.pin(entry)
  if M.same_run(M.baseline, entry) then
    M.baseline = nil
    util.message "Unpinned the baseline: runs compare with the one before again"
  else
    M.baseline = entry
    util.message(
      string.format(
        "Pinned the run of %s at %s as the baseline to compare with",
        vim.fn.fnamemodify(entry.query, ":t"),
        clock(entry)
      )
    )
  end
  vim.api.nvim_exec_autocmds("User", { pattern = "CodeqlBaseline", data = entry, modeline = false })
end

-- whether the history ENTRY is the pinned baseline
function M.is_baseline(entry)
  return M.same_run(M.baseline, entry)
end

-- the run the history ENTRY compares with: the pinned baseline of its
-- query, or the run of the same query before it, with an evaluator log
function M.previous(entry)
  local baseline = M.baseline
  if baseline and baseline.query == entry.query and not M.same_run(baseline, entry) and has_log(baseline) then
    return baseline
  end
  local runs = require("codeql.history").entries()
  local found = false
  for i = #runs, 1, -1 do
    if found and runs[i].query == entry.query and has_log(runs[i]) then
      return runs[i]
    end
    found = found or M.same_run(runs[i], entry)
  end
end

-- the last run of the query at PATH, with an evaluator log
function M.last(path)
  local runs = require("codeql.history").entries()
  for i = #runs, 1, -1 do
    if runs[i].query == path and has_log(runs[i]) then
      return runs[i]
    end
  end
end

local function total(events)
  local sum = 0
  for _, event in ipairs(events) do
    sum = sum + (event.millis or 0)
  end
  return sum
end

-- the cells of the table of hotspots, each a text and its highlight
local function hotspot_cells(row, before)
  local threshold = M.threshold()
  local cells = {}
  local function cell(text, width, group)
    cells[#cells + 1] = { pad(text, width, true), group }
    cells[#cells + 1] = { "  " }
  end
  local function blowup_group(b)
    return b and b >= threshold and "DiagnosticWarn" or nil
  end
  if row.gone then
    cell(row.cached and "cached" or "gone", 7, "Comment")
    cell("", 6)
    cell("", 6)
    cell("", 8)
  else
    cell(row.blowup and M.times(row.blowup) or "-", 7, blowup_group(row.blowup))
    cell(row.peak and M.count(row.peak) or "-", 6)
    cell(M.count(row.rows), 6)
    local group
    local was = row.before and row.before.millis
    if was and math.abs(row.millis - was) >= 5 then
      group = row.millis < was * 0.8 and "DiagnosticOk" or row.millis > was * 1.25 and "DiagnosticError" or nil
    end
    cell(M.milliseconds(row.millis), 8, group)
  end
  if before then
    cells[#cells] = { "│ ", "Comment" }
    local b = row.before
    if b then
      cell(b.blowup and M.times(b.blowup) or "-", 7, blowup_group(b.blowup) and "DiagnosticWarn" or "Comment")
      cell(b.peak and M.count(b.peak) or "-", 6, "Comment")
      cell(M.milliseconds(b.millis), 8, "Comment")
    else
      cell("new", 7, "Comment")
      cell("", 6)
      cell("", 8)
    end
    cells[#cells] = { "│ ", "Comment" }
  end
  cells[#cells + 1] = { row.name }
  return cells
end

local hotspot_ns = vim.api.nvim_create_namespace "codeql_hotspots"

-- shows the relations of the run ENTRY of a query by their blowup, beside
-- the same ones in the run BEFORE it, the previous run of the query unless
-- false; the last run of the query in the current buffer without ENTRY
function M.hotspots(entry, before)
  if not entry then
    local path = vim.api.nvim_buf_get_name(0)
    local xray = package.loaded["codeql.xray"]
    for _, state in pairs(xray and xray.all() or {}) do
      for _, view in ipairs(state.views) do
        if view.buf == vim.api.nvim_get_current_buf() then
          path = state.path
        end
      end
    end
    entry = M.last(path)
    if not entry then
      require("codeql.history").select("Hotspots of", has_log, function(e)
        M.hotspots(e, before)
      end)
      return
    end
  end
  if before == nil then
    before = M.previous(entry) or false
  end
  M.summary_events(entry, function(events)
    local function show_with(before_events)
      M.events = events
      local rows = M.blowups(events)
      if before_events then
        M.against(rows, M.blowups(before_events))
      end
      local threshold = M.threshold()
      local exploding, computed, cached = 0, 0, 0
      for _, row in ipairs(rows) do
        computed = computed + (row.gone and 0 or 1)
        cached = cached + (row.cached and 1 or 0)
        if row.blowup and row.blowup >= threshold then
          exploding = exploding + 1
        end
      end
      local data = { by = "blowup" }
      local render
      render = function()
        M.sort(rows, data.by)
        local max = config.values.performance and config.values.performance.max_predicates or 300
        local title = string.format(
          "Hotspots of %s at %s: %d of %s blow up %s or more, in %s",
          vim.fn.fnamemodify(entry.query, ":t"),
          clock(entry),
          exploding,
          computed,
          M.times(threshold),
          M.milliseconds(total(events))
        )
        if before_events then
          title = title
            .. string.format(
              ", %s at %s%s",
              M.milliseconds(total(before_events)),
              clock(before),
              M.is_baseline(before) and " (baseline)" or ""
            )
          if cached > 0 then
            -- what it computed before, it reads now
            title = title .. string.format(", which computed %d read from the cache now", cached)
            if not (entry.cold and before.cold) then
              title = title .. " (:QL query run-cold for comparable times)"
            end
          end
        end
        title = title .. "  (sorted by " .. data.by .. ": <CR> QL, r RA, s sort, b pin baseline, q close)"
        local header = {
          { pad("Blowup", 7, true) .. "  " },
          { pad("Peak", 6, true) .. "  " },
          { pad("Rows", 6, true) .. "  " },
          { pad("Time", 8, true) .. "  " },
        }
        if before_events then
          header[#header] = { pad("Time", 8, true) .. "│ " }
          vim.list_extend(header, {
            { pad("Before", 7, true) .. "  " },
            { pad("Peak", 6, true) .. "  " },
            { pad("Time", 8, true) .. "│ " },
          })
        end
        header[#header + 1] = { "Relation" }
        local lines, marks, shown = { title }, {}, {}
        local function add(cells)
          local text, col = "", 0
          for _, c in ipairs(cells) do
            if c[2] then
              marks[#marks + 1] = { #lines, col, col + #c[1], c[2] }
            end
            text = text .. c[1]
            col = col + #c[1]
          end
          lines[#lines + 1] = text
        end
        add(header)
        for i, row in ipairs(rows) do
          if i > max then
            lines[#lines + 1] = string.format("... %d more relations", #rows - max)
            break
          end
          add(hotspot_cells(row, before_events))
          shown[#shown + 1] = row
        end
        show("codeql://hotspots", lines, shown, 2)
        local bufnr = vim.api.nvim_get_current_buf()
        vim.api.nvim_buf_clear_namespace(bufnr, hotspot_ns, 0, -1)
        for _, m in ipairs(marks) do
          vim.api.nvim_buf_set_extmark(bufnr, hotspot_ns, m[1], m[2], { end_col = m[3], hl_group = m[4] })
        end
        local order = before_events and { "blowup", "time", "change" } or { "blowup", "time" }
        vim.keymap.set("n", "s", function()
          for i, by in ipairs(order) do
            if by == data.by then
              data.by = order[i % #order + 1]
              break
            end
          end
          render()
        end, { buffer = bufnr, desc = "Sort by blowup, time or change in time" })
        vim.keymap.set("n", "r", function()
          local row = M.rows[bufnr] and M.rows[bufnr].rows[vim.api.nvim_win_get_cursor(0)[1] - 2]
          if not row then
            return
          end
          local xray = package.loaded["codeql.xray"]
          if not (xray and xray.reveal(entry.query, row.event.predicateName, row.step)) then
            M.show_ra(row.event.predicateName, row.step)
          end
        end, { buffer = bufnr, desc = "Go to the step of the relation making the most tuples" })
        vim.keymap.set("n", "b", function()
          M.pin(entry)
        end, { buffer = bufnr, desc = "Pin this run as the baseline the later runs compare with" })
      end
      render()
    end
    if before then
      M.summary_events(before, show_with)
    else
      show_with()
    end
  end)
end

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

-- shows the relational algebra of the predicate NAME in the last summary,
-- at the line STEP if given
function M.show_ra(name, step)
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
  local row = step and vim.fn.index(lines, step) or -1
  vim.api.nvim_win_set_cursor(0, { math.max(row + 1, 1), 0 })
  vim.keymap.set("n", "q", "<cmd>close<CR>", { buffer = bufnr, desc = "Close" })
end

return M
