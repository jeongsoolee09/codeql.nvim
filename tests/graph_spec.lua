local graph = require "codeql.graph"
local config = require "codeql.config"

local function write(text)
  local path = vim.fn.tempname() .. ".dot"
  vim.fn.writefile(vim.split(text, "\n", { plain = true }), path)
  return path
end

-- a dot file as written by `codeql bqrs interpret`
local dot = 'digraph {\n  compound=true;\n  0["label"="a\\\\n b"; ];\n  1["label"="say \\"hi\\""; ];\n  0 -> 1[];\n}\n'

-- a dot file of an if statement, with labelled branches
local diamond = table.concat({
  "digraph {",
  "  compound=true;",
  '  0["label"="if (x)"; ];',
  '  1["label"="then"; ];',
  '  2["label"="else"; ];',
  '  3["label"="join"; ];',
  '  0 -> 1["label"="true"; ];',
  '  0 -> 2["label"="false"; ];',
  "  1 -> 3[];",
  "  2 -> 3[];",
  "}",
}, "\n")

local function url(line)
  return { uri = "file:///src/a.js", startLine = line, startColumn = 1, endLine = line, endColumn = 3 }
end

local diamond_nodes = {
  { label = "if (x)", url = url(1) },
  { label = "then", url = url(2) },
  { label = "else", url = url(3) },
  { label = "join", url = url(4) },
}

describe("dot parsing", function()
  it("reads node labels by node, unescaped", function()
    assert.same({ "a\\n b", 'say "hi"' }, graph.dot_labels(dot))
    -- dot files not numbered from 0 like those of bqrs interpret
    assert.is_nil(graph.dot_labels 'digraph {\n  1["label"="a"; ];\n}\n')
  end)

  it("reads edges with their labels, unescaped", function()
    assert.same(
      { { from = 1, to = 2 }, { from = 2, to = 1, label = 'say "hi"' } },
      graph.dot_edges 'digraph {\n  0["label"="a"; ];\n  0 -> 1[];\n  1 -> 0["label"="say \\"hi\\""; ];\n}\n'
    )
  end)
end)

describe("graph nodes", function()
  it("are the distinct entities of the nodes result set", function()
    local a = url(2)
    assert.same(
      {
        { label = "call to f", url = a },
        { label = "entry of f", url = url(1) },
        { label = "nowhere" },
        { label = "g", url = { uri = "file:///src/b.js", startLine = 5, startColumn = 1, endLine = 5, endColumn = 2 } },
      },
      graph.bqrs_nodes {
        tuples = {
          { { id = 1, label = "f()", url = a }, "semmle.order", "1" },
          { { id = 2, label = "entry", url = url(1) }, "semmle.label", "entry of f" },
          { { id = 1, label = "f()" }, "semmle.label", "call to f" },
          { { id = 3, label = "nowhere", url = { uri = "file:///" } }, "semmle.label", "nowhere" },
          { { id = 4, label = "g", url = "file:///src/b.js:5:1:5:2" } },
        },
      }
    )
  end)

  it("are only known when they match the dot nodes in order", function()
    local nodes = { { label = "a\\n      b", url = url(1) }, { label = 'say "hi"' } }
    -- whitespace is collapsed in dot labels
    assert.same(nodes, graph.match_nodes(dot, nodes))
    assert.is_nil(graph.match_nodes(dot, { nodes[2], nodes[1] }))
    assert.is_nil(graph.match_nodes(dot, { nodes[2] }))
  end)

  it("are located by their range and label, or else as the innermost one around a position", function()
    local function at(label, sl, sc, el, ec)
      return {
        label = label,
        url = { uri = "file:///a.js", startLine = sl, startColumn = sc, endLine = el, endColumn = ec },
      }
    end
    local nodes = {
      { label = "?" },
      at("f", 1, 1, 3, 1),
      at("[post update] req", 2, 5, 2, 7),
      at("req.body", 2, 5, 2, 12),
      at("req", 2, 5, 2, 7),
      at("x", 2, 6, 2, 6),
    }
    assert.equals(4, graph.located(nodes, { 2, 5, 2, 12 }))
    assert.equals(5, graph.located(nodes, { 2, 5, 2, 7, label = "req" }))
    assert.equals(3, graph.located(nodes, { 2, 5, 2, 7, label = "[post update] req" }))
    assert.equals(3, graph.located(nodes, { 2, 5, 2, 7 }))
    assert.equals(3, graph.located(nodes, { 2, 5 }))
    assert.equals(6, graph.located(nodes, { 2, 6 }))
    assert.equals(4, graph.located(nodes, { 2, 9 }))
    assert.equals(2, graph.located(nodes, { 3, 1 }))
    assert.is_nil(graph.located(nodes, { 4, 1 }))
  end)
end)

