-- the panel the results render to, and the CLI they're read with
local panel = { panels = {} }
function panel.get_panel_bufnr()
  return 1
end
function panel.render(opts)
  panel.rendered = opts
  panel.panels[1] = { state = opts.state }
end
package.loaded["codeql.panel"] = panel
package.loaded["codeql.diagnostics"] = { update = function() end }

local cli = { calls = {} }
package.loaded["codeql.cliserver"] = cli
package.loaded["codeql.results"] = nil
local results = require "codeql.results"
local config = require "codeql.config"

local function entity(label)
  return {
    label = label,
    url = { uri = "file:///src/" .. label .. ".js", startLine = 1, startColumn = 1, endColumn = 2 },
  }
end

local columns = { { name = "name" }, { name = "count" }, { name = "where" } }
local rows = {
  { "foo", 10, entity "a" },
  { "bar", 2, entity "b" },
  { "baz qux", 33, entity "c" },
  { "get_x", 100, entity "d" },
}

-- the rows of the BQRS files the fake CLI wrote, by path
local files = {}

local function option(args, name)
  for _, arg in ipairs(args) do
    local value = arg:match("^%-%-" .. name .. "=(.*)$")
    if value then
      return value
    end
  end
end

local function sorted(tuples, keys, directions)
  local copy = vim.list_slice(tuples)
  table.sort(copy, function(a, b)
    for i, key in ipairs(keys) do
      local x, y = a[key + 1], b[key + 1]
      x, y = type(x) == "table" and x.label or x, type(y) == "table" and y.label or y
      if x ~= y then
        if directions[i] == "desc" then
          return x > y
        end
        return x < y
      end
    end
    return false
  end)
  return copy
end

