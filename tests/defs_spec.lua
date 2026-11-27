local codeql = require "codeql"
local config = require "codeql.config"
local defs = require "codeql.defs"

describe("source archive xrefs", function()
  local runs, messages
  local run_templated_query, notify = codeql.run_templated_query, vim.notify

  -- queries finish when told to, with whether they succeeded
  local function finish(i, ok)
    runs[i].on_done(ok)
  end

  before_each(function()
    defs.clear_cache()
    runs, messages = {}, {}
    config.database.path = "/db"
    config.values.xref = { resolve_on_visit = false, timeout = 1000 }
    codeql.run_templated_query = function(name, fname, on_done)
      table.insert(runs, { name = name, fname = fname, on_done = on_done })
      return true
    end
    vim.notify = function(msg)
      table.insert(messages, msg)
    end
  end)

  after_each(function()
    codeql.run_templated_query, vim.notify = run_templated_query, notify
    config.database.path = nil
    vim.cmd "silent! %bwipeout!"
  end)

  it("are resolved when first looked up, waiting for their query", function()
    vim.defer_fn(function()
      finish(1, true)
    end, 20)
    assert.is_true(defs.ensure("definitions", "src/a.js"))
    assert.same({ name = "localDefinitions", fname = "src/a.js" }, { name = runs[1].name, fname = runs[1].fname })
    assert.same({ "Resolving CodeQL definitions for a.js, please hold." }, messages)
    -- and only once
    assert.is_true(defs.ensure("definitions", "src/a.js"))
    assert.equals(1, #runs)
    -- references are resolved by a query of their own
    vim.defer_fn(function()
      finish(2, true)
    end, 20)
    assert.is_true(defs.ensure("references", "src/a.js"))
    assert.equals("localReferences", runs[2].name)
  end)

  it("wait for a query that is already running", function()
    assert.is_true(defs.resolve("definitions", "src/a.js"))
    vim.defer_fn(function()
      finish(1, true)
    end, 20)
    assert.is_true(defs.ensure("definitions", "src/a.js"))
    assert.equals(1, #runs)
  end)

  it("run a query again after it failed or took too long", function()
    vim.defer_fn(function()
      finish(1, false)
    end, 20)
    assert.is_false(defs.ensure("definitions", "src/a.js"))
    assert.equals(1, #messages)
    config.values.xref.timeout = 20
    assert.is_false(defs.ensure("definitions", "src/a.js"))
    assert.equals(2, #runs)
    assert.equals("Gave up resolving CodeQL definitions for a.js.", messages[#messages])
    -- the query given up on failing doesn't let a third run start beside the next
    assert.is_true(defs.resolve("definitions", "src/a.js"))
    finish(2, false)
    assert.is_true(defs.resolve("definitions", "src/a.js"))
    assert.equals(3, #runs)
    -- while it succeeding resolves them all the same
    finish(2, true)
    assert.is_true(defs.ensure("definitions", "src/a.js"))
    assert.equals(3, #runs)
  end)

  it("aren't resolved without a database or a query", function()
    config.database.path = nil
    assert.is_false(defs.ensure("definitions", "src/a.js"))
    assert.equals(0, #runs)
    assert.matches("without a database", messages[1])
    config.database.path = "/db"
    codeql.run_templated_query = function()
      return false
    end
    assert.is_false(defs.resolve("definitions", "src/a.js"))
    assert.is_nil(defs.resolved.definitions["src/a.js"])
    assert.is_false(defs.ensure("definitions", "src/a.js"))
    assert.equals(1, #messages)
  end)

  it("are looked up after they are resolved", function()
    local bufnr = vim.api.nvim_create_buf(true, false)
    vim.api.nvim_buf_set_name(bufnr, "ql://src/a.js")
    vim.api.nvim_set_current_buf(bufnr)
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, { "f(x)" })
    vim.defer_fn(function()
      local target = { fname = "/src/a.js", lnum = 1, range = { 1, 1 }, label = "f" }
      defs.cache.definitions["/src/a.js::1"] = { [{ 3, 3 }] = target }
      finish(1, true)
    end, 20)
    vim.api.nvim_win_set_cursor(0, { 1, 2 })
    defs.find_at_cursor "definitions"
    assert.equals(1, #runs)
    assert.same({ 1, 0 }, vim.api.nvim_win_get_cursor(0))
  end)

  it("are resolved as soon as a file is opened when asked to", function()
    local util = require "codeql.util"
    local function open(name)
      local bufnr = vim.api.nvim_create_buf(false, true)
      vim.api.nvim_buf_set_name(bufnr, name)
      vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, { "", "f(x)" })
      util.set_source_buffer_options(bufnr)
    end
    open "ql://src/a.js"
    assert.equals(0, #runs)
    config.values.xref.resolve_on_visit = true
    open "ql://src/b.js"
    assert.same({ "localDefinitions", "localReferences" }, { runs[1].name, runs[2].name })
    assert.equals("src/b.js", runs[1].fname)
  end)
end)