describe("graph layout", function()
  local function layout(successors)
    return vim.tbl_map(function(row)
      return {
        vim.tbl_map(function(node)
          return { node.id, node.lane, node.back }
        end, row.nodes),
        row.node,
        row.link or vim.NIL,
      }
    end, graph.layout(successors))
  end

  local function diagram(successors)
    return vim.tbl_map(function(row)
      return row.node
    end, graph.layout(successors))
  end

  local function rows(list)
    return vim.tbl_map(function(row)
      return row.node
    end, list)
  end

  it("splits branches off side by side and merges them back into the lane of their node", function()
    assert.same({
      { { { 1, 1, {} } }, "o-.", "| |" },
      { { { 2, 1, {} }, { 3, 2, {} } }, "o o", "| |" },
      { { { 4, 1, {} } }, "o-'", vim.NIL },
    }, layout { { 2, 3 }, { 4 }, { 4 }, {} })
  end)

  it("points loops back up", function()
    assert.same({
      { { { 1, 1, {} } }, "o", "|" },
      { { { 2, 1, {} } }, "o-.", "| |" },
      { { { 3, 1, { 2 } }, { 4, 2, {} } }, "o o", vim.NIL },
    }, layout { { 2 }, { 3, 4 }, { 2 }, {} })
  end)

  it("puts nodes without predecessors first, then unreachable cycles by node", function()
    assert.same({
      { { { 2, 1, {} } }, "o", "|" },
      { { { 1, 1, {} } }, "o", "" },
      { { { 3, 1, {} } }, "o", "|" },
      { { { 4, 1, { 3 } } }, "o", vim.NIL },
    }, layout { {}, { 1 }, { 4 }, { 3 } })
    assert.same({ { { { 1, 1, { 1 } } }, "o", vim.NIL } }, layout { { 1 } })
  end)

  it("passes lanes by nodes they don't end at", function()
    assert.same({ "o-.", "o |", "o |", "o-'" }, diagram { { 2, 4 }, { 3 }, { 4 }, {} })
  end)

  it("gives nested branches room not to cross the branches beside them", function()
    assert.same({ "o---.", "o-. o", "o o |", "o-'-'" }, diagram { { 2, 5 }, { 3, 4 }, { 6 }, { 6 }, { 6 }, {} })
    -- but not beyond where they join
    assert.same(
      { "o-.", "o o", "o-'-.", "o   o", "o---'" },
      diagram { { 2, 3 }, { 4 }, { 4 }, { 5, 6 }, { 7 }, { 7 }, {} }
    )
  end)

  it("finds labels from a node on, ignoring case unless asked not to", function()
    local labels = { "if (x)", "Then", "else", "join" }
    local order = { 1, 2, 3, 4 }
    assert.equals(2, graph.find(order, labels, "e", 2, 0))
    assert.equals(3, graph.find(order, labels, "e", 2, 1))
    assert.equals(2, graph.find(order, labels, "e", 3, 1))
    assert.equals(2, graph.find(order, labels, "e", 4, 1))
    assert.equals(3, graph.find(order, labels, "e", 4, -1))
    assert.equals(2, graph.find(order, labels, "T", 3, 0))
    assert.is_nil(graph.find(order, labels, "E", 1, 0))
    assert.equals(1, graph.find(order, labels, "(", 1, 1))
    assert.is_nil(graph.find(order, labels, "", 1, 0))
    -- only nodes drawn are searched, in the order they're drawn
    assert.equals(4, graph.find({ 4, 1 }, labels, "i", 1, 1))
    assert.is_nil(graph.find({ 1 }, labels, "join", 1, 0))
  end)

  it("folds away the nodes only reached through folded nodes", function()
    local g = graph.graph(diamond)
    -- the join is still reached through the other branch
    assert.same({ true, true, true, true }, graph.visible(g.successors, g.predecessors, { [2] = true }))
    assert.same({ [1] = true }, graph.visible(g.successors, g.predecessors, { [1] = true }))
    local view = graph.collapse(g, { [2] = true, [3] = true })
    assert.same({ [1] = true, [2] = true, [3] = true }, view.visible)
    assert.same({ [2] = 1, [3] = 1 }, view.hidden)
    assert.same({ "o-.", "o o" }, rows(view.rows))
    -- the graph itself stays as it is
    assert.same({ "o-.", "o o", "o-'" }, rows(g.rows))
    assert.same({}, graph.collapse(g, {}).hidden)
    -- cycles no node without predecessors leads to are reached from their first node
    local cycle = graph.graph 'digraph {\n  0["label"="a"; ];\n  1["label"="b"; ];\n  1 -> 0[];\n  0 -> 1[];\n}'
    assert.same({ [1] = true }, graph.visible(cycle.successors, cycle.predecessors, { [1] = true }))
  end)

  it("gives separate parts of a graph rows of their own", function()
    assert.same({
      { { { 1, 1, {} } }, "o", "" },
      { { { 2, 1, {} } }, "o", "|" },
      { { { 3, 1, {} } }, "o", vim.NIL },
    }, layout { {}, { 3 }, {} })
  end)
end)

