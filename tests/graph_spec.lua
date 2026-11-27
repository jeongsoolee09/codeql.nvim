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
end)

describe("graph layout", function()
  local function layout(successors)
    return vim.tbl_map(function(row)
      return { row.id, row.node, row.link or vim.NIL, row.back }
    end, graph.layout(successors))
  end

  it("splits branches off and merges them back into the lane of their node", function()
    assert.same({
      { 1, "o-.", "| |", {} },
      { 2, "o |", "| |", {} },
      { 3, "| o", "| |", {} },
      { 4, "o-'", vim.NIL, {} },
    }, layout { { 2, 3 }, { 4 }, { 4 }, {} })
  end)

  it("points loops back up", function()
    assert.same({
      { 1, "o", "|", {} },
      { 2, "o-.", "| |", {} },
      { 3, "o |", "  |", { 2 } },
      { 4, "  o", vim.NIL, {} },
    }, layout { { 2 }, { 3, 4 }, { 2 }, {} })
  end)

  it("puts nodes without predecessors first, then unreachable cycles by node", function()
    assert.same({
      { 2, "o", "|", {} },
      { 1, "o", "", {} },
      { 3, "o", "|", {} },
      { 4, "o", vim.NIL, { 3 } },
    }, layout { {}, { 1 }, { 4 }, { 3 } })
    assert.same({ { 1, "o", vim.NIL, { 1 } } }, layout { { 1 } })
  end)

  it("passes lanes by nodes they don't end at", function()
    assert.same(
      { "o-.", "o |", "o |", "o-'" },
      vim.tbl_map(function(row)
        return row.node
      end, graph.layout { { 2, 4 }, { 3 }, { 4 }, {} })
    )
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
    panel.jump_to_node = function(node)
      table.insert(visited, node.url.startLine)
    end
    vim.notify = function(msg, level)
      table.insert(notified, { msg, level })
    end
    config.values.graph = { format = "text", image_format = "svg" }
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
      "  o |  then  a.js:2",
      "  | o  else  a.js:3",
      "  o-'  join  a.js:4",
      "",
      "  if (x)",
      "  Location: a.js:1",
      "  Predecessors: none",
      "  Successors: [true] then, [false] else",
      "",
    }, vim.list_slice(lines(), 1, 10))
    assert.equals("codeql_graph", vim.bo[bufnr].filetype)
    assert.is_false(vim.bo[bufnr].modifiable)
    -- the rows of lanes are virtual lines below the nodes
    local links = {}
    for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(bufnr, -1, 0, -1, { details = true })) do
      if mark[4].virt_lines then
        links[mark[2] + 1] = mark[4].virt_lines[1][1][1]
      end
    end
    assert.same({ "  | |", "  | |", "  | |" }, links)
    -- the selected node is drawn as x, with the cursor on it
    local overlay = vim.api.nvim_buf_get_extmark_by_id(bufnr, vim.api.nvim_get_namespaces().codeql_graph, state.mark, {
      details = true,
    })
    assert.same({ 0, 2 }, { overlay[1], overlay[2] })
    assert.equals("x", overlay[3].virt_text[1][1])
    assert.same({ 1, 2 }, vim.api.nvim_win_get_cursor(0))
    assert.equals(" if (x)%#Comment#  a.js:1", vim.wo.winbar)
    -- the label of the selected node is bold in the details too
    local bold = vim.api.nvim_buf_get_extmarks(bufnr, -1, { 5, 0 }, { 5, -1 }, { details = true })
    assert.same(
      { "CodeqlGraphSelectedLabel" },
      vim.tbl_map(function(mark)
        return mark[4].hl_group
      end, bold)
    )
  end)

  it("draws graphs with unknown nodes", function()
    bufnr = graph.open(write(diamond), nil)
    state = graph._state(bufnr)
    assert.equals("  o-.  if (x)", lines()[1])
    assert.equals("  Location: unknown", lines()[7])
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
    assert.equals("No other branch in that direction", notified[#notified][1])
    press "l"
    assert.same({ 3, { 1 } }, selected())
    assert.same({ 3, 4 }, vim.api.nvim_win_get_cursor(0))
    press "<C-f>"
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
    vim.api.nvim_win_set_cursor(0, { 4, 0 })
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = bufnr })
    assert.same({ 4, { 1 } }, selected())
    state.trail = {}
    press "k"
    assert.same(2, state.selected)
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
