-- Exploration of the data flow of a query: how far flow gets from a source
-- forward and from a sink backward, with the partial flow of the flow module
-- of the query, shown in the graph viewer, so that the gap between them is
-- where an expected alert gets lost.  Everything runs in the query server, on
-- a copy of the query with the exploration predicates appended.
local util = require "codeql.util"
local config = require "codeql.config"
local cli = require "codeql.cliserver"

local M = {}

-- the results of the last exploration, to pick another source or sink from
M.last = nil

local RESULT_SETS = {
  sources = "codeqlNvimSources",
  sinks = "codeqlNvimSinks",
  fwd = "codeqlNvimFwd",
  fwd_edges = "codeqlNvimFwdEdges",
  rev = "codeqlNvimRev",
  rev_edges = "codeqlNvimRevEdges",
}
M.RESULT_SETS = RESULT_SETS

local function strip_comments(text)
  return (text:gsub("/%*.-%*/", ""):gsub("//[^\n]*", ""))
end

-- returns the names of the flow modules of the query TEXT, the ones it
-- defines with `Global` modules of the data flow libraries first, then the
-- ones whose path graph it imports or whose flow it asks for
function M.detect_modules(text)
  text = strip_comments(text)
  local found, seen = {}, {}
  local function add(name)
    if name and not seen[name] then
      seen[name] = true
      table.insert(found, name)
    end
  end
  for name in text:gmatch "module%s+([%w_]+)%s*=%s*[%w_:]*Global%w*%s*<" do
    add(name)
  end
  for name in text:gmatch "import%s+([%w_:]+)::PathGraph" do
    add(name)
  end
  for name in text:gmatch "([%w_:]+)::flowPath%s*%(" do
    add(name)
  end
  for name in text:gmatch "([%w_:]+)::flow%s*%(" do
    add(name)
  end
  return found
end

-- returns the type of the data flow nodes of the query TEXT, as told by its
-- `isSource` predicates, or `DataFlow::Node`
function M.node_type(text)
  return strip_comments(text):match "predicate%s+isSource%s*%(%s*([%w_:]+)%s+[%w_]+%s*[,)]" or "DataFlow::Node"
end

-- returns the QL appended to a query to explore the flow of its flow module
-- MODULE up to LIMIT callables away, over nodes of NODE_TYPE
function M.exploration_ql(module, limit, node_type)
  local t = node_type or "DataFlow::Node"
  return table.concat({
    "",
    "// codeql.nvim flow exploration",
    string.format("int codeqlNvimExplorationLimit() { result = %d }", limit),
    string.format("module CodeqlNvimFwd = %s::FlowExplorationFwd<codeqlNvimExplorationLimit/0>;", module),
    string.format("module CodeqlNvimRev = %s::FlowExplorationRev<codeqlNvimExplorationLimit/0>;", module),
    string.format("query predicate codeqlNvimSources(%s node) {", t),
    "  exists(CodeqlNvimFwd::PartialPathNode s | s.isFwdSource() and node = s.getNode())",
    "}",
    string.format("query predicate codeqlNvimSinks(%s node) {", t),
    "  exists(CodeqlNvimRev::PartialPathNode s | s.isRevSink() and node = s.getNode())",
    "}",
    string.format("query predicate codeqlNvimFwd(%s source, %s node, string text, int dist) {", t, t),
    "  exists(CodeqlNvimFwd::PartialPathNode s, CodeqlNvimFwd::PartialPathNode p |",
    "    CodeqlNvimFwd::partialFlow(s, p, dist) and source = s.getNode() and node = p.getNode() and",
    "    text = p.toString())",
    "}",
    -- the partial path nodes of each step, with their call contexts and the
    -- distances of their callables, tell what kind of step it is
    string.format(
      "query predicate codeqlNvimFwdEdges(%s a, %s b, string aText, string bText, int aDist, int bDist) {",
      t,
      t
    ),
    "  exists(CodeqlNvimFwd::PartialPathNode x, CodeqlNvimFwd::PartialPathNode y |",
    "    CodeqlNvimFwd::PartialPathGraph::edges(x, y) and a = x.getNode() and b = y.getNode() and a != b and",
    "    aText = x.toStringWithContext() and bText = y.toStringWithContext() and",
    "    (if exists(x.getSourceDistance()) then aDist = x.getSourceDistance() else aDist = -1) and",
    "    (if exists(y.getSourceDistance()) then bDist = y.getSourceDistance() else bDist = -1))",
    "}",
    string.format("query predicate codeqlNvimRev(%s sink, %s node, string text, int dist) {", t, t),
    "  exists(CodeqlNvimRev::PartialPathNode s, CodeqlNvimRev::PartialPathNode p |",
    "    CodeqlNvimRev::partialFlow(p, s, dist) and sink = s.getNode() and node = p.getNode() and",
    "    text = p.toString())",
    "}",
    string.format(
      "query predicate codeqlNvimRevEdges(%s a, %s b, string aText, string bText, int aDist, int bDist) {",
      t,
      t
    ),
    "  exists(CodeqlNvimRev::PartialPathNode x, CodeqlNvimRev::PartialPathNode y |",
    "    CodeqlNvimRev::PartialPathGraph::edges(x, y) and a = x.getNode() and b = y.getNode() and a != b and",
    "    aText = x.toString() and bText = y.toString() and",
    "    (if exists(x.getSinkDistance()) then aDist = x.getSinkDistance() else aDist = -1) and",
    "    (if exists(y.getSinkDistance()) then bDist = y.getSinkDistance() else bDist = -1))",
    "}",
    "",
  }, "\n")
