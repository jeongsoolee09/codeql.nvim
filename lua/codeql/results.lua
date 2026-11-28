-- Paginated results.
--
-- Raw results are read from the BQRS file a page at a time: `bqrs info
-- --paginate-rows` gives the offset of each page of a result set, and `bqrs
-- decode --start-at --rows` decodes just that page.  Sorting writes a sorted
-- copy of the result set with `bqrs decode --format=bqrs --sort-key`, which
-- is then paginated the same way.
--
-- Filtering decodes all rows of the (sorted) result set once and pages the
-- rows meeting the conditions in memory.  Sorting, then filtering, then
-- choosing the columns to show (projecting) make up the view of a result set,
-- and changing the result set starts over.
--
-- Problem and path-problem results are interpreted to SARIF once, and their
-- alerts are paged in memory.

local util = require "codeql.util"
local config = require "codeql.config"
local cli = require "codeql.cliserver"

local M = {}

---------------------------------------------------------------------------
-- page cache

local cache = { keys = {}, pages = {} }

local function cache_get(key)
  local page = cache.pages[key]
  if page then
    -- most recently used last
    for i, k in ipairs(cache.keys) do
      if k == key then
        table.remove(cache.keys, i)
        break
      end
    end
    table.insert(cache.keys, key)
  end
  return page
end

local function cache_put(key, page)
  if cache.pages[key] == nil then
    table.insert(cache.keys, key)
  end
  cache.pages[key] = page
  local size = config.values.results and config.values.results.page_cache_size or 50
  while #cache.keys > math.max(size, 1) do
    cache.pages[table.remove(cache.keys, 1)] = nil
  end
end

function M.clear_cache()
  cache = { keys = {}, pages = {} }
end

-- exposed for tests
M._cache_get = cache_get
M._cache_put = cache_put
M._cache = function()
  return cache
end

---------------------------------------------------------------------------
-- helpers

-- returns the number of results to report for the result sets of a BQRS
-- file: the rows of #select, or of all of them without one
function M.count_rows(result_sets)
  local total = 0
  for _, rs in ipairs(result_sets or {}) do
    if rs.name == "#select" then
      return rs.rows
    end
    total = total + rs.rows
  end
  return total
end

-- returns the result set to show by default: #select, or the first one with rows
function M.default_result_set(result_sets)
  local first_with_rows
  for _, rs in ipairs(result_sets or {}) do
    if rs.name == "#select" then
      return rs.name
    end
    if not first_with_rows and rs.rows > 0 then
      first_with_rows = rs.name
    end
  end
  return first_with_rows or (result_sets and result_sets[1] and result_sets[1].name)
end

-- returns the first and last result (1-based) of PAGE, and the number of pages
function M.page_range(page, page_size, total)
  local pages = math.max(1, math.ceil(total / page_size))
  local first = (page - 1) * page_size + 1
  local last = math.min(page * page_size, total)
  return first, last, pages
end

local function column_names(columns)
  local names = {}
  for i, col in ipairs(columns or {}) do
    names[i] = col.name or ("col" .. (i - 1))
  end
  return names
end

-- returns the text of a raw result cell: entities by their label, booleans as
-- true/false, and nothing as ""
function M.cell_value(cell)
  if cell == nil or cell == vim.NIL then
    return ""
  elseif type(cell) == "table" then
    return M.cell_value(cell.label)
  elseif type(cell) == "number" and cell == math.floor(cell) and math.abs(cell) < 2 ^ 53 then
    return string.format("%d", cell)
  end
  return tostring(cell)
end

-- returns the number TEXT reads as, if it's written as a decimal number
function M.number(text)
  if type(text) ~= "string" then
    return nil
  end
  local mantissa = text:match "^(.-)[eE][-+]?%d+$" or text
  if mantissa:match "^[-+]?%d+%.?%d*$" or mantissa:match "^[-+]?%.%d+$" then
    return tonumber(text)
  end
  return nil
end

local comparisons = {
  ["="] = function(a, b)
    return a == b
  end,
  ["!="] = function(a, b)
    return a ~= b
  end,
  ["<"] = function(a, b)
    return a < b
  end,
  ["<="] = function(a, b)
    return a <= b
  end,
  [">"] = function(a, b)
    return a > b
  end,
  [">="] = function(a, b)
    return a >= b
  end,
}

