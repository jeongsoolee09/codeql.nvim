local codeql = require "codeql"
local config = require "codeql.config"
local queryserver = require "codeql.queryserver"
local util = require "codeql.util"

describe("running queries", function()
  local saved, ran, errors

  before_each(function()
    saved = {
      database = config.database,
      run_query = queryserver.run_query,
      resolve = util.resolve_library_path,
      query_info = util.query_info,
      notify = vim.notify,
    }
    ran, errors = {}, {}
    queryserver.run_query = function(opts)
      table.insert(ran, vim.fs.basename(opts.query))
    end
    util.resolve_library_path = function()
      return { libraryPath = {}, dbscheme = "x.dbscheme" }
    end
    util.query_info = function()
      return {}
    end
    vim.notify = function(msg, level)
      if level == vim.log.levels.ERROR then
        table.insert(errors, msg)
      end
    end
  end)

  after_each(function()
    config.database = saved.database
    queryserver.run_query, util.resolve_library_path = saved.run_query, saved.resolve
    util.query_info, vim.notify = saved.query_info, saved.notify
    vim.cmd "silent! %bwipeout!"
  end)

  local function query_in(name)
    vim.cmd.edit(vim.fn.tempname() .. "/" .. name)
    codeql.query(false, { 1, 1, 1, 1 })
  end

  it("runs queries and quick evaluates libraries", function()
    config.database = { path = "/db" }
    query_in "Foo.ql"
    query_in "Lib.qll"
    assert.same({ "Foo.ql", "Lib.qll" }, ran)
    assert.same({}, errors)
  end)

  it("says when the buffer isn't QL, before looking for a database", function()
    config.database = nil
    query_in "index.js"
    assert.same({}, ran)
    assert.same({ "Not a QL buffer" }, errors)
  end)
end)
