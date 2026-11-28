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

  it("runs a query cold after clearing the cache of the database, and not when it can't", function()
    config.database = { path = "/db" }
    local clear_cache, cleared, opts = queryserver.clear_cache, {}, nil
    local ok_to_clear = false
    queryserver.clear_cache = function(db, cb)
      table.insert(cleared, db)
      cb(ok_to_clear)
    end
    queryserver.run_query = function(o)
      opts = o
      table.insert(ran, vim.fs.basename(o.query))
    end
    local ok, err = pcall(function()
      vim.cmd.edit(vim.fn.tempname() .. "/Foo.ql")
      codeql.run_query_cold()
      assert.same({ "/db" }, cleared)
      assert.same({}, ran)
      ok_to_clear = true
      codeql.run_query_cold()
      assert.same({ "Foo.ql" }, ran)
      assert.is_true(opts.cold)
      codeql.run_query()
      assert.same({ "/db", "/db" }, cleared)
      assert.is_nil(opts.cold)
    end)
    queryserver.clear_cache = clear_cache
    assert(ok, err)
  end)

  it("runs templated queries at the cursor, or at a given position", function()
    config.database = { path = "/db" }
    local resolve_qlpacks, is_file, opts = util.resolve_qlpacks, util.is_file, nil
    util.resolve_qlpacks = function()
      return { ["codeql/javascript-all"] = { "/packs/js" } }
    end
    util.is_file = function()
      return true
    end
    queryserver.run_query = function(o)
      opts = o
    end
    local ok, err = pcall(function()
      vim.cmd.edit(vim.fn.tempname() .. "/a.js")
      vim.api.nvim_buf_set_lines(0, 0, -1, false, { "", "  foo()" })
      vim.api.nvim_win_set_cursor(0, { 2, 2 })
      codeql.run_templated_query("printCfg", "src/a.js")
      assert.equals("/packs/js/printCfg.ql", opts.query)
      assert.same(
        { selectedSourceFile = "/src/a.js", selectedSourceLine = "2", selectedSourceColumn = "3" },
        opts.templateValues
      )
      assert.is_nil(opts.position)
      codeql.run_templated_query("printLocalFlow", "src/a.js", nil, { position = { 7, 5 } })
      assert.same(
        { selectedSourceFile = "/src/a.js", selectedSourceLine = "7", selectedSourceColumn = "5" },
        opts.templateValues
      )
      assert.same({ 7, 5 }, opts.position)
    end)
    util.resolve_qlpacks, util.is_file = resolve_qlpacks, is_file
    assert(ok, err)
  end)

  it("says when the buffer isn't QL, before looking for a database", function()
    config.database = nil
    query_in "index.js"
    assert.same({}, ran)
    assert.same({ "Not a QL buffer" }, errors)
  end)
end)