-- the operators of filter conditions, longest first so they parse greedily
M.operators = { "!~", "!=", "<=", ">=", "=", "<", ">", "~" }

-- returns a function telling whether a tuple meets the condition WHERE
-- ({column, op, value}), or nil and why it isn't valid
function M.condition(where)
  local column, op, value = where.column, where.op, where.value or ""
  if op == "~" or op == "!~" then
    local ok, regex = pcall(vim.regex, value)
    if not ok then
      return nil, string.format("Invalid regexp %s: %s", value, regex)
    end
    return function(tuple)
      return (regex:match_str(M.cell_value(tuple[column + 1])) ~= nil) == (op == "~")
    end
  end
  local compare = comparisons[op]
  if not compare then
    return nil, "Unknown operator " .. tostring(op)
  end
  local number = M.number(value)
  return function(tuple)
    local cell = M.cell_value(tuple[column + 1])
    local cell_number = number and M.number(cell)
    if cell_number then
      return compare(cell_number, number)
    end
    return compare(cell, value)
  end
end

-- returns the TUPLES meeting all the conditions of WHERE, or nil and an error
function M.filter_tuples(tuples, where)
  local conditions = {}
  for _, w in ipairs(where or {}) do
    local condition, err = M.condition(w)
    if not condition then
      return nil, err
    end
    table.insert(conditions, condition)
  end
  local kept = {}
  for _, tuple in ipairs(tuples or {}) do
    local meets = true
    for _, condition in ipairs(conditions) do
      if not condition(tuple) then
        meets = false
        break
      end
    end
    if meets then
      table.insert(kept, tuple)
    end
  end
  return kept
end

-- returns the cells of TUPLES in the 0-based COLUMNS, all of them without
function M.project_tuples(tuples, columns)
  if not columns then
    return tuples
  end
  local projected = {}
  for i, tuple in ipairs(tuples or {}) do
    local row = {}
    for j, column in ipairs(columns) do
      row[j] = tuple[column + 1]
    end
    projected[i] = row
  end
  return projected
end

local function quote(value)
  if value == "" or value:find '[%s"\\]' then
    return '"' .. value:gsub('[\\"]', "\\%0") .. '"'
  end
  return value
end

-- descriptions of the sort keys, filter conditions and columns of a view,
-- with the column NAMES of its result set
function M.describe_sort(sort, names)
  local keys = {}
  for _, key in ipairs(sort or {}) do
    table.insert(keys, (names[key.column + 1] or tostring(key.column)) .. " " .. key.direction)
  end
  return table.concat(keys, ", ")
end

function M.describe_where(where, names)
  local conditions = {}
  for _, w in ipairs(where or {}) do
    table.insert(conditions, string.format("%s %s %s", names[w.column + 1] or w.column, w.op, quote(w.value)))
  end
  return table.concat(conditions, " and ")
end

function M.describe_columns(columns, names)
  local shown = {}
  for _, column in ipairs(columns or {}) do
    table.insert(shown, names[column + 1] or tostring(column))
  end
  return table.concat(shown, ", ")
end

-- returns the 0-based column of the result set with the column NAMES that
-- TEXT names, by name or by 0-based index
function M.find_column(text, names)
  text = vim.trim(text or "")
  for i, name in ipairs(names) do
    if name == text then
      return i - 1
    end
  end
  local index = text:match "^%d+$" and tonumber(text)
  if index and index < #names then
    return index
  end
  return nil
end

local function no_column(text)
  return "No column " .. vim.trim(text)
end

-- parses sort keys like "name, count desc" into {column, direction} keys
function M.parse_sort(text, names)
  local keys = {}
  for _, part in ipairs(vim.split(text or "", ",", { plain = true, trimempty = true })) do
    part = vim.trim(part)
    if part ~= "" then
      local column_text, direction = part:match "^(.-)%s+(%a+)$"
      if not (direction and (direction == "asc" or direction == "desc")) then
        column_text, direction = part, "asc"
      end
      local column = M.find_column(column_text, names)
      if not column then
        return nil, no_column(column_text)
      end
      table.insert(keys, { column = column, direction = direction })
    end
  end
  return keys
