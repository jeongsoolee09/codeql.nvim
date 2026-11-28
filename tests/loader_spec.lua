-- a loader of its own, which renders to this panel
local panel = { render = function() end }
package.loaded["codeql.panel"] = panel
package.loaded["codeql.loader"] = nil
local loader = require "codeql.loader"

describe("loading SARIF", function()
  local home, rendered, errors
  local notify = vim.notify

  before_each(function()
    home = vim.env.HOME
    vim.env.HOME = vim.fn.tempname()
    vim.fn.mkdir(vim.env.HOME, "p")
    rendered, errors = {}, {}
    panel.render = function(opts)
      table.insert(rendered, opts)
    end
    vim.notify = function(msg, level)
      if level == vim.log.levels.ERROR then
        table.insert(errors, msg)
      end
    end
  end)

  after_each(function()
    vim.env.HOME, vim.notify = home, notify
  end)

  it("expands ~ in the path", function()
    vim.fn.writefile({ vim.json.encode { runs = { { results = {} } } } }, vim.env.HOME .. "/r.sarif")
    loader.load_sarif_results "~/r.sarif"
    assert.equals(1, #rendered)
    assert.same({}, errors)
  end)

  it("tells about missing files rather than showing no results", function()
    loader.load_sarif_results "~/missing.sarif"
    assert.same({}, rendered)
    assert.equals(1, #errors)
    assert.matches("missing%.sarif", errors[1])
  end)
end)

describe("query results", function()
  local rendered, messages
  local notify = vim.notify

  before_each(function()
    rendered, messages = {}, {}
    panel.render = function(opts)
      table.insert(rendered, opts or {})
    end
    vim.notify = function(msg)
      table.insert(messages, msg)
    end
  end)

  after_each(function()
    vim.notify = notify
  end)

  local function no_results(query)
    loader.process_results(
      { bqrs_path = "results.bqrs", query_path = "/queries/" .. query },
      { ["result-sets"] = { { name = "#select", rows = 0 } }, ["compatible-query-kinds"] = { "Table" } }
    )
  end

  it("show that a query has none", function()
    no_results "Foo.ql"
    assert.equals(1, #rendered)
    assert.same({ "No results for /queries/Foo.ql" }, messages)
  end)

  it("leave the panel alone when a source file has no definitions or references", function()
    no_results "localDefinitions.ql"
    no_results "localReferences.ql"
    assert.same({}, rendered)
    assert.same({}, messages)
  end)

  it("tell templated queries whether they resolved anything", function()
    local done = {}
    local function on_done(ok)
      table.insert(done, ok)
    end
    local opts = { bqrs_path = "results.bqrs", query_path = "/queries/localDefinitions.ql", on_done = on_done }
    loader.process_results(opts, { ["result-sets"] = { { name = "#select", rows = 0 } } })
    loader.process_results(opts, vim.NIL)
    local cli = require "codeql.cliserver"
    local run_async = cli.runAsync
    cli.runAsync = function(_, callback)
      callback ""
    end
    loader.process_results(opts, { ["result-sets"] = { { name = "#select", rows = 1 } } })
    cli.runAsync = run_async
    vim.wait(100, function()
      return #done == 3
    end)
    -- results that can't be decoded aren't resolved
    assert.same({ true, false, false }, done)
  end)

  it("leave the panel alone when there's no AST to print", function()
    no_results "printAst.ql"
    assert.same({}, rendered)
    assert.same({ "No results for /queries/printAst.ql" }, messages)
  end)

  local function results(query)
    local cli = require "codeql.cliserver"
    local run_async, decoded = cli.runAsync, nil
    cli.runAsync = function(cmd)
      decoded = cmd
    end
    loader.process_results(
      { bqrs_path = "results.bqrs", query_path = "/queries/" .. query },
      { ["result-sets"] = { { name = "#select", rows = 15 } }, ["compatible-query-kinds"] = { "Table" } }
    )
    cli.runAsync = run_async
    assert.is_not_nil(decoded)
  end

  it("tell how many there are", function()
    results "Foo.ql"
    assert.same({ "Processing 15 results for /queries/Foo.ql" }, messages)
  end)

  it("let an AST or a CFG show up by itself", function()
    results "printAst.ql"
    assert.same({}, rendered)
    results "printCfg.ql"
    results "printLocalFlow.ql"
    assert.same({}, messages)
  end)
end)