end

-- returns what the partial path node TEXT of the node labeled LABEL tells of
-- the flow there, its type and access path: only the head content of the
-- access path and its length are tracked, `[c]` and `[c, ... (n)]`, and the
-- call context of forward flow when it ends in ` <CONTEXT>`
function M.parse_text(text, label)
  local result, rest, ap = {}, nil, nil
  local body, ctx = text:match "^(.*) <(Cc.*)>$"
  if body then
    text, result.ctx = body, ctx
  end
  if label and text:sub(1, #label) == label then
    -- what follows the node: ` [Ext]` for its implicit reads, ` : TYPE`,
    -- ` [AP]`, both or neither
    rest = text:sub(#label + 1)
    if rest:sub(1, 6) == " [Ext]" then
      result.implicit_read, rest = true, rest:sub(7)
    end
    ap = rest:match "^ : .- (%[.*%])$" or rest:match "^ (%[.*%])$"
    result.type = ap and rest:match "^ : (.-) %[" or rest:match "^ : (.*)$"
  else
    -- without the node, contents are told apart only by their form
    ap = text:match "%s(%[[^%[%]]*, %.%.%. %(%d+%)%])$" or text:match "%s(%[[^%[%]]*%])$"
  end
  if ap then
    local head, len = ap:match "^%[(.*), %.%.%. %((%d+)%)%]$"
    if head then
      result.head, result.len = head, tonumber(len)
    else
      result.head, result.len = ap:sub(2, -2), 1
    end
    result.ap = ap
  end
  return result
end

-- the access paths APS as shown in a node label, the shortest ones first and
-- at most MAX of them, 3 by default, as reverse flow is told of all the
-- contents a sink might take.  No contents, "", are shown as `[]` when
-- EMPTY, else left out.
function M.shown_aps(aps, max, empty)
  max = max or 3
  local sorted = {}
  for _, ap in ipairs(aps) do
    if ap ~= "" then
      table.insert(sorted, ap)
    elseif empty then
      table.insert(sorted, "[]")
    end
  end
  table.sort(sorted, function(a, b)
    if #a ~= #b then
      return #a < #b
    end
    return a < b
  end)
  local shown = vim.list_slice(sorted, 1, max)
  local text = table.concat(shown, " ")
  if #sorted > max then
    text = text .. string.format(" +%d", #sorted - max)
  end
  return text
end

local CALL_CONTEXTS = { CcCallSpecific = true, CcSomeCall = true }

-- returns the kind of a step of flow between partial path nodes A and B, as
-- parsed by `M.parse_text`, in callables A_DIST and B_DIST away from the
-- source or sink (-1 or nil when unknown), or nil for a step within a
-- callable that keeps the contents.  The contents tell stores and reads
-- apart, and the call context of forward flow, set on entering and leaving
-- callables, tells calls from returns and jumps; the distances alone, all
-- backward flow has, only tell that flow leaves a callable.
function M.step_kind(a, b, a_dist, b_dist)
  local la, lb = a.len or 0, b.len or 0
  if lb == la + 1 then
    return "store " .. b.head
  elseif lb == la - 1 then
    return "read " .. a.head
  end
  local moved = a_dist and b_dist and a_dist >= 0 and b_dist >= 0 and a_dist ~= b_dist
  if b.ctx and (moved or a.ctx ~= b.ctx) then
    if CALL_CONTEXTS[b.ctx] then
      return "call"
    elseif b.ctx:match "^CcReturn" then
      return "return"
    end
    return "return/jump"
  elseif moved then
    return "across callables"
  end
end

-- walks the STEPS of flow, `{ from, to, a, b }` tables with the parsed
-- partial path nodes A of FROM and B of TO, from the node keyed ROOT with no
-- contents, backward when BACKWARD, and calls VISIT with the key of every
-- node reached and the whole stack of contents it is reached with, the head
-- first: partial path nodes only tell the head and the length of it.  Stops
-- at MAX stacks for a node, 4 by default.
function M.content_stacks(steps, root, backward, visit, max)
  max = max or 4
  local by_from = {}
  for _, step in ipairs(steps) do
    local from, here, there = step.from, step.a, step.b
    if backward then
      from, here, there = step.to, step.b, step.a
    end
    by_from[from] = by_from[from] or {}
    table.insert(by_from[from], { to = backward and step.from or step.to, here = here, there = there })
  end
  local seen, count, queue = {}, {}, { { root, {} } }
  local function enqueue(key, stack)
    local id = key .. "\0" .. table.concat(stack, "\1")
    if not seen[id] and (count[key] or 0) < max then
      seen[id], count[key] = true, (count[key] or 0) + 1
      visit(key, stack)
      table.insert(queue, { key, stack })
    end
  end
  seen[root .. "\0"], count[root] = true, 1
  visit(root, {})
  local i = 1
  while queue[i] do
    local key, stack = queue[i][1], queue[i][2]
    i = i + 1
    for _, step in ipairs(by_from[key] or {}) do
      local lh, lt = step.here.len or 0, step.there.len or 0
      if lh == #stack and (lh == 0 or step.here.head == stack[1]) then
        local next = stack
        if lt == lh + 1 then
          next = vim.list_extend({ step.there.head }, stack)
        elseif lt == lh - 1 then
          next = vim.list_slice(stack, 2)
        end
        enqueue(step.to, next)
      end
    end
  end
end

-- the content STACKS of a node as shown in its details
function M.shown_stacks(stacks)
  return table.concat(
    vim.tbl_map(function(stack)
      return "[" .. table.concat(stack, ", ") .. "]"
    end, stacks),
    "  "
  )
end

-- the access paths both in A and in B, in the order of A
function M.common_aps(a, b)
  local in_b, common = {}, {}
  for _, ap in ipairs(b) do
    in_b[ap] = true
  end
  for _, ap in ipairs(a) do
    if in_b[ap] then
      table.insert(common, ap)
    end
  end
  return common
end

local function entity_key(entity)
  if type(entity) == "table" then
    return "id:" .. tostring(entity.id or vim.inspect(entity))
  end
  return "value:" .. tostring(entity)
end

-- returns the distinct entities of column COLUMN of TUPLES, in order
function M.entities(tuples, column)
  local seen, result = {}, {}
  for _, tuple in ipairs(tuples or {}) do
    local entity = tuple[column]
    local key = entity_key(entity)
    if not seen[key] then
      seen[key] = true
      table.insert(result, entity)
    end
  end
  return result
end

-- the location of ENTITY as `file:line`, to tell nodes with the same label
-- apart
function M.describe(entity)
  local url = type(entity) == "table" and entity.url
  local label = type(entity) == "table" and entity.label or tostring(entity)
  if type(url) == "table" and url.uri then
    return string.format("%s  %s:%s", label, vim.fn.fnamemodify(url.uri:gsub("^file://", ""), ":t"), url.startLine)
  end
  return label
end

-- returns the graph of the exploration DATA, the decoded result sets named
-- by the keys of `M.RESULT_SETS`, from the source SOURCE forward and to the
-- sink SINK backward, either may be nil: its dot source, its nodes for
-- `graph.open` and the information on them, by node id.  Nodes are marked
-- `source` and `sink`, `stops` where forward flow ends short of the sink,
-- `starts` where backward flow ends short of the source, `path` when both
-- reach them with the same access path, and `content mismatch` when they
-- reach them with different ones.
function M.build(data, source, sink)
  local infos, order = {}, {}
  local function info(entity)
    local key = entity_key(entity)
    if not infos[key] then
      infos[key] = { entity = entity, aps = { fwd = {}, rev = {} }, seen = {}, marks = {}, out = {}, into = {} }
      table.insert(order, key)
    end
    return infos[key]
  end
  local function add_ap(node, text, side)
    local parsed = M.parse_text(text, node.entity.label)
    node.implicit_read = node.implicit_read or parsed.implicit_read
    -- "" for no contents, which only matches no contents
    local ap = parsed.ap or ""
    if not node.seen[side .. ap] then
      node.seen[side .. ap] = true
      table.insert(node.aps[side], ap)
    end
  end
  local source_key, sink_key = source and entity_key(source), sink and entity_key(sink)
  if source then
    info(source).source, info(source).fwd = true, true
    for _, row in ipairs(data.fwd or {}) do
      if entity_key(row[1]) == source_key then
        local node = info(row[2])
        node.fwd = true
        add_ap(node, row[3], "fwd")
      end
    end
  end
  if sink then
    info(sink).sink, info(sink).rev = true, true
    for _, row in ipairs(data.rev or {}) do
      if entity_key(row[1]) == sink_key then
        local node = info(row[2])
        node.rev = true
        add_ap(node, row[3], "rev")
      end
    end
  end
  local edges, linked, steps = {}, {}, { fwd = {}, rev = {} }
  local function link(rows, side)
    for _, row in ipairs(rows or {}) do
      local a, b = infos[entity_key(row[1])], infos[entity_key(row[2])]
      if a and b and a[side] and b[side] then
        local ka, kb = entity_key(row[1]), entity_key(row[2])
        a.out[side], b.into[side] = true, true
        local edge = linked[ka .. "->" .. kb]
        if not edge then
          edge = { ka, kb, kinds = {} }
          linked[ka .. "->" .. kb] = edge
          table.insert(edges, edge)
        end
        if row[3] and row[4] then
          local pa, pb = M.parse_text(row[3], a.entity.label), M.parse_text(row[4], b.entity.label)
          local kind = M.step_kind(pa, pb, row[5], row[6])
          if kind and not vim.tbl_contains(edge.kinds, kind) then
            table.insert(edge.kinds, kind)
          end
          table.insert(steps[side], { from = ka, to = kb, a = pa, b = pb })
        end
      end
    end
  end
  link(data.fwd_edges, "fwd")
  link(data.rev_edges, "rev")
  if source then
    M.content_stacks(steps.fwd, source_key, false, function(key, stack)
      local node = infos[key]
      node.stacks = node.stacks or { fwd = {}, rev = {} }
      table.insert(node.stacks.fwd, stack)
    end)
  end
  if sink then
    M.content_stacks(steps.rev, sink_key, true, function(key, stack)
      local node = infos[key]
      node.stacks = node.stacks or { fwd = {}, rev = {} }
      table.insert(node.stacks.rev, stack)
    end)
  end

  local lines, nodes, ids = { "digraph {" }, {}, {}
  local graph = require "codeql.graph"
  for i, key in ipairs(order) do
    local node = infos[key]
    ids[key] = i - 1
    if node.source then
      table.insert(node.marks, "source")
    end
    if node.sink then
      table.insert(node.marks, "sink")
    end
    -- the source starts and the sink ends with no contents, whatever else
    -- they have, like the contents read implicitly at the sink
    local fwd_aps = node.source and vim.list_extend({ "" }, node.aps.fwd) or node.aps.fwd
    local rev_aps = node.sink and vim.list_extend({ "" }, node.aps.rev) or node.aps.rev
    local common = node.fwd and node.rev and M.common_aps(fwd_aps, rev_aps)
    local shown
    if common and #common > 0 then
      table.insert(node.marks, "path")
      shown = M.shown_aps(common)
    elseif common then
      -- flow gets there, but not with the contents the sink needs
      table.insert(node.marks, "content mismatch")
      shown = string.format("has %s needs %s", M.shown_aps(fwd_aps, nil, true), M.shown_aps(rev_aps, nil, true))
    else
      shown = M.shown_aps(node.fwd and fwd_aps or rev_aps)
    end
    if node.fwd and not node.out.fwd and not node.sink then
      table.insert(node.marks, "stops")
    end
    if node.rev and not node.into.rev and not node.source then
      table.insert(node.marks, "starts")
    end
    if node.implicit_read then
      table.insert(node.marks, "implicit read")
    end
    local label = node.entity.label or tostring(node.entity)
    if shown ~= "" then
      label = label .. " " .. shown
    end
    if #node.marks > 0 then
      label = label .. "  <" .. table.concat(node.marks, ", ") .. ">"
    end
    node.label = label
    local url = graph.bqrs_nodes({ tuples = { { node.entity } } })[1].url
    local details = {}
    if node.stacks and #node.stacks.fwd > 0 then
      table.insert(details, "Contents: " .. M.shown_stacks(node.stacks.fwd))
    end
    if node.stacks and #node.stacks.rev > 0 then
      table.insert(details, "Contents needed: " .. M.shown_stacks(node.stacks.rev))
    end
    table.insert(nodes, { label = label, url = url, flow = node, details = details })
    table.insert(lines, string.format('  %d["label"="%s"; ];', i - 1, (label:gsub('[\\"]', "\\%0"))))
  end
  for _, edge in ipairs(edges) do
    if #edge.kinds > 0 then
      local text = table.concat(edge.kinds, " | "):gsub('[\\"]', "\\%0")
      table.insert(lines, string.format('  %d -> %d["label"="%s"; ];', ids[edge[1]], ids[edge[2]], text))
    else
      table.insert(lines, string.format("  %d -> %d[];", ids[edge[1]], ids[edge[2]]))
    end
  end
  table.insert(lines, "}")
  local by_key = {}
  for key, node in pairs(infos) do
    by_key[key] = node
  end
  return table.concat(lines, "\n"), nodes, by_key
end

local flow_graphs

-- shows the graph of the exploration DATA from SOURCE and to SINK, see
-- `M.build`, named after the query NAME
function M.show(data, source, sink, name)
  if not flow_graphs then
    flow_graphs = vim.fn.fnamemodify(vim.fn.tempname(), ":h") .. "/codeql-flow-graphs"
    vim.fn.mkdir(flow_graphs, "p")
  end
  local text, nodes = M.build(data, source, sink)
  local dot_path = string.format("%s/flow-%s.dot", flow_graphs, ((name or "query"):gsub("[^%w.]+", "-")))
  vim.fn.writefile(vim.split(text, "\n", { plain = true }), dot_path)
  return require("codeql.graph").open(dot_path, nodes, { selected = 1 })
end

-- lets the user pick a source and a sink of the exploration DATA, then shows
-- the graph of the flow from and to them
function M.pick(data)
  data = data or (M.last and M.last.data)
  if not data then
    util.err_message "No flow exploration yet, use `:QL flow explore`"
    return
  end
  local name = M.last and M.last.name
  local none = {}
  local sources = M.entities(data.sources, 1)
  local sinks = M.entities(data.sinks, 1)
  table.insert(sources, none)
  table.insert(sinks, none)
  local function format(skip)
    return function(entity)
      return entity == none and skip or M.describe(entity)
    end
  end
  vim.ui.select(sources, { prompt = "Source:", format_item = format "(none, backward only)" }, function(source)
    if not source then
      return
    end
    vim.ui.select(sinks, { prompt = "Sink:", format_item = format "(none, forward only)" }, function(sink)
      if not sink then
        return
      end
      source = source ~= none and source or nil
      sink = sink ~= none and sink or nil
      if not source and not sink then
        util.err_message "Pick a source, a sink or both"
        return
      end
      M.show(data, source, sink, name)
    end)
  end)
end

-- calls CB with the exploration data decoded from the result sets of BQRS
local function decode(bqrs, cb)
  local data, keys = {}, vim.tbl_keys(RESULT_SETS)
  table.sort(keys)
  local function step(i)
    local key = keys[i]
    if not key then
      return cb(data)
    end
    local file = vim.fn.tempname() .. ".json"
    local args = {
      "bqrs",
      "decode",
      "--format=json",
      "--entities=id,url,string",
      "--result-set=" .. RESULT_SETS[key],
      "--output=" .. file,
      bqrs,
    }
    cli.runAsync(args, function(_, err)
      if err or not util.is_file(file) then
        util.err_message("Cannot decode " .. RESULT_SETS[key] .. ": " .. tostring(err))
        return
      end
      data[key] = (util.read_json_file(file) or {}).tuples or {}
      os.remove(file)
      step(i + 1)
    end)
  end
  step(1)
end
M._decode = decode

-- explores the flow of the flow module MODULE of the query of the current
-- buffer, by default the one it defines or uses, up to LIMIT callables away
-- from sources and sinks, then lets the user pick a source and a sink
function M.explore(module, limit)
  if vim.fn.expand "%:e" ~= "ql" then
    util.err_message "Not a QL query buffer"
    return
  end
  if module and tonumber(module) and not limit then
    module, limit = nil, module
  end
  local bufnr = vim.api.nvim_get_current_buf()
  local text = table.concat(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false), "\n")
  if not module then
    local modules = M.detect_modules(text)
    if #modules == 0 then
      util.err_message "Cannot find the flow module of the query, give it as `:QL flow explore MODULE`"
      return
    end
    module = modules[1]
  end
  limit = tonumber(limit) or (config.values.flow or {}).exploration_limit or 3

  local db = config.database
  if not db or not db.path then
    util.err_message "Missing database. Use `:QL db set` command"
    return
  end
  local query_path = vim.fn.expand "%:p"
  local lib = util.resolve_library_path(query_path)
  if not lib then
    util.err_message("Cannot resolve QL library paths for " .. query_path)
    return
  end
  -- next to the query, for its pack and relative imports to resolve
  local name = vim.fn.fnamemodify(query_path, ":t")
  local temp = vim.fn.fnamemodify(query_path, ":h") .. "/.codeql-nvim-flow-" .. name
  local ql = text .. "\n" .. M.exploration_ql(module, limit, M.node_type(text))
  vim.fn.writefile(vim.split(ql, "\n", { plain = true }), temp)
  util.message(string.format("Exploring the flow of %s up to %d callables away", module, limit))
  local ok = require("codeql.queryserver").run_query {
    bufnr = bufnr,
    query = temp,
    dbPath = db.path,
    libraryPath = lib.libraryPath,
    dbschemePath = lib.dbscheme,
    on_results = function(bqrs)
      os.remove(temp)
      decode(bqrs, function(data)
        M.last = { data = data, name = name, module = module, limit = limit }
        util.message(
          string.format(
            "%s: %d sources, %d sinks, %d nodes forward, %d nodes backward",
            module,
            #M.entities(data.sources, 1),
            #M.entities(data.sinks, 1),
            #M.entities(data.fwd, 2),
            #M.entities(data.rev, 2)
          )
        )
        M.pick(data)
      end)
    end,
    on_done = function(success)
      if not success then
        os.remove(temp)
      end
    end,
  }
  if ok == false then
    os.remove(temp)
  end
end

return M
