local performance = require "codeql.performance"

describe("the performance of a query run", function()
  local dir, lib

  before_each(function()
    dir = vim.fn.tempname()
    vim.fn.mkdir(dir, "p")
    dir = vim.fn.resolve(dir)
    lib = dir .. "/Lib.qll"
    vim.fn.writefile({ "predicate p() { any() }", "", "predicate q() { p() }" }, lib)
    vim.fn.writefile({}, dir .. "/log.jsonl")
    vim.fn.writefile({
      vim.json.encode { predicateName = "p", millis = 5, position = lib .. ":1,11-1,11" },
      vim.json.encode { predicateName = "q", millis = 9, position = lib .. ":3,11-3,11" },
    }, dir .. "/log.jsonl.summary.jsonl")
  end)

  after_each(function()
    vim.cmd "silent! only!"
    vim.cmd "silent! %bwipeout!"
  end)

  local function table_window()
    performance.summary { log_path = dir .. "/log.jsonl", query = "/q/Foo.ql" }
    return vim.api.nvim_get_current_win()
  end

  local function windows()
    return #vim.api.nvim_tabpage_list_wins(0)
  end

  it("shows predicates in another window, keeping the table", function()
    vim.cmd "edit /tmp/a.ql"
    local query_win = vim.api.nvim_get_current_win()
    local win = table_window()
    -- the slowest first
    vim.api.nvim_win_set_cursor(win, { 3, 0 })
    vim.api.nvim_feedkeys(vim.keycode "<CR>", "mx", false)
    assert.equals(query_win, vim.api.nvim_get_current_win())
    assert.equals(lib, vim.api.nvim_buf_get_name(0))
    assert.same({ 3, 10 }, vim.api.nvim_win_get_cursor(0))
    assert.equals("codeql://performance", vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(win)))

    -- even when the window it was opened from is gone
    vim.api.nvim_set_current_win(win)
    vim.cmd "vsplit"
    vim.cmd "close"
    vim.api.nvim_win_set_cursor(win, { 4, 0 })
    vim.api.nvim_feedkeys(vim.keycode "<CR>", "mx", false)
    assert.equals(query_win, vim.api.nvim_get_current_win())
    assert.same({ 1, 10 }, vim.api.nvim_win_get_cursor(0))
    assert.equals(2, windows())
  end)

  it("splits for predicates when the table is alone", function()
    local win = table_window()
    vim.cmd "only"
    vim.api.nvim_win_set_cursor(win, { 3, 0 })
    vim.api.nvim_feedkeys(vim.keycode "<CR>", "mx", false)
    assert.equals(2, windows())
    assert.equals(lib, vim.api.nvim_buf_get_name(0))
    assert.equals("codeql://performance", vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(win)))
  end)
end)

