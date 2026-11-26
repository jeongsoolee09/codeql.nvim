-- Paginated results.
--
-- Raw results are read from the BQRS file a page at a time: `bqrs info
-- --paginate-rows` gives the offset of each page of a result set, and `bqrs
-- decode --start-at --rows` decodes just that page.  Sorting writes a sorted
-- copy of the result set with `bqrs decode --format=bqrs --sort-key`, which
-- is then paginated the same way.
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
  local lines = {
    string.format(
      "Page:     %d/%d (results %d-%d of %d)",
      state.page,
      pages,
      state.total > 0 and first or 0,
      last,
      state.total
    ),
  }
  if state.kind == "raw" and state.result_sets and #state.result_sets > 1 then
    table.insert(lines, "Set:      " .. state.result_set)
  end
  if state.sort then
    table.insert(
      lines,
      string.format(
        "Sort:     %s %s",
        column_names(state.columns)[state.sort.column + 1] or state.sort.column,
        state.sort.direction
      )
    )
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
        state.columns = rs.columns
        cb()
        return
      end
    end
    util.err_message("No result set " .. state.result_set)
  end)
end

local function show_raw_page(state, page)
  local key = table.concat({ state.bqrs, state.result_set, state.page_size, page }, "\0")
  local function show(decoded)
    if not decoded then
      return
    end
    state.page = page
    render_page(state, M.tuples_to_issues(decoded.tuples, state.result_set), column_names(state.columns))
  end
  local decoded = cache_get(key)
  if decoded then
    show(decoded)
    return
  end
  local offset = state.offsets[page]
  if not offset then
    show { tuples = {} }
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
      show(result)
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

-- sorts the raw results by COLUMN (0-based) in DIRECTION ("asc" or "desc"),
-- asking for them when not given
function M.sort(column, direction)
  local state = current_state()
  if not state then
    return
  end
  if state.kind ~= "raw" then
    util.err_message "Only raw results can be sorted"
    return
  end
  local names = column_names(state.columns)
  local function apply(col, dir)
    if col == nil then
      state.sort = nil
      state.bqrs = state.source_bqrs
      paginate(state, function()
        show_page(state, 1)
      end)
      return
    end
    local sorted = string.format(
      "%s.sorted-%s.bqrs",
      state.source_bqrs,
      vim.fn.sha256(state.result_set .. ":" .. col .. ":" .. dir):sub(1, 12)
    )
    local function done()
      state.sort = { column = col, direction = dir }
      state.bqrs = sorted
      paginate(state, function()
        show_page(state, 1)
      end)
    end
    if util.is_file(sorted) then
      done()
      return
    end
    cli.runAsync({
      "bqrs",
      "decode",
      "--format=bqrs",
      "--result-set=" .. state.result_set,
      "--sort-key=" .. col,
      "--sort-direction=" .. dir,
      "--output=" .. sorted,
      state.source_bqrs,
    }, function(_, err)
      if err then
        util.err_message("Could not sort the results: " .. err)
        return
      end
      done()
    end)
  end

  if column ~= nil then
    apply(tonumber(column), direction or "asc")
    return
  end
  local choices = {}
  for i, name in ipairs(names) do
    table.insert(choices, { column = i - 1, direction = "asc", label = name .. " ascending" })
    table.insert(choices, { column = i - 1, direction = "desc", label = name .. " descending" })
  end
  table.insert(choices, { label = "unsorted" })
  vim.ui.select(choices, {
    prompt = "Sort by",
    format_item = function(item)
      return item.label
    end,
  }, function(choice)
    if choice then
      apply(choice.column, choice.direction)
    end
  end)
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
    state.sort = nil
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
