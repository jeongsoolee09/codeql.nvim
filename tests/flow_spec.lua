local flow = require "codeql.flow"

local function node(id, label, line)
  return {
    id = id,
    label = label,
    url = { uri = "file:///src/a.js", startLine = line, startColumn = 1, endLine = line, endColumn = 5 },
  }
end

-- source s -> a -> b, stopping there; sink k reached backward from c only,
-- d is in the forward flow of another source
local s, a, b, c, k, d, other =
  node(1, "s", 1), node(2, "a", 2), node(3, "b", 3), node(4, "c", 4), node(5, "k", 5), node(6, "d", 6), node(7, "o", 7)

local data = {
  sources = { { s }, { other } },
  sinks = { { k } },
  fwd = {
    { s, a, "a [f]", 1 },
    { s, a, "a [g, ... (2)]", 1 },
    { s, b, "b", 1 },
    { other, d, "d", 0 },
  },
  fwd_edges = { { s, a }, { a, b }, { other, d }, { d, a } },
  rev = { { k, c, "c [Ext] [h]", 0 } },
  rev_edges = { { c, k }, { b, c } },
}

local function marks(nodes, label)
  for _, n in ipairs(nodes) do
    if n.flow.entity.label == label then
      return table.concat(n.flow.marks, ",")
    end
  end
end