describe("the hotspots of a query run", function()
  local join = "    {2} r1 = JOIN x WITH x ON FIRST 1 OUTPUT Lhs.0, Rhs.1"
  local lib
  local after = function()
    return {
      { predicateName = "D::cached/0#ffffffff", evaluationStrategy = "CACHE_HIT", resultSize = 1 },
      {
        predicateName = "A::p/1#aaaaaaaa",
        raHash = "ha",
        millis = 900,
        resultSize = 10,
        dependencies = { x = "hx" },
        position = lib .. ":3,11-3,11",
        ra = { pipeline = { join, "    {1} r2 = SCAN r1 OUTPUT In.0", "    return r2" } },
        -- over two iterations
        pipelineRuns = {
          { raReference = "pipeline", counts = { 6000, 6 } },
          { raReference = "pipeline", counts = { 4000, 4 } },
        },
      },
      { predicateName = "x", raHash = "hx", evaluationStrategy = "EXTENSIONAL", resultSize = 100 },
      {
        predicateName = "B::q/0#bbbbbbbb",
        millis = 5,
        resultSize = 3,
        dependencies = { x = "hx" },
        ra = { pipeline = { "    {1} r1 = SCAN x OUTPUT In.0", "    return r1" } },
        pipelineRuns = { { raReference = "pipeline", counts = { 3 } } },
      },
      { predicateName = "D::empty/0#eeeeeeee", evaluationStrategy = "SENTINEL_EMPTY", dependencies = { x = "hx" } },
    }
  end
  local before = {
    {
      predicateName = "A::p/1#cccccccc",
      millis = 50,
      resultSize = 10,
      dependencies = { x = "hx2" },
      ra = { pipeline = { join, "    return r1" } },
      pipelineRuns = { { raReference = "pipeline", counts = { 20 } } },
    },
    { predicateName = "x", raHash = "hx2", evaluationStrategy = "EXTENSIONAL", resultSize = 100 },
    { predicateName = "C::gone/0#dddddddd", millis = 7, resultSize = 1 },
    { predicateName = "D::cached/0#eeeeeeee", millis = 3, resultSize = 1 },
  }

  before_each(function()
    local dir = vim.fn.resolve(vim.fn.tempname())
    vim.fn.mkdir(dir, "p")
    lib = dir .. "/Lib.qll"
    vim.fn.writefile({ "import javascript", "", "predicate p(int x) { x = 1 }" }, lib)
  end)

  after_each(function()
    vim.cmd "silent! only!"
    vim.cmd "silent! %bwipeout!"
  end)

  it("tells the step making the most tuples, and how many times as many as its relation reads or makes", function()
    local events = after()
    -- the same relation evaluated again, with more tuples from a larger input
    table.insert(events, {
      predicateName = "A::p/1#ffffffff",
      millis = 0,
      resultSize = 0,
      dependencies = { y = "hy" },
      ra = { pipeline = { "    {1} r1 = SCAN y OUTPUT In.0", "    return r1" } },
      pipelineRuns = { { raReference = "pipeline", counts = { 50000 } } },
    })
    table.insert(
      events,
      { predicateName = "y", raHash = "hy", evaluationStrategy = "EXTENSIONAL", resultSize = 100000 }
    )
    local rows =
      performance.sort(performance.against(performance.blowups(events), performance.blowups(before)), "blowup")
    assert.are.same(
      { "A::p/1#aaaaaaaa", "B::q/0#bbbbbbbb", "C::gone/0#dddddddd", "D::cached/0#eeeeeeee" },
      vim.tbl_map(function(row)
        return row.name
      end, rows)
    )
    local a = rows[1]
    -- the counts summed over the iterations, over the larger of its input and its result
    assert.are.same({ 10000, 100, join }, { a.peak, a.blowup, a.step })
    -- the same relation compiled again, by its name without hashes
    assert.are.same({ 20, 50 }, { a.before.peak, a.before.millis })
    assert.is_nil(rows[2].before)
    assert.are.same({ true, true }, { rows[3].gone, rows[4].gone })
    -- read from the cache
    assert.are.same({ nil, true }, { rows[3].cached, rows[4].cached })
    assert.are.same(
      { "×100", "×2.5", "×0.0" },
      { performance.times(100), performance.times(2.5), performance.times(0.03) }
    )
    -- by time, the relations not evaluated last
    performance.sort(rows, "time")
    assert.are.same({ "A::p/1#aaaaaaaa", "B::q/0#bbbbbbbb", "C::gone/0#dddddddd", "D::cached/0#eeeeeeee" }, {
      rows[1].name,
      rows[2].name,
      rows[3].name,
      rows[4].name,
    })
    -- by the change, among the others
    performance.sort(rows, "change")
    assert.are.same({ "A::p/1#aaaaaaaa", "C::gone/0#dddddddd", "B::q/0#bbbbbbbb" }, {
      rows[1].name,
      rows[2].name,
      rows[3].name,
    })
  end)

  it("compares the runs of a query with the pinned baseline, telling cold runs", function()
    local history = require("codeql.history").entries()
    local function log()
      local path = vim.fn.tempname()
      vim.fn.writefile({}, path)
      return path
    end
    local base = { query = "/q/Foo.ql", epoch = 0, log_path = log(), cold = true }
    local middle = { query = "/q/Foo.ql", epoch = 0, log_path = log() }
    local run = { query = "/q/Foo.ql", epoch = 0, log_path = log(), cold = true }
    local other = { query = "/q/Bar.ql", epoch = 0, log_path = log() }
    local summary_events = performance.summary_events
    performance.summary_events = function(entry, callback)
      callback(entry == run and after() or before)
    end
    local ok, err = pcall(function()
      vim.list_extend(history, { base, middle, other, run })
      assert.are.equal(middle, performance.previous(run))
      performance.pin(base)
      assert.are.equal(base, performance.previous(run))
      -- itself, and the runs of other queries, compare with the run before
      assert.is_nil(performance.previous(base))
      assert.is_nil(performance.previous(other))
      performance.hotspots(run)
      local title = vim.api.nvim_get_current_line()
      vim.api.nvim_buf_call(vim.fn.bufnr "codeql://hotspots", function()
        title = vim.fn.getline(1)
      end)
      assert.is_truthy(title:find(" cold: ", 1, true))
      assert.is_truthy(title:find("cold (baseline)", 1, true))
      -- both cold: nothing to tell about the cache
      assert.is_falsy(title:find("run-cold", 1, true))
      vim.api.nvim_feedkeys("b", "x", false)
      assert.are.equal(run, performance.baseline)
      performance.pin(run)
      assert.is_nil(performance.baseline)
      performance.hotspots(run)
      title = vim.fn.getline(1)
      assert.is_falsy(title:find("(baseline)", 1, true))
      -- read from the cache, warm
      assert.is_truthy(title:find("run-cold for comparable times", 1, true))
    end)
    performance.baseline = nil
    performance.summary_events = summary_events
    for i = #history, 1, -1 do
      if vim.tbl_contains({ base, middle, run, other }, history[i]) then
        table.remove(history, i)
      end
    end
    assert(ok, err)
  end)

  it("lists the relations by their blowup beside the run before, going to their QL and RA", function()
    local summary_events = performance.summary_events
    local run, previous = { query = "/q/Foo.ql", epoch = 0 }, { query = "/q/Foo.ql", epoch = 0 }
    performance.summary_events = function(entry, callback)
      callback(entry == run and after() or before)
    end
    vim.cmd "edit /tmp/a.ql"
    local ok, err = pcall(function()
      performance.hotspots(run, previous)
      local buf = vim.api.nvim_get_current_buf()
      assert.are.equal("codeql://hotspots", vim.api.nvim_buf_get_name(buf))
      local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
      assert.is_truthy(lines[1]:find("1 of 2 blow up ×50 or more", 1, true))
      assert.are.equal("   ×100     10k      10    900 ms│    ×0.2      20     50 ms│ A::p/1#aaaaaaaa", lines[3])
      assert.is_truthy(lines[4]:find("new", 1, true))
      assert.is_truthy(lines[5]:find "^ *gone")
      assert.is_truthy(lines[6]:find "^ *cached")
      assert.is_truthy(lines[1]:find("which computed 1 read from the cache now", 1, true))
      local function groups(row)
        local out = {}
        local ns = vim.api.nvim_create_namespace "codeql_hotspots"
        for _, m in ipairs(vim.api.nvim_buf_get_extmarks(buf, ns, { row, 0 }, { row, -1 }, { details = true })) do
          out[#out + 1] = lines[row + 1]:sub(m[3] + 1, m[4].end_col):gsub("^ +", "") .. "=" .. m[4].hl_group
        end
        return out
      end
      -- blowing up, and slower than before
      assert.is_true(vim.tbl_contains(groups(2), "×100=DiagnosticWarn"))
      assert.is_true(vim.tbl_contains(groups(2), "900 ms=DiagnosticError"))
      -- the step blowing up in its RA, without an x-ray
      vim.api.nvim_win_set_cursor(0, { 3, 0 })
      vim.api.nvim_feedkeys("r", "x", false)
      assert.are.equal("codeql://performance-ra", vim.api.nvim_buf_get_name(0))
      assert.are.equal(join, vim.api.nvim_get_current_line())
      -- its QL, in the window showing it
      vim.cmd("buffer " .. buf)
      vim.cmd("aboveleft split " .. vim.fn.fnameescape(lib))
      local lib_win = vim.api.nvim_get_current_win()
      vim.cmd "wincmd p"
      -- the previous window being another one
      vim.cmd "belowright new"
      vim.cmd "wincmd p"
      vim.api.nvim_win_set_cursor(0, { 3, 0 })
      vim.api.nvim_feedkeys(vim.keycode "<CR>", "x", false)
      assert.are.equal(lib_win, vim.api.nvim_get_current_win())
      assert.are.equal(3, vim.api.nvim_win_get_cursor(0)[1])
      -- sorted by time
      vim.api.nvim_set_current_win(vim.fn.bufwinid(buf))
      vim.api.nvim_feedkeys("s", "x", false)
      lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
      assert.is_truthy(lines[1]:find("sorted by time", 1, true))
      assert.is_truthy(lines[5]:find("C::gone", 1, true))
    end)
    performance.summary_events = summary_events
    assert(ok, err)
  end)
end)
