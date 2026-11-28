local xray = require "codeql.xray"

local source = {
  "/** A query. */", -- 0
  "import javascript", -- 1
  "", -- 2
  "module Inner {", -- 3
  "  pragma[noinline]", -- 4
  '  predicate big(File f, int n) { n = f.getNumberOfLines() and f.getBaseName() = "{" }', -- 5
  "", -- 6
  "  class Big extends File {", -- 7
  "    int n;", -- 8
  "    Big() { big(this, n) }", -- 9
  "    // a member { with a brace", -- 10
  "    int lines() {", -- 11
  "      result = n", -- 12
  "    }", -- 13
  "  }", -- 14
  "}", -- 15
  "", -- 16
  "newtype TKind = TA() or TB(int i) { i = [1 .. 2] }", -- 17
  "", -- 18
  "query predicate files(Inner::Big b, int n) { n = b.lines() }", -- 19
  "", -- 20
  "int unused(int x, Map<int, int>::T y) { x = 1 and result = 2 }", -- 21
  "", -- 22
  "from Inner::Big b", -- 23
  "where b.lines() > 100", -- 24
  "select b, b.lines()", -- 25
  "", -- 26
  "predicate after() { any() }", -- 27
}

local function summary(defs)
  local out = {}
  for _, def in ipairs(defs) do
    table.insert(out, string.format("%s %s %d-%d", def.kind, table.concat(def.keys, ","), def.srow, def.erow))
  end
  return out
end

describe("xray outline", function()
  it("finds the definitions of a query and the keys of their relations", function()
    assert.are.same({
      "predicate Inner::big/2 4-5",
      "class Inner::Big 7-14",
      "predicate Inner::Big.lines/0 11-13",
      "newtype TKind,TA,TB 17-17",
      "predicate files/2,query:files 19-19",
      "predicate unused/2 21-21",
      "select #select 23-25",
      "predicate after/0 27-27",
    }, summary(xray.outline(source)))
  end)

  it("picks the innermost definition at a row", function()
    local defs = xray.outline(source)
    -- the characteristic predicate is part of its class
    assert.are.equal("class", xray.def_at(defs, 9).kind)
    assert.are.equal("class", xray.def_at(defs, 8).kind)
    assert.are.equal("Inner::Big.lines/0", xray.def_at(defs, 12).keys[1])
    assert.is_nil(xray.def_at(defs, 16))
  end)
end)

describe("xray keys", function()
  it("names the definitions of the query module", function()
    assert.are.equal("Inner::big/2", xray.key("`Deep::Inner::big/2#0154355b`", "Deep"))
    assert.are.equal("C.p/1", xray.key("`#Deep::C.p/1#dispred#1234Merge`", "Deep"))
    assert.are.equal("p/0", xray.key("project#Deep#ab12cd::p/0#ff", "Deep"))
    assert.are.equal("M::C", xray.key("Deep::M<int, Other::X<Y>>::C#99", "Deep"))
    assert.are.equal("#select", xray.key("#select#query", "Deep"))
    assert.are.equal("query:edges", xray.key("edges#query", "Deep"))
  end)

  it("leaves the library alone", function()
    assert.is_nil(xray.key("`Files::Container.getRelativePath/0#dispred#6933ed0f`", "Deep"))
    assert.is_nil(xray.key("`DeepLib::p/0#12`", "Deep"))
    assert.is_nil(xray.key("`NotDeep::p/0#12`", "Deep"))
    -- a library module named like the query
    assert.is_nil(xray.key("`DeepQuery::Deep::isSink/1#55`", "Deep"))
  end)
end)

local dil = {
  "overlayLocal",
  "`Lib::helper/1#11`(int x)",
  "{",
  "  x = 1",
  "}",
  "",
  "`Deep::Inner::big/2#0154355b`(",
  "  /* Files::File */ interned unique entity f,",
  "  int n",
  ")",
  "{",
  "  `Lib::helper/1#11`(n)",
  "}",
  "",
  "#select(int b, int n)",
  "{",
  "  `Deep::Inner::big/2#0154355b`(b, n)",
  "}",
}

local ra = {
  "LOAD RELATION: files(unique entity id, cached string name)",
  "EVALUATE NONRECURSIVE RELATION:",
  "  `Lib::helper/1#11`(int x) :- ",
  "    {1} r1 = CONSTANT(int)[1]",
  "    return r1",
  "",
  "EVALUATE RECURSIVE LAYER:",
  "  rec `Deep::Inner::Big.lines/0#dispred#77`(int this, int result) :- ",
  "    [[[ BASE CASE ]]]",
  "    {2} r1 = SCAN `Deep::Inner::big/2#0154355b` OUTPUT In.0, In.1",
  "    return r1",
  "",
  "  rec `Other::q/1#22`(int x) :- ",
  "    {2} r1 = SCAN `Deep::Inner::Big.lines/0#dispred#77#prev_delta` OUTPUT In.1, In.0",
  "    return r1",
  "",
  "EVALUATE NONRECURSIVE RELATION:",
  "  #select(int b, int n) :- ",
  "    {2} r1 = SCAN `Deep::Inner::Big.lines/0#dispred#77` OUTPUT In.0 'b', In.1 'n'",
  "    return r1",
}

-- Inst.ql, instantiating parameterized modules
local inst = {
  "import javascript", -- 0
  "module Flow = TaintTracking::Global<Config>;", -- 1
  "module Graph = PathGraph<Flow::PathNode,", -- 2
  "  Flow::PathGraph>;", -- 3
  "from Flow::PathNode n", -- 4
  "select n", -- 5
}

local G = "TaintTracking::Global<Lib::Config>::Flow"

local inst_dil = {
  "`" .. G .. "::p/0#1`()",
  "{ }",
  "",
  "`Lib::PathGraph<" .. G .. "::PathNode," .. G .. "::PathGraph>::edges/2#2`(int a, int b)",
  "{ }",
  "",
  "`Impl::Sens<" .. G .. "::Input>::q/0#3`()",
  "{ }",
  "",
  "`TaintTracking::Global<Lib::Other>::Flow::p/0#4`()",
  "{ }",
  "",
  "#select(/* Lib::PathGraph<" .. G .. "::PathNode, " .. G .. "::PathGraph>::Node */ int n)",
  "{ `TaintTracking::Global<Lib::Other>::Flow::p/0#4`() }",
}

local inst_ra = {
  "EVALUATE NONRECURSIVE RELATION:",
  "  `Impl::Sens<" .. G .. "::Input>::q/0#3`() :- ",
  "    return r1",
  "",
  "EVALUATE NONRECURSIVE RELATION:",
  "  `num#" .. G .. "::p/0#9`(int x) :- ",
  "    return r1",
  "",
  "EVALUATE NONRECURSIVE RELATION:",
  "  #select(int n) :- ",
  "    return r1",
  "",
  "EVALUATE NONRECURSIVE RELATION:",
  "  `num#TaintTracking::Global<Lib::Other>::Flow::p/0#8`() :- ",
  "    return r1",
}