end

local function unquote(value)
  local inner = value:match '^"(.*)"$'
  if inner then
    return (inner:gsub("\\(.)", "%1"))
  end
  return value
end

-- parses a filter condition like `name ~ ^get` or `count >= 10` into a
-- {column, op, value} condition, column names with spaces included
function M.parse_condition(text, names)
  text = vim.trim(text or "")
  local candidates = {}
  for i, name in ipairs(names) do
    table.insert(candidates, { text = name, column = i - 1 })
  end
  table.sort(candidates, function(a, b)
    return #a.text > #b.text
  end)
  local column, rest
  for _, candidate in ipairs(candidates) do
    if vim.startswith(text, candidate.text) then
      column, rest = candidate.column, text:sub(#candidate.text + 1)
      break
    end
  end
  if not column then
    local index
    index, rest = text:match "^(%d+)(.*)$"
    column = index and M.find_column(index, names)
    if not column then
      return nil, no_column(text:match "^[^%s=!<>~]*")
    end
  end
  rest = vim.trim(rest)
  for _, op in ipairs(M.operators) do
    if vim.startswith(rest, op) then
      local where = { column = column, op = op, value = unquote(vim.trim(rest:sub(#op + 1))) }
      local ok, err = M.condition(where)
      if not ok then
        return nil, err
      end
      return where
    end
  end
  return nil, "Expected one of " .. table.concat(M.operators, " ") .. " after the column"
end

-- parses columns like "name, count" into a projection, nil for all of them
-- in their order
function M.parse_columns(text, names)
  local columns = {}
  for _, part in ipairs(vim.split(text or "", ",", { plain = true, trimempty = true })) do
    if vim.trim(part) ~= "" then
      local column = M.find_column(part, names)
      if not column then
        return nil, no_column(part)
      end
      table.insert(columns, column)
    end
  end
  local natural = #columns == #names
  for i, column in ipairs(columns) do
    natural = natural and column == i - 1
  end
  if #columns == 0 or natural then
    return false
  end
  return columns
end

-- returns the panel nodes of a page of raw TUPLES of the result set NAME
function M.tuples_to_issues(tuples, name)
  local issues = {}
  for _, tuple in ipairs(tuples or {}) do
    local path = {}
    for _, element in ipairs(tuple) do
      local node
      if type(element) == "table" and element.url and type(element.url) == "table" and element.url.uri then
        -- bqrs end columns are inclusive, panel nodes use exclusive ones
        local url = vim.deepcopy(element.url)
        if url.endColumn then
          url.endColumn = url.endColumn + 1
        end
        node = {
          label = element.label,
          mark = "→",
          filename = util.uri_to_fname(url.uri),
          line = url.startLine,
          visitable = true,
          url = url,
        }
      elseif type(element) == "table" then
        node = { label = element.label or "", mark = "≔", visitable = false }
      else
        node = { label = element, mark = "≔", visitable = false }
      end
      table.insert(path, node)
    end
    local paths = { path }
    table.insert(issues, {
      is_folded = true,
      paths = paths,
      active_path = 1,
      hidden = false,
      node = paths[1][1],
      query_id = name,
    })
  end
  return issues
end

-- calls CB with the decoded JSON of FILE after running ARGS in the CLI server
local function run_to_json(args, file, cb)
  cli.runAsync(args, function(_, err)
    if err then
      util.err_message("codeql " .. table.concat(args, " ") .. " failed: " .. err)
      return
    end
    if not util.is_file(file) then
      util.err_message("Cannot find " .. file)
      return
    end
    cb(util.read_json_file(file))
  end)
end

---------------------------------------------------------------------------
-- state

-- the pagination state of the results shown in the panel
M.state = nil

local function current_state()
  local panel = require "codeql.panel"
  local bufnr = panel.get_panel_bufnr()
  local state = bufnr and panel.panels[bufnr] and panel.panels[bufnr].state
  if not state then
    util.err_message "No paginated results to navigate"
  end
  return state
end

local function header_lines(state)
  local first, last, pages = M.page_range(state.page, state.page_size, state.total)
  local total = tostring(state.total)
  if state.filtered then
    total = string.format("%d, filtered from %d", state.total, state.source_rows or 0)
  end
  local lines = {
    string.format(
      "Page:     %d/%d (results %d-%d of %s)",
      state.page,
      pages,
      state.total > 0 and first or 0,
      last,
      total
    ),
  }
  if state.kind == "raw" and state.result_sets and #state.result_sets > 1 then
    table.insert(lines, "Set:      " .. state.result_set)
  end
  local names = column_names(state.columns)
  if state.sort then
    table.insert(lines, "Sort:     " .. M.describe_sort(state.sort, names))
  end
  if state.where then
    table.insert(lines, "Filter:   " .. M.describe_where(state.where, names))
  end
  if state.projection then
    table.insert(lines, "Columns:  " .. M.describe_columns(state.projection, names))
  end
  return lines
end

local function render_page(state, issues, columns)
  local panel = require "codeql.panel"
  local render_columns
  if columns then
    render_columns = { [state.result_set] = columns }
  end
  panel.render {
    source = state.kind,
    mode = state.mode,
    issues = issues,
    columns = render_columns,
    header = header_lines(state),
    state = state,
  }
  require("codeql.diagnostics").update()
  vim.cmd "redraw"
end

---------------------------------------------------------------------------
-- raw results

-- reads the page offsets of the current result set, then calls CB
local function paginate(state, cb)
  local args = {
    "bqrs",
    "info",
    "--format=json",
    "--paginate-rows=" .. state.page_size,
    "--paginate-result-set=" .. state.result_set,
    state.bqrs,
  }
  cli.runAsync(args, function(json, err)
    if err or not json then
      util.err_message("Could not paginate the results: " .. tostring(err))
      return
    end
    local info = util.json_decode(json)
    for _, rs in ipairs(info and info["result-sets"] or {}) do
      if rs.name == state.result_set then
        state.offsets = rs.pagination and rs.pagination.offsets or {}
        state.total = rs.rows
        state.source_rows = rs.rows
        state.columns = rs.columns
        cb()
        return
      end
    end
    util.err_message("No result set " .. state.result_set)
  end)
end

local function show_raw_page(state, page)
  local function show(tuples)
    state.page = page
    local names = M.project_tuples({ column_names(state.columns) }, state.projection)[1]
    render_page(state, M.tuples_to_issues(M.project_tuples(tuples, state.projection), state.result_set), names)
  end
  if state.filtered then
    local first, last = M.page_range(page, state.page_size, state.total)
    show(vim.list_slice(state.filtered, first, last))
    return
  end
  local key = table.concat({ state.bqrs, state.result_set, state.page_size, page }, "\0")
  local decoded = cache_get(key)
  if decoded then
    show(decoded.tuples)
    return
  end
  local offset = state.offsets[page]
  if not offset then
    show {}
    return
  end
  local file = vim.fn.tempname() .. ".json"
  run_to_json(
    {
      "bqrs",
      "decode",
      "--format=json",
      "--entities=string,url",
      "--result-set=" .. state.result_set,
      "--rows=" .. state.page_size,
      "--start-at=" .. offset,
      "--output=" .. file,
      state.bqrs,
    },
    file,
    function(result)
      if result then
        cache_put(key, result)
      end
      vim.fn.delete(file)
      if result then
        show(result.tuples)
      end
    end
  )
end

---------------------------------------------------------------------------
-- SARIF results

local function show_sarif_page(state, page)
  local first, last = M.page_range(page, state.page_size, state.total)
  local slice = {}
  for i = first, last do
    table.insert(slice, state.sarif.runs[1].results[i])
  end
  state.page = page
  local issues = require("codeql.sarif").process_sarif {
    path = state.sarif_path,
    decoded = state.sarif,
    results = slice,
    max_length = config.values.results.max_path_depth,
    group_by = config.values.panel.group_by,
  } or {}
  render_page(state, issues)
end

---------------------------------------------------------------------------
-- loading

local function show_page(state, page)
  local _, _, pages = M.page_range(1, state.page_size, state.total)
  if page < 1 or page > pages then
    util.err_message(string.format("No page %d, there are %d", page, pages))
    return
  end
  if state.kind == "sarif" then
    show_sarif_page(state, page)
  else
    show_raw_page(state, page)
  end
end

-- returns whether results of the query KIND with the given compatible query
-- kinds can be interpreted as alerts
local function interpretable(opts, query_kinds)
  if not opts.query_id then
    return false
  end
  if opts.query_kind == "path-problem" then
    return vim.tbl_contains(query_kinds, "PathProblem")
  elseif opts.query_kind == "problem" then
    return vim.tbl_contains(query_kinds, "Problem")
  end
  return false
end

-- shows the first page of the results in OPTS.bqrs_path, whose `bqrs info` is INFO
function M.load(opts, info)
  local conf = config.values
  local query_kinds = info["compatible-query-kinds"] or {}
  local state = {
    query_path = opts.query_path,
    source_bqrs = opts.bqrs_path,
    bqrs = opts.bqrs_path,
    result_sets = info["result-sets"],
    page = 1,
  }

  if interpretable(opts, query_kinds) then
    state.kind = "sarif"
    state.mode = "tree"
    state.page_size = conf.results.sarif_page_size
    local file = vim.fn.tempname() .. ".sarif"
    local args = {
      "bqrs",
      "interpret",
      "--format=sarifv2.1.0",
      "-t=id=" .. opts.query_id,
      "-t=kind=" .. opts.query_kind,
      "--no-group-results",
      "--threads=0",
      "--max-paths=" .. conf.results.max_paths,
      "--output=" .. file,
      opts.bqrs_path,
    }
    vim.list_extend(args, config.ram_opts or {})
    run_to_json(args, file, function(decoded)
      if not decoded or not decoded.runs or not decoded.runs[1] then
        return
      end
      decoded.runs[1].results = decoded.runs[1].results or {}
      state.sarif = decoded
      state.sarif_path = file
      state.total = #decoded.runs[1].results
      if state.total == 0 then
        util.message(string.format("No alerts for %s", opts.query_path))
      end
      show_page(state, 1)
    end)
    return
  elseif opts.query_kind == "path-problem" and not opts.query_id then
    util.err_message "Insuficient Metadata for a Path Problem. Need at least @kind and @id elements"
    return
  end

  state.kind = "raw"
  state.mode = "table"
  state.page_size = conf.results.page_size
  state.result_set = M.default_result_set(info["result-sets"])
  paginate(state, function()
    show_page(state, 1)
  end)
end

---------------------------------------------------------------------------
-- navigation

function M.next_page()
  local state = current_state()
  if state then
    show_page(state, state.page + 1)
  end
end

function M.prev_page()
  local state = current_state()
  if state then
    show_page(state, state.page - 1)
  end
end

function M.first_page()
  local state = current_state()
  if state then
    show_page(state, 1)
  end
end

function M.last_page()
  local state = current_state()
  if state then
    local _, _, pages = M.page_range(1, state.page_size, state.total)
    show_page(state, pages)
  end
end

function M.goto_page(page)
  local state = current_state()
  if not state then
    return
  end
  page = tonumber(page)
  if page then
    show_page(state, page)
    return
  end
  local _, _, pages = M.page_range(1, state.page_size, state.total)
  vim.ui.input({ prompt = string.format("Page (1-%d): ", pages) }, function(input)
    if tonumber(input) then
      show_page(state, tonumber(input))
    end
  end)
end

---------------------------------------------------------------------------
-- sorting, filtering and choosing columns

-- returns the sorted copy of the result set SET of the BQRS file SOURCE by
-- the sort keys SORT
function M.sorted_path(source, set, sort)
  local keys = {}
  for _, key in ipairs(sort) do
    table.insert(keys, key.column .. ":" .. key.direction)
  end
  return string.format("%s.sorted-%s.bqrs", source, vim.fn.sha256(set .. ":" .. table.concat(keys, ",")):sub(1, 12))
end

-- calls CB when the user agrees to PROMPT
function M.confirm(prompt, cb)
  vim.ui.select({ "Yes", "No" }, { prompt = prompt }, function(choice)
    if choice == "Yes" then
      cb()
    end
  end)
end

-- shows from its first page the raw results of STATE with the sort keys
-- (`sort`), filter conditions (`where`) and columns (`projection`) of VIEW
-- changed, false meaning none.  STATE is left as it was when that fails.
local function update(state, view)
  local new = {}
  for k, v in pairs(state) do
    new[k] = v
  end
  for _, field in ipairs { "sort", "where", "projection" } do
    if view[field] ~= nil then
      new[field] = view[field] or nil
    end
  end
  new.bqrs = new.sort and M.sorted_path(new.source_bqrs, new.result_set, new.sort) or new.source_bqrs
  local key = new.bqrs .. "\0" .. new.result_set
  local must_sort = new.sort and not util.is_file(new.bqrs)
  local must_decode = new.where and not (new.decoded and new.decoded.key == key)

  local function finish()
    for k in pairs(state) do
      if new[k] == nil then
        state[k] = nil
      end
    end
    for k, v in pairs(new) do
      state[k] = v
    end
    show_page(state, 1)
  end

  local function filter(tuples)
    local kept, err = M.filter_tuples(tuples, new.where)
    if not kept then
      util.err_message(err)
      return
    end
    if #kept == 0 then
      util.err_message(
        string.format("No rows of %s meet %s", new.result_set, M.describe_where(new.where, column_names(new.columns)))
      )
      return
    end
    new.filtered, new.total = kept, #kept
    finish()
  end

  local function decode()
    new.filtered = nil
    if not new.where then
      finish()
    elseif not must_decode then
      filter(new.decoded.tuples)
    else
      local file = vim.fn.tempname() .. ".json"
      run_to_json(
        {
          "bqrs",
          "decode",
          "--format=json",
          "--entities=string,url",
          "--result-set=" .. new.result_set,
          "--output=" .. file,
          new.bqrs,
        },
        file,
        function(result)
          vim.fn.delete(file)
          if result then
            new.decoded = { key = key, tuples = result.tuples or {} }
            filter(new.decoded.tuples)
          end
        end
      )
    end
  end

  local function start()
    local function paginated()
      paginate(new, decode)
    end
    if not must_sort then
      paginated()
      return
    end
    local columns, directions = {}, {}
    for _, k in ipairs(new.sort) do
      table.insert(columns, tostring(k.column))
      table.insert(directions, k.direction)
    end
    cli.runAsync({
      "bqrs",
      "decode",
      "--format=bqrs",
      "--result-set=" .. new.result_set,
      "--sort-key=" .. table.concat(columns, ","),
      "--sort-direction=" .. table.concat(directions, ","),
      "--output=" .. new.bqrs,
      new.source_bqrs,
    }, function(_, err)
      if err then
        util.err_message("Could not sort the results: " .. err)
        return
      end
      paginated()
    end)
  end

  local threshold = config.values.results.large_threshold
  local rows = state.source_rows or state.total or 0
  if (must_sort or must_decode) and threshold and rows > threshold then
    M.confirm(
      string.format("%s has %d rows, %s it anyway?", new.result_set, rows, must_sort and "sort" or "filter"),
      start
    )
  else
    start()
  end
end

-- returns the state of the raw results in the panel, telling that the others
-- can't be WHAT (like "sorted") otherwise
local function raw_state(what)
  local state = current_state()
  if state and state.kind ~= "raw" then
    util.err_message("Only raw results can be " .. what)
    return nil
  end
  return state
end

-- asks for SPEC with PROMPT, listing the columns of STATE, when it isn't given
local function with_spec(state, spec, prompt, default, cb)
  if spec ~= nil then
    cb(spec)
    return
  end
  local names = table.concat(column_names(state.columns), ", ")
  vim.ui.input({ prompt = string.format("%s [%s]: ", prompt, names), default = default }, function(input)
    if input ~= nil then
      cb(input)
    end
  end)
end

-- sorts the raw results by the sort keys SPEC: a list of {column, direction}
-- or text like "name, count desc", columns being named or 0-based, ascending
-- by default.  DIRECTION, when given, is that of a single column.  No keys
-- restore the original order.  Asks for them when not given.
function M.sort(spec, direction)
  local state = raw_state "sorted"
  if not state then
    return
  end
  local names = column_names(state.columns)
  if spec ~= nil and direction then
    spec = tostring(spec) .. " " .. direction
  end
  with_spec(state, spec, "Sort by", M.describe_sort(state.sort, names), function(input)
    local keys, err = input, nil
    if type(input) ~= "table" then
      keys, err = M.parse_sort(tostring(input), names)
    end
    if not keys then
      util.err_message(err)
      return
    end
    update(state, { sort = #keys > 0 and keys or false })
  end)
end

-- shows only the raw results that also meet the condition SPEC: a
-- {column, op, value} or text like `count >= 10` or `name ~ ^get`, where `~`
-- and `!~` match a Vim regexp and the others compare numbers when both sides
-- are numbers.  Asks for it when not given.
function M.filter(spec)
  local state = raw_state "filtered"
  if not state then
    return
  end
  local names = column_names(state.columns)
  with_spec(state, spec, "Filter (column op value)", nil, function(input)
    local where, err = input, nil
    if type(input) ~= "table" then
      if vim.trim(input) == "" then
        return
      end
      where, err = M.parse_condition(input, names)
    end
    if not where then
      util.err_message(err)
      return
    end
    local conditions = vim.list_extend(vim.deepcopy(state.where or {}), { where })
    update(state, { where = conditions })
  end)
end

-- removes the INDEX-th condition of the filter of the raw results, or all of
-- them when INDEX is "all", asking which when not given
function M.unfilter(index)
  local state = raw_state "filtered"
  if not state then
    return
  end
  if not state.where then
    util.err_message "The results aren't filtered"
    return
  end
  local function remove(i)
    if i == "all" then
      update(state, { where = false })
      return
    end
    i = tonumber(i)
    if not i or not state.where[i] then
      util.err_message("No condition " .. tostring(i))
      return
    end
    local conditions = vim.deepcopy(state.where)
    table.remove(conditions, i)
    update(state, { where = #conditions > 0 and conditions or false })
  end
  if index ~= nil then
    remove(index)
    return
  end
  if #state.where == 1 then
    remove(1)
    return
  end
  local names = column_names(state.columns)
  local choices = {}
  for i, w in ipairs(state.where) do
    table.insert(choices, { index = i, label = M.describe_where({ w }, names) })
  end
  table.insert(choices, { index = "all", label = "all conditions" })
  vim.ui.select(choices, {
    prompt = "Remove the condition",
    format_item = function(item)
      return item.label
    end,
  }, function(choice)
    if choice then
      remove(choice.index)
    end
  end)
end

-- shows only the columns SPEC of the raw results: a list of 0-based columns
-- or text like "name, count", in that order.  No columns, or all of them in
-- their order, show all of them.  Asks for them when not given.
function M.columns(spec)
  local state = raw_state "projected"
  if not state then
    return
  end
  local names = column_names(state.columns)
  local default = M.describe_columns(state.projection, names)
  with_spec(state, spec, "Columns", default ~= "" and default or table.concat(names, ", "), function(input)
    local columns, err = input, nil
    if type(input) ~= "table" then
      columns, err = M.parse_columns(input, names)
    elseif #input == 0 then
      columns = false
    end
    if columns == nil then
      util.err_message(err)
      return
    end
    update(state, { projection = columns })
  end)
end

-- shows the raw results unsorted, unfiltered and with all their columns
function M.reset()
  local state = raw_state "sorted, filtered or projected"
  if state then
    update(state, { sort = false, where = false, projection = false })
  end
end

-- shows the result set NAME of the raw results, asking for it when not given
function M.choose_result_set(name)
  local state = current_state()
  if not state then
    return
  end
  if state.kind ~= "raw" then
    util.err_message "Only raw results have several result sets"
    return
  end
  local function apply(set)
    state.result_set = set
    state.sort, state.where, state.projection, state.filtered = nil, nil, nil, nil
    state.bqrs = state.source_bqrs
    paginate(state, function()
      show_page(state, 1)
    end)
  end
  if name then
    apply(name)
    return
  end
  vim.ui.select(state.result_sets, {
    prompt = "Result set",
    format_item = function(rs)
      return string.format("%s (%d rows)", rs.name, rs.rows)
    end,
  }, function(rs)
    if rs then
      apply(rs.name)
    end
  end)
end

return M