describe("flow exploration", function()
  it("finds the flow modules of a query", function()
    local text = table.concat({
      "// module Commented = TaintTracking::Global<C>;",
      "module MyFlow = TaintTracking::GlobalWithState<C>;",
      "import Other::PathGraph",
      "where MyFlow::flowPath(a, b) and Third::flow(x, y)",
    }, "\n")
    assert.are.same({ "MyFlow", "Other", "Third" }, flow.detect_modules(text))
    assert.are.same({}, flow.detect_modules "select 1")
  end)

  it("finds the node type of the sources", function()
    assert.equals("DataFlow::Node", flow.node_type "select 1")
    assert.equals("DataFlow::ExprNode", flow.node_type "predicate isSource(DataFlow::ExprNode n) { any() }")
    assert.equals("Node", flow.node_type "predicate isSource(Node n, FlowState s) { any() }")
  end)

  it("appends exploration predicates of the flow module", function()
    local ql = flow.exploration_ql("MyFlow", 5, "Node")
    assert.truthy(ql:find("result = 5", 1, true))
    assert.truthy(ql:find("module CodeqlNvimFwd = MyFlow::FlowExplorationFwd<codeqlNvimExplorationLimit/0>;", 1, true))
    assert.truthy(ql:find("module CodeqlNvimRev = MyFlow::FlowExplorationRev<codeqlNvimExplorationLimit/0>;", 1, true))
    for _, name in pairs(flow.RESULT_SETS) do
      assert.truthy(ql:find("query predicate " .. name .. "(Node ", 1, true), name)
    end
    -- the steps of forward flow tell their call contexts
    assert.truthy(ql:find("aText = x.toStringWithContext()", 1, true))
    assert.truthy(ql:find("aDist = x.getSinkDistance()", 1, true))
  end)

  it("parses contents of partial path nodes", function()
    assert.are.same({ ap = "[f]", head = "f", len = 1 }, flow.parse_text("x [f]", "x"))
    assert.are.same(
      { ap = "[f, ... (3)]", head = "f", len = 3, type = "T" },
      flow.parse_text("x : T [f, ... (3)]", "x")
    )
    assert.are.same({ type = "T" }, flow.parse_text("x : T", "x"))
    assert.are.same({ ap = "[h]", head = "h", len = 1, implicit_read = true }, flow.parse_text("x [Ext] [h]", "x"))
    -- node labels may end in brackets themselves
    assert.are.same({}, flow.parse_text("[a, b]", "[a, b]"))
    assert.are.same({ ap = "[0]", head = "0", len = 1 }, flow.parse_text("[a, b] [0]", "[a, b]"))
    -- forward flow tells its call context
    assert.are.same(
      { ap = "[f]", head = "f", len = 1, ctx = "CcReturn(f(x))" },
      flow.parse_text("x [f] <CcReturn(f(x))>", "x")
    )
    assert.are.same({ ctx = "CcAny" }, flow.parse_text("x <CcAny>", "x"))
  end)

  it("shows the shortest access paths first", function()
    assert.equals("[a] [bb] [ccc] +1", flow.shown_aps { "[dddd]", "[ccc]", "[a]", "[bb]" })
    assert.equals("[a]", flow.shown_aps { "[a]" })
    assert.equals("", flow.shown_aps {})
  end)

  it("draws forward flow from a source, marking where it stops", function()
    local text, nodes = flow.build(data, s, nil)
    assert.equals(3, #nodes)
    assert.equals("source", marks(nodes, "s"))
    assert.equals("", marks(nodes, "a"))
    assert.equals("stops", marks(nodes, "b"))
    assert.equals("a [f] [g, ... (2)]", nodes[2].label)
    -- edges of the flow of other sources are left out
    assert.falsy(text:find('"d', 1, true))
    assert.truthy(text:find("0 -> 1[];", 1, true))
    assert.truthy(text:find("1 -> 2[];", 1, true))
    assert.equals(1, nodes[1].url.startLine)
  end)

  it("draws the gap between flow from a source and to a sink", function()
    local text, nodes = flow.build(data, s, k)
    assert.equals(5, #nodes)
    assert.equals("stops", marks(nodes, "b"))
    assert.equals("starts,implicit read", marks(nodes, "c"))
    assert.equals("sink", marks(nodes, "k"))
    assert.equals("c [h]  <starts, implicit read>", nodes[5].label)
    -- b -> c is a backward step only, from outside of the backward flow
    assert.falsy(text:find("2 -> 4", 1, true))
  end)

  it("marks the nodes both flows reach as a path", function()
    local joined = vim.deepcopy(data)
    -- backward flow gets back to the source, forward flow misses b -> c
    vim.list_extend(joined.rev, { { k, b, "b", 1 }, { k, a, "a [f]", 1 }, { k, s, "s", 1 } })
    vim.list_extend(joined.rev_edges, { { a, b }, { s, a } })
    -- forward flow reaches the sink another way, and ends there
    table.insert(joined.fwd, { s, k, "k", 2 })
    -- contents read implicitly at the sink, besides none
    table.insert(joined.rev, { k, k, "k [Ext] [x]", 0 })
    local _, nodes = flow.build(joined, s, k)
    assert.equals("source,path", marks(nodes, "s"))
    assert.equals("path", marks(nodes, "a"))
    assert.equals("path,stops", marks(nodes, "b"))
    assert.equals("implicit read", marks(nodes, "c"))
    assert.equals("sink,path,implicit read", marks(nodes, "k"))
    -- only the access paths both have are shown
    assert.equals("a [f]  <path>", nodes[2].label)
  end)

  it("marks nodes both flows reach with different contents", function()
    local needs = vim.deepcopy(data)
    -- the sink needs contents on the source, which flow from it doesn't have
    vim.list_extend(needs.rev, { { k, b, "b [h]", 1 }, { k, a, "a [h, ... (2)]", 1 }, { k, s, "s [h, ... (3)]", 1 } })
    vim.list_extend(needs.rev_edges, { { a, b }, { s, a } })
    local _, nodes = flow.build(needs, s, k)
    assert.equals("source,content mismatch", marks(nodes, "s"))
    assert.equals("s has [] needs [h, ... (3)]  <source, content mismatch>", nodes[1].label)
    assert.equals("content mismatch", marks(nodes, "a"))
    assert.equals("content mismatch,stops", marks(nodes, "b"))
  end)

  it("tells the kinds of steps from their partial path nodes", function()
    local function kind(a, b, da, db)
      return flow.step_kind(flow.parse_text(a, "x"), flow.parse_text(b, "y"), da, db)
    end
    assert.equals("store f", kind("x <CcAny>", "y [f] <CcAny>", 0, 0))
    assert.equals("read g", kind("x [g, ... (2)] <CcAny>", "y [f] <CcAny>", 0, 0))
    assert.is_nil(kind("x [f] <CcAny>", "y [f] <CcAny>", 0, 0))
    -- the call context changes on entering and leaving callables
    assert.equals("call", kind("x <CcAny>", "y <CcSomeCall>", 0, 0))
    assert.equals("call", kind("x <CcSomeCall>", "y <CcSomeCall>", 1, 0))
    assert.equals("return", kind("x <CcSomeCall>", "y <CcReturn(f(x))>", 1, 0))
    assert.equals("return/jump", kind("x <CcSomeCall>", "y <CcAny>", 1, 1))
    assert.is_nil(kind("x <CcSomeCall>", "y <CcSomeCall>", 1, -1))
    -- backward flow has no call contexts, only distances
    assert.equals("across callables", kind("x", "y", 1, 2))
    assert.is_nil(kind("x", "y", 1, 1))
    assert.equals("read h", kind("x [h]", "y", 1, 2))
  end)

  it("rebuilds the whole stacks of contents along the flow", function()
    local function p(text)
      return flow.parse_text(text)
    end
    local steps = {
      { from = "s", to = "a", a = p "s", b = p "a [f]" },
      { from = "a", to = "b", a = p "a [f]", b = p "b [g, ... (2)]" },
      -- a read of h, which is not at the head of the stack
      { from = "b", to = "x", a = p "b [h, ... (2)]", b = p "x [f]" },
      { from = "b", to = "c", a = p "b [g, ... (2)]", b = p "c [f]" },
      { from = "c", to = "d", a = p "c [f]", b = p "d" },
    }
    local fwd = {}
    flow.content_stacks(steps, "s", false, function(key, stack)
      fwd[key] = flow.shown_stacks { stack }
    end)
    assert.same({ s = "[]", a = "[f]", b = "[g, f]", c = "[f]", d = "[]" }, fwd)
    -- backward from d, what each node needs to get there
    local rev = {}
    flow.content_stacks(steps, "d", true, function(key, stack)
      rev[key] = flow.shown_stacks { stack }
    end)
    assert.same({ d = "[]", c = "[f]", b = "[g, f]", a = "[f]", s = "[]" }, rev)
    -- at most MAX stacks for a node
    local stacks = {}
    flow.content_stacks(
      {
        { from = "s", to = "s", a = p "s", b = p "s [f]" },
        { from = "s", to = "s", a = p "s [f]", b = p "s [f, ... (2)]" },
      },
      "s",
      false,
      function(_, stack)
        table.insert(stacks, flow.shown_stacks { stack })
      end,
      2
    )
    assert.same({ "[]", "[f]" }, stacks)
  end)

  it("labels the edges with their kinds and describes the contents of nodes", function()
    local kinds = vim.deepcopy(data)
    kinds.fwd_edges = {
      { s, a, "s <CcAny>", "a [f] <CcAny>", 0, 0 },
      { s, a, "s <CcAny>", "a [g] <CcAny>", 0, 0 },
      -- the same kind of step in another call context
      { s, a, "s <CcSomeCall>", "a [f] <CcSomeCall>", 0, 0 },
      { a, b, "a [f] <CcAny>", "b <CcSomeCall>", 0, 1 },
      { a, b, "a [f] <CcAny>", "b [f] <CcSomeCall>", 0, 1 },
    }
    kinds.rev_edges = { { c, k, "c [h]", "k", 0, 0 }, { b, c, "b", "c [h]", 0, 0 } }
    local text, nodes = flow.build(kinds, s, k)
    assert.truthy(text:find('0 -> 1["label"="store f | store g"; ];', 1, true))
    assert.truthy(text:find('1 -> 2["label"="read f | call"; ];', 1, true))
    assert.truthy(text:find('4 -> 3["label"="read h"; ];', 1, true))
    assert.same({ "Contents: [f]  [g]" }, nodes[2].details)
    assert.same({ "Contents: []  [f]" }, nodes[3].details)
    assert.same({ "Contents needed: []" }, nodes[4].details)
    assert.same({ "Contents needed: [h]" }, nodes[5].details)
  end)
end)