describe("xray dumps", function()
  it("splits DIL into the blank-line separated definitions", function()
    local blocks = xray.blocks(dil, "DIL")
    assert.are.same(
      { 1, 7, 15 },
      vim.tbl_map(function(b)
        return b.first
      end, blocks)
    )
    assert.are.same(
      { { "Lib::helper/1#11" }, { "Deep::Inner::big/2#0154355b" }, { "#select" } },
      vim.tbl_map(function(b)
        return b.names
      end, blocks)
    )
  end)

  it("splits RA into the steps of the plan with all relations of a layer", function()
    local blocks = xray.blocks(ra, "RA")
    assert.are.same(
      { { 1, 1 }, { 2, 5 }, { 7, 15 }, { 17, 20 } },
      vim.tbl_map(function(b)
        return { b.first, b.last }
      end, blocks)
    )
    assert.are.same({ "Deep::Inner::Big.lines/0#dispred#77", "Other::q/1#22" }, blocks[3].names)
    assert.are.same({}, blocks[1].names)
  end)

  it("finds the definitions using each definition by name", function()
    local defs = xray.outline(source)
    local users = xray.users(source, defs)
    local function names(name)
      for _, def in ipairs(defs) do
        if def.name == name then
          return vim.tbl_map(function(d)
            return d.name
          end, users[def] or {})
        end
      end
    end
    -- the class itself, with its characteristic predicate, doesn't count
    assert.are.same({ "Big" }, names "big")
    assert.are.same({ "files", "select" }, names "Big")
    assert.are.same({ "files", "select" }, names "lines")
    assert.are.same({}, names "unused")
  end)

  it("tells the blocks new or changed since the last compile, and how many are gone", function()
    local old =
      { "`M::p/0#aa11`()", "{ x = 1 }", "", "`M::q/0#bb22`()", "{ `M::p/0#aa11`() }", "", "`M::r/0#cc`()", "{ }" }
    local new =
      { "`M::p/0#dd33`()", "{ x = 2 }", "", "`M::q/0#ee44`()", "{ `M::p/0#dd33`() }", "", "`M::s/0#ff`()", "{ }" }
    local old_blocks, blocks = xray.blocks(old, "DIL"), xray.blocks(new, "DIL")
    assert.are.equal(1, xray.diff(old, old_blocks, new, blocks))
    assert.are.same({ "changed", "new" }, { blocks[1].diff, blocks[3].diff })
    -- only the hashes differ
    assert.is_nil(blocks[2].diff)
  end)

  it("sums the time and rows of a relation, telling a bare name only one relation has", function()
    local costs = xray.costs {
      { predicateName = "M::p/0#aa", millis = 2, resultSize = 3 },
      { predicateName = "M::p/0#aa", millis = 5, resultSize = 4 },
      { predicateName = "num#M::q/0#bb", millis = 1, resultSize = 1 },
      { predicateName = "M::q/0#cc", millis = 1, resultSize = 1 },
      { predicateName = "cached_M::r/0#dd", evaluationStrategy = "CACHACA", resultSize = 2 },
    }
    assert.are.same({ 7, 7, 9 }, { costs.by["M::p/0#aa"].millis, costs.by["M::p/0#aa"].rows, costs.total })
    assert.are.equal(costs.by["M::p/0#aa"], costs.bare["M::p/0"])
    assert.is_false(costs.bare["M::q/0"])
    assert.are.same({ how = "cached", rows = 2 }, { how = costs.bare["M::r/0"].how, rows = costs.bare["M::r/0"].rows })
    assert.is_nil(costs.bare["M::r/0"].computed)
  end)

  it("maps the blocks of the query module to its definitions", function()
    local defs = xray.outline(source)
    local mapped = xray.map(xray.blocks(ra, "RA"), "Deep", defs)
    assert.are.same(
      { "Inner::Big.lines/0", "#select" },
      vim.tbl_map(function(m)
        return m.def.keys[1]
      end, mapped)
    )
    -- a class compiles to one relation with its characteristic predicate
    local class = xray.map({ { first = 1, last = 1, names = { "Deep::Inner::Big#33" } } }, "Deep", defs)
    assert.are.equal("class", class[1].def.kind)
  end)

  it("maps the relations of the modules a query instantiates to their aliases", function()
    local defs = xray.outline(inst)
    assert.are.same(
      { "instance Flow 1-1", "instance Graph 2-3", "select select 4-5" },
      vim.tbl_map(function(d)
        return string.format("%s %s %d-%d", d.kind, d.name, d.srow, d.erow)
      end, defs)
    )
    assert.are.same({ "Global<Config>", "PathGraph<PathNode,PathGraph>" }, { defs[1].shape, defs[2].shape })
    assert.are.equal("Global<Opt<int>>", xray.shape "M::Global<Lib::Opt<int>>")
    -- named after the instantiated module, through the ones it instantiates,
    -- but for those of other arguments
    assert.are.same(
      { "Flow", "Graph", "Flow", "select" },
      vim.tbl_map(function(m)
        return m.def.name
      end, xray.map(xray.blocks(inst_dil, "DIL"), "Inst", defs))
    )
  end)
end)

-- the x-ray of Deep.ql with a view of each of KINDS, windows left to right,
-- or of the query NAME with the LINES and the dumps DUMPS
local function open_xray(kinds, name, lines, dumps)
  vim.cmd "silent! only | enew"
  local src = vim.api.nvim_get_current_buf()
  vim.api.nvim_buf_set_name(src, vim.fn.tempname() .. "/" .. (name or "Deep") .. ".ql")
  vim.api.nvim_buf_set_lines(src, 0, -1, false, lines or source)
  local state = xray.attach(src, kinds)
  for _, view in ipairs(state.views) do
    vim.cmd "rightbelow vsplit"
    vim.api.nvim_win_set_buf(0, view.buf)
  end
  vim.cmd "1wincmd w"
  xray.show(state, {
    success = true,
    DIL = dumps and dumps.DIL or dil,
    RA = dumps and dumps.RA or ra,
    messages = { { severity = "WARNING", message = "unused predicate 'unused'" } },
  })
  return state, src
end

-- the text under each mark within a line, with its group
local function spans(bufnr, name)
  local out = {}
  for _, m in
    ipairs(vim.api.nvim_buf_get_extmarks(bufnr, vim.api.nvim_create_namespace(name), 0, -1, { details = true }))
  do
    local d = m[4]
    if d.end_row == m[2] and d.end_col then
      local text = vim.api.nvim_buf_get_text(bufnr, m[2], m[3], m[2], d.end_col, {})[1]
      table.insert(out, string.format("%d %s %s", m[2], text, d.hl_group))
    end
  end
  return out
end

local function marks(bufnr, name)
  local out = {}
  for _, m in
    ipairs(vim.api.nvim_buf_get_extmarks(bufnr, vim.api.nvim_create_namespace(name), 0, -1, { details = true }))
  do
    local d = m[4]
    table.insert(
      out,
      d.hl_group and string.format("%d-%d %s", m[2], d.end_row - 1, d.hl_group)
        or string.format("%d %s", m[2], d.virt_text[1][1])
    )
  end
  return out
end