function cli.runAsync(args, cb)
  table.insert(cli.calls, args)
  local bqrs = args[#args]
  local tuples = files[bqrs] or rows
  if args[2] == "info" then
    local size = tonumber(option(args, "paginate%-rows"))
    local offsets = {}
    for i = 0, #tuples - 1, size do
      table.insert(offsets, i)
    end
    cb(vim.json.encode {
      ["result-sets"] = { { name = "#select", rows = #tuples, columns = columns, pagination = { offsets = offsets } } },
    })
  elseif option(args, "format") == "bqrs" then
    local keys = vim.tbl_map(tonumber, vim.split(option(args, "sort%-key"), ","))
    local output = option(args, "output")
    files[output] = sorted(tuples, keys, vim.split(option(args, "sort%-direction"), ","))
    vim.fn.writefile({}, output)
    cb("", nil)
  else
    local start, count = tonumber(option(args, "start%-at") or 0), tonumber(option(args, "rows") or #tuples)
    vim.fn.writefile(
      { vim.json.encode { tuples = vim.list_slice(tuples, start + 1, start + count) } },
      option(args, "output")
    )
    cb("", nil)
  end
end

-- the CLI calls of a kind: sorting, or decoding all rows
local function calls(kind)
  local found = {}
  for _, args in ipairs(cli.calls) do
    local format = option(args, "format")
    if
      (kind == "sort" and format == "bqrs")
      or (kind == "decode-all" and args[2] == "decode" and format == "json" and not option(args, "rows"))
    then
      table.insert(found, args)
    end
  end
  return found
end

local function shown()
  local labels = {}
  for _, issue in ipairs(panel.rendered.issues) do
    table.insert(
      labels,
      table.concat(
        vim.tbl_map(function(node)
          return results.cell_value(node.label)
        end, issue.paths[1]),
        " "
      )
    )
  end
  return labels
end

local function header(prefix)
  for _, line in ipairs(panel.rendered.header) do
    if vim.startswith(line, prefix) then
      return line
    end
  end
end

describe("raw result cells", function()
  it("read entities by their label and nothing as empty", function()
    assert.equals("a", results.cell_value(entity "a"))
    assert.equals("true", results.cell_value(true))
    assert.equals("false", results.cell_value(false))
    assert.equals("", results.cell_value(vim.NIL))
    assert.equals("3", results.cell_value(3))
    assert.equals("2.5", results.cell_value(2.5))
  end)

  it("are numbers only when written as decimal numbers", function()
    for _, text in ipairs { "10", "-1.5e3", ".5", "+2.", "7E-2" } do
      assert.is_not_nil(results.number(text), text)
    end
    for _, text in ipairs { "0x10", " 1", "1a", "", "e5", "." } do
      assert.is_nil(results.number(text), text)
    end
  end)
end)

describe("filter conditions", function()
  local names = { "the name", "count" }

  local function meets(condition, tuple)
    return assert(results.condition(condition))(tuple)
  end

  it("compare numbers when both sides are numbers, and text otherwise", function()
    assert.is_true(meets({ column = 1, op = ">", value = "9" }, { "x", 10 }))
    assert.is_true(meets({ column = 0, op = ">", value = "9" }, { "10", 1 }))
    assert.is_true(meets({ column = 0, op = ">", value = "9" }, { "a10", 1 }))
    assert.is_true(meets({ column = 0, op = "<", value = "b" }, { "a10", 1 }))
    assert.is_true(meets({ column = 1, op = "=", value = "10.0" }, { "x", 10 }))
    assert.is_true(meets({ column = 0, op = "!=", value = "" }, { "x", 10 }))
  end)

  it("match Vim regexps by ~ and !~", function()
    assert.is_true(meets({ column = 0, op = "~", value = "^get_" }, { "get_x" }))
    assert.is_false(meets({ column = 0, op = "!~", value = "^get_" }, { "get_x" }))
    assert.is_true(meets({ column = 0, op = "~", value = "c" }, { entity "c" }))
    local ok, err = results.condition { column = 0, op = "~", value = "\\(" }
    assert.is_nil(ok)
    assert.matches("Invalid regexp", err)
  end)

  it("parse with column names with spaces and quoted values", function()
    assert.same({ column = 0, op = "=", value = 'a "b"' }, results.parse_condition([[the name = "a \"b\""]], names))
    assert.same({ column = 1, op = ">=", value = "10" }, results.parse_condition("count>=10", names))
    assert.same({ column = 1, op = "!~", value = "x y" }, results.parse_condition("1 !~ x y", names))
    assert.matches("No column nope", select(2, results.parse_condition("nope = 1", names)))
    assert.matches("Expected one of", select(2, results.parse_condition("count is 1", names)))
  end)

  it("describe themselves as they parse", function()
    for _, text in ipairs { [[the name = "a \"b\""]], "count >= 10", 'the name = ""', [[the name ~ "\\d"]] } do
      local where = results.parse_condition(text, names)
      assert.equals(text, results.describe_where({ where }, names))
    end
    assert.equals(
      "the name ~ x and count < 3",
      results.describe_where({ { column = 0, op = "~", value = "x" }, { column = 1, op = "<", value = "3" } }, names)
    )
  end)
end)

describe("sort keys and columns", function()
  local names = { "name", "count", "where" }

  it("parse columns by name or 0-based index, ascending by default", function()
    assert.same(
      { { column = 1, direction = "desc" }, { column = 0, direction = "asc" } },
      results.parse_sort("count desc, name", names)
    )
    assert.same({ { column = 2, direction = "asc" } }, results.parse_sort("2", names))
    assert.same({}, results.parse_sort("", names))
    assert.matches("No column 3", select(2, results.parse_sort("3", names)))
    assert.equals("count desc, name asc", results.describe_sort(results.parse_sort("count desc, name", names), names))
  end)

  it("project nothing for all the columns in their order", function()
    assert.same({ 1, 0 }, results.parse_columns("count, name", names))
    assert.is_false(results.parse_columns("name, count, where", names))
    assert.is_false(results.parse_columns(" ", names))
    assert.matches("No column", select(2, results.parse_columns("name, nope", names)))
    assert.same({ { 2, "x" } }, results.project_tuples({ { "x", 1, 2 } }, { 2, 0 }))
  end)
end)

describe("raw results", function()
  local errors, notify, select_ui, bqrs, page_size, threshold

  local function load()
    results.load(
      { bqrs_path = bqrs, query_path = "/q.ql" },
      { ["result-sets"] = { { name = "#select", rows = #rows } } }
    )
  end

  before_each(function()
    bqrs = vim.fn.tempname() .. ".bqrs"
    vim.fn.writefile({}, bqrs)
    cli.calls, files, errors = {}, {}, {}
    page_size, threshold = config.values.results.page_size, config.values.results.large_threshold
    config.values.results.page_size = 2
    results.clear_cache()
    notify, select_ui = vim.notify, vim.ui.select
    vim.notify = function(msg, level)
      if level == vim.log.levels.ERROR then
        table.insert(errors, msg)
      end
    end
    load()
  end)

  after_each(function()
    vim.notify, vim.ui.select = notify, select_ui
    config.values.results.page_size, config.values.results.large_threshold = page_size, threshold
  end)

  it("sort by several columns, reusing the sorted copy", function()
    results.sort "count desc, name"
    assert.equals(1, #calls "sort")
    assert.equals("--sort-key=1,0", calls("sort")[1][5])
    assert.equals("--sort-direction=desc,asc", calls("sort")[1][6])
    assert.same({ "get_x 100 d", "baz qux 33 c" }, shown())
    assert.equals("Sort:     count desc, name asc", header "Sort:")
    results.sort ""
    assert.same({ "foo 10 a", "bar 2 b" }, shown())
    assert.is_nil(header "Sort:")
    results.sort "1 desc, 0"
    assert.equals(1, #calls "sort")
    assert.same({ "get_x 100 d", "baz qux 33 c" }, shown())
    results.sort("name", "desc")
    assert.equals(2, #calls "sort")
    assert.same({ "get_x 100 d", "foo 10 a" }, shown())
  end)

  it("filter in memory from one decoding of the result set", function()
    results.filter "count > 5"
    assert.same({ "foo 10 a", "baz qux 33 c" }, shown())
    assert.equals("Page:     1/2 (results 1-2 of 3, filtered from 4)", header "Page:")
    results.next_page()
    assert.same({ "get_x 100 d" }, shown())
    results.filter "name !~ ^get"
    assert.equals("Filter:   count > 5 and name !~ ^get", header "Filter:")
    assert.same({ "foo 10 a", "baz qux 33 c" }, shown())
    assert.equals("Page:     1/1 (results 1-2 of 2, filtered from 4)", header "Page:")
    assert.equals(1, #calls "decode-all")
  end)

  it("keep the view as it was when no row meets the filter", function()
    results.filter "count > 5"
    results.filter "where = z"
    assert.same({ "No rows of #select meet count > 5 and where = z" }, errors)
    assert.equals("Filter:   count > 5", header "Filter:")
    results.filter "where = d"
    assert.same({ "get_x 100 d" }, shown())
    assert.equals(1, #calls "decode-all")
  end)

  it("sort, then filter, then show the columns chosen", function()
    results.filter "count < 50"
    results.columns "where, name"
    assert.same({ "a foo", "b bar" }, shown())
    assert.same({ "where", "name" }, panel.rendered.columns["#select"])
    assert.equals("Columns:  where, name", header "Columns:")
    -- filtering by a hidden column
    results.filter "count != 2"
    assert.same({ "a foo", "c baz qux" }, shown())
    results.sort "name"
    assert.same({ "c baz qux", "a foo" }, shown())
    results.unfilter(2)
    assert.same({ "b bar", "c baz qux" }, shown())
    results.reset()
    assert.same({ "foo 10 a", "bar 2 b" }, shown())
    assert.is_nil(header "Filter:" or header "Sort:" or header "Columns:")
  end)

  it("start over on another result set", function()
    results.sort "count"
    results.filter "count > 5"
    results.choose_result_set "#select"
    local state = panel.panels[1].state
    assert.is_nil(state.sort or state.where or state.projection or state.filtered)
    assert.same({ "foo 10 a", "bar 2 b" }, shown())
  end)

  it("ask before sorting or filtering large result sets", function()
    config.values.results.large_threshold = 3
    local prompts = {}
    vim.ui.select = function(_, opts, cb)
      table.insert(prompts, opts.prompt)
      cb "No"
    end
    results.sort "count"
    results.filter "count > 5"
    assert.same({ "#select has 4 rows, sort it anyway?", "#select has 4 rows, filter it anyway?" }, prompts)
    assert.equals(0, #calls "sort" + #calls "decode-all")
    assert.is_nil(header "Sort:" or header "Filter:")
    -- projecting needs neither
    results.columns "name"
    assert.equals(2, #prompts)
    config.values.results.large_threshold = false
    results.sort "count"
    assert.equals(1, #calls "sort")
  end)

  it("tell about bad columns and non-raw results", function()
    results.sort "nope"
    results.columns "name, nope"
    results.filter "count ~ \\("
    assert.equals(3, #errors)
    panel.panels[1].state.kind = "sarif"
    results.filter "count > 1"
    results.reset()
    assert.same("Only raw results can be filtered", errors[4])
    assert.same("Only raw results can be sorted, filtered or projected", errors[5])
  end)
end)
