-- Viewer of the results of `@kind graph` queries, like the CFG of printCfg.
--
-- Graphs are drawn as text diagrams like those of undo-tree: one node per
-- line, with an `o` in the lane of each node and the edges pointing down the
-- diagram as lanes of `|` between them
--
--   o      while (i < n)
--   |
--   o-.    if (x)
--   | |
--   o |    then
--   | |
--   | o    else
--   | |
--   o-'    i++  ^ while (i < n)
--
-- `.` starts the lane of another successor, `'` ends that of another
-- predecessor, and edges pointing up the diagram are listed after the label
-- as `^ LABEL`.  As in the builtin undotree, the rows of lanes between nodes
-- are virtual lines, so that each line of the buffer is a node.
--
-- Dot files of `codeql bqrs interpret` number their nodes from 0, node n of a
-- graph here is dot node n - 1.

local util = require "codeql.util"
local config = require "codeql.config"
local vim = vim

local M = {}

local ns = vim.api.nvim_create_namespace "codeql_graph"
local details_ns = vim.api.nvim_create_namespace "codeql_graph_details"
local follow_ns = vim.api.nvim_create_namespace "codeql_graph_follow"

-- state of the graph buffers, by buffer number
local graphs = {}

-- the default color of the selected node, red, bright on dark backgrounds
local function selected_color()
  local light = vim.o.background == "light"
  return { fg = light and "#ee0000" or "#ff5f5f", ctermfg = light and 160 or 203 }
end

local function set_highlights()
  local color = selected_color()
  vim.api.nvim_set_hl(0, "CodeqlGraphSelected", { default = true, fg = color.fg, ctermfg = color.ctermfg, bold = true })
  vim.api.nvim_set_hl(0, "CodeqlGraphSelectedLabel", { default = true, link = "CodeqlGraphSelected" })
  vim.api.nvim_set_hl(0, "CodeqlGraphNode", { default = true, bold = true })
  vim.api.nvim_set_hl(0, "CodeqlGraphButton", { default = true, link = "Underlined" })
  vim.api.nvim_set_hl(0, "CodeqlFollowSource", { default = true, link = "Visual" })
end
set_highlights()
local highlights_group = vim.api.nvim_create_augroup("codeql_graph_highlights", {})
-- colorschemes clear the highlights they don't define
vim.api.nvim_create_autocmd("ColorScheme", { group = highlights_group, callback = set_highlights })
vim.api.nvim_create_autocmd("OptionSet", {
  group = highlights_group,
  pattern = "background",
  callback = function()
    -- the default color follows the background, a color set by the user stays
    local fg = vim.api.nvim_get_hl(0, { name = "CodeqlGraphSelected" }).fg
    if fg == 0xee0000 or fg == 0xff5f5f then
      local color = selected_color()
      vim.api.nvim_set_hl(0, "CodeqlGraphSelected", { fg = color.fg, ctermfg = color.ctermfg, bold = true })
    end
  end,
})

-- reads the dot string starting at index I of S, after its opening quote,
-- returns it unescaped and the index of its closing quote
local function read_string(s, i)
  local chars = {}
  while i <= #s do
    local c = s:sub(i, i)
    if c == "\\" then
      table.insert(chars, s:sub(i + 1, i + 1))
      i = i + 2
    elseif c == '"' then
      return table.concat(chars), i
    else
      table.insert(chars, c)
      i = i + 1
    end
  end
end

-- returns the labels of the nodes of the dot source TEXT, by node, or nil
-- when its nodes aren't numbered from 0
function M.dot_labels(text)
  local labels = {}
  for line in vim.gsplit(text, "\n", { plain = true }) do
    local id, start = line:match '^ *(%d+)%["label"="()'
    if id then
      if tonumber(id) ~= #labels then
        return nil
      end
      table.insert(labels, (read_string(line, start)))
    end
  end
  if #labels > 0 then
    return labels
  end
end

-- returns the edges of the dot source TEXT as { from, to, label } tables,
-- label is nil when the edge has none
function M.dot_edges(text)
  local edges = {}
  for line in vim.gsplit(text, "\n", { plain = true }) do
    local from, to, rest = line:match "^ *(%d+) %-> (%d+)()"
    if from then
      local start = line:match('^%["label"="()', rest)
      table.insert(edges, {
        from = tonumber(from) + 1,
        to = tonumber(to) + 1,
        label = start and (read_string(line, start)) or nil,
      })
    end
  end
  return edges
end

local function normalize(label)
  return vim.trim(((label or ""):gsub("%s+", " ")))
end

-- returns the bqrs location URL as a table with a uri and positions, or nil
-- when it has no file, URL is either such a table or a string in the
-- file://PATH:LINE:COLUMN:END-LINE:END-COLUMN form of getURL predicates
local function location_url(url)
  if type(url) == "string" then
    local path, sl, sc, el, ec = url:match "^file://(.+):(%d+):(%d+):(%d+):(%d+)$"
    url = path
      and {
        uri = "file://" .. path,
        startLine = tonumber(sl),
        startColumn = tonumber(sc),
        endLine = tonumber(el),
        endColumn = tonumber(ec),
      }
  end
  if type(url) == "table" and type(url.uri) == "string" and url.uri:match "^file:///?[^/]" then
    return url
  end
end

-- returns the nodes of the decoded `nodes` result set of graph results, as
-- { label, url } tables in order of first appearance, url is nil for nodes
-- without a location
function M.bqrs_nodes(decoded)
  local seen, nodes = {}, {}
  for _, tuple in ipairs(decoded and decoded.tuples or {}) do
    local entity = tuple[1]
    local key = type(entity) == "table" and ("id:" .. tostring(entity.id or vim.inspect(entity)))
      or ("value:" .. tostring(entity))
    local node = seen[key]
    if not node then
      node = {
        label = type(entity) == "table" and entity.label or tostring(entity),
        url = type(entity) == "table" and location_url(entity.url) or nil,
      }
      seen[key] = node
      table.insert(nodes, node)
    end
    if #tuple == 3 and tuple[2] == "semmle.label" then
      node.label = tuple[3]
    end
  end
  return nodes
end

-- returns NODES when they are the nodes of the dot source TEXT in the same
-- order, as told by their labels, since dot files don't carry locations
function M.match_nodes(text, nodes)
  local labels = M.dot_labels(text)
  if not labels or not nodes or #labels ~= #nodes then
    return nil
  end
  for i, label in ipairs(labels) do
    if normalize(label) ~= normalize(nodes[i].label) then
      return nil
    end
  end
  return nodes
end

local function reversed(list)
  local result = {}
  for i = #list, 1, -1 do
    table.insert(result, list[i])
  end
  return result
end