describe("xray buffers", function()
  local state, src, buf

  before_each(function()
    state, src = open_xray { "DIL" }
    buf = state.views[1].buf
  end)

  after_each(function()
    xray.close(src)
    vim.cmd("bwipeout! " .. src)
  end)

  local function lines()
    return vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  end

  it("shows only the code of the query, colored like its definitions", function()
    assert.are.same({
      "`Deep::Inner::big/2#0154355b`(",
      "  /* Files::File */ interned unique entity f,",
      "  int n",
      ")",
      "{",
      "  `Lib::helper/1#11`(n)",
      "}",
      "",
      "#select(int b, int n)",
      "{",
      "  `Deep::Inner::big/2#0154355b`(b, n)",
      "}",
    }, lines())
    assert.are.same({ "0-6 CodeqlXray1", "8-11 CodeqlXray4", "10-9 CodeqlXray2" }, marks(buf, "codeql_xray"))
    -- Big has no DIL of its own, but its characteristic predicate went into
    -- the select, calling big
    assert.are.same({ "10 `Deep::Inner::big/2#0154355b` CodeqlXray2" }, spans(buf, "codeql_xray"))
    local src_marks = marks(src, "codeql_xray")
    -- big has DIL, lines has only RA, and all keep their colors in either
    assert.is_true(vim.tbl_contains(src_marks, "4-5 CodeqlXray1"))
    assert.is_true(vim.tbl_contains(src_marks, "7-14 CodeqlXray2"))
    assert.is_true(vim.tbl_contains(src_marks, "11-13 CodeqlXray3"))
    assert.is_true(vim.tbl_contains(src_marks, "23-25 CodeqlXray4"))
    -- lines is used by files, without DIL, and the select clause
    assert.is_true(vim.tbl_contains(src_marks, "11 no DIL: inlined into select"))
    assert.is_true(vim.tbl_contains(src_marks, "21 no DIL: unused"))
    assert.is_true(vim.tbl_contains(src_marks, "27 no DIL: inlined"))
    -- a class has code when an inner definition has
    assert.is_true(vim.tbl_contains(src_marks, "7 no DIL: inlined into select"))
    vim.cmd "wincmd l"
    vim.api.nvim_feedkeys(vim.keycode "<Tab>", "x", false)
    src_marks = marks(src, "codeql_xray")
    assert.is_false(vim.tbl_contains(src_marks, "7 no RA: inlined"))
  end)

  it("highlights the code of the definition at the cursor, and the other way around", function()
    vim.api.nvim_win_set_cursor(0, { 25, 0 })
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = src })
    assert.are.same({ "8-11 CodeqlXrayActive" }, marks(buf, "codeql_xray_active"))
    assert.are.same({ "23-25 CodeqlXrayActive" }, marks(src, "codeql_xray_active"))

    vim.cmd "wincmd l"
    vim.api.nvim_win_set_cursor(0, { 2, 0 })
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = buf })
    assert.are.same({ "4-5 CodeqlXrayActive" }, marks(src, "codeql_xray_active"))
    vim.api.nvim_feedkeys(vim.keycode "<CR>", "x", false)
    assert.are.equal(src, vim.api.nvim_get_current_buf())
    assert.are.same({ 5, 0 }, vim.api.nvim_win_get_cursor(0))
  end)

  it("toggles RA and peeks at the relations of the library", function()
    vim.cmd "wincmd l"
    vim.api.nvim_feedkeys(vim.keycode "<Tab>", "x", false)
    assert.are.equal("EVALUATE RECURSIVE LAYER:", lines()[1])
    assert.are.equal("RA", state.views[1].kind)
    -- the previous iteration of a recursive relation is the relation
    vim.api.nvim_win_set_cursor(0, { 8, 30 })
    vim.api.nvim_feedkeys("gd", "x", false)
    assert.are.same({ 1, 0 }, vim.api.nvim_win_get_cursor(0))
    vim.api.nvim_feedkeys(vim.keycode "<Tab>", "x", false)
    vim.api.nvim_win_set_cursor(0, { 6, 6 })
    vim.api.nvim_feedkeys("gd", "x", false)
    local row = vim.api.nvim_win_get_cursor(0)[1]
    assert.are.same({ "overlayLocal", "`Lib::helper/1#11`(int x)" }, vim.list_slice(lines(), row, row + 1))
    -- peeked blocks have no definition in the query
    assert.are.same({ "0-6 CodeqlXray1", "8-11 CodeqlXray4", "10-9 CodeqlXray2" }, marks(buf, "codeql_xray"))
  end)

  it("follows the definitions as the query is edited", function()
    vim.api.nvim_buf_set_lines(src, 0, 0, false, { "", "" })
    vim.api.nvim_exec_autocmds("TextChanged", { buffer = src })
    assert.is_true(vim.tbl_contains(marks(src, "codeql_xray"), "6-7 CodeqlXray1"))
  end)

  it("drops the code of a definition renamed until it compiles again", function()
    assert.is_true(vim.tbl_contains(lines(), "`Deep::Inner::big/2#0154355b`("))
    local line = vim.api.nvim_buf_get_lines(src, 5, 6, false)[1]
    vim.api.nvim_buf_set_lines(src, 5, 6, false, { (line:gsub("big%(", "bigger(")) })
    vim.api.nvim_exec_autocmds("TextChanged", { buffer = src })
    assert.is_false(vim.tbl_contains(lines(), "`Deep::Inner::big/2#0154355b`("))
  end)

  it("shows why the query doesn't compile", function()
    xray.show(state, {
      success = false,
      messages = {
        { severity = "ERROR", message = "could not resolve type Bigg", position = { line = 24, column = 6 } },
      },
    })
    assert.are.same({ "-- Deep.ql doesn't compile", "error:24:6: could not resolve type Bigg" }, lines())
  end)
end)