describe("AST graphs", function()
  local function loc(line, column, end_line, end_column)
    return { uri = "file:///a.js", startLine = line, startColumn = column, endLine = end_line, endColumn = end_column }
  end

  local function item(label, location, ...)
    return { label = label, location = location, children = { ... } }
  end

  local roots = {
    item(
      '[CallExpr] f("x")',
      loc(1, 1, 1, 6),
      item("[VarRef] f", loc(1, 1, 1, 1)),
      item(
        "(Arguments)",
        { uri = "", startLine = 0, startColumn = 0, endLine = 0, endColumn = 0 },
        item('[Literal] "x"', loc(1, 3, 1, 5))
      )
    ),
    item("[ExprStmt] g;", loc(2, 1, 2, 2)),
  }

  it("are numbered in preorder, with the innermost node containing a position", function()
    local text, nodes, selected = graph.ast_graph(roots, { 1, 4 })
    assert.same({
      { label = '[CallExpr] f("x")', url = loc(1, 1, 1, 6) },
      { label = "[VarRef] f", url = loc(1, 1, 1, 1) },
      { label = "(Arguments)" },
      { label = '[Literal] "x"', url = loc(1, 3, 1, 5) },
      { label = "[ExprStmt] g;", url = loc(2, 1, 2, 2) },
    }, nodes)
    assert.same({ { from = 1, to = 2 }, { from = 1, to = 3 }, { from = 3, to = 4 } }, graph.dot_edges(text))
    -- labels survive being written to dot
    assert.same(nodes, graph.match_nodes(text, nodes))
    assert.equals(4, selected)
    assert.equals(1, select(3, graph.ast_graph(roots, { 1, 2 })))
    assert.is_nil(select(3, graph.ast_graph(roots, { 3, 1 })))
  end)

  it("are shown compact, each tree a part of its own", function()
    config.values.graph = { format = "text", follow_source = false, ast_direction = "down" }
    local bufnr = graph.open_ast(roots, "/src/a.js", { 1, 4 })
    local state = graph._state(bufnr)
    assert.equals("codeql-graph://ast-a.js", vim.api.nvim_buf_get_name(bufnr))
    assert.same({ 1, 5 }, state.graph.roots)
    assert.equals(4, state.selected)
    -- rows show node types, the selected node is described in full
    assert.same({
      "  o-.  [CallExpr]",
      "  o o  [VarRef] │ (Arguments)",
      "    o  [Literal]",
      "  o  [ExprStmt]",
      "",
      '  [Literal] "x"',
      "  Location: a.js:1",
    }, vim.list_slice(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false), 1, 7))
    assert.equals(' [Literal] "x"%#Comment#  a.js:1', vim.wo.winbar)
    vim.cmd "silent! %bwipeout!"
  end)

  it("are drawn from left to right, siblings one below the other", function()
    config.values.graph = { format = "text", follow_source = false }
    local notify, notified = vim.notify, {}
    vim.notify = function(msg)
      table.insert(notified, msg)
    end
    local bufnr = graph.open_ast(roots, "/src/a.js", { 1, 4 })
    local state = graph._state(bufnr)
    local function press(keys)
      vim.api.nvim_feedkeys(keys, "mx", false)
      return state.selected
    end
    assert.same({
      "  [CallExpr]─┬─[VarRef]",
      "             └─(Arguments)───[Literal]",
      "  [ExprStmt]",
      "",
      '  [Literal] "x"',
    }, vim.api.nvim_buf_get_lines(bufnr, 0, 5, false))
    assert.equals(4, state.selected)
    -- the cursor is on the label of the selected node
    assert.same({ 2, #"             └─(Arguments)───" }, vim.api.nvim_win_get_cursor(0))
    -- whose brackets aren't matched, which would only outshine it
    vim.cmd "runtime plugin/matchparen.vim"
    vim.cmd "doautocmd CursorMoved"
    assert.same({}, vim.fn.getmatches())
    assert.equals(3, press "h")
    assert.equals(1, press "h")
    assert.equals(2, press "l")
    assert.equals(3, press "j")
    assert.equals(3, press "j")
    assert.equals("No other sibling in that direction", notified[#notified])
    assert.equals(2, press "k")
    assert.equals(5, press "J")
    assert.equals(1, press "j" and press "k")
    -- moving the cursor to a row selects the nearest label
    vim.api.nvim_win_set_cursor(0, { 2, 0 })
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = bufnr })
    assert.equals(3, state.selected)
    vim.api.nvim_win_set_cursor(0, { 2, #"             └─(Arguments)──" })
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = bufnr })
    assert.equals(4, state.selected)
    press "t"
    assert.equals("down", state.direction)
    assert.equals("  o-.  [CallExpr]", vim.api.nvim_buf_get_lines(bufnr, 0, 1, false)[1])
    vim.notify = notify
    vim.cmd "silent! %bwipeout!"
  end)

  it("fold subtrees, unfolding them to select nodes inside", function()
    config.values.graph = { format = "text", follow_source = false }
    local bufnr = graph.open_ast(roots, "/src/a.js", { 2, 1 })
    local state = graph._state(bufnr)
    local function press(keys)
      vim.api.nvim_feedkeys(keys, "mx", false)
      return vim.api.nvim_buf_get_lines(bufnr, 0, state.height, false)
    end
    assert.equals(5, state.selected)
    assert.same({ "  [CallExpr] [+3]", "  [ExprStmt]" }, press "zM")
    -- the parent of a node selected inside a folded subtree is unfolded
    press "K"
    assert.equals(1, state.selected)
    assert.same({
      "  [CallExpr]─┬─[VarRef]",
      "             └─(Arguments) [+1]",
      "  [ExprStmt]",
    }, press "l")
    assert.equals(2, state.selected)
    assert.same({ "  [CallExpr] [+3]", "  [ExprStmt]" }, press "hzc")
    -- like zo in vim, folds inside the subtree stay
    assert.equals("             └─(Arguments) [+1]", press("zo")[2])
    assert.equals("  [CallExpr] [+3]", press("za")[1])
    assert.equals("             └─(Arguments) [+1]", press("za")[2])
    assert.equals("             └─(Arguments)───[Literal]", press("zR")[2])
    vim.cmd "silent! %bwipeout!"
  end)

  it("select the innermost node at the cursor of their source, quietly", function()
    vim.cmd "silent! %bwipeout!"
    config.values.graph = { format = "text", follow_source = true }
    local panel = require "codeql.panel"
    local jump_to_node, followed = panel.jump_to_node, 0
    panel.jump_to_node = function(node, opts)
      followed = followed + 1
      -- like the panel, which goes to the start of the node
      local cursor = { node.url.startLine, node.url.startColumn - 1 }
      pcall(vim.api.nvim_win_set_cursor, opts.target_winid, cursor)
    end
    local source = vim.api.nvim_get_current_buf()
    vim.api.nvim_buf_set_lines(source, 0, -1, false, { 'f("x")', "g;" })
    local source_win = vim.api.nvim_get_current_win()
    local bufnr = graph.open_ast(roots, "/src/a.js", { 2, 1 }, source)
    local graph_win = vim.api.nvim_get_current_win()
    local state = graph._state(bufnr)
    assert.equals(5, state.selected)
    assert.equals(1, followed)
    local ns = vim.api.nvim_get_namespaces().codeql_graph_follow
    local function move(row, column)
      vim.api.nvim_set_current_win(source_win)
      vim.api.nvim_win_set_cursor(source_win, { row, column })
      vim.api.nvim_exec_autocmds("CursorMoved", { buffer = source })
      -- the source keeps its cursor
      assert.same({ row, column }, vim.api.nvim_win_get_cursor(source_win))
      local marks = vim.api.nvim_buf_get_extmarks(source, ns, 0, -1, { details = true })
      return state.selected, marks[1] and { marks[1][2], marks[1][3], marks[1][4].end_col }
    end
    assert.same({ 2, { 0, 0, 1 } }, { move(1, 0) })
    assert.same({ 1, { 0, 0, 6 } }, { move(1, 5) })
    assert.same({ 4, { 0, 2, 5 } }, { move(1, 3) })
    -- entering the source where following the graph left its cursor keeps
    -- what was selected in the graph
    vim.api.nvim_set_current_win(graph_win)
    vim.api.nvim_feedkeys("K", "mx", false)
    assert.equals(1, state.selected)
    vim.api.nvim_set_current_win(source_win)
    assert.same({ 1, 0 }, vim.api.nvim_win_get_cursor(source_win))
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = source })
    assert.equals(1, state.selected)
    -- only selecting in the graph shows the source in another window
    assert.equals(2, followed)
    -- a node inside a folded subtree selects the folded node
    vim.api.nvim_set_current_win(graph_win)
    vim.api.nvim_feedkeys("zM", "mx", false)
    assert.equals(5, (move(2, 0)))
    assert.equals(1, (move(1, 3)))
    assert.equals("  [CallExpr] [+3]", vim.api.nvim_buf_get_lines(bufnr, 0, 1, false)[1])
    -- the source stops following the graph once it's gone
    vim.api.nvim_buf_delete(bufnr, { force = true })
    move(2, 0)
    assert.same({}, vim.api.nvim_get_autocmds { event = "CursorMoved", buffer = source })
    panel.jump_to_node = jump_to_node
    vim.cmd "silent! %bwipeout!"
  end)

  it("show the selected node in bold red, whatever the colorscheme and background", function()
    local function selected()
      local hl = vim.api.nvim_get_hl(0, { name = "CodeqlGraphSelected" })
      return { hl.fg, hl.bold }
    end
    vim.o.background = "dark"
    vim.cmd "colorscheme default"
    assert.same({ 0xff5f5f, true }, selected())
    assert.equals("CodeqlGraphSelected", vim.api.nvim_get_hl(0, { name = "CodeqlGraphSelectedLabel" }).link)
    assert.is_true(vim.api.nvim_get_hl(0, { name = "CodeqlGraphNode" }).bold)
    -- even without a colorscheme to reload, OptionSet waits for VimEnter
    vim.g.colors_name = nil
    local function background(value)
      vim.o.background = value
      vim.api.nvim_exec_autocmds("OptionSet", { pattern = "background" })
    end
    background "light"
    assert.same({ 0xee0000, true }, selected())
    background "dark"
    assert.same({ 0xff5f5f, true }, selected())
    -- a color of the user stays
    vim.api.nvim_set_hl(0, "CodeqlGraphSelected", { fg = "#00ff00" })
    background "light"
    assert.same({ 0x00ff00 }, selected())
    vim.o.background = "dark"
    vim.cmd "colorscheme default"
  end)

  it("lay out trees with lines past the subtrees of earlier siblings", function()
    local lines, places = graph.tree_layout(
      { { 2, 3, 4 }, {}, { 5, 6 }, {}, {}, {} },
      { 1 },
      { "a", "b", "c", "d", "e", "f" }
    )
    assert.same({
      "  a─┬─b",
      "    ├─c─┬─e",
      "    │   └─f",
      "    └─d",
    }, lines)
    assert.same({ row = 1, from = 2, to = 3 }, places[1])
    assert.same({ row = 1, from = #"  a─┬─", to = #"  a─┬─b" }, places[2])
    assert.same({ row = 3, from = #"    │   └─", to = #"    │   └─f" }, places[6])
    -- wide characters take two screen cells
    lines, places = graph.tree_layout({ { 2, 3 }, {}, {} }, { 1 }, { "가", "b", "c" })
    assert.same({ "  가─┬─b", "     └─c" }, lines)
    assert.same({ row = 1, from = 2, to = 2 + #"가" }, places[1])
    -- cycles aren't trees, even when no node has two predecessors
    local cycle = 'digraph {\n  0["label"="a"; ];\n  1["label"="b"; ];\n  0 -> 1[];\n  1 -> 0[];\n}\n'
    assert.is_not_nil(graph.graph(cycle))
    assert.is_nil(graph.graph(cycle).tree_roots)
  end)

  it("have short labels, the types of AST nodes", function()
    assert.equals("[IfStmt]", graph.short_label "[IfStmt] if (x) ...")
    assert.equals("then: [BlockStmt]", graph.short_label "then: [BlockStmt] { }")
    assert.equals("(Parameters)", graph.short_label "(Parameters)")
    assert.equals("a very long label w…", graph.short_label "a very long label without any type")
  end)
end)

-- the paths of a path-problem result, as made by `codeql.sarif`: located
-- steps with exclusive end columns, each path ending with the message
local function path_step(label, file, line, mark)
  return {
    label = label,
    mark = mark or "→",
    filename = file,
    line = line,
    visitable = true,
    url = { uri = "file:%SRCROOT%/" .. file, startLine = line, startColumn = 1, endLine = line, endColumn = 5 },
  }
end

local function result_paths()
  local source = path_step("req.body", "a.js", 1, "⭃")
  local a, b = path_step("x", "a.js", 2), path_step("y", "a.js", 3)
  b.url.startColumn, b.url.endColumn = nil, nil
  local sink = path_step('query("q")\n  + x', "b.js", 9, "⦿")
  local unlocated = {
    label = "lib",
    mark = "→",
    filename = "lib",
    line = -1,
    visitable = false,
    url = { uri = "lib", startLine = -1, endLine = -1, startColumn = -1, endColumn = -1 },
  }
  local message = { label = "Tainted", mark = "≔", visitable = false }
  local copy = vim.deepcopy
  return {
    { source, a, sink, message },
    -- the same step twice in a row is no loop
    { copy(source), b, copy(b), unlocated, copy(sink), copy(message) },
    -- steps without a location are apart
    { copy(source), copy(unlocated), copy(sink), copy(message) },
    { copy(source), copy(a), copy(sink), copy(message) },
  }
end

describe("path graphs", function()
  it("merge the steps of the paths of a result at the same location", function()
    local paths = result_paths()
    local text, nodes = graph.paths_graph(paths)
    assert.equals(
      table.concat({
        "digraph {",
        '  0["label"="req.body"; ];',
        '  1["label"="x"; ];',
        '  2["label"="query(\\"q\\") + x"; ];',
        '  3["label"="y"; ];',
        '  4["label"="lib"; ];',
        '  5["label"="lib"; ];',
        "  0 -> 1[];",
        "  1 -> 2[];",
        "  0 -> 3[];",
        "  3 -> 4[];",
        "  4 -> 2[];",
        "  0 -> 5[];",
        "  5 -> 2[];",
        "}",
      }, "\n"),
      text
    )
    assert.same({ "req.body", "x", 'query("q") + x', "y", "lib", "lib" }, graph.dot_labels(text))
    -- graph nodes have bqrs end columns, and carry the panel nodes to visit
    assert.equals(4, nodes[2].url.endColumn)
    assert.equals(5, paths[1][2].url.endColumn)
    assert.equals(paths[1][2], nodes[2].panel)
    assert.is_nil(nodes[5].url)
  end)

  it("tell the node of a step, also when an earlier path has it", function()
    local paths = result_paths()
    assert.equals(2, select(3, graph.paths_graph(paths, paths[1][2])))
    assert.equals(2, select(3, graph.paths_graph(paths, paths[4][2])))
    assert.equals(4, select(3, graph.paths_graph(paths, paths[2][3])))
    assert.is_nil(select(3, graph.paths_graph(paths, paths[1][4])))
    assert.is_nil(select(3, graph.paths_graph(paths)))
  end)
end)

describe("graph viewer", function()
  local bufnr, state, visited, notified

  local function lines()
    return vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  end

  local function selected()
    return { state.selected, state.trail }
  end

  local function press(keys)
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(keys, true, false, true), "mx", false)
  end

  -- visiting nodes jumps to them like results of the panel
  local panel = {}
  package.loaded["codeql.panel"] = panel
  local notify, executable = vim.notify, vim.fn.executable

  before_each(function()
    visited, notified = {}, {}
    panel.jump_to_node = function(node, opts)
      if not opts.stay_in_panel then
        table.insert(visited, node.url.startLine)
      end
    end
    vim.notify = function(msg, level)
      table.insert(notified, { msg, level })
    end
    config.values.graph = { format = "text", image_format = "svg", follow_source = false }
    bufnr = graph.open(write(diamond), diamond_nodes)
    state = graph._state(bufnr)
  end)

  after_each(function()
    vim.notify, vim.fn.executable = notify, executable
    vim.cmd "silent! %bwipeout!"
  end)

  it("draws the graph with the selected node described", function()
    assert.same({
      "  o-.  if (x)  a.js:1",
      "  o o  then  a.js:2 │ else  a.js:3",
      "  o-'  join  a.js:4",
      "",
      "  if (x)",
      "  Location: a.js:1",
      "  Predecessors: none",
      "  Successors: [true] then, [false] else",
      "",
    }, vim.list_slice(lines(), 1, 9))
    assert.equals("codeql_graph", vim.bo[bufnr].filetype)
    assert.is_false(vim.wo.wrap)
    assert.is_false(vim.bo[bufnr].modifiable)
    -- the rows of lanes are virtual lines below the nodes
    local links = {}
    for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(bufnr, -1, 0, -1, { details = true })) do
      if mark[4].virt_lines then
        links[mark[2] + 1] = mark[4].virt_lines[1][1][1]
      end
    end
    assert.same({ "  | |", "  | |" }, links)
    -- the selected node is drawn as x, with the cursor on it
    local overlay = vim.api.nvim_buf_get_extmark_by_id(bufnr, vim.api.nvim_get_namespaces().codeql_graph, state.mark, {
      details = true,
    })
    assert.same({ 0, 2 }, { overlay[1], overlay[2] })
    assert.equals("x", overlay[3].virt_text[1][1])
    -- the other nodes are bold
    local nodes = {}
    for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(bufnr, -1, 0, -1, { details = true })) do
      if mark[4].hl_group == "CodeqlGraphNode" then
        table.insert(nodes, { mark[2], mark[3], mark[4].end_col })
      end
    end
    table.sort(nodes, function(a, b)
      return a[1] < b[1] or (a[1] == b[1] and a[2] < b[2])
    end)
    assert.same({ { 0, 2, 3 }, { 1, 2, 3 }, { 1, 4, 5 }, { 2, 2, 3 } }, nodes)
    assert.same({ 1, 2 }, vim.api.nvim_win_get_cursor(0))
    assert.equals(" if (x)%#Comment#  a.js:1", vim.wo.winbar)
    -- the label of the selected node is bold in the details too
    local bold = vim.api.nvim_buf_get_extmarks(bufnr, -1, { 4, 0 }, { 4, -1 }, { details = true })
    assert.same(
      { "CodeqlGraphSelectedLabel" },
      vim.tbl_map(function(mark)
        return mark[4].hl_group
      end, bold)
    )
  end)

  it("selects the node at a position, and shows the local flow of its function", function()
    bufnr = graph.open(write(diamond), diamond_nodes, { position = { 3, 2 } })
    state = graph._state(bufnr)
    assert.equals(3, state.selected)
    local codeql = require "codeql"
    local run, ran = codeql.run_print_local_flow, nil
    codeql.run_print_local_flow = function(...)
      ran = { ... }
    end
    press "L"
    codeql.run_print_local_flow = run
    assert.same({ "src/a.js", { 3, 1, 3, 3, label = "else" } }, ran)
  end)

  it("opens a graph from another one below it, leaving it be", function()
    local first_win = vim.api.nvim_get_current_win()
    local second = graph.open(write(diamond), diamond_nodes, { selected = 2 })
    local second_win = vim.api.nvim_get_current_win()
    assert.are_not.equal(first_win, second_win)
    assert.equals(bufnr, vim.api.nvim_win_get_buf(first_win))
    assert.equals(second, vim.api.nvim_win_get_buf(second_win))
    -- visiting a node shows its source in the window that isn't a graph
    local target
    panel.jump_to_node = function(_, opts)
      target = opts.target_winid
    end
    press "<CR>"
    assert.is_true(vim.api.nvim_win_is_valid(target))
    assert.are_not.equal("codeql_graph", vim.bo[vim.api.nvim_win_get_buf(target)].filetype)
    assert.equals(bufnr, vim.api.nvim_win_get_buf(first_win))
    press "q"
    assert.equals(first_win, vim.api.nvim_get_current_win())
    assert.is_not_nil(graph._state(bufnr))
  end)

  it("draws graphs with unknown nodes", function()
    bufnr = graph.open(write(diamond), nil)
    state = graph._state(bufnr)
    assert.equals("  o-.  if (x)", lines()[1])
    assert.equals("  Location: unknown", lines()[6])
  end)

  it("lists edges pointing back up after labels", function()
    bufnr = graph.open(write 'digraph {\n  0["label"="loop"; ];\n  1["label"="body"; ];\n  0 -> 1[];\n  1 -> 0[];\n}')
    assert.same({ "  o  loop", "  o  body  ^ loop" }, vim.list_slice(lines(), 1, 2))
  end)

  it("is navigated like undo-tree-visualize", function()
    assert.same({ 1, {} }, selected())
    press "j"
    assert.same({ 2, { 1 } }, selected())
    assert.same({ 2, 2 }, vim.api.nvim_win_get_cursor(0))
    press "h"
    assert.equals("No other node in that direction", notified[#notified][1])
    press "l"
    assert.same({ 3, { 1 } }, selected())
    assert.same({ 2, 4 }, vim.api.nvim_win_get_cursor(0))
    press "<C-f>"
    assert.equals("No other node in that direction", notified[#notified][1])
    assert.same({ 3, { 1 } }, selected())
    press "n"
    assert.same({ 4, { 3, 1 } }, selected())
    press "j"
    assert.equals("This node has no successors", notified[#notified][1])
    -- back the way we came
    press "k"
    assert.same({ 3, { 1 } }, selected())
    press "p"
    assert.same({ 1, {} }, selected())
    press "<Up>"
    assert.equals("This node has no predecessors", notified[#notified][1])
    -- or to the first predecessor
    vim.api.nvim_win_set_cursor(0, { 3, 0 })
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = bufnr })
    assert.same({ 4, { 1 } }, selected())
    state.trail = {}
    press "k"
    assert.same(2, state.selected)
  end)

  it("folds the nodes that can only be reached through the selected node", function()
    local function diagram()
      return vim.list_slice(lines(), 1, state.height)
    end
    -- the nodes after a branch join stay
    press "j"
    press "<Tab>"
    assert.same({ "No nodes to fold below then", vim.log.levels.WARN }, notified[#notified])
    press "k"
    press "<Tab>"
    assert.same({ "  +  if (x) [+3]  a.js:1" }, diagram())
    assert.equals(
      "  j/k successor/predecessor   l/h beside   J/K root   <Tab>/za fold   t turn   <CR> visit   g<CR> pick   s search   f format   q quit",
      lines()[#lines()]
    )
    -- going down unfolds it
    press "j"
    assert.same({ 2, { 1 } }, selected())
    assert.equals("  o-.  if (x)  a.js:1", diagram()[1])
    -- folding all keeps the selection in sight, on the node hiding it
    press "zM"
    assert.same({ 1, {} }, selected())
    assert.same({ "  +  if (x) [+3]  a.js:1" }, diagram())
    press "<S-Tab>"
    assert.equals(3, #diagram())
  end)

  it("searches the labels of the nodes as you type", function()
    local seen = {}
    vim.keymap.set("c", "<F2>", function()
      table.insert(seen, state.selected)
    end, { buffer = bufnr })
    press "s<CR>"
    assert.same({ "No previous search", vim.log.levels.WARN }, notified[#notified])
    -- the first match from the selected node down, then the next and previous
    press "se<F2>l<F2><BS><F2><C-g><F2><C-t><F2><C-c>"
    assert.same({ 2, 3, 3, 2, 3 }, seen)
    -- cancelling goes back
    assert.same({ 1, {} }, selected())
    press "sE<CR>"
    assert.same({ "No node matches E", vim.log.levels.WARN }, notified[#notified])
    assert.same({ 1, {} }, selected())
    -- where the search started is a step back
    press "sJOIN<CR>"
    assert.same({ 1, {} }, selected())
    press "sthen<CR>"
    assert.same({ 2, { 1 } }, selected())
    press "k"
    assert.same({ 1, {} }, selected())
    -- an empty input searches for the next match
    press "se<CR>"
    assert.same({ 2, { 1 } }, selected())
    press "/<CR>"
    assert.same({ 3, { 2, 1 } }, selected())
    -- hidden nodes don't match
    press "k<Tab>/<CR>"
    assert.same({ "No node matches e", vim.log.levels.WARN }, notified[#notified])
    -- and the search leaves nothing behind
    assert.same({}, vim.api.nvim_get_autocmds { event = "CmdlineChanged", pattern = "@" })
    assert.equals("", vim.fn.maparg("<C-g>", "c"))
  end)

  it("selects the node whose label or lane is at the cursor", function()
    local line = lines()[2]
    vim.api.nvim_win_set_cursor(0, { 2, line:find("else", 1, true) - 1 })
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = bufnr })
    assert.same({ 3, { 1 } }, selected())
    -- the cursor is moved onto its x, and the diagram belongs to the nearest lane
    assert.same({ 2, 4 }, vim.api.nvim_win_get_cursor(0))
    vim.api.nvim_win_set_cursor(0, { 2, 1 })
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = bufnr })
    assert.equals(2, state.selected)
    vim.api.nvim_win_set_cursor(0, { 2, 5 })
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = bufnr })
    assert.equals(3, state.selected)
    press "h"
    local mark =
      vim.api.nvim_buf_get_extmark_by_id(bufnr, vim.api.nvim_get_namespaces().codeql_graph, state.label_mark, {
        details = true,
      })
    assert.same({ 1, line:find("then", 1, true) - 1, line:find("then", 1, true) + 3 }, {
      mark[1],
      mark[2],
      mark[3].end_col,
    })
  end)

  it("only turns trees to draw them from left to right", function()
    assert.is_nil(state.graph.tree_roots)
    press "t"
    assert.equals("down", state.direction)
    assert.same({ "Only trees can be drawn from left to right", vim.log.levels.WARN }, notified[#notified])
  end)

  it("jumps between the roots of the graph", function()
    -- a graph of three parts, like those of a CFG
    bufnr = graph.open(write(table.concat({
      "digraph {",
      '  0["label"="f"; ];',
      '  1["label"="entry"; ];',
      '  2["label"="if (x)"; ];',
      '  3["label"="then"; ];',
      '  4["label"="exit"; ];',
      '  5["label"="other"; ];',
      "  1 -> 2[];",
      "  2 -> 3[];",
      "  2 -> 4[];",
      "  3 -> 4[];",
      "}",
    }, "\n")))
    state = graph._state(bufnr)
    assert.same({ 1, 2, 6 }, state.graph.roots)
    assert.equals(1, state.selected)
    press "K"
    assert.equals("No other root in that direction", notified[#notified][1])
    press "J"
    assert.equals(2, state.selected)
    assert.matches("^  o +entry", lines()[2])
    assert.same({ 2, 2 }, vim.api.nvim_win_get_cursor(0))
    press "jj"
    assert.equals(4, state.selected)
    -- back from inside a part goes to its root
    press "<M-p>"
    assert.same({ 2, {} }, selected())
    vim.api.nvim_win_set_cursor(0, { 4, 0 })
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = bufnr })
    press "<M-n>"
    assert.equals(6, state.selected)
    press "J"
    assert.equals("No other root in that direction", notified[#notified][1])
    -- nothing beside a node without parallel branches
    press "l"
    assert.equals("No other node in that direction", notified[#notified][1])
    -- roots are only selected in text diagrams
    vim.fn.executable = function()
      return 0
    end
    press "fJ"
    assert.equals("Roots are only selected in text diagrams", notified[#notified][1])
  end)

  it("visits the node of the row at the cursor, or the selected one", function()
    press "j"
    press "<CR>"
    vim.api.nvim_win_set_cursor(0, { #lines(), 0 })
    press "<CR>"
    assert.same({ 2, 2 }, visited)
    -- end columns of bqrs locations are inclusive
    panel.jump_to_node = function(node)
      assert.equals(4, node.url.endColumn)
      assert.equals("/src/a.js", node.filename)
    end
    press "gg<CR>"
  end)

  it("selects nodes with the buttons of the details", function()
    local row = vim.fn.search("Successors: ", "n")
    vim.api.nvim_win_set_cursor(0, { row, #lines()[row] - 1 })
    press "<CR>"
    assert.equals(3, state.selected)
    row = vim.fn.search("Predecessors: ", "n")
    vim.api.nvim_win_set_cursor(0, { row, #lines()[row] - 1 })
    press "<CR>"
    assert.equals(1, state.selected)
    assert.same({}, visited)
  end)

  it("describes nodes with their details, keeping the buttons in place", function()
    local nodes = vim.deepcopy(diamond_nodes)
    nodes[1].details = { "Contents: [f, g]" }
    bufnr = graph.open(write(diamond), nodes)
    state = graph._state(bufnr)
    assert.same({ "  Location: a.js:1", "  Contents: [f, g]" }, vim.list_slice(lines(), 6, 7))
    local row = vim.fn.search("Successors: ", "n")
    vim.api.nvim_win_set_cursor(0, { row, #lines()[row] - 1 })
    press "<CR>"
    assert.equals(3, state.selected)
  end)

  it("picks nodes to visit by their label", function()
    local select = vim.ui.select
    vim.ui.select = function(items, opts, choose)
      assert.same({ 1, 2, 3, 4 }, items)
      assert.equals("else  a.js:3", opts.format_item(3))
      choose(3)
    end
    press "g<CR>"
    vim.ui.select = select
    assert.same({ 3, { 1 } }, selected())
    assert.same({ 3 }, visited)
  end)

  it("cycles through the dot source and the image format", function()
    vim.fn.executable = function()
      return 0
    end
    press "f"
    assert.equals("dot", state.format)
    assert.equals("digraph {", lines()[1])
    assert.equals("", vim.wo.winbar)
    -- motions move as usual in the dot source
    press "j"
    assert.equals(2, vim.api.nvim_win_get_cursor(0)[1])
    -- image formats need graphviz
    press "f"
    assert.equals("text", state.format)
    assert.equals("  o-.  if (x)  a.js:1", lines()[1])
    vim.fn.executable = function()
      return 1
    end
    local open, system, rendered = vim.ui.open, vim.system, nil
    vim.system = function(cmd, _, on_exit)
      rendered = cmd
      on_exit { code = 0 }
    end
    vim.ui.open = function(path)
      rendered = { opened = path }
    end
    press "ff"
    assert.equals("svg", state.format)
    assert.equals("-Tsvg", rendered[2])
    vim.wait(1000, function()
      return rendered.opened ~= nil
    end)
    vim.ui.open, vim.system = open, system
    assert.matches("%.svg$", rendered.opened)
    assert.matches("^// Opened .*%.svg in an external viewer$", lines()[1])
  end)

  it("follows the source of the selected node without leaving the graph", function()
    vim.cmd "silent! %bwipeout!"
    config.values.graph.follow_source = true
    local source = vim.api.nvim_create_buf(true, false)
    vim.api.nvim_buf_set_lines(source, 0, -1, false, { "if (x)", "  then", "  else", "join" })
    local followed = {}
    panel.jump_to_node = function(node, opts)
      table.insert(followed, { node.url.startLine, opts.stay_in_panel, opts.hl_group })
      -- like the panel, which leaves the target window unless told to stay
      vim.api.nvim_win_set_buf(opts.target_winid, source)
      vim.api.nvim_set_current_win(opts.target_winid)
      vim.api.nvim_buf_add_highlight(source, opts.range_ns, opts.hl_group, node.url.startLine - 1, 0, -1)
    end
    bufnr = graph.open(write(diamond), diamond_nodes)
    state = graph._state(bufnr)
    local namespaces = vim.api.nvim_get_namespaces()
    local function highlights()
      return #vim.api.nvim_buf_get_extmarks(source, namespaces.codeql_graph_follow, 0, -1, {})
    end
    assert.same({ { 1, true, "CodeqlFollowSource" } }, followed)
    assert.equals(bufnr, vim.api.nvim_get_current_buf())
    assert.equals(2, #vim.api.nvim_tabpage_list_wins(0))
    press "jl"
    assert.same({ 2, true, "CodeqlFollowSource" }, followed[2])
    assert.same({ 3, true, "CodeqlFollowSource" }, followed[3])
    assert.equals(bufnr, vim.api.nvim_get_current_buf())
    assert.equals(1, highlights())
    -- the highlight goes with the text diagram
    vim.fn.executable = function()
      return 0
    end
    press "f"
    assert.equals(0, highlights())
    assert.equals(3, #followed)
    press "f"
    assert.equals(1, highlights())
    vim.cmd.bwipeout(bufnr)
    assert.equals(0, highlights())
    -- and can be turned off
    config.values.graph.follow_source = false
    bufnr = graph.open(write(diamond), diamond_nodes)
    assert.equals(4, #followed)
  end)

  it("shows the paths of a result, visiting their steps in the panel", function()
    local paths = result_paths()
    local jumped
    panel.jump_to_node = function(node, opts)
      if not opts.stay_in_panel then
        jumped = node
      end
    end
    bufnr = graph.open_paths(paths, paths[2][2], "js/sql-injection-2")
    state = graph._state(bufnr)
    assert.equals("codeql-graph://paths-js-sql-injection-2", vim.api.nvim_buf_get_name(bufnr))
    assert.equals(4, state.selected)
    assert.matches("^  o", lines()[1])
    press "<CR>"
    assert.equals(paths[2][2], jumped)
  end)

  it("opens in another window than the current one, or else beside it", function()
    vim.cmd.bwipeout(bufnr)
    vim.cmd "only"
    local query = vim.api.nvim_get_current_win()
    local query_buffer = vim.api.nvim_get_current_buf()
    vim.cmd "vsplit"
    vim.cmd.enew()
    local source = vim.api.nvim_get_current_buf()
    bufnr = graph.open(write(diamond), diamond_nodes)
    assert.equals(2, #vim.api.nvim_tabpage_list_wins(0))
    assert.equals(query, vim.api.nvim_get_current_win())
    assert.equals(bufnr, vim.api.nvim_win_get_buf(query))
    assert.equals(source, vim.api.nvim_win_get_buf(vim.fn.win_getid(vim.fn.winnr "#")))
    -- another graph goes in its place, and quitting shows what was there
    vim.cmd.wincmd "p"
    local other = graph.open(write 'digraph {\n  0["label"="a"; ];\n}')
    assert.equals(other, vim.api.nvim_win_get_buf(query))
    press "q"
    assert.equals(query_buffer, vim.api.nvim_win_get_buf(query))
    assert.equals(2, #vim.api.nvim_tabpage_list_wins(0))
    -- but not in the panel, so that quitting closes the new window
    vim.cmd "only"
    vim.bo.filetype = "codeql_panel"
    vim.cmd "vsplit"
    vim.cmd.enew()
    bufnr = graph.open(write(diamond), diamond_nodes)
    assert.equals(3, #vim.api.nvim_tabpage_list_wins(0))
    press "q"
    assert.equals(2, #vim.api.nvim_tabpage_list_wins(0))
  end)

  it("scrolls to the selected node when it is out of view, centering it", function()
    local t = { "digraph {" }
    for i = 0, 29 do
      table.insert(t, string.format('  %d["label"="node%d"; ];', i, i))
      if i > 0 then
        table.insert(t, string.format("  %d -> %d[];", i - 1, i))
      end
    end
    table.insert(t, "}")
    -- a chain is a tree, drawn from left to right as one long row
    bufnr = graph.open(write(table.concat(t, "\n")), nil, { direction = "right" })
    state = graph._state(bufnr)
    local width = vim.api.nvim_win_get_width(0) - vim.fn.getwininfo(vim.api.nvim_get_current_win())[1].textoff
    local scrolls, leftcol = 0, 0
    for _ = 1, 25 do
      press "l"
      local line, column = lines()[1], vim.api.nvim_win_get_cursor(0)[2]
      local from = vim.fn.strdisplaywidth(line:sub(1, column))
      local to = vim.fn.strdisplaywidth(line:sub(1, state.labels[state.selected].to))
      local view = vim.fn.winsaveview().leftcol
      assert.is_true(from >= view and to <= view + width)
      if view ~= leftcol then
        scrolls, leftcol = scrolls + 1, view
        assert.equals(from - math.floor(width / 2), view)
      end
    end
    assert.equals(26, state.selected)
    assert.is_true(scrolls > 0 and scrolls < 13)
  end)

  it("shows the dot source of graphs it can't draw", function()
    bufnr = graph.open(write "digraph { a -> b }")
    state = graph._state(bufnr)
    assert.equals("dot", state.format)
    assert.same(
      { "// This graph can't be drawn as text, showing the dot file instead.", "", "digraph { a -> b }" },
      lines()
    )
  end)
end)
