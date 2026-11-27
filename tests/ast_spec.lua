local ast = require "codeql.ast"

describe("the AST viewer", function()
  local source, other

  before_each(function()
    source = vim.api.nvim_create_buf(true, true)
    other = vim.api.nvim_create_buf(true, true)
    vim.api.nvim_set_current_buf(source)
    ast._entries[source].results = { lines = { "[TopLevel]", "  [ExprStmt]" } }
  end)

  after_each(function()
    vim.cmd "silent! only!"
    vim.cmd "silent! %bwipeout!"
  end)

  it("shows the AST in another window, beside the source", function()
    vim.cmd "vsplit"
    local other_win = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(other_win, other)
    vim.wo[other_win].number = true
    vim.cmd "wincmd p"
    local source_win = vim.api.nvim_get_current_win()

    local display = ast.open(source)
    assert.equals(2, #vim.api.nvim_tabpage_list_wins(0))
    assert.equals(source_win, vim.api.nvim_get_current_win())
    assert.equals(display, vim.api.nvim_win_get_buf(other_win))
    assert.same({ "[TopLevel]", "  [ExprStmt]" }, vim.api.nvim_buf_get_lines(display, 0, -1, false))
    assert.is_false(vim.wo[other_win].number)
    ast.open(source)
    assert.equals(2, #vim.api.nvim_tabpage_list_wins(0))

    -- CTRL-^ shows what the window showed before, as it was
    vim.api.nvim_set_current_win(other_win)
    vim.cmd "buffer #"
    assert.equals(other, vim.api.nvim_win_get_buf(other_win))
    assert.is_true(vim.wo[other_win].number)

    -- and showing the AST again goes back to that window
    vim.api.nvim_set_current_win(source_win)
    ast.open(source)
    assert.equals(display, vim.api.nvim_win_get_buf(other_win))
    assert.equals(2, #vim.api.nvim_tabpage_list_wins(0))

    -- nor do the AST's window options leak to other buffers
    vim.api.nvim_set_current_win(other_win)
    vim.cmd "enew"
    assert.is_true(vim.wo[other_win].number)
  end)

  it("splits the window of the source when there's no other one", function()
    local display = ast.open(source)
    assert.equals(2, #vim.api.nvim_tabpage_list_wins(0))
    assert.equals(source, vim.api.nvim_get_current_buf())
    assert.equals(1, #vim.fn.win_findbuf(display))
  end)
end)