describe("xray colors", function()
  it("colors each definition differently, and its code in the dumps the same", function()
    local lines, dil = {}, {}
    for i = 1, 8 do
      lines[#lines + 1] = string.format("predicate p%d() { any() }", i)
      vim.list_extend(dil, { string.format("`Many::p%d/0#%d`()", i, i), "{ }", "" })
    end
    local state, src = open_xray({ "DIL" }, "Many", lines, { DIL = dil, RA = {} })
    local function groups(buf)
      local out = {}
      for _, m in
        ipairs(vim.api.nvim_buf_get_extmarks(buf, vim.api.nvim_create_namespace "codeql_xray", 0, -1, {
          details = true,
        }))
      do
        if m[4].hl_group then
          out[#out + 1] = m[4].hl_group
        end
      end
      return out
    end
    local ql, code = groups(src), groups(state.views[1].buf)
    assert.are.equal(8, #ql)
    assert.are.same(ql, code)
    local backgrounds = {}
    for _, group in ipairs(ql) do
      local bg = vim.api.nvim_get_hl(0, { name = group }).bg
      assert.is_not_nil(bg)
      assert.is_nil(backgrounds[bg], group)
      backgrounds[bg] = true
    end
    xray.close(src)
    vim.cmd("bwipeout! " .. src)
  end)
end)

describe("xray columns", function()
  local state, src, dil_view, ra_view

  before_each(function()
    state, src = open_xray { "DIL", "RA" }
    dil_view, ra_view = state.views[1], state.views[2]
  end)

  after_each(function()
    xray.close(src)
    vim.cmd("bwipeout! " .. src)
  end)

  it("tells which dumps a definition has no code in", function()
    local src_marks = marks(src, "codeql_xray")
    assert.is_true(vim.tbl_contains(src_marks, "11 no DIL: inlined into select"))
    assert.is_true(vim.tbl_contains(src_marks, "21 no DIL or RA: unused"))
    -- the class has RA through lines, but no DIL
    assert.is_true(vim.tbl_contains(src_marks, "7 no DIL: inlined into select"))
    -- big is inlined into the characteristic predicate of Big
    assert.is_true(vim.tbl_contains(src_marks, "4 no RA: inlined into Big"))
  end)

  it("highlights the definition at the cursor in the query and both dumps", function()
    vim.api.nvim_win_set_cursor(0, { 25, 0 })
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = src })
    assert.are.same({ "8-11 CodeqlXrayActive" }, marks(dil_view.buf, "codeql_xray_active"))
    assert.are.same({ "10-13 CodeqlXrayActive" }, marks(ra_view.buf, "codeql_xray_active"))

    vim.cmd "2wincmd w"
    vim.api.nvim_win_set_cursor(0, { 2, 0 })
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = dil_view.buf })
    assert.are.same({ "4-5 CodeqlXrayActive" }, marks(src, "codeql_xray_active"))
    -- big is inlined into the RA of lines, which scans it
    assert.are.same({ "3 `Deep::Inner::big/2#0154355b` CodeqlXrayActive" }, spans(ra_view.buf, "codeql_xray_active"))
    assert.are.same({ "3 `Deep::Inner::big/2#0154355b` CodeqlXray1" }, spans(ra_view.buf, "codeql_xray"))
  end)

  it("scrolls the other dumps to the definition at the cursor", function()
    local win = vim.fn.bufwinid(ra_view.buf)
    -- a short RA window, showing its first lines
    vim.api.nvim_open_win(vim.api.nvim_create_buf(false, true), false, { win = win, split = "below" })
    vim.api.nvim_win_set_height(win, 3)
    vim.api.nvim_win_set_cursor(win, { 1, 0 })
    assert.are.equal(1, vim.fn.line("w0", win))
    vim.api.nvim_win_set_cursor(0, { 25, 0 })
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = src })
    assert.are.equal(11, vim.fn.line("w0", win))
  end)

  it("goes to the code of the same definition in the other dump", function()
    vim.cmd "2wincmd w"
    vim.api.nvim_win_set_cursor(0, { 10, 0 })
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = dil_view.buf })
    vim.api.nvim_feedkeys(vim.keycode "<Tab>", "x", false)
    assert.are.equal(ra_view.buf, vim.api.nvim_get_current_buf())
    assert.are.same({ 11, 0 }, vim.api.nvim_win_get_cursor(0))
    assert.are.equal("DIL", dil_view.kind)
    vim.api.nvim_feedkeys(vim.keycode "<Tab>", "x", false)
    assert.are.equal(dil_view.buf, vim.api.nvim_get_current_buf())
    assert.are.same({ 9, 0 }, vim.api.nvim_win_get_cursor(0))
  end)

  it("goes to the code of the same relation of a definition with several", function()
    xray.show(state, {
      success = true,
      DIL = vim.list_extend(vim.deepcopy(dil), { "", "#select#query(int b)", "{", "  #select(b, _)", "}" }),
      RA = vim.list_extend(
        vim.deepcopy(ra),
        { "", "EVALUATE NONRECURSIVE RELATION:", "  #select#query(int b) :- ", "    return r1" }
      ),
    })
    vim.cmd "2wincmd w"
    vim.api.nvim_win_set_cursor(0, { 15, 0 })
    vim.api.nvim_feedkeys(vim.keycode "<Tab>", "x", false)
    local row = vim.api.nvim_win_get_cursor(0)[1]
    assert.are.equal("  #select#query(int b) :- ", vim.api.nvim_buf_get_lines(0, row, row + 1, false)[1])
    vim.api.nvim_feedkeys(vim.keycode "<Tab>", "x", false)
    assert.are.equal("#select#query(int b)", vim.api.nvim_get_current_line())
  end)

  it("marks the block of the relation at the cursor in both dumps, as it moves", function()
    xray.show(state, {
      success = true,
      DIL = vim.list_extend(vim.deepcopy(dil), { "", "#select#query(int b)", "{", "  #select(b, _)", "}" }),
      RA = vim.list_extend(
        vim.deepcopy(ra),
        { "", "EVALUATE NONRECURSIVE RELATION:", "  #select#query(int b) :- ", "    return r1" }
      ),
    })
    local function rows(buf)
      local out = {}
      for _, m in
        ipairs(vim.api.nvim_buf_get_extmarks(buf, vim.api.nvim_create_namespace "codeql_xray_peer", 0, -1, {}))
      do
        out[#out + 1] = m[2]
      end
      return out
    end
    local function ra_block()
      local r = rows(ra_view.buf)
      return vim.api.nvim_buf_get_lines(ra_view.buf, r[1] + 1, r[1] + 2, false)[1]
    end
    vim.cmd "2wincmd w"
    local select = vim.fn.search "^#select(" - 1
    vim.api.nvim_win_set_cursor(0, { select + 1, 0 })
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = dil_view.buf })
    assert.are.equal(select, rows(dil_view.buf)[1])
    local first = ra_block()
    vim.api.nvim_win_set_cursor(0, { vim.fn.search "^#select#query", 0 })
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = dil_view.buf })
    assert.are.same({ dil_view.spans[#dil_view.spans].first }, { rows(dil_view.buf)[1] })
    assert.are.equal("  #select#query(int b) :- ", ra_block())
    assert.are_not.equal(first, ra_block())
  end)

  it("marks the blocks changed since the last compile, and goes to them", function()
    local changed = vim.deepcopy(ra)
    changed[19] = "    {2} r1 = SCAN `Deep::Inner::Big.lines/0#dispred#78` OUTPUT In.1 'b', In.0 'n'"
    xray.show(state, { success = true, DIL = dil, RA = changed })
    local diff = vim.api.nvim_create_namespace "codeql_xray_diff"
    assert.are.same({}, vim.api.nvim_buf_get_extmarks(dil_view.buf, diff, 0, -1, {}))
    local found = vim.api.nvim_buf_get_extmarks(ra_view.buf, diff, 0, -1, {})
    assert.are.equal(1, #found)
    assert.are.equal(
      "  #select(int b, int n) :- ",
      vim.api.nvim_buf_get_lines(ra_view.buf, found[1][2] + 1, found[1][2] + 2, false)[1]
    )
    local win = vim.fn.bufwinid(ra_view.buf)
    assert.is_truthy(vim.wo[win].winbar:find("1 changed", 1, true))
    vim.api.nvim_set_current_win(win)
    vim.api.nvim_win_set_cursor(0, { 1, 0 })
    vim.api.nvim_feedkeys("]c", "x", false)
    assert.are.equal(found[1][2] + 1, vim.api.nvim_win_get_cursor(0)[1])
    -- compiling the same again changes nothing
    xray.show(state, { success = true, DIL = dil, RA = changed })
    assert.are.same({}, vim.api.nvim_buf_get_extmarks(ra_view.buf, diff, 0, -1, {}))
    assert.is_falsy(vim.wo[win].winbar:find("changed", 1, true))
  end)

  it("tells the time, rows and tuples of the relations the last run of the query evaluated", function()
    local performance = require "codeql.performance"
    local summary_events = performance.summary_events
    performance.summary_events = function(_, callback)
      callback {
        -- the same plan, on another relation, recursive over two iterations
        {
          predicateName = "Deep::Inner::Big.lines/0#dispred#77",
          millis = 1200,
          resultSize = 4999,
          ra = { base = { "    {2} r1 = SCAN `cached_Other::q/1#22` OUTPUT In.0, In.1", "    return r1" } },
          pipelineRuns = { { raReference = "base", counts = { 2000 } }, { raReference = "base", counts = { 2999 } } },
        },
        -- the same plan, on the cached relation, named unquoted
        {
          predicateName = "#select",
          millis = 0,
          resultSize = 7,
          ra = {
            pipeline = {
              "    {2} r1 = SCAN cached_Deep::Inner::Big.lines/0#dispred#77 OUTPUT In.0, In.1",
              "    return r1",
            },
          },
          -- -1 for no count
          pipelineRuns = { { raReference = "pipeline", counts = { 7 } }, { raReference = "pipeline", counts = { -1 } } },
        },
        -- another plan, timed with its layer
        {
          predicateName = "Other::q/1#22",
          evaluationStrategy = "IN_LAYER",
          resultSize = 1,
          ra = { pipeline = { "    {1} r1 = CONSTANT(int)[2]", "    return r1" } },
          pipelineRuns = { { raReference = "pipeline", counts = { 1 } } },
        },
        -- the library, not shown
        { predicateName = "Lib::helper/1#11", millis = 500, resultSize = 1, ra = {}, pipelineRuns = {} },
        -- a DIL relation inlined in the RA, not evaluated
        { predicateName = "Deep::Inner::big/2#0154355b", evaluationStrategy = "SENTINEL_EMPTY" },
      }
    end
    vim.api.nvim_exec_autocmds("User", {
      pattern = "CodeqlQueryRun",
      data = { query = state.path, log_path = "evaluator-log.jsonl" },
    })
    performance.summary_events = summary_events

    local cost = vim.api.nvim_create_namespace "codeql_xray_cost"
    -- the virtual text of the cost marks on the RA line ROW
    local function on(row)
      local out = {}
      for _, m in ipairs(vim.api.nvim_buf_get_extmarks(ra_view.buf, cost, { row, 0 }, { row, -1 }, { details = true })) do
        local d = m[4]
        for _, chunk in ipairs(d.virt_text or {}) do
          out[#out + 1] = (d.virt_text_pos == "overlay" and "over:" or "eol:") .. chunk[1]
        end
        for _, line in ipairs(d.virt_lines or {}) do
          local text = ""
          for _, chunk in ipairs(line) do
            text = text .. chunk[1]
          end
          out[#out + 1] = "below:" .. text
        end
      end
      return out
    end
    local function at(pattern)
      return on(vim.fn.match(ra_view.lines, pattern))
    end
    -- the counts summed over the iterations, over the indentation, and the
    -- relation the evaluated step reads instead
    assert.are.same(
      { "over:5.0k", "below:  ≠ {2} r1 = SCAN `cached_Other::q/1#22` OUTPUT In.0, In.1" },
      at "SCAN `Deep::Inner::big"
    )
    local select = vim.fn.match(ra_view.lines, "SCAN `Deep::Inner::Big.lines/0#dispred#77` OUTPUT")
    assert.are.same({ "over:  7 " }, on(select))
    assert.are.same({ "eol:⏱ <1 ms · 7 rows" }, on(select + 1))
    -- the plan evaluated where the dump has no steps of its shape, after
    -- the time of the whole layer
    local q = vim.fn.match(ra_view.lines, "prev_delta")
    assert.are.same({}, on(q))
    assert.are.same({
      "eol:⏱ 1.2 s · 5.0k rows",
      "below:    evaluated with the statistics of the database:",
      "below:  1 {1} r1 = CONSTANT(int)[2]",
      "below:    return r1",
    }, on(q + 1))
    -- the time of the query's own relations of the whole run
    local win = vim.fn.bufwinid(ra_view.buf)
    assert.is_truthy(vim.wo[win].winbar:find("⏱ 1.2 s of 1.7 s", 1, true))
    -- the DIL at the closing brace of the block
    local dil_row = #dil_view.lines - 1
    local dil_marks = vim.api.nvim_buf_get_extmarks(
      dil_view.buf,
      cost,
      { dil_row, 0 },
      { dil_row, -1 },
      { details = true }
    )
    assert.are.equal("⏱ <1 ms · 7 rows", dil_marks[1][4].virt_text[1][1])
    local big = vim.fn.match(dil_view.lines, "^}", vim.fn.match(dil_view.lines, "big/2"))
    dil_marks = vim.api.nvim_buf_get_extmarks(dil_view.buf, cost, { big, 0 }, { big, -1 }, { details = true })
    assert.are.equal("⏱ skipped: an input is empty", dil_marks[1][4].virt_text[1][1])
    -- a run taking it from the cache
    performance.summary_events = function(_, callback)
      callback { { predicateName = "Deep::Inner::big/2#0154355b", evaluationStrategy = "CACHACA", resultSize = 3 } }
    end
    vim.api.nvim_exec_autocmds("User", {
      pattern = "CodeqlQueryRun",
      data = { query = state.path, log_path = "evaluator-log.jsonl" },
    })
    performance.summary_events = summary_events
    dil_marks = vim.api.nvim_buf_get_extmarks(dil_view.buf, cost, { big, 0 }, { big, -1 }, { details = true })
    assert.are.equal("⏱ cached · 3 rows", dil_marks[1][4].virt_text[1][1])
  end)

  it("flags the steps blowing up, beside the cost of the run before, and goes to them", function()
    local performance = require "codeql.performance"
    local history = require("codeql.history").entries()
    local function log()
      local path = vim.fn.tempname()
      vim.fn.writefile({}, path)
      return path
    end
    local previous = { query = state.path, log_path = log() }
    local run = { query = state.path, log_path = log() }
    local scan = "    {2} r1 = SCAN `cached_Other::q/1#22` OUTPUT In.0, In.1"
    local delta = "    {2} r1 = SCAN `Big.lines#prev_delta` OUTPUT In.1, In.0"
    local function big(millis, counts, q_counts)
      return {
        -- a plan of another shape
        {
          predicateName = "Other::q/1#22",
          raHash = "hq",
          evaluationStrategy = "IN_LAYER",
          resultSize = 10,
          dependencies = { q = "hq" },
          ra = {
            pipeline = { "    {1} r1 = CONSTANT(int)[2]", "    return r1" },
            -- of the shape of the base case too
            rec = { delta, "    return r1" },
          },
          pipelineRuns = { { raReference = "pipeline", counts = q_counts }, { raReference = "rec", counts = { 7 } } },
        },
        {
          predicateName = "Deep::Inner::Big.lines/0#dispred#77",
          millis = millis,
          resultSize = 20,
          dependencies = { q = "hq" },
          ra = { base = { scan, "    return r1" } },
          pipelineRuns = { { raReference = "base", counts = counts } },
        },
      }
    end
    local summary_events = performance.summary_events
    performance.summary_events = function(entry, callback)
      -- a regression: 5000 tuples for 20 rows, when there were 20
      callback(entry.log_path == run.log_path and big(1200, { 5000 }, { 600 }) or big(40, { 20 }, { 10 }))
    end
    local ok, err = pcall(function()
      table.insert(history, previous)
      table.insert(history, run)
      vim.api.nvim_exec_autocmds("User", { pattern = "CodeqlQueryRun", data = run })
      local cost = vim.api.nvim_create_namespace "codeql_xray_cost"
      local row = vim.fn.match(ra_view.lines, "SCAN `Deep::Inner::big")
      local marks = vim.api.nvim_buf_get_extmarks(ra_view.buf, cost, { row, 0 }, { row, -1 }, { details = true })
      assert.are.same({ "5.0k", "CodeqlXrayBlowup" }, marks[1][4].virt_text[1])
      -- at the end of the layer
      local last = vim.fn.match(ra_view.lines, "prev_delta") + 1
      marks = vim.api.nvim_buf_get_extmarks(ra_view.buf, cost, { last, 0 }, { last, -1 }, { details = true })
      local text, below = {}, {}
      for _, m in ipairs(marks) do
        vim.list_extend(text, m[4].virt_text or {})
        vim.list_extend(below, m[4].virt_lines or {})
      end
      assert.are.same({
        { "⏱ 1.2 s · 30 rows", "CodeqlXrayCost" },
        { " · ×250 blowup", "CodeqlXrayBlowup" },
        { "  was 40 ms · 30 rows", "CodeqlXrayWas" },
      }, text)
      -- beside its definition in the query too, and none beside one inlined
      local function src_marks(r)
        local out = {}
        for _, m in ipairs(vim.api.nvim_buf_get_extmarks(src, cost, { r, 0 }, { r, -1 }, { details = true })) do
          vim.list_extend(out, m[4].virt_text)
        end
        return out
      end
      assert.are.same({}, src_marks(11))
      assert.are.same(text, src_marks(13))
      assert.are.same({}, src_marks(21))
      -- compiled again without its code: nothing it cost
      xray.show(state, { success = true, DIL = {}, RA = {}, messages = {} })
      assert.are.same({}, src_marks(13))
      xray.show(state, { success = true, DIL = dil, RA = ra, messages = {} })
      -- 600 tuples for 10 rows, of the plan evaluated
      assert.are.same({ "600 ", "CodeqlXrayBlowup" }, below[2][1])
      local win = vim.fn.bufwinid(ra_view.buf)
      assert.is_truthy(vim.wo[win].winbar:find("⏱ 1.2 s of 1.2 s, was 40 ms of 40 ms", 1, true))
      vim.api.nvim_set_current_win(win)
      vim.api.nvim_win_set_cursor(0, { 1, 0 })
      vim.api.nvim_feedkeys("]x", "x", false)
      assert.are.equal(row + 1, vim.api.nvim_win_get_cursor(0)[1])
      vim.api.nvim_feedkeys("]x", "x", false)
      assert.are.equal(last + 1, vim.api.nvim_win_get_cursor(0)[1])
      vim.api.nvim_feedkeys("[x", "x", false)
      assert.are.equal(row + 1, vim.api.nvim_win_get_cursor(0)[1])
      -- the step of the hotspots, from another window
      vim.api.nvim_set_current_win(vim.fn.bufwinid(src))
      assert.is_true(xray.reveal(state.path, "Deep::Inner::Big.lines/0#dispred#77", scan))
      assert.are.same({ win, row + 1 }, { vim.api.nvim_get_current_win(), vim.api.nvim_win_get_cursor(0)[1] })
      -- the step it was matched with, of a shape another step has too
      assert.is_true(xray.reveal(state.path, "Other::q/1#22", delta))
      assert.are.equal(vim.fn.match(ra_view.lines, "prev_delta") + 1, vim.api.nvim_win_get_cursor(0)[1])
      -- a relation of the libraries, peeked at
      assert.is_true(xray.reveal(state.path, "Lib::helper/1#11"))
      assert.are.equal("  `Lib::helper/1#11`(int x) :- ", vim.fn.getline(vim.fn.line "." + 1))
      assert.is_false(xray.reveal("/elsewhere/Other.ql", "Lib::helper/1#11"))
    end)
    performance.summary_events = summary_events
    for i = #history, 1, -1 do
      if history[i] == run or history[i] == previous then
        table.remove(history, i)
      end
    end
    assert(ok, err)
  end)

  it("tells the tuples of each step in the run compared with, and goes to the steps by their tuples", function()
    local performance = require "codeql.performance"
    local history = require("codeql.history").entries()
    local function log()
      local path = vim.fn.tempname()
      vim.fn.writefile({}, path)
      return path
    end
    local base = { query = state.path, log_path = log(), cold = true }
    local previous = { query = state.path, log_path = log() }
    local run = { query = state.path, log_path = log(), cold = true }
    local scan = "    {2} r1 = SCAN `cached_Other::q/1#22` OUTPUT In.0, In.1"
    local delta = "    {2} r1 = SCAN `Big.lines#prev_delta` OUTPUT In.1, In.0"
    local function big(millis, scanned, delta_count)
      return {
        {
          predicateName = "Other::q/1#22",
          evaluationStrategy = "IN_LAYER",
          resultSize = 10,
          ra = { rec = { delta, "    return r1" } },
          pipelineRuns = { { raReference = "rec", counts = { delta_count } } },
        },
        {
          predicateName = "Deep::Inner::Big.lines/0#dispred#77",
          millis = millis,
          resultSize = 20,
          ra = { base = { scan, "    return r1" } },
          pipelineRuns = { { raReference = "base", counts = { scanned } } },
        },
      }
    end
    local by_log = {
      [base.log_path] = big(40, 20, 7),
      [previous.log_path] = big(900, 3000, 7),
      [run.log_path] = big(1200, 5000, 7),
    }
    local summary_events = performance.summary_events
    performance.summary_events = function(entry, callback)
      callback(by_log[entry.log_path])
    end
    local ok, err = pcall(function()
      vim.list_extend(history, { base, previous, run })
      vim.api.nvim_exec_autocmds("User", { pattern = "CodeqlQueryRun", data = run })
      local cost = vim.api.nvim_create_namespace "codeql_xray_cost"
      local row = vim.fn.match(ra_view.lines, "SCAN `Deep::Inner::big")
      local d = vim.fn.match(ra_view.lines, "prev_delta")
      local function at(r)
        local out = {}
        for _, m in ipairs(vim.api.nvim_buf_get_extmarks(ra_view.buf, cost, { r, 0 }, { r, -1 }, { details = true })) do
          for _, chunk in ipairs(m[4].virt_text or {}) do
            out[#out + 1] = vim.trim(chunk[1])
          end
        end
        return out
      end
      -- the step made 3000 tuples the run before; the other one, as many
      assert.are.same({ "5.0k", "was 3.0k" }, at(row))
      assert.are.same({ "7" }, at(d))
      local win = vim.fn.bufwinid(ra_view.buf)
      assert.is_truthy(vim.wo[win].winbar:find("⏱ 1.2 s of 1.2 s cold, was 900 ms of 900 ms", 1, true))

      performance.pin(base)
      assert.are.same({ "5.0k", "was 20" }, at(row))
      assert.is_truthy(vim.wo[win].winbar:find("cold, baseline 40 ms of 40 ms cold", 1, true))

      -- the steps by their tuples, the most first
      vim.api.nvim_set_current_win(win)
      vim.api.nvim_win_set_cursor(0, { 1, 0 })
      vim.api.nvim_feedkeys("]h", "x", false)
      assert.are.equal(row + 1, vim.api.nvim_win_get_cursor(0)[1])
      vim.api.nvim_feedkeys("]h", "x", false)
      assert.are.equal(d + 1, vim.api.nvim_win_get_cursor(0)[1])
      -- none after the last
      vim.v.errmsg = ""
      vim.api.nvim_feedkeys("]h", "x", false)
      assert.are.equal(d + 1, vim.api.nvim_win_get_cursor(0)[1])
      assert.are.equal("", vim.v.errmsg)
      vim.api.nvim_feedkeys("[h", "x", false)
      assert.are.equal(row + 1, vim.api.nvim_win_get_cursor(0)[1])
      vim.api.nvim_win_set_cursor(0, { 1, 0 })
      vim.api.nvim_feedkeys("[h", "x", false)
      assert.are.equal(d + 1, vim.api.nvim_win_get_cursor(0)[1])

      -- the last run pinned instead, compared with nothing then
      vim.api.nvim_feedkeys("B", "x", false)
      assert.is_true(performance.is_baseline(run))
      assert.are.same({ "5.0k", "was 3.0k" }, at(row))
      vim.api.nvim_feedkeys("B", "x", false)
      assert.is_nil(performance.baseline)
    end)
    performance.baseline = nil
    performance.summary_events = summary_events
    for i = #history, 1, -1 do
      if vim.tbl_contains({ base, previous, run }, history[i]) then
        table.remove(history, i)
      end
    end
    assert(ok, err)
  end)

  it("peeks at the same relation of the libraries in the other dump", function()
    vim.cmd "2wincmd w"
    local row = vim.fn.search "`Lib::helper"
    vim.api.nvim_win_set_cursor(0, { row, 4 })
    vim.api.nvim_feedkeys("gd", "x", false)
    assert.are.equal("`Lib::helper/1#11`(int x)", vim.fn.getline(vim.fn.line "." + 1))
    vim.api.nvim_feedkeys(vim.keycode "<Tab>", "x", false)
    assert.are.equal(ra_view.buf, vim.api.nvim_get_current_buf())
    assert.are.equal("  `Lib::helper/1#11`(int x) :- ", vim.fn.getline(vim.fn.line "." + 1))
  end)

  it("keeps the kind of a dump in a narrow bar", function()
    local bar = vim.api.nvim_eval_statusline(
      vim.wo[vim.fn.bufwinid(ra_view.buf)].winbar,
      { winid = vim.fn.bufwinid(ra_view.buf), use_winbar = true, maxwidth = 20 }
    ).str
    assert.are.equal(" RA", bar:sub(1, 3))
  end)

  it("highlights the types naming a class inlined into its users", function()
    local with_types = vim.deepcopy(dil)
    with_types[15] = "#select(/* Deep::Inner::Big */ interned unique entity b, int n)"
    xray.show(state, { success = true, DIL = with_types, RA = ra })
    -- a short DIL window, showing its first lines
    local win = vim.fn.bufwinid(dil_view.buf)
    vim.api.nvim_open_win(vim.api.nvim_create_buf(false, true), false, { win = win, split = "below" })
    vim.api.nvim_win_set_height(win, 3)
    vim.api.nvim_win_set_cursor(win, { 1, 0 })
    vim.api.nvim_win_set_cursor(0, { 8, 0 })
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = src })
    -- and the call of its characteristic predicate, once each
    assert.are.same({
      "8 /* Deep::Inner::Big */ CodeqlXrayActive",
      "10 `Deep::Inner::big/2#0154355b` CodeqlXrayActive",
    }, spans(dil_view.buf, "codeql_xray_active"))
    -- and scrolls to them
    assert.are.equal(9, vim.fn.line("w0", win))
  end)

  it("keeps the other view when one is closed", function()
    vim.cmd("bwipeout " .. ra_view.buf)
    assert.are.same({ dil_view }, state.views)
    assert.are.equal(state, xray.get(src))
  end)
end)

-- Route.ql, a class inlined into the select
local route = {
  "import javascript", -- 0
  'predicate isRoute(File f) { f.getBaseName() = "r.js" }', -- 1
  "class Input extends DataFlow::Node {", -- 2
  "  Input() { isRoute(this.getFile()) }", -- 3
  "  string kind() { result = super.getSourceType() }", -- 4
  "}", -- 5
  "from Input i", -- 6
  "select i, i.kind()", -- 7
}

local route_dil = {
  "`Route::isRoute/1#aa`(/* Files::File */ interned unique entity f)",
  '{ `Files::File.getBaseName/0#dispred#bb`(f, "r.js") }',
  "",
  "#select(/* Route::Input */ DataFlowNode#4b input, string kind)",
  "{",
  "  `Route::isRoute/1#aa`(`AST::AstNode.getFile/0#dispred#cc`(input)) and",
  "  `DataFlow::Node.getSourceType/0#dd`(input, kind) and",
  "  `Lib::Input.kind/0#ee`(input, _)",
  "}",
}

local route_ra = {
  "EVALUATE NONRECURSIVE RELATION:",
  "  `Route::isRoute/1#aa`(int f) :- ",
  "    {1} r1 = SCAN `Files::File.getBaseName/0#dispred#bb` OUTPUT In.0",
  "    return r1",
  "",
  "EVALUATE NONRECURSIVE RELATION:",
  "  #select(numbered_tuple input, string kind) :- ",
  "    {1} r1 = JOIN `Route::isRoute/1#aa` WITH `AST::AstNode.getFile/0#dispred#cc` ON In.0 OUTPUT Rhs.0 'input'",
  "    {2} r2 = JOIN r1 WITH `DataFlow::Node.getSourceType/0#dd` ON In.0 OUTPUT In.0 'input', Rhs.1 'kind'",
  "    return r2",
}

describe("xray inlined definitions", function()
  local state, src, dil_view, ra_view

  before_each(function()
    state, src = open_xray({ "DIL", "RA" }, "Route", route, { DIL = route_dil, RA = route_ra })
    dil_view, ra_view = state.views[1], state.views[2]
  end)

  after_each(function()
    xray.close(src)
    vim.cmd("bwipeout! " .. src)
  end)

  it("color the code of their users they went into", function()
    -- each definition in its own color, even with no code of its own
    local src_marks = marks(src, "codeql_xray")
    assert.is_true(vim.tbl_contains(src_marks, "1-1 CodeqlXray1"))
    assert.is_true(vim.tbl_contains(src_marks, "2-5 CodeqlXray2"))
    assert.is_true(vim.tbl_contains(src_marks, "4-4 CodeqlXray3"))
    assert.is_true(vim.tbl_contains(src_marks, "6-7 CodeqlXray4"))
    assert.is_true(vim.tbl_contains(src_marks, "2 no DIL or RA: inlined into select"))
    -- the class: the type naming it and the predicates its characteristic
    -- predicate calls; its member: the predicate it calls
    assert.are.same({
      "3 /* Route::Input */ CodeqlXray2",
      "5 `Route::isRoute/1#aa` CodeqlXray2",
      "5 `AST::AstNode.getFile/0#dispred#cc` CodeqlXray2",
      "6 `DataFlow::Node.getSourceType/0#dd` CodeqlXray3",
    }, spans(dil_view.buf, "codeql_xray"))
    -- and in the RA the columns of the variables of the class
    assert.are.same({
      "6 input CodeqlXray2",
      "7 `Route::isRoute/1#aa` CodeqlXray2",
      "7 `AST::AstNode.getFile/0#dispred#cc` CodeqlXray2",
      "7 'input' CodeqlXray2",
      "8 `DataFlow::Node.getSourceType/0#dd` CodeqlXray3",
      "8 'input' CodeqlXray2",
    }, spans(ra_view.buf, "codeql_xray"))
  end)

  it("follow the cursor from the query to their code and back", function()
    vim.api.nvim_win_set_cursor(0, { 5, 0 })
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = src })
    assert.are.same(
      { "6 `DataFlow::Node.getSourceType/0#dd` CodeqlXrayActive" },
      spans(dil_view.buf, "codeql_xray_active")
    )
    assert.are.same(
      { "8 `DataFlow::Node.getSourceType/0#dd` CodeqlXrayActive" },
      spans(ra_view.buf, "codeql_xray_active")
    )

    vim.cmd "3wincmd w"
    -- on the columns of the class in the select
    vim.api.nvim_win_set_cursor(0, { 9, 83 })
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = ra_view.buf })
    assert.are.same({ "2-5 CodeqlXrayActive" }, marks(src, "codeql_xray_active"))
    assert.are.same({
      "3 /* Route::Input */ CodeqlXrayActive",
      "5 `Route::isRoute/1#aa` CodeqlXrayActive",
      "5 `AST::AstNode.getFile/0#dispred#cc` CodeqlXrayActive",
    }, spans(dil_view.buf, "codeql_xray_active"))
    -- elsewhere in the select, even past them
    vim.api.nvim_win_set_cursor(0, { 9, 95 })
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = ra_view.buf })
    assert.are.same({ "6-7 CodeqlXrayActive" }, marks(src, "codeql_xray_active"))
  end)
