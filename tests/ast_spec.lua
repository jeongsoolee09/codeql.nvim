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

  describe("visiting nodes", function()
    local source_win, display, notified

    local function node(label, line, column)
      return { label = label, location = { startLine = line, startColumn = column, endLine = line, endColumn = column } }
    end

    before_each(function()
      vim.api.nvim_buf_set_lines(source, 0, -1, false, { "", 'require("./commands.js");' })
      source_win = vim.api.nvim_get_current_win()
      display = ast.open(source)
      vim.bo[display].modifiable = true
      vim.api.nvim_buf_set_lines(display, 0, -1, false, { "a", "b", "c" })
      ast._entries[source].tree2buf =
        { node("[VarRef] require", 2, 1), node("(Arguments)", 0, 0), node("[Literal]", 2, 9) }
      vim.api.nvim_set_current_win(vim.fn.win_findbuf(display)[1])
      notified = nil
      vim.notify = function(msg, level)
        notified = { msg, level }
      end
    end)

    after_each(function()
      vim.notify = vim.api.nvim_notify
    end)

    it("puts the cursor on the node's first character", function()
      vim.api.nvim_win_set_cursor(0, { 3, 0 })
      ast.goto_node(source)
      assert.equals(source_win, vim.api.nvim_get_current_win())
      assert.same({ 2, 8 }, vim.api.nvim_win_get_cursor(source_win))
    end)

    it("says so when a node has no location", function()
      vim.api.nvim_win_set_cursor(source_win, { 2, 3 })
      vim.api.nvim_win_set_cursor(0, { 2, 0 })
      ast.goto_node(source)
      assert.same({ "Node (Arguments) has no location", vim.log.levels.ERROR }, notified)
      assert.same({ 2, 3 }, vim.api.nvim_win_get_cursor(source_win))
    end)

    it("follows the node at point in the source", function()
      vim.api.nvim_win_set_cursor(0, { 1, 0 })
      ast.highlight_node(source)
      assert.same({ 2, 0 }, vim.api.nvim_win_get_cursor(source_win))
      vim.api.nvim_win_set_cursor(0, { 2, 0 })
      ast.highlight_node(source)
      assert.same({ 2, 0 }, vim.api.nvim_win_get_cursor(source_win))
    end)
  end)

  it("says it's on its way", function()
    local codeql = require "codeql"
    local run, notify = codeql.run_templated_query, vim.notify
    local ran, notified
    codeql.run_templated_query = function(...)
      ran = { ... }
    end
    vim.notify = function(msg)
      notified = msg
    end
    vim.api.nvim_buf_set_name(source, "ql://db/src/index.js")
    codeql.run_print_ast()
    assert.same({ "printAst", "db/src/index.js" }, ran)
    assert.equals("Cooking up AST for index.js, please hold.", notified)
    -- and so does a CFG
    codeql.run_print_cfg()
    assert.same({ "printCfg", "db/src/index.js" }, ran)
    assert.equals("Cooking up CFG for index.js, please hold.", notified)
    -- and so does a local flow graph, of the function at the cursor or at a node
    codeql.run_templated_query = function(name, fname, on_done, opts)
      ran = { name, fname, on_done or false, opts }
    end
    vim.api.nvim_win_set_cursor(0, { 1, 0 })
    codeql.run_print_local_flow()
    local cursor_ran, cursor_notified = ran, notified
    codeql.run_print_local_flow("db/src/lib.js", { 7, 1 })
    codeql.run_templated_query, vim.notify = run, notify
    assert.same({ "printLocalFlow", "db/src/index.js", false, { position = { 1, 1 } } }, cursor_ran)
    assert.equals("Cooking up local flow for index.js:1, please hold.", cursor_notified)
    assert.same({ "printLocalFlow", "db/src/lib.js", false, { position = { 7, 1 } } }, ran)
  end)
end)