-- returns the nodes of a graph in the order of its diagram, given the lists
-- of SUCCESSORS of its nodes: the reverse postorder of a depth-first search
-- from the nodes without predecessors, then from those left over, so that
-- most edges point down the diagram, and a node is followed by its first
-- successor where possible
function M.order(successors)
  local count = #successors
  local visited, is_root = {}, {}
  for id = 1, count do
    is_root[id] = true
  end
  for id = 1, count do
    for _, successor in ipairs(successors[id]) do
      if successor ~= id then
        is_root[successor] = false
      end
    end
  end
  local order = {}
  local function search(roots)
    local postorder = {}
    -- visit the roots in reverse so that the first comes first
    for i = #roots, 1, -1 do
      local root = roots[i]
      if not visited[root] then
        visited[root] = true
        -- stack of { node, successors left to visit }
        local stack = { { root, reversed(successors[root]) } }
        while #stack > 0 do
          local top = stack[#stack]
          local index
          for k, id in ipairs(top[2]) do
            if not visited[id] then
              index = k
              break
            end
          end
          if not index then
            table.insert(postorder, top[1])
            table.remove(stack)
          else
            local next = top[2][index]
            top[2] = vim.list_slice(top[2], index + 1)
            visited[next] = true
            table.insert(stack, { next, reversed(successors[next]) })
          end
        end
      end
    end
    vim.list_extend(order, reversed(postorder))
  end
  local roots = {}
  for id = 1, count do
    if is_root[id] then
      table.insert(roots, id)
    end
  end
  search(roots)
  -- nodes on cycles that can't be reached from those
  for id = 1, count do
    if not visited[id] then
      search { id }
    end
  end
  return order
end

-- returns the row of each node of a graph in its diagram, by node, given the
-- lists of SUCCESSORS of its nodes and their ORDER, see `M.order`: the edges
-- pointing forward in ORDER are drawn down the diagram, and a node is in the
-- row below the lowest of its predecessors along them, so that the nodes of
-- parallel branches share rows.  The separate parts of the graph get rows of
-- their own, in ORDER of their nodes.
function M.ranks(successors, order)
  local count = #successors
  local position, neighbors, component, depth = {}, {}, {}, {}
  for index, id in ipairs(order) do
    position[id] = index
  end
  for id = 1, count do
    neighbors[id], depth[id] = neighbors[id] or {}, 0
    for _, successor in ipairs(successors[id]) do
      neighbors[successor] = neighbors[successor] or {}
      table.insert(neighbors[id], successor)
      table.insert(neighbors[successor], id)
    end
  end
  for _, id in ipairs(order) do
    if not component[id] then
      component[id] = id
      local stack = { id }
      while #stack > 0 do
        for _, neighbor in ipairs(neighbors[table.remove(stack)]) do
          if not component[neighbor] then
            component[neighbor] = id
            table.insert(stack, neighbor)
          end
        end
      end
    end
  end
  -- the forward predecessors of a node come before it in ORDER
  for _, id in ipairs(order) do
    for _, successor in ipairs(successors[id]) do
      if position[successor] > position[id] then
        depth[successor] = math.max(depth[successor], depth[id] + 1)
      end
    end
  end
  local height, bases, base = {}, {}, 1
  for _, id in ipairs(order) do
    height[component[id]] = math.max(depth[id], height[component[id]] or 0)
  end
  for _, id in ipairs(order) do
    if not bases[component[id]] then
      bases[component[id]] = base
      base = base + 1 + height[component[id]]
    end
  end
  local rank = {}
  for id = 1, count do
    rank[id] = bases[component[id]] + depth[id]
  end
  return rank
end

-- returns the rows of the diagram of a graph, given the lists of SUCCESSORS
-- of its nodes, as { nodes, node, link } tables: the nodes drawn in the row
-- from left to right, the diagram of its line, and the line of lanes drawn
-- below it, nil for the last row.  Its nodes are { id, lane, back } tables
-- of the node, the lane it is drawn in, whose `o` is the character 2 * lane - 1
-- of the line, and its successors that edges point back up to, which aren't
-- drawn.
function M.layout(successors)
  local order = M.order(successors)
  local count = #successors
  local rank = M.ranks(successors, order)
  local position = {}
  for index, id in ipairs(order) do
    position[id] = index
  end
  local function forward(id)
    return vim.tbl_filter(function(successor)
      return position[successor] > position[id]
    end, successors[id])
  end
  local by_rank = {}
  for _, id in ipairs(order) do
    by_rank[rank[id]] = by_rank[rank[id]] or {}
    table.insert(by_rank[rank[id]], id)
  end
  -- the lanes taken by the branches below each node up to where they join
  -- others, so that its branches start far enough apart not to cross those
  -- of the branches beside them
  local width = {}
  do
    local parent, joins, sums = {}, {}, {}
    for _, id in ipairs(order) do
      for _, successor in ipairs(forward(id)) do
        if parent[successor] then
          joins[successor] = true
        else
          parent[successor] = id
        end
      end
    end
    for id in pairs(joins) do
      parent[id] = nil
    end
    for i = #order, 1, -1 do
      local id = order[i]
      width[id] = math.max(1, sums[id] or 0)
      if parent[id] then
        sums[parent[id]] = (sums[parent[id]] or 0) + width[id]
      end
    end
  end
  -- the target nodes of the edges drawn in each lane, false when free
  local lanes, n = {}, 0
  local function grow(size)
    for k = n + 1, size do
      lanes[k] = false
    end
    n = math.max(n, size)
  end
  local rows, last = {}, 0
  for id = 1, count do
    last = math.max(last, rank[id])
  end
  for r = 1, last do
    local ids = by_rank[r] or {}
    local is_here, ends, through = {}, {}, {}
    for _, id in ipairs(ids) do
      is_here[id] = true
    end
    for k = 1, n do
      if lanes[k] and is_here[lanes[k]] then
        ends[lanes[k]] = ends[lanes[k]] or {}
        table.insert(ends[lanes[k]], k)
      elseif lanes[k] then
        table.insert(through, k)
      end
    end
    -- the lane of each node, the first leading to it, or the first free one
    local columns, taken = {}, {}
    for _, id in ipairs(ids) do
      if ends[id] then
        columns[id] = ends[id][1]
        taken[ends[id][1]] = true
      end
    end
    for _, id in ipairs(ids) do
      if not columns[id] then
        local k = 1
        while (k <= n and lanes[k]) or taken[k] do
          k = k + 1
        end
        columns[id], taken[k] = k, true
      end
    end
    local sorted = vim.list_extend({}, ids)
    table.sort(sorted, function(a, b)
      return columns[a] < columns[b]
    end)
    for _, id in ipairs(sorted) do
      grow(columns[id])
    end
    local merges, merging = {}, {}
    for _, id in ipairs(ids) do
      merges[id] = vim.list_slice(ends[id] or {}, 2)
      for _, k in ipairs(merges[id]) do
        merging[k] = true
      end
    end
    for _, id in ipairs(sorted) do
      lanes[columns[id]] = forward(id)[1] or false
      for _, k in ipairs(merges[id]) do
        lanes[k] = false
      end
    end
    local starts = {}
    for _, id in ipairs(sorted) do
      local next = forward(id)
      starts[id] = {}
      for i = 2, #next do
        local k = columns[id]
        for j = 1, i - 1 do
          k = k + width[next[j]]
        end
        while (k <= n and lanes[k]) or taken[k] or merging[k] do
          k = k + 1
        end
        grow(k)
        lanes[k] = next[i]
        table.insert(starts[id], k)
      end
    end
    local line = {}
    for p = 1, math.max(0, 2 * n - 1) do
      line[p] = " "
    end
    for _, k in ipairs(through) do
      line[2 * k - 1] = "|"
    end
    local nodes = {}
    for _, id in ipairs(sorted) do
      local column = columns[id]
      local low, high = column, column
      for _, k in ipairs(vim.list_extend(vim.list_extend({}, merges[id]), starts[id])) do
        low, high = math.min(low, k), math.max(high, k)
      end
      for _, k in ipairs(merges[id]) do
        line[2 * k - 1] = "'"
      end
      for _, k in ipairs(starts[id]) do
        line[2 * k - 1] = "."
      end
      for p = 2 * low - 1, 2 * high - 1 do
        if line[p] == " " then
          line[p] = "-"
        end
      end
      line[2 * column - 1] = "o"
      table.insert(nodes, {
        id = id,
        lane = column,
        back = vim.tbl_filter(function(successor)
          return position[successor] <= position[id]
        end, successors[id]),
      })
    end
    while n > 0 and not lanes[n] do
      lanes[n] = nil
      n = n - 1
    end
    local link = {}
    for k = 1, n do
      link[k] = lanes[k] and "|" or " "
    end
    table.insert(rows, {
      nodes = nodes,
      node = (table.concat(line):gsub("%s+$", "")),
      link = (table.concat(link, " "):gsub("%s+$", "")),
    })
  end
  if #rows > 0 then
    rows[#rows].link = nil
  end
  return rows
end

-- returns the rows of the diagram of the nodes of a graph that are VISIBLE,
-- all of them when nil, see `M.layout`, given the lists of SUCCESSORS and
-- PREDECESSORS of all its nodes.  Also returns the { row, lane } place of
-- each node drawn, the successors edges point back up to by node, and the
-- roots, the nodes no edge leads down the diagram to, from top to bottom.
local function arrange(successors, predecessors, visible)
  -- the layout is of the visible nodes only, numbered from 1
  local ids, index, shown = {}, {}, {}
  for id = 1, #successors do
    if not visible or visible[id] then
      table.insert(ids, id)
      index[id] = #ids
    end
  end
  for i, id in ipairs(ids) do
    shown[i] = {}
    for _, successor in ipairs(successors[id]) do
      if index[successor] then
        table.insert(shown[i], index[successor])
      end
    end
  end
  local rows = M.layout(shown)
  local places, back, roots = {}, {}, {}
  for r, row in ipairs(rows) do
    for _, node in ipairs(row.nodes) do
      node.id = ids[node.id]
      node.back = vim.tbl_map(function(other)
        return ids[other]
      end, node.back)
      places[node.id] = { row = r, lane = node.lane }
      back[node.id] = node.back
    end
  end
  for _, row in ipairs(rows) do
    for _, node in ipairs(row.nodes) do
      local below = false
      for _, predecessor in ipairs(predecessors[node.id]) do
        below = below or (places[predecessor] ~= nil and places[predecessor].row < places[node.id].row)
      end
      if not below then
        table.insert(roots, node.id)
      end
    end
  end
  return rows, places, back, roots
end

-- returns the set of the nodes of a graph that aren't folded away, given the
-- lists of SUCCESSORS and PREDECESSORS of its nodes and the set of FOLDED
-- nodes: those reached from the nodes without predecessors, or from the ones
-- on cycles no such node leads to, without going through a folded node.  In
-- a tree, the nodes that aren't are the subtrees of the folded nodes.
function M.visible(successors, predecessors, folded)
  local function walk(starts, seen, stop)
    local stack = {}
    for _, id in ipairs(starts) do
      seen[id] = true
      table.insert(stack, id)
    end
    while #stack > 0 do
      local id = table.remove(stack)
      if not (stop and stop[id]) then
        for _, successor in ipairs(successors[id]) do
          if not seen[successor] then
            seen[successor] = true
            table.insert(stack, successor)
          end
        end
      end
    end
  end
  local starts, reached = {}, {}
  for id = 1, #successors do
    if #vim.tbl_filter(function(predecessor)
      return predecessor ~= id
    end, predecessors[id]) == 0 then
      table.insert(starts, id)
    end
  end
  walk(starts, reached)
  -- the cycles no node without predecessors leads to, by node
  for id = 1, #successors do
    if not reached[id] then
      table.insert(starts, id)
      walk({ id }, reached)
    end
  end
  local visible = {}
  walk(starts, visible, folded)
  return visible
end

-- returns the graph of `M.graph` with the nodes the FOLDED ones lead to
-- folded away, see `M.visible`: its diagram is of the `visible` nodes, and
-- `hidden` tells how many nodes each visible folded node hides.  The
-- successors and predecessors of nodes stay all of them.
function M.collapse(graph, folded)
  if not next(folded) then
    return graph
  end
  local view = vim.tbl_extend("force", {}, graph)
  local visible = M.visible(graph.successors, graph.predecessors, folded)
  view.visible, view.hidden = visible, {}
  view.rows, view.places, view.back, view.roots = arrange(graph.successors, graph.predecessors, visible)
  for id in pairs(folded) do
    if visible[id] then
      local seen, stack, count = {}, { id }, 0
      while #stack > 0 do
        for _, successor in ipairs(graph.successors[table.remove(stack)]) do
          if not (seen[successor] or visible[successor]) then
            seen[successor], count = true, count + 1
            table.insert(stack, successor)
          end
        end
      end
      if count > 0 then
        view.hidden[id] = count
      end
    end
  end
  return view
end

-- returns the diagram of the dot source TEXT, or nil when its nodes aren't
-- numbered from 0.  Its places are the { row, lane } of each node, by node,
-- and its roots the nodes no edge leads down the diagram to, from top to
-- bottom.  No node is folded away, see `M.collapse`.
function M.graph(text)
  local labels = M.dot_labels(text)
  if not labels then
    return nil
  end
  local count = #labels
  local edges, successors, predecessors = {}, {}, {}
  for id = 1, count do
    successors[id], predecessors[id] = {}, {}
  end
  for _, edge in ipairs(M.dot_edges(text)) do
    if edge.from <= count and edge.to <= count then
      table.insert(edges, edge)
      if not vim.tbl_contains(successors[edge.from], edge.to) then
        table.insert(successors[edge.from], edge.to)
      end
      if not vim.tbl_contains(predecessors[edge.to], edge.from) then
        table.insert(predecessors[edge.to], edge.from)
      end
    end
  end
  local rows, places, back, roots = arrange(successors, predecessors)
  -- graphs whose nodes have at most one predecessor, all reached from the
  -- nodes without any, are forests, like ASTs: they can be drawn as trees
  local tree_roots, reached = {}, 0
  local function reach(id)
    reached = reached + 1
    for _, successor in ipairs(successors[id]) do
      reach(successor)
    end
  end
  for id = 1, count do
    if #predecessors[id] > 1 then
      tree_roots = nil
      break
    elseif #predecessors[id] == 0 then
      table.insert(tree_roots, id)
    end
  end
  if tree_roots then
    for _, id in ipairs(tree_roots) do
      reach(id)
    end
    if reached ~= count then
      tree_roots = nil
    end
  end
  return {
    -- dot labels break lines with \n
    labels = vim.tbl_map(function(label)
      return vim.trim((label:gsub("\\n", " "):gsub("%s+", " ")))
    end, labels),
    edges = edges,
    successors = successors,
    predecessors = predecessors,
    rows = rows,
    places = places,
    back = back,
    roots = roots,
    tree_roots = tree_roots,
    hidden = {},
  }
end

-- returns the lines of a drawing of the forest of SUCCESSORS from left to
-- right, with TEXTS[id] the label of each node: the ROOTS at the left, one
-- below the other, and the children of a node at its right, the first one on
-- its row and the others below, joined to it by lines.  Also returns the
-- place of each node, its 1-based row and the 0-based byte range of its label.
-- Columns are screen cells, so labels with wide characters stay aligned.
function M.tree_layout(successors, roots, texts)
  local cells, places = {}, {}
  -- writes TEXT from the screen cell COLUMN of ROW, and returns its width:
  -- the cells a wide character covers after the first one are empty
  local function put(row, column, text)
    cells[row] = cells[row] or {}
    local width = 0
    for _, char in ipairs(vim.fn.split(text, "\\zs")) do
      cells[row][column + width] = char
      for k = 1, vim.api.nvim_strwidth(char) - 1 do
        cells[row][column + width + k] = ""
      end
      width = width + math.max(1, vim.api.nvim_strwidth(char))
    end
    return width
  end
  local function place(id, row, column)
    places[id] = { row = row, column = column, width = put(row, column, texts[id]) }
    local stop, children, bottom = column + places[id].width, successors[id], row
    for i, child in ipairs(children) do
      local child_row = i == 1 and row or bottom + 1
      if #children == 1 then
        put(row, stop, "───")
      elseif i == 1 then
        put(row, stop, "─┬─")
      else
        for r = places[children[i - 1]].row + 1, child_row - 1 do
          put(r, stop + 1, "│")
        end
        put(child_row, stop + 1, i == #children and "└─" or "├─")
      end
      bottom = place(child, child_row, stop + 3)
    end
    return bottom
  end
  local bottom = 0
  for _, root in ipairs(roots) do
    bottom = place(root, bottom + 1, 3)
  end
  local lines, offsets = {}, {}
  for row = 1, bottom do
    local line, width = {}, 0
    for column in pairs(cells[row] or {}) do
      width = math.max(width, column)
    end
    offsets[row] = {}
    local bytes = 0
    for column = 1, width do
      offsets[row][column] = bytes
      line[column] = cells[row][column] or " "
      bytes = bytes + #line[column]
    end
    offsets[row][width + 1] = bytes
    lines[row] = table.concat(line)
  end
  local result = {}
  for id, p in pairs(places) do
    result[id] = { row = p.row, from = offsets[p.row][p.column], to = offsets[p.row][p.column + p.width] }
  end
  return lines, result
end

-- returns whether the bqrs location URL contains POSITION, a { line,
-- column } pair, 1-based like locations are
local function contains(url, position)
  if not (url and url.startLine and url.startLine > 0) then
    return false
  end
  local function before(a, b)
    return a[1] < b[1] or (a[1] == b[1] and a[2] <= b[2])
  end
  return before({ url.startLine, url.startColumn or 1 }, position)
    and before(position, { url.endLine or url.startLine, url.endColumn or math.huge })
end

-- returns the id of the node of NODES, see `M.bqrs_nodes`, at POSITION, a
-- { line, column } pair that may go on with the end line and column of the
-- node and have its `label`: the node with that range, preferably with that
-- label, as nodes like those of data flow share ranges, or else the innermost
-- node containing POSITION, if any
function M.located(nodes, position)
  local best, best_rank
  for id, node in ipairs(nodes or {}) do
    local url = node.url
    if contains(url, position) then
      local exact = url.startLine == position[1]
        and (url.startColumn or 1) == position[2]
        and url.endLine == position[3]
        and url.endColumn == position[4]
      local rank = {
        exact and 1 or 0,
        exact and position.label and normalize(node.label) == normalize(position.label) and 1 or 0,
        -((url.endLine or url.startLine) - url.startLine),
        -((url.endColumn or 0) - (url.startColumn or 1)),
      }
      local better = not best_rank
      for i = 1, #rank do
        if better or rank[i] ~= best_rank[i] then
          better = better or rank[i] > best_rank[i]
          break
        end
      end
      if better then
        best, best_rank = id, rank
      end
    end
  end
  return best
end

-- returns the dot source of the graph of the AST ROOTS, see
-- `codeql.ast.build_ast`, its nodes like those of `M.bqrs_nodes`, and the
-- node of the innermost AST node containing POSITION, a { line, column }
-- pair, if any.  Nodes are numbered in preorder, so children come after
-- their parents.
function M.ast_graph(roots, position)
  local lines, edges, nodes, selected = { "digraph {" }, {}, {}, nil
  local function walk(item, parent)
    local id = #nodes
    local text = vim.trim(((item.label ~= "" and item.label or "???"):gsub("%s+", " ")))
    local url = location_url(item.location)
    table.insert(nodes, { label = text, url = url })
    table.insert(lines, string.format('  %d["label"="%s"; ];', id, (text:gsub('[\\"]', "\\%0"))))
    if parent then
      table.insert(edges, string.format("  %d -> %d[];", parent, id))
    end
    if position and contains(url, position) then
      selected = id + 1
    end
    for _, child in ipairs(item.children) do
      walk(child, id)
    end
  end
  for _, root in ipairs(roots) do
    walk(root)
  end
  vim.list_extend(lines, edges)
  table.insert(lines, "}")
  return table.concat(lines, "\n") .. "\n", nodes, selected
end

local function truncate(s, width)
  if vim.fn.strchars(s) > width then
    return vim.fn.strcharpart(s, 0, width - 1) .. "…"
  end
  return s
end

local function edge_label(state, from, to)
  for _, edge in ipairs(state.graph.edges) do
    if edge.from == from and edge.to == to then
      return edge.label
    end
  end
end

-- returns the location of node ID of the graph of STATE as FILE:LINE, or nil
local function location(state, id)
  local node = state.nodes and state.nodes[id]
  if not node or not node.url then
    return nil
  end
  local file = vim.fn.fnamemodify(util.uri_to_fname(node.url.uri), ":t")
  if node.url.startLine and node.url.startLine > 0 then
    return string.format("%s:%d", file, node.url.startLine)
  end
  return file
end

local function label(state, id, width)
  local text = state.graph.labels[id]
  return width and truncate(text, width) or text
end

-- returns the short label of a node of a dense graph like an AST: the [TYPE]
-- of AST node labels like "[TYPE] text", after the "EDGE: " label they may
-- have, or else the label truncated to 20
function M.short_label(text)
  local prefix, kind = text:match "^([^%[%]]-: )(%[[^%]]*%])"
  if prefix then
    return prefix .. kind
  end
  return text:match "^%[[^%]]*%]" or truncate(text, 20)
end

local function set_lines(bufnr, start, stop, lines)
  vim.bo[bufnr].modifiable = true
  vim.api.nvim_buf_set_lines(bufnr, start, stop, false, lines)
  vim.bo[bufnr].modifiable = false
  vim.bo[bufnr].modified = false
end

local function windows(bufnr)
  return vim.fn.win_findbuf(bufnr)
end

-- the ways text diagrams are drawn, by direction, see `layouts.down` and
-- `layouts.right` below.  Each one `draw`s the graph of a state, filling in
-- where its nodes are (`state.cells`, `.labels`, `.spans` and `.height`),
-- finds the node `nearest` a position of a line without a label there, the
-- one `beside` the selected node, and tells whether its nodes have a lane
-- `marker`, the `keys` it moves with differently, its `help`, and whether
-- it `folds` subtrees.
local layouts = {}
local render

-- writes the description of the selected node below the diagram
local function render_details(state)
  local id = state.selected
  local start = state.height
  local lines = { "", "  " .. label(state, id), "  Location: " .. (location(state, id) or "unknown") }
  local marks = { { 1, 2, #lines[2], "CodeqlGraphSelectedLabel" } }
  local node = state.nodes and state.nodes[id]
  for _, line in ipairs(node and node.details or {}) do
    table.insert(lines, "  " .. line)
  end
  state.buttons = {}
  local function list(title, ids, label_of)
    local line = "  " .. title .. ": "
    if #ids == 0 then
      line = line .. "none"
    end
    for i, other in ipairs(ids) do
      if i > 1 then
        line = line .. ", "
      end
      local edge = label_of(other)
      if edge then
        local text = "[" .. edge .. "] "
        table.insert(marks, { #lines, #line, #line + #text, "Comment" })
        line = line .. text
      end
      local text = label(state, other, 40)
      table.insert(marks, { #lines, #line, #line + #text, "CodeqlGraphButton" })
      table.insert(state.buttons, { line = start + #lines + 1, from = #line, to = #line + #text, id = other })
      line = line .. text
    end
    table.insert(lines, line)
  end
  list("Predecessors", state.graph.predecessors[id], function(other)
    return edge_label(state, other, id)
  end)
  list("Successors", state.graph.successors[id], function(other)
    return edge_label(state, id, other)
  end)
  table.insert(lines, "")
  table.insert(lines, layouts[state.direction].help)
  table.insert(marks, { #lines - 1, 0, #lines[#lines], "Comment" })
  set_lines(state.bufnr, start, -1, lines)
  vim.api.nvim_buf_clear_namespace(state.bufnr, details_ns, 0, -1)
  for _, mark in ipairs(marks) do
    vim.api.nvim_buf_set_extmark(state.bufnr, details_ns, start + mark[1], mark[2], {
      end_col = mark[3],
      hl_group = mark[4],
    })
  end
end

local function set_winbar(state)
  local text = ""
  if state.format == "text" and state.selected then
    local function escape(s)
      return (s:gsub("%%", "%%%%"))
    end
    text = " " .. escape(label(state, state.selected))
    local loc = location(state, state.selected)
    if loc then
      text = text .. "%#Comment#  " .. escape(loc)
    end
  end
  for _, win in ipairs(windows(state.bufnr)) do
    vim.wo[win][0].winbar = text
  end
end

local function warn(msg)
  vim.notify(msg, vim.log.levels.WARN, { title = "CodeQL" })
end

-- puts the cursor of WIN on the node at ROW and COLUMN of a graph, and
-- when the node or its label ending at byte TO was out of view, centers
-- the node like Emacs does with point, so that what is around it shows
local function show(win, row, column, to)
  vim.api.nvim_win_call(win, function()
    local leftcol = vim.fn.winsaveview().leftcol
    vim.api.nvim_win_set_cursor(win, { row, column })
    local line = vim.api.nvim_buf_get_lines(0, row - 1, row, false)[1] or ""
    local from, to = vim.fn.strdisplaywidth(line:sub(1, column)), vim.fn.strdisplaywidth(line:sub(1, to))
    local width = vim.api.nvim_win_get_width(win) - vim.fn.getwininfo(win)[1].textoff
    if from < leftcol or to > leftcol + width then
      vim.fn.winrestview { leftcol = math.max(0, from - math.floor(width / 2)) }
    end
  end)
end

-- returns the window to show the nodes of the graph of STATE in, see
-- `util.other_window', or else a new one
local function source_window(state)
  -- like `util.other_window`, but leaving other graphs alone too
  local candidates = { vim.fn.win_getid(vim.fn.winnr "#") }
  vim.list_extend(candidates, vim.api.nvim_tabpage_list_wins(0))
  for _, win in ipairs(candidates) do
    if win ~= 0 and vim.api.nvim_win_get_config(win).relative == "" then
      local ft = vim.bo[vim.api.nvim_win_get_buf(win)].filetype
      if not vim.tbl_contains({ "codeql_graph", "codeql_panel", "codeql_performance" }, ft) then
        return win
      end
    end
  end
  vim.cmd "aboveleft vsplit"
  local win = vim.api.nvim_get_current_win()
  vim.cmd.wincmd "p"
  return win
end

-- shows the location of NODE of a graph like a result of the panel, see
-- `panel.jump_to_node` for OPTS
local function jump(node, opts)
  if node.panel then
    -- the panel node the graph node was made from
    return require("codeql.panel").jump_to_node(node.panel, opts)
  end
  -- bqrs end columns are inclusive, panel nodes use exclusive ones
  local url = vim.deepcopy(node.url)
  if url.endColumn then
    url.endColumn = url.endColumn + 1
  end
  require("codeql.panel").jump_to_node({
    label = node.label,
    filename = util.uri_to_fname(url.uri),
    line = url.startLine,
    url = url,
    visitable = true,
  }, opts)
end

-- visits the location of node ID of the graph of STATE
local function visit(state, id)
  local node = state.nodes and state.nodes[id]
  if not state.nodes then
    return warn "The node locations of this graph are unknown"
  elseif not node.url then
    return warn(string.format("Node %s has no location", label(state, id)))
  end
  jump(node, { target_winid = source_window(state) })
end

-- removes the highlight of the source of the selected node
local function unfollow(state)
  if state.followed and vim.api.nvim_buf_is_valid(state.followed) then
    vim.api.nvim_buf_clear_namespace(state.followed, follow_ns, 0, -1)
  end
  state.followed = nil
end

-- shows the source of the selected node of the diagram of STATE in another
-- window, highlighted, without leaving the graph.  When the node was
-- selected from the source of an AST, see `M.open_ast`, the highlight
-- moves there, quietly: the source window keeps its cursor and view.
local function follow(state)
  unfollow(state)
  local node = state.format == "text" and state.nodes and state.nodes[state.selected]
  if
    (config.values.graph or {}).follow_source == false
    or not (node and node.url and node.url.startLine and node.url.startLine > 0)
  then
    return
  end
  local current = vim.api.nvim_get_current_buf()
  if current == state.source then
    -- bqrs end columns are inclusive
    util.highlight_range(current, {
      range_ns = follow_ns,
      hl_group = "CodeqlFollowSource",
      startLine = node.url.startLine,
      startColumn = node.url.startColumn,
      endLine = node.url.endLine,
      endColumn = node.url.endColumn + 1,
    })
    state.followed = current
    return
  elseif current ~= state.bufnr then
    return
  end
  local win, target = vim.api.nvim_get_current_win(), source_window(state)
  jump(node, { target_winid = target, stay_in_panel = true, range_ns = follow_ns, hl_group = "CodeqlFollowSource" })
  if vim.api.nvim_win_is_valid(target) then
    state.followed = vim.api.nvim_win_get_buf(target)
    if state.followed == state.source then
      -- not a move to select the node at
      state.synced = vim.api.nvim_win_get_cursor(target)
    end
  end
  if vim.api.nvim_win_is_valid(win) then
    vim.api.nvim_set_current_win(win)
  end
end

-- returns the node of the diagram of STATE at its LINE and byte COLUMN, both
-- 0-based: the node whose label is there, or else the one of the nearest lane
local function node_at(state, line, column)
  local spans = state.spans[line + 1]
  if not spans or line >= state.height then
    return nil
  end
  for _, span in ipairs(spans) do
    if column >= span.from and column < span.to then
      return span.id
    end
  end
  return layouts[state.direction].nearest(state, line, column, spans)
end

-- returns the node of the lane nearest the byte COLUMN of a LINE, both
-- 0-based, of a diagram drawn top down
local function nearest_lane(state, line, column)
  local row = state.graph.rows[line + 1]
  local lane, best = (column - 2) / 2 + 1, nil
  for _, node in ipairs(row.nodes) do
    if not best or math.abs(node.lane - lane) < math.abs(best.lane - lane) then
      best = node
    end
  end
  return best.id
end

-- returns the node of the label of SPANS, those of a line, nearest its byte
-- COLUMN, for diagrams without lanes
local function nearest_label(_, _, column, spans)
  local best, distance = nil, math.huge
  for _, span in ipairs(spans) do
    local d = math.min(math.abs(column - span.from), math.abs(column - span.to + 1))
    if d < distance then
      best, distance = span.id, d
    end
  end
  return best
end

-- returns whether node ID of the diagram of STATE is shown, not folded away
local function shown(state, id)
  return not state.graph.visible or state.graph.visible[id] == true
end

-- returns node ID, or when it is folded away the nearest node shown above
-- it, which is a folded node, see `M.visible`
local function nearest_shown(state, id)
  local seen, queue = { [id] = true }, { id }
  while not shown(state, id) and #queue > 0 do
    for _, predecessor in ipairs(state.graph.predecessors[table.remove(queue, 1)]) do
      if not seen[predecessor] then
        if shown(state, predecessor) then
          return predecessor
        end
        seen[predecessor] = true
        table.insert(queue, predecessor)
      end
    end
  end
  return id
end

-- folds the graph of STATE as `state.folded` says, see `M.collapse`
local function collapse(state)
  state.graph = M.collapse(state.full, state.folded)
end

-- unfolds the folded nodes node ID is hidden by, see `actions.fold`
local function reveal(state, id)
  while not shown(state, id) do
    local above = nearest_shown(state, id)
    if not state.folded[above] then
      return
    end
    state.folded[above] = nil
    collapse(state)
  end
end

-- selects node ID of the diagram of STATE, reached after the nodes of TRAIL,
-- most recent first.  A node folded away is unfolded, like moving into a
-- fold opens it in vim.
local function select(state, id, trail)
  state.selected, state.trail = id, trail or {}
  if not state.cells[id] then
    reveal(state, id)
    if not shown(state, id) then
      state.selected = nil
    end
    return render(state)
  end
  local cell = state.cells[id]
  local row, column = cell.row, cell.column
  for _, key in ipairs { "mark", "label_mark" } do
    if state[key] then
      vim.api.nvim_buf_del_extmark(state.bufnr, ns, state[key])
    end
  end
  state.mark, state.label_mark = nil, nil
  if layouts[state.direction].marker then
    state.mark = vim.api.nvim_buf_set_extmark(state.bufnr, ns, row - 1, column, {
      virt_text = { { "x", "CodeqlGraphSelected" } },
      virt_text_pos = "overlay",
      priority = 200,
    })
  end
  local span = state.labels[id]
  state.label_mark = vim.api.nvim_buf_set_extmark(state.bufnr, ns, row - 1, span.from, {
    end_col = span.to,
    hl_group = "CodeqlGraphSelectedLabel",
  })
  render_details(state)
  set_winbar(state)
  for _, win in ipairs(windows(state.bufnr)) do
    show(win, row, column, span.to)
  end
  follow(state)
end

-- draws the diagram of STATE, the labels of the nodes of a row following it
-- from left to right
local function render_text(state)
  local rows = state.graph.rows
  -- the labels of each part are aligned after its own diagram, an empty
  -- link line ends a part, see `M.ranks`
  local widths, first = {}, 1
  for i, row in ipairs(rows) do
    if not row.link or row.link == "" then
      local width = 0
      for j = first, i do
        width = math.max(width, #rows[j].node)
      end
      for j = first, i do
        widths[j] = width
      end
      first = i + 1
    end
  end
  local lines, marks = {}, {}
  state.spans, state.labels, state.cells, state.height = {}, {}, {}, #rows
  for id, place in pairs(state.graph.places) do
    state.cells[id] = { row = place.row, column = 2 + 2 * (place.lane - 1) }
  end
  for i, row in ipairs(rows) do
    local line = "  " .. row.node .. string.rep(" ", widths[i] - #row.node) .. "  "
    -- folded nodes are drawn as +
    for _, node in ipairs(row.nodes) do
      if state.graph.hidden[node.id] then
        local column = state.cells[node.id].column
        line = line:sub(1, column) .. "+" .. line:sub(column + 2)
      end
    end
    local label_width = #row.nodes > 1 and math.max(20, math.floor(60 / #row.nodes)) or 60
    state.spans[i] = {}
    for k, node in ipairs(row.nodes) do
      if k > 1 then
        table.insert(marks, { i - 1, #line, #line + #" │ ", "Comment" })
        line = line .. " │ "
      end
      local from = #line
      line = line .. (state.compact and M.short_label(label(state, node.id)) or label(state, node.id, label_width))
      state.labels[node.id] = { from = from, to = #line }
      if state.graph.hidden[node.id] then
        local count = string.format(" [+%d]", state.graph.hidden[node.id])
        table.insert(marks, { i - 1, #line + 1, #line + #count, "CodeqlGraphNode" })
        line = line .. count
      end
      local tail = #line
      local loc = not state.compact and location(state, node.id)
      if loc then
        line = line .. "  " .. loc
      end
      for _, other in ipairs(node.back) do
        line = line .. "  ^ " .. (state.compact and M.short_label(label(state, other)) or label(state, other, 30))
      end
      if #line > tail then
        table.insert(marks, { i - 1, tail, #line, "Comment" })
      end
      table.insert(state.spans[i], { from = from, to = #line, id = node.id })
    end
    lines[i] = line
  end
  set_lines(state.bufnr, 0, -1, lines)
  for _, mark in ipairs(marks) do
    vim.api.nvim_buf_set_extmark(state.bufnr, ns, mark[1], mark[2], { end_col = mark[3], hl_group = mark[4] })
  end
  for _, cell in pairs(state.cells) do
    vim.api.nvim_buf_set_extmark(state.bufnr, ns, cell.row - 1, cell.column, {
      end_col = cell.column + 1,
      hl_group = "CodeqlGraphNode",
    })
  end
  for i, row in ipairs(rows) do
    if row.link then
      vim.api.nvim_buf_set_extmark(state.bufnr, ns, i - 1, 0, { virt_lines = { { { "  " .. row.link } } } })
    end
  end
  state.mark = nil
  select(state, state.selected or rows[1].nodes[1].id, state.trail)
end

-- draws the forest of STATE from left to right, see `M.tree_layout`
local function render_tree(state)
  local successors, texts = {}, {}
  for id = 1, #state.graph.labels do
    texts[id] = state.compact and M.short_label(label(state, id)) or label(state, id, 40)
    if state.graph.hidden[id] then
      texts[id] = string.format("%s [+%d]", texts[id], state.graph.hidden[id])
    end
    successors[id] = vim.tbl_filter(function(successor)
      return shown(state, successor)
    end, state.graph.successors[id])
  end
  local lines, places = M.tree_layout(successors, state.graph.tree_roots, texts)
  state.spans, state.labels, state.cells, state.height = {}, {}, {}, #lines
  for id, place in pairs(places) do
    state.labels[id] = { from = place.from, to = place.to }
    state.cells[id] = { row = place.row, column = place.from }
    state.spans[place.row] = state.spans[place.row] or {}
    table.insert(state.spans[place.row], { from = place.from, to = place.to, id = id })
  end
  for _, spans in pairs(state.spans) do
    table.sort(spans, function(a, b)
      return a.from < b.from
    end)
  end
  set_lines(state.bufnr, 0, -1, lines)
  -- the lines joining nodes
  for i, line in ipairs(lines) do
    local from = 0
    for _, span in ipairs(state.spans[i] or {}) do
      if span.from > from then
        vim.api.nvim_buf_set_extmark(state.bufnr, ns, i - 1, from, { end_col = span.from, hl_group = "Comment" })
      end
      from = span.to
    end
    if #line > from then
      vim.api.nvim_buf_set_extmark(state.bufnr, ns, i - 1, from, { end_col = #line, hl_group = "Comment" })
    end
  end
  state.mark = nil
  select(state, state.selected or state.graph.tree_roots[1], state.trail)
end

local function image_format()
  return (config.values.graph or {}).image_format or "svg"
end

local function formats()
  local list = { "text", "dot" }
  if vim.fn.executable "dot" == 1 then
    table.insert(list, image_format())
  end
  return list
end

local function render_dot(state, note)
  local lines = vim.fn.readfile(state.dot_path)
  if note then
    lines = vim.list_extend({ "// " .. note, "" }, lines)
  end
  set_lines(state.bufnr, 0, -1, lines)
  vim.bo[state.bufnr].syntax = "dot"
end

local function render_image(state)
  local format = state.format
  local output = vim.fn.fnamemodify(state.dot_path, ":r") .. "." .. format
  render_dot(state, string.format("Rendering %s ...", vim.fn.fnamemodify(output, ":t")))
  vim.system({ "dot", "-T" .. format, "-o", output, state.dot_path }, { text = true }, function(result)
    vim.schedule(function()
      if not vim.api.nvim_buf_is_valid(state.bufnr) or state.format ~= format then
        return
      end
      if result.code ~= 0 then
        render_dot(state, "Failed to render the graph: " .. vim.trim(result.stderr or ""))
        return
      end
      render_dot(state, string.format("Opened %s in an external viewer", vim.fn.fnamemodify(output, ":t")))
      vim.ui.open(output)
    end)
  end)
end

-- draws the graph of STATE in its format
function render(state)
  unfollow(state)
  vim.api.nvim_buf_clear_namespace(state.bufnr, ns, 0, -1)
  vim.api.nvim_buf_clear_namespace(state.bufnr, details_ns, 0, -1)
  vim.bo[state.bufnr].syntax = ""
  state.mark = nil
  if state.format == "text" and not state.graph then
    state.format = "dot"
    render_dot(state, "This graph can't be drawn as text, showing the dot file instead.")
  elseif state.format == "text" then
    layouts[state.direction].draw(state)
  elseif state.format == "dot" then
    render_dot(state)
  else
    render_image(state)
  end
  set_winbar(state)
end

local function current()
  local state = graphs[vim.api.nvim_get_current_buf()]
  if not state then
    util.err_message "Not a CodeQL graph buffer"
  end
  return state
end

-- returns the node the selected node was reached from: the previously
-- selected node if it is a predecessor, or else its first predecessor
local function parent(state)
  local predecessors = state.graph.predecessors[state.selected]
  if vim.tbl_contains(predecessors, state.trail[1]) then
    return state.trail[1]
  end
  return predecessors[1]
end

local actions = {}
local pick

-- selects a successor of the selected node, the one below it if any
function actions.next(state)
  local id = state.selected
  local back = state.graph.back[id]
  local next
  for _, successor in ipairs(state.graph.successors[id]) do
    if not vim.tbl_contains(back, successor) then
      next = successor
      break
    end
  end
  next = next or state.graph.successors[id][1]
  if not next then
    return warn "This node has no successors"
  end
  select(state, next, vim.list_extend({ id }, state.trail))
end

-- selects the node the selected node was reached from
function actions.previous(state)
  local id = parent(state)
  if not id then
    return warn "This node has no predecessors"
  end
  select(state, id, id == state.trail[1] and vim.list_slice(state.trail, 2) or {})
end

-- returns the node DELTA nodes away on the row of the selected node, and the
-- trail to select it with: branches run side by side, so these are the
-- nodes of the other branches at the same depth
local function beside_on_row(state, delta)
  local nodes = state.graph.rows[state.graph.places[state.selected].row].nodes
  local next
  for i, node in ipairs(nodes) do
    if node.id == state.selected then
      next = nodes[i + delta]
    end
  end
  if not next then
    return nil, "No other node in that direction"
  end
  -- going back still leads to a branch node they share
  local shared = vim.tbl_contains(state.graph.predecessors[next.id], state.trail[1])
  return next.id, shared and state.trail or {}
end

-- returns the sibling DELTA siblings away from the selected node of a tree,
-- and the trail going back to their parent
local function beside_sibling(state, delta)
  local parent_id = state.graph.predecessors[state.selected][1]
  local siblings = parent_id and state.graph.successors[parent_id] or state.graph.tree_roots
  local next
  for i, sibling in ipairs(siblings) do
    if sibling == state.selected then
      next = siblings[i + delta]
    end
  end
  if not next then
    return nil, "No other sibling in that direction"
  end
  return next, parent_id and parent_id == state.trail[1] and state.trail or {}
end

local function switch(state, delta)
  local id, trail = layouts[state.direction].beside(state, delta)
  if not id then
    return warn(trail)
  end
  select(state, id, trail)
end

-- selects the root DELTA roots away from the selected node: the nodes no
-- edge leads down the diagram to.  Going back from a node that isn't one
-- selects the root above it.
local function root(state, delta)
  if state.format ~= "text" then
    return warn "Roots are only selected in text diagrams"
  end
  local places = state.cells
  local function before(a, b)
    return a.row < b.row or (a.row == b.row and a.column < b.column)
  end
  local here = places[state.selected]
  local candidates = {}
  for _, id in ipairs(state.graph.roots) do
    if delta > 0 and before(here, places[id]) or delta < 0 and before(places[id], here) then
      table.insert(candidates, id)
    end
  end
  -- nearest first
  table.sort(candidates, function(a, b)
    if delta > 0 then
      return before(places[a], places[b])
    end
    return before(places[b], places[a])
  end)
  local next = candidates[math.abs(delta)]
  if not next then
    return warn "No other root in that direction"
  end
  select(state, next)
end

function actions.next_root(state)
  root(state, 1)
end

function actions.previous_root(state)
  root(state, -1)
end

-- draws the diagram the other way: forests from left to right, or top down
function actions.turn(state)
  if state.format ~= "text" then
    return warn "Only text diagrams can be turned"
  elseif not state.graph.tree_roots then
    return warn "Only trees can be drawn from left to right"
  end
  state.direction = state.direction == "right" and "down" or "right"
  render(state)
end

-- trees drawn from left to right go to children with the keys going down
-- graphs, and to siblings with the keys going beside
local transposed = { next = "forward", previous = "backward", forward = "next", backward = "previous" }

layouts.down = {
  draw = render_text,
  nearest = nearest_lane,
  beside = beside_on_row,
  marker = true,
  keys = {},
  help = "  j/k successor/predecessor   l/h beside   J/K root   <Tab>/za fold   t turn   <CR> visit   g<CR> pick   s search   f format   q quit",
}

layouts.right = {
  draw = render_tree,
  nearest = nearest_label,
  beside = beside_sibling,
  marker = false,
  keys = transposed,
  help = "  l/h child/parent   j/k sibling   J/K root   <Tab>/za fold   t turn   <CR> visit   g<CR> pick   s search   f format   q quit",
}

-- folds or unfolds the nodes below the selected node of a text diagram, as
-- HOW says: "close", "open" or "toggle" the selected node, or "close_all" or
-- "open_all".  A folded node hides the nodes that can only be reached
-- through it, see `M.visible`: its subtree in a tree, while folding a branch
-- of a CFG keeps the nodes after the branches join.  It is drawn as + and
-- tells how many nodes it hides, and selecting a node it hides unfolds it,
-- so the selected node stays in sight.
function actions.fold(state, how)
  if state.format ~= "text" then
    return warn "Only text diagrams fold"
  end
  local id = state.selected
  local folded = vim.deepcopy(state.folded)
  if how == "open_all" then
    folded = {}
  elseif how == "close_all" then
    for other = 1, #state.graph.labels do
      if #state.graph.successors[other] > 0 then
        folded[other] = true
      end
    end
  elseif how == "toggle" then
    folded[id] = not folded[id] or nil
  else
    folded[id] = how == "close" or nil
  end
  if
    (how == "toggle" or how == "close")
    and folded[id]
    and not state.folded[id]
    and not M.collapse(state.full, folded).hidden[id]
  then
    return warn(string.format("No nodes to fold below %s", label(state, id, 40)))
  end
  state.folded = folded
  collapse(state)
  -- the selection stays in sight, as if gone back to the node hiding it
  state.selected = nearest_shown(state, id)
  local trail = state.trail
  for i, other in ipairs(trail) do
    if other == state.selected then
      trail = vim.list_slice(trail, i + 1)
      break
    end
  end
  state.trail = vim.tbl_filter(function(other)
    return shown(state, other)
  end, trail)
  render(state)
end

function actions.forward(state)
  switch(state, 1)
end

function actions.backward(state)
  switch(state, -1)
end

-- returns the button of the details below the diagram at LINE and byte
-- COLUMN, both 1-based
local function button_at(state, line, column)
  for _, button in ipairs(state.buttons or {}) do
    if button.line == line and column > button.from and column <= button.to then
      return button
    end
  end
end

-- visits the node at the cursor, or pushes the button of the details there
function actions.visit(state)
  if state.format ~= "text" then
    return pick(state)
  end
  local cursor = vim.api.nvim_win_get_cursor(0)
  local button = button_at(state, cursor[1], cursor[2] + 1)
  if button then
    return select(state, button.id)
  end
  visit(state, node_at(state, cursor[1] - 1, cursor[2]) or state.selected)
end

-- shows the local data flow graph of the function of the selected node, with
-- the node selected
function actions.local_flow(state)
  local id = state.selected
  local node = id and state.nodes and state.nodes[id]
  if not node then
    return warn "The node locations of this graph are unknown"
  elseif not node.url then
    return warn(string.format("Node %s has no location", label(state, id)))
  end
  local url = node.url
  local fname = util.uri_to_fname(url.uri):gsub("^/", "")
  -- the nodes of flow exploration are labelled with more than their name
  local name = node.flow and node.flow.entity and node.flow.entity.label or node.label
  require("codeql").run_print_local_flow(
    fname,
    { url.startLine, url.startColumn or 1, url.endLine, url.endColumn, label = name }
  )
end

-- picks a node by its label and visits it
pick = function(state)
  if not state.nodes then
    return warn "The node locations of this graph are unknown"
  end
  local ids = {}
  for id, node in ipairs(state.nodes) do
    if node.url then
      table.insert(ids, id)
    end
  end
  vim.ui.select(ids, {
    prompt = "Visit node",
    format_item = function(id)
      local loc = location(state, id)
      return normalize(state.nodes[id].label) .. (loc and ("  " .. loc) or "")
    end,
  }, function(id)
    if id then
      if state.format == "text" and state.graph then
        select(state, id, { state.selected })
      end
      visit(state, id)
    end
  end)
end

actions.pick = pick

-- cycles the format the graph is shown in
function actions.cycle_format(state)
  local list = formats()
  local index = 0
  for i, format in ipairs(list) do
    if format == state.format then
      index = i
    end
  end
  state.format = list[index % #list + 1]
  render(state)
end

-- returns the first of the node ids ORDER from FROM whose LABELS contain
-- TEXT, FROM itself when DIRECTION is 0, else going forward when it is 1 or
-- backward when it is -1, wrapping around.  Like 'smartcase', case is
-- ignored unless TEXT has upper case letters.
function M.find(order, labels, text, from, direction)
  if text == "" or #order == 0 then
    return nil
  end
  local start = 1
  for i, id in ipairs(order) do
    if id == from then
      start = i
    end
  end
  local fold = not text:find "%u"
  local needle = fold and text:lower() or text
  local step = direction == -1 and -1 or 1
  for i = direction == 0 and 0 or 1, #order do
    local id = order[(start - 1 + i * step) % #order + 1]
    local label = labels[id] or ""
    if (fold and label:lower() or label):find(needle, 1, true) then
      return id
    end
  end
end

-- the next node of the diagram of STATE, as drawn from top to bottom and
-- left to right, whose label contains TEXT, see `M.find`
local function find(state, text, direction)
  local order = {}
  for i = 1, state.height do
    for _, span in ipairs(state.spans[i] or {}) do
      table.insert(order, span.id)
    end
  end
  return M.find(order, state.graph.labels, text, state.selected, direction)
end

-- input() returns this when cancelled, which no input can be
local cancelled = "\n"

-- searches the labels of the nodes of the diagram of STATE, selecting the
-- first match from the selected node down as you type.  <C-g> and <C-t>
-- select the next and previous match, like 'incsearch', and cancelling goes
-- back to the node selected before.  An empty input searches for the next
-- match of the last search.  Like picking a node, the match is reached from
-- the node selected before, which k goes back to when it's a predecessor.
function actions.search(state)
  if state.format ~= "text" or not state.graph then
    return warn "Nodes are only searched in text diagrams"
  end
  local start, trail, bufnr = state.selected, state.trail, state.bufnr
  local function update(direction)
    local id = find(state, vim.fn.getcmdline(), direction)
    if id and id ~= state.selected then
      select(state, id, trail)
      vim.cmd.redraw()
    end
  end
  local group = vim.api.nvim_create_augroup("codeql_graph_search", {})
  vim.api.nvim_create_autocmd("CmdlineChanged", {
    group = group,
    pattern = "@",
    callback = function()
      update(0)
    end,
  })
  local steps = { ["<C-g>"] = 1, ["<C-t>"] = -1 }
  for lhs, direction in pairs(steps) do
    vim.keymap.set("c", lhs, function()
      update(direction)
    end, { buffer = bufnr, desc = "graph: search " .. (direction == 1 and "forward" or "backward") })
  end
  local ok, text = pcall(vim.fn.input, {
    prompt = state.search and string.format("Search nodes (default %s): ", state.search) or "Search nodes: ",
    cancelreturn = cancelled,
    -- like a failing search in Vim, the input is red when nothing matches
    highlight = function(input)
      if input ~= "" and not find(state, input, 0) then
        return { { 0, #input, "ErrorMsg" } }
      end
      return {}
    end,
  })
  vim.api.nvim_del_augroup_by_id(group)
  for lhs in pairs(steps) do
    pcall(vim.keymap.del, "c", lhs, { buffer = bufnr })
  end
  if graphs[bufnr] ~= state then
    return
  end
  if not ok or text == cancelled then
    return select(state, start, trail)
  end
  if text == "" then
    if not state.search then
      return warn "No previous search"
    end
    local id = find(state, state.search, 1)
    if not id then
      return warn("No node matches " .. state.search)
    end
    select(state, id, trail)
  else
    state.search = text
    if not find(state, text, 0) then
      warn("No node matches " .. text)
    end
  end
  if start and start ~= state.selected then
    select(state, state.selected, vim.list_extend({ start }, trail))
  end
end

-- reads the dot file again and draws the graph
function actions.refresh(state)
  local text = table.concat(vim.fn.readfile(state.dot_path), "\n")
  state.full = M.graph(text)
  if state.full then
    -- the nodes may be others now
    for id in pairs(state.folded) do
      if id > #state.full.labels then
        state.folded[id] = nil
      end
    end
    collapse(state)
  else
    state.graph = nil
  end
  if state.nodes then
    state.nodes = M.match_nodes(text, state.nodes)
  end
  if state.graph and not state.graph.places[state.selected or 0] then
    state.selected, state.trail = nil, {}
  end
  render(state)
end

-- the node of the diagram clicked selects it, and visits it when it is
-- already selected
function actions.click(state)
  local pos = vim.fn.getmousepos()
  if state.format ~= "text" or pos.winid == 0 or vim.api.nvim_win_get_buf(pos.winid) ~= state.bufnr then
    return false
  end
  vim.api.nvim_set_current_win(pos.winid)
  local id = pos.line > 0 and node_at(state, pos.line - 1, pos.column - 1)
  if id then
    if id == state.selected then
      visit(state, id)
    else
      select(state, id, vim.list_extend({ state.selected }, state.trail))
    end
    return true
  end
  local button = button_at(state, pos.line, pos.column)
  if button then
    select(state, button.id)
    return true
  end
  return false
end

-- runs ACTION on the graph of the current buffer
function M.act(action)
  local state = current()
  if state then
    actions[action](state)
  end
end

-- keys moving through the diagram, which move as usual in the dot source
local motions = {
  next = { "j", "n", "<C-n>", "<Down>" },
  previous = { "k", "p", "<C-p>", "<Up>" },
  forward = { "l", "<C-f>", "<Right>" },
  backward = { "h", "<C-b>", "<Left>" },
  next_root = { "J", "<M-n>" },
  previous_root = { "K", "<M-p>" },
}

local function set_keymaps(bufnr)
  local function map(lhs, fn, desc, opts)
    vim.keymap.set("n", lhs, fn, vim.tbl_extend("force", { buffer = bufnr, nowait = true, desc = desc }, opts or {}))
  end
  for action, keys in pairs(motions) do
    for _, key in ipairs(keys) do
      map(key, function()
        local state = graphs[bufnr]
        if state and (state.format == "text" or action:find "root") then
          local name = layouts[state.direction].keys[action] or action
          return string.format("<Cmd>lua require('codeql.graph').act('%s')<CR>", name)
        end
        return key
      end, "graph: " .. action, { expr = true })
    end
  end
  map("<CR>", function()
    M.act "visit"
  end, "graph: visit node")
  map("g<CR>", function()
    M.act "pick"
  end, "graph: pick a node to visit")
  map("<LeftMouse>", function()
    local state = graphs[bufnr]
    if state and actions.click(state) then
      return "<Ignore>"
    end
    return "<LeftMouse>"
  end, "graph: select or visit node", { expr = true })
  map("t", function()
    M.act "turn"
  end, "graph: turn the diagram")
  map("L", function()
    M.act "local_flow"
  end, "graph: local flow of the node's function")
  local folds = {
    za = "toggle",
    ["<Tab>"] = "toggle",
    zc = "close",
    zo = "open",
    zR = "open_all",
    ["<S-Tab>"] = "open_all",
    zM = "close_all",
  }
  for lhs, how in pairs(folds) do
    map(lhs, function()
      local state = current()
      if state then
        actions.fold(state, how)
      end
    end, "graph: fold " .. (how:gsub("_", " ")))
  end
  for _, lhs in ipairs { "s", "/" } do
    map(lhs, function()
      M.act "search"
    end, "graph: search nodes")
  end
  map("f", function()
    M.act "cycle_format"
  end, "graph: cycle format")
  map("gr", function()
    M.act "refresh"
  end, "graph: redraw")
  map("q", function()
    -- like Emacs' `quit-window', the window shows what it did before the
    -- graph, or else goes away
    local previous = vim.w.codeql_graph_quit
    vim.w.codeql_graph_quit = nil
    if previous and vim.api.nvim_buf_is_valid(previous) then
      vim.api.nvim_win_set_buf(0, previous)
    elseif #vim.api.nvim_tabpage_list_wins(0) > 1 then
      vim.cmd.close()
    else
      vim.cmd.bdelete()
    end
  end, "graph: quit")
end

-- the buffer showing the graph of the dot file at DOT_PATH
local function graph_buffer(dot_path)
  local name = "codeql-graph://" .. vim.fn.fnamemodify(dot_path, ":t:r")
  local bufnr = vim.fn.bufnr("^" .. name .. "$")
  if bufnr ~= -1 and graphs[bufnr] then
    return bufnr
  end
  bufnr = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_name(bufnr, name)
  vim.bo[bufnr].bufhidden = "wipe"
  vim.bo[bufnr].modifiable = false
  vim.bo[bufnr].filetype = "codeql_graph"
  -- every label is bracketed, so matching them only outshines the selection
  vim.bo[bufnr].matchpairs = ""
  set_keymaps(bufnr)
  local group = vim.api.nvim_create_augroup("codeql_graph_" .. bufnr, {})
  vim.api.nvim_create_autocmd("CursorMoved", {
    group = group,
    buffer = bufnr,
    callback = function()
      local state = graphs[bufnr]
      if not state or state.format ~= "text" or not state.graph then
        return
      end
      -- moving to another node selects it, like visiting it from the selected one
      local cursor = vim.api.nvim_win_get_cursor(0)
      local id = node_at(state, cursor[1] - 1, cursor[2])
      if id and id ~= state.selected then
        select(state, id, vim.list_extend({ state.selected }, state.trail))
      end
    end,
  })
  vim.api.nvim_create_autocmd("BufWinEnter", {
    group = group,
    buffer = bufnr,
    callback = function()
      -- diagrams are as wide as their branches
      vim.wo[0][0].wrap = false
      if graphs[bufnr] then
        set_winbar(graphs[bufnr])
      end
    end,
  })
  vim.api.nvim_create_autocmd("BufWipeout", {
    group = group,
    buffer = bufnr,
    callback = function()
      if graphs[bufnr] then
        unfollow(graphs[bufnr])
      end
      graphs[bufnr] = nil
      vim.api.nvim_del_augroup_by_id(group)
    end,
  })
  return bufnr
end

-- shows the graph of the dot file at DOT_PATH, with the NODES of the `nodes`
-- result set of the graph results, see `M.bqrs_nodes`, in a window.  OPTS
-- may select a node at first, or the node at `position`, see `M.located`,
-- make it `compact` to list the short labels of nodes in rows, see
-- `M.short_label`, and draw trees with `direction` "right" from left to
-- right.
function M.open(dot_path, nodes, opts)
  opts = opts or {}
  local bufnr = graph_buffer(dot_path)
  local text = table.concat(vim.fn.readfile(dot_path), "\n")
  local format = (config.values.graph or {}).format or "text"
  if not vim.tbl_contains(formats(), format) then
    format = "text"
  end
  local state = {
    bufnr = bufnr,
    dot_path = dot_path,
    full = M.graph(text),
    nodes = nodes and M.match_nodes(text, nodes),
    format = format,
    trail = {},
    compact = opts.compact,
    direction = "down",
    folded = {},
  }
  state.graph = state.full
  if opts.direction == "right" and state.graph and state.graph.tree_roots then
    state.direction = "right"
  end
  local selected = opts.selected
  if opts.position and state.nodes then
    selected = M.located(state.nodes, opts.position) or selected
  end
  if state.graph and state.graph.places[selected or 0] then
    state.selected = selected
  end
  graphs[bufnr] = state
  local win = windows(bufnr)[1]
  if win then
    vim.api.nvim_set_current_win(win)
  elseif vim.bo.filetype == "codeql_graph" then
    -- a graph opened from another one, like the local flow of one of its
    -- nodes, goes below it, so that `q` gets back to it
    vim.cmd "belowright split"
    vim.api.nvim_win_set_buf(0, bufnr)
  else
    -- like Emacs' `switch-to-buffer-other-window', so that what the graph
    -- was opened from stays beside it
    win = util.other_window(bufnr, vim.api.nvim_get_current_win())
    if win then
      vim.api.nvim_set_current_win(win)
      -- what `q` shows again, unless the window already shows a graph
      if vim.bo.filetype ~= "codeql_graph" then
        vim.w.codeql_graph_quit = vim.api.nvim_get_current_buf()
      end
    else
      vim.cmd "botright vsplit"
    end
    vim.api.nvim_win_set_buf(0, bufnr)
  end
  render(state)
  return bufnr
end

local ast_graphs

-- selects the innermost node at the cursor of the SOURCE buffer of the AST
-- graph of BUFNR, when it is shown, or the folded node hiding it.  Returns
-- true when the graph is gone, to stop following SOURCE.
local function sync(bufnr, source)
  local state = graphs[bufnr]
  if not state or state.source ~= source then
    return true
  end
  local cursor = vim.api.nvim_win_get_cursor(0)
  if state.format ~= "text" or #windows(bufnr) == 0 or vim.deep_equal(cursor, state.synced) then
    return
  end
  state.synced = cursor
  local position, id = { cursor[1], cursor[2] + 1 }, nil
  -- nodes are numbered in preorder, so the innermost node is the last one
  for i, node in ipairs(state.nodes or {}) do
    if contains(node.url, position) then
      id = i
    end
  end
  if id then
    id = nearest_shown(state, id)
    if id ~= state.selected then
      select(state, id)
    end
  end
end

-- shows the AST ROOTS of the file NAME, see `codeql.ast.build_ast`, as a
-- compact graph, with the innermost node containing POSITION, a { line,
-- column } pair, selected.  While the graph is shown, moving the cursor in
-- the SOURCE buffer of the file selects the innermost node at the cursor.
function M.open_ast(roots, name, position, source)
  if not ast_graphs then
    ast_graphs = vim.fn.fnamemodify(vim.fn.tempname(), ":h") .. "/codeql-ast-graphs"
    vim.fn.mkdir(ast_graphs, "p")
  end
  local text, nodes, selected = M.ast_graph(roots, position)
  local dot_path = string.format("%s/ast-%s.dot", ast_graphs, vim.fn.fnamemodify(name, ":t"))
  vim.fn.writefile(vim.split(text, "\n", { plain = true }), dot_path)
  local bufnr = M.open(dot_path, nodes, {
    compact = true,
    selected = selected,
    direction = (config.values.graph or {}).ast_direction or "right",
  })
  if source and (config.values.graph or {}).ast_sync ~= false then
    graphs[bufnr].source = source
    vim.api.nvim_create_autocmd("CursorMoved", {
      group = vim.api.nvim_create_augroup("codeql_ast_graph_sync_" .. source, {}),
      buffer = source,
      callback = function()
        return sync(bufnr, source)
      end,
    })
  end
  return bufnr
end

-- returns the dot source of the graph of the PATHS of a path-problem result,
-- lists of panel nodes from source to sink, then its nodes, made from those
-- panel nodes, and the id of the node of the panel node STEP if any. Steps at
-- the same location are one node, so where paths part ways and join again
-- shows as branches, steps without one are nodes of their own.
function M.paths_graph(paths, step)
  local lines, edges, nodes = { "digraph {" }, {}, {}
  local by_location, by_step, linked = {}, {}, {}
  for _, path in ipairs(paths) do
    local previous
    -- the message of the result ends the path without a location
    for _, s in ipairs(path) do
      if s.url then
        local url = s.url
        -- regions may span whole lines, without columns
        local key = s.visitable
          and string.format("%s:%s:%s:%s:%s", s.filename, url.startLine, url.startColumn, url.endLine, url.endColumn)
        local id = key and by_location[key]
        if not id then
          local located = nil
          if key then
            -- panel nodes have exclusive end columns, graph nodes bqrs ones
            located = vim.deepcopy(url)
            if located.endColumn and located.endColumn > 0 then
              located.endColumn = located.endColumn - 1
            end
          end
          table.insert(nodes, { label = normalize(s.label), url = located, panel = s })
          id = #nodes
          if key then
            by_location[key] = id
          end
          local text = nodes[id].label:gsub('[\\"]', "\\%0")
          table.insert(lines, string.format('  %d["label"="%s"; ];', id - 1, text))
        end
        by_step[s] = id
        local edge = previous and previous .. "->" .. id
        if edge and previous ~= id and not linked[edge] then
          linked[edge] = true
          table.insert(edges, string.format("  %d -> %d[];", previous - 1, id - 1))
        end
        previous = id
      end
    end
  end
  vim.list_extend(lines, edges)
  table.insert(lines, "}")
  return table.concat(lines, "\n"), nodes, step and by_step[step]
end

local path_graphs

-- shows the PATHS of a path-problem result as a graph named NAME, with the
-- node of the panel node STEP selected, see `M.paths_graph`
function M.open_paths(paths, step, name)
  if not path_graphs then
    path_graphs = vim.fn.fnamemodify(vim.fn.tempname(), ":h") .. "/codeql-path-graphs"
    vim.fn.mkdir(path_graphs, "p")
  end
  local text, nodes, selected = M.paths_graph(paths, step)
  local dot_path = string.format("%s/paths-%s.dot", path_graphs, (name:gsub("[^%w.]+", "-")))
  vim.fn.writefile(vim.split(text, "\n", { plain = true }), dot_path)
  return M.open(dot_path, nodes, { selected = selected })
end

-- the state of the graph buffer BUFNR, for tests
function M._state(bufnr)
  return graphs[bufnr]
end

return M