end)

describe("xray instances", function()
  local state, src, dil_view, ra_view

  before_each(function()
    state, src = open_xray({ "DIL", "RA" }, "Inst", inst, { DIL = inst_dil, RA = inst_ra })
    dil_view, ra_view = state.views[1], state.views[2]
  end)

  after_each(function()
    xray.close(src)
    vim.cmd("bwipeout! " .. src)
  end)

  it("folds the relations of an instantiated module into one line", function()
    local win = vim.fn.bufwinid(dil_view.buf)
    vim.api.nvim_win_call(win, function()
      -- the code of each definition together, in the order of the query
      assert.are.same({ 1, 5 }, { vim.fn.foldclosed(1), vim.fn.foldclosedend(1) })
      assert.are.equal(
        "▸ Flow  ·  2 blocks  ·  TaintTracking::Global<Config>  ·  zo opens",
        vim.fn.foldtextresult(1)
      )
      assert.are.equal(7, vim.fn.foldclosed(7))
      assert.are.equal("#select(", vim.fn.getline(vim.fn.foldclosedend(7) + 2):sub(1, 8))
    end)
    -- and keeps an open one open
    vim.api.nvim_win_call(win, function()
      vim.cmd "1foldopen"
    end)
    xray.show(state, { success = true, DIL = inst_dil, RA = inst_ra })
    vim.api.nvim_win_call(win, function()
      assert.are.same({ -1, 7 }, { vim.fn.foldclosed(1), vim.fn.foldclosed(7) })
    end)
  end)

  it("peeks at a relation of the libraries in the other dump, named differently", function()
    vim.cmd "2wincmd w"
    vim.api.nvim_win_set_cursor(0, { vim.fn.search "Lib::Other", 4 })
    vim.api.nvim_feedkeys("gd", "x", false)
    vim.api.nvim_feedkeys(vim.keycode "<Tab>", "x", false)
    assert.are.equal(ra_view.buf, vim.api.nvim_get_current_buf())
    assert.are.equal(
      "  `num#TaintTracking::Global<Lib::Other>::Flow::p/0#8`() :- ",
      vim.fn.getline(vim.fn.line "." + 1)
    )
  end)

  it("marks no other block for a relation only one dump has, nor for a closed fold", function()
    xray.show(state, {
      success = true,
      DIL = vim.list_extend({ "`" .. G .. "::r/0#5`()", "{ }", "" }, vim.deepcopy(inst_dil)),
      RA = inst_ra,
    })
    local peer = vim.api.nvim_create_namespace "codeql_xray_peer"
    vim.cmd "2wincmd w"
    vim.api.nvim_win_set_cursor(0, { 1, 0 })
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = dil_view.buf })
    assert.are.same({}, vim.api.nvim_buf_get_extmarks(dil_view.buf, peer, 0, -1, {}))
    vim.cmd "normal! zo"
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = dil_view.buf })
    assert.are_not.same({}, vim.api.nvim_buf_get_extmarks(dil_view.buf, peer, 0, -1, {}))
    assert.are.same({}, vim.api.nvim_buf_get_extmarks(ra_view.buf, peer, 0, -1, {}))
  end)

  it("opens the fold of a block changed since the last compile, and counts it", function()
    local changed = vim.deepcopy(inst_ra)
    changed[7] = "    return r2"
    xray.show(state, { success = true, DIL = inst_dil, RA = changed })
    vim.cmd "3wincmd w"
    assert.are.equal(1, ra_view.folds[1].changed)
    vim.api.nvim_win_set_cursor(0, { 1, 0 })
    assert.are_not.equal(-1, vim.fn.foldclosed(1))
    vim.api.nvim_feedkeys("]c", "x", false)
    assert.are.equal("  `num#" .. G .. "::p/0#9`(int x) :- ", vim.fn.getline(vim.fn.line "." + 1))
    assert.are.equal(-1, vim.fn.foldclosed ".")
  end)

  it("goes over a closed fold as one block", function()
    vim.cmd "2wincmd w"
    vim.api.nvim_win_set_cursor(0, { 1, 0 })
    vim.api.nvim_feedkeys("]]", "x", false)
    assert.are.equal(7, vim.fn.line ".")
    vim.api.nvim_feedkeys("]]", "x", false)
    assert.are.equal("#select(", vim.fn.getline("."):sub(1, 8))
    vim.api.nvim_feedkeys("[[[[", "x", false)
    assert.are.equal(1, vim.fn.line ".")
    -- and an open one as its blocks
    vim.cmd "1foldopen"
    vim.api.nvim_feedkeys("]]", "x", false)
    assert.are.equal(4, vim.fn.line ".")
  end)

  it("goes to the same relation in the other dump, named differently, opening its fold", function()
    vim.cmd "2wincmd w"
    vim.cmd "1foldopen"
    vim.api.nvim_win_set_cursor(0, { 1, 0 })
    vim.api.nvim_feedkeys(vim.keycode "<Tab>", "x", false)
    assert.are.equal(ra_view.buf, vim.api.nvim_get_current_buf())
    assert.are.equal(-1, vim.fn.foldclosed ".")
    local row = vim.api.nvim_win_get_cursor(0)[1]
    assert.are.equal("  `num#" .. G .. "::p/0#9`(int x) :- ", vim.fn.getline(row + 1))
  end)

  it("highlights the types of an instantiated module in other code", function()
    local ns = vim.api.nvim_create_namespace "codeql_xray_active"
    local function mentions()
      local out = {}
      for _, m in ipairs(vim.api.nvim_buf_get_extmarks(dil_view.buf, ns, 0, -1, { details = true })) do
        if not m[4].end_row or m[4].end_row == m[2] then
          table.insert(out, vim.api.nvim_buf_get_text(dil_view.buf, m[2], m[3], m[2], m[4].end_col, {})[1])
        end
      end
      return out
    end
    vim.api.nvim_win_set_cursor(0, { 3, 0 })
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = src })
    assert.are.same({ "/* Lib::PathGraph<" .. G .. "::PathNode, " .. G .. "::PathGraph>::Node */" }, mentions())
    -- the flow only within the arguments of the type
    vim.api.nvim_win_set_cursor(0, { 2, 0 })
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = src })
    assert.are.same({}, mentions())
    -- of the code of the last compile
    local plain = vim.deepcopy(inst_dil)
    plain[13] = "#select(int " .. string.rep("n", 300) .. ")"
    xray.show(state, { success = true, DIL = plain, RA = inst_ra })
    vim.api.nvim_win_set_cursor(0, { 3, 0 })
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = src })
    assert.are.same({}, mentions())
  end)
end)
