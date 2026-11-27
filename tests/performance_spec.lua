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
