-- an x-ray of a query, like Compiler Explorer: the DIL or RA its definitions
-- compile to, beside it, the definitions and their code in the same colors
local util = require "codeql.util"
local performance = require "codeql.performance"

local M = {}

local ns = vim.api.nvim_create_namespace "codeql_xray"
local active_ns = vim.api.nvim_create_namespace "codeql_xray_active"
local peer_ns = vim.api.nvim_create_namespace "codeql_xray_peer"
local diff_ns = vim.api.nvim_create_namespace "codeql_xray_diff"
local cost_ns = vim.api.nvim_create_namespace "codeql_xray_cost"

-- the background colors of the definitions, pastel on light backgrounds; past
-- these, more are made with the hues spread by the golden ratio
local palette = {
  dark = { "#1f3548", "#3d2a48", "#21402f", "#463a22", "#48262f", "#2f3f1f" },
  light = { "#dbe8f6", "#ecdff6", "#dcf3e4", "#f6ecd8", "#f7dde4", "#e8f3d6" },
}

local function hsl(h, s, l)
  local function channel(n)
    local k = (n + h * 12) % 12
    local a = s * math.min(l, 1 - l)
    return math.floor((l - a * math.max(-1, math.min(k - 3, 9 - k, 1))) * 255 + 0.5)
  end
  return string.format("#%02x%02x%02x", channel(0), channel(8), channel(4))
end

-- the I-th color for the BACKGROUND, each different from those before it
local function color(i, background)
  local colors = palette[background]
  while #colors < i do
    local n, bg = #colors, nil
    repeat
      n = n + 1
      local hue = (0.58 + n * 0.618034) % 1
      bg = background == "light" and hsl(hue, 0.6, 0.91) or hsl(hue, 0.4, 0.21)
    until not vim.tbl_contains(colors, bg)
    colors[#colors + 1] = bg
  end
  return colors[i]
end

-- the number of colors with highlight groups
local defined = #palette.dark

local function define_color(i, force)
  local background = vim.o.background == "light" and "light" or "dark"
  local other = background == "light" and "dark" or "light"
  local name = "CodeqlXray" .. i
  -- a color of the other background is ours to replace, one set by the user stays
  local current = vim.api.nvim_get_hl(0, { name = name }).bg
  local ours = current and string.format("#%06x", current) == color(i, other)
  vim.api.nvim_set_hl(0, name, { default = not (force and ours) or nil, bg = color(i, background) })
end

local function set_highlights(force)
  for i = 1, defined do
    define_color(i, force)
  end
  local visual = vim.api.nvim_get_hl(0, { name = "Visual", link = false })
  vim.api.nvim_set_hl(0, "CodeqlXrayActive", { default = true, bg = visual.bg, ctermbg = visual.ctermbg, bold = true })
  vim.api.nvim_set_hl(0, "CodeqlXrayNone", { default = true, link = "Comment" })
  vim.api.nvim_set_hl(0, "CodeqlXrayPeer", { default = true, link = "Special" })
  vim.api.nvim_set_hl(0, "CodeqlXrayNew", { default = true, link = "Added" })
  vim.api.nvim_set_hl(0, "CodeqlXrayChanged", { default = true, link = "Changed" })
  vim.api.nvim_set_hl(0, "CodeqlXrayCost", { default = true, link = "DiagnosticHint" })
  vim.api.nvim_set_hl(0, "CodeqlXrayBlowup", { default = true, link = "DiagnosticWarn" })
  vim.api.nvim_set_hl(0, "CodeqlXrayWas", { default = true, link = "Comment" })
end
set_highlights()
local highlights_group = vim.api.nvim_create_augroup("codeql_xray_highlights", {})
vim.api.nvim_create_autocmd("ColorScheme", {
  group = highlights_group,
  callback = function()
    set_highlights()
  end,
})
vim.api.nvim_create_autocmd("OptionSet", {
  group = highlights_group,
  pattern = "background",
  callback = function()
    set_highlights(true)
  end,
})

-- the relation NAME without the prefixes, hashes and suffixes the DIL and the
-- RA name it differently by, like "M::p/1" for "num#M::p/1#dom#1234"
local function bare(name)
  name = name:gsub("^#", ""):gsub("^[%l_]+#", "")
  local depth = 0
  for i = 1, #name do
    local c = name:sub(i, i)
    depth = depth + (c == "<" and 1 or c == ">" and -1 or 0)
    if c == "#" and depth == 0 then
      return name:sub(1, i - 1)
    end
  end
  return name
end

-- the shape of an RA step, its arity, registers and operators, without the
-- names the compiled and the evaluated plans call the same relations by
local function skeleton(line)
  line = line:gsub("'[^']*'", ""):gsub("`[^`]*`", ""):gsub('"[^"]*"', "")
  local tokens = {}
  for token in line:gmatch "[{}%w_#@:./|=]+" do
    if token:match "^{%d+}$" or token:match "^r%d+$" or token == "|" or token == "=" or token:match "^%u%u+$" then
      tokens[#tokens + 1] = token
    end
  end
  return table.concat(tokens, " ")
end

local function is_step(line)
  return line:match "^%s*{%d+}" ~= nil
end

-- the relations an RA step reads, by bare name
local function relations(line)
  local names = {}
  local function add(name)
    names[#names + 1] = bare((name:gsub("^cached_", "")))
  end
  line = line:gsub("'[^']*'", ""):gsub('"[^"]*"', ""):gsub("`([^`]*)`", function(name)
    add(name)
    return ""
  end)
  for token in line:gmatch "[%w_#@:./]+" do
    if token:find "::" or token:find "#" then
      add(token)
    end
  end
  table.sort(names)
  return table.concat(names, " ")
end

-- the time, rows and tuple counts of each predicate in the EVENTS of the
-- summary of an evaluator log, by name and by bare name if only one has it.
-- How it came by its rows without computing them, if it did: "cached", or
-- "empty" when it was skipped as it reads an empty relation
function M.costs(events)
  local costs = { by = {}, bare = {}, total = 0 }
  local sizes = performance.sizes(events)
  for _, event in ipairs(events) do
    local name = event.predicateName
    if name then
      local millis, strategy = event.millis or 0, event.evaluationStrategy
      costs.total = costs.total + millis
      local cost = costs.by[name] or { millis = 0, rows = 0, pipelines = {} }
      costs.by[name] = cost
      cost.millis = cost.millis + millis
      cost.rows = cost.rows + (event.resultSize or 0)
      if strategy == "CACHACA" or strategy == "SENTINEL_EMPTY" then
        cost.how = cost.how or (strategy == "CACHACA" and "cached" or "empty")
      else
        cost.computed = true
      end
      local sums = performance.step_counts(event)
      -- the rows of the relation a step making many times as many tuples blows up
      local scale = performance.scale(event, sizes)
      local refs = vim.tbl_keys(event.ra or {})
      table.sort(refs)
      for _, ref in ipairs(refs) do
        local sum, i, lines, shape = sums[ref] or {}, 0, {}, {}
        for _, line in ipairs(event.ra[ref]) do
          local n
          if not vim.trim(line):match "^return" then
            i = i + 1
            n = sum[i]
          end
          lines[#lines + 1] = { line = line, count = n }
          if n and scale and n / scale > (cost.blowup or 0) then
            cost.blowup = n / scale
          end
          if is_step(line) then
            shape[#shape + 1] = { skeleton = skeleton(line), relations = relations(line), line = line, count = n }
          end
        end
        table.insert(cost.pipelines, { ref = ref, lines = lines, steps = shape, scale = scale })
      end
      -- the evaluator names a cached relation after the cache
      local b = bare((name:gsub("^cached_", "")))
      if costs.bare[b] == nil then
        costs.bare[b] = cost
      elseif costs.bare[b] ~= cost then
        costs.bare[b] = false
      end
    end
  end
  return costs
end

local milliseconds, count = performance.milliseconds, performance.count

-- the tokens of the QL source LINES, without comments, each with its row
local function tokenize(lines)
  local tokens = {}
  local in_comment = false
  for r, line in ipairs(lines) do
    local i, n = 1, #line
    while i <= n do
      if in_comment then
        local e = line:find("*/", i, true)
        in_comment = not e
        i = e and e + 2 or n + 1
      else
        local c = line:sub(i, i)
        local two = line:sub(i, i + 1)
        if c:match "%s" then
          i = i + 1
        elseif two == "//" then
          break
        elseif two == "/*" then
          in_comment = true
          i = i + 2
        elseif c == '"' then
          local j = i + 1
          while j <= n and line:sub(j, j) ~= '"' do
            j = j + (line:sub(j, j) == "\\" and 2 or 1)
          end
          tokens[#tokens + 1] = { v = '""', row = r - 1 }
          i = j + 1
        elseif c:match "[%w_@]" then
          local word = line:match("^[%w_@]+", i)
          tokens[#tokens + 1] = { v = word, id = not word:match "^%d", row = r - 1 }
          i = i + #word
        elseif two == "::" then
          tokens[#tokens + 1] = { v = "::", row = r - 1 }
          i = i + 2
        else
          tokens[#tokens + 1] = { v = c, row = r - 1 }
          i = i + 1
        end
      end
    end
  end
  return tokens
end

local function set(list)
  local s = {}
  for _, v in ipairs(list) do
    s[v] = true
  end
  return s
end

-- words that can't be the type of a predicate
local not_types = set {
  "and",
  "or",
  "not",
  "exists",
  "forall",
  "forex",
  "if",
  "then",
  "else",
  "implies",
  "in",
  "instanceof",
  "any",
  "none",
  "count",
  "sum",
  "min",
  "max",
  "avg",
  "strictcount",
  "strictsum",
  "rank",
  "concat",
  "strictconcat",
  "unique",
  "result",
  "this",
  "super",
  "as",
  "from",
  "where",
  "select",
  "order",
  "by",
  "asc",
  "desc",
  "import",
  "module",
  "class",
  "newtype",
  "extends",
  "private",
  "cached",
  "pragma",
  "bindingset",
  "language",
  "deprecated",
  "abstract",
  "final",
  "override",
  "external",
  "transient",
  "library",
  "query",
  "additional",
  "signature",
  "default",
  "implements",
  "overlay",
  "true",
  "false",
}
local annotations = set {
  "private",
  "cached",
  "deprecated",
  "abstract",
  "final",
  "override",
  "external",
  "transient",
  "library",
  "query",
  "additional",
  "signature",
  "default",
  "extensible",
}
local bracketed_annotations = set { "pragma", "bindingset", "language", "overlay" }
-- the words ending the select clause of a query
local clause_end = set {
  "class",
  "module",
  "predicate",
  "import",
  "newtype",
  "private",
  "cached",
  "pragma",
  "bindingset",
  "query",
  "deprecated",
  "abstract",
  "final",
  "additional",
  "signature",
  "overlay",
  "language",
}

-- the index of the bracket closing the one at index I of TOKENS
local function closing(tokens, i)
  local open = tokens[i].v
  local close = ({ ["("] = ")", ["["] = "]", ["{"] = "}", ["<"] = ">" })[open]
  local depth = 0
  for j = i, #tokens do
    local v = tokens[j].v
    if v == open then
      depth = depth + 1
    elseif v == close then
      depth = depth - 1
      if depth == 0 then
        return j
      end
    end
  end
  return #tokens
end

-- the shapes of the parameterized modules instantiated along the module
-- path S, like "Global<Config>" for "TaintTracking::Global<Lib::Config>::Flow::p/0",
-- each the last name of a module with the shapes of its arguments, those
-- along S itself first and then those within the arguments
local function shapes(s)
  local i = 1
  local nested = {}
  local function path()
    local found, last = {}, nil
    while true do
      local name = s:match("^[^:<>,]*", i)
      i = i + #name
      last = name
      if s:sub(i, i) == "<" then
        i = i + 1
        local args = {}
        repeat
          local inner = path()
          table.insert(args, inner.last)
          vim.list_extend(nested, inner.found)
          local c = s:sub(i, i)
          i = i + 1
        until c ~= ","
        last = name .. "<" .. table.concat(args, ",") .. ">"
        table.insert(found, last)
      end
      if s:sub(i, i + 1) ~= "::" then
        return { found = found, last = last }
      end
      i = i + 2
    end
  end
  local found = path().found
  return vim.list_extend(vim.list_extend({}, found), nested), found
end

-- the shape of the instantiation of a parameterized module EXPR, like
-- "Global<Config>" for "TaintTracking::Global<Config>"
function M.shape(expr)
  local _, found = shapes((expr:gsub("%s", "")))
  return found[#found]
end

-- the definitions of the QL source LINES, each with the keys its compiled
-- relations are named by, like "M::C.p/1", and its 0-based rows, innermost last
function M.outline(lines)
  local tokens = tokenize(lines)
  local defs = {}
  local scopes = { { prefix = "" } }
  local start, query
  local i = 1
  local function add(def)
    def.srow = start or def.srow
    defs[#defs + 1] = def
    start, query = nil, nil
  end
  while i <= #tokens do
    local token = tokens[i]
    local v = token.v
    local scope = scopes[#scopes]
    local nxt = tokens[i + 1]
    if v == "}" then
      if #scopes > 1 then
        table.remove(scopes)
      end
      start, query = nil, nil
      i = i + 1
    elseif v == ";" then
      start, query = nil, nil
      i = i + 1
    elseif bracketed_annotations[v] and nxt and nxt.v == "[" then
      start = start or token.row
      i = closing(tokens, i + 1) + 1
    elseif annotations[v] then
      start = start or token.row
      query = query or v == "query"
      i = i + 1
    elseif v == "import" then
      local j = i + 1
      while tokens[j] and tokens[j].row == token.row do
        j = j + 1
      end
      start, query = nil, nil
      i = j
    elseif (v == "module" or v == "class") and nxt and nxt.id then
      local j = i + 2
      while tokens[j] and tokens[j].v ~= "{" and tokens[j].v ~= ";" and tokens[j].v ~= "=" do
        j = tokens[j].v == "<" and closing(tokens, j) + 1 or j + 1
      end
      if tokens[j] and tokens[j].v == "{" then
        local key = scope.prefix .. nxt.v
        if v == "class" then
          add { keys = { key }, kind = "class", name = nxt.v, srow = token.row, erow = tokens[closing(tokens, j)].row }
        end
        start, query = nil, nil
        scopes[#scopes + 1] = { prefix = key .. (v == "class" and "." or "::"), class = v == "class" and nxt.v }
        i = j + 1
      else
        -- an alias, like `module M = N;`, or an instantiation, like
        -- `module F = TaintTracking::Global<Config>;`
        local from = j + 1
        while tokens[j] and tokens[j].v ~= ";" do
          j = j + 1
        end
        local expr = {}
        for k = from, j - 1 do
          table.insert(expr, tokens[k].v)
        end
        expr = table.concat(expr)
        if v == "module" and expr:find("<", 1, true) then
          local erow = tokens[math.min(j, #tokens)].row
          add {
            keys = {},
            kind = "instance",
            name = nxt.v,
            expr = expr,
            shape = M.shape(expr),
            srow = token.row,
            erow = erow,
          }
        end
        start, query = nil, nil
        i = j + 1
      end
    elseif v == "newtype" and nxt and nxt.id then
      local def = { keys = { scope.prefix .. nxt.v }, kind = "newtype", name = nxt.v, srow = token.row }
      local j = i + 2
      while tokens[j] and not clause_end[tokens[j].v] and tokens[j].v ~= "}" and tokens[j].v ~= "from" do
        local t = tokens[j]
        if
          t.id
          and tokens[j + 1]
          and tokens[j + 1].v == "("
          and (tokens[j - 1].v == "=" or tokens[j - 1].v == "or")
        then
          table.insert(def.keys, scope.prefix .. t.v)
        end
        local bracket = t.v == "(" or t.v == "{" or t.v == "["
        def.erow = tokens[bracket and closing(tokens, j) or j].row
        j = bracket and closing(tokens, j) + 1 or j + 1
      end
      add(def)
      i = j
    elseif (v == "from" or v == "where" or v == "select") and #scopes == 1 then
      local def = { keys = { "#select" }, kind = "select", name = "select", srow = token.row, erow = token.row }
      local j = i + 1
      while tokens[j] and not clause_end[tokens[j].v] do
        local bracket = tokens[j].v == "(" or tokens[j].v == "{" or tokens[j].v == "["
        local last = bracket and closing(tokens, j) or j
        def.erow = tokens[last].row
        j = last + 1
      end
      add(def)
      i = j
    elseif token.id and nxt and nxt.v == "(" and i > 1 then
      local prev = tokens[i - 1]
      local charpred = scope.class == v
      local typed = (prev.id and not not_types[prev.v]) or prev.v == ">" or prev.v == "predicate"
      local close = closing(tokens, i + 1)
      local after = tokens[close + 1]
      if (charpred or typed) and after and (after.v == "{" or after.v == ";") then
        local arity, depth = 0, 0
        for j = i + 2, close - 1 do
          local t = tokens[j].v
          if arity == 0 then
            arity = 1
          end
          if t == "(" or t == "<" or t == "[" then
            depth = depth + 1
          elseif t == ")" or t == ">" or t == "]" then
            depth = depth - 1
          elseif t == "," and depth == 0 then
            arity = arity + 1
          end
        end
        local erow = after.v == "{" and tokens[closing(tokens, close + 1)].row or after.row
        if charpred then
          -- a class compiles to one relation with its characteristic
          -- predicate and its supertypes, so that belongs to the class
          start, query = nil, nil
        else
          local keys = { scope.prefix .. v .. "/" .. arity }
          if query then
            table.insert(keys, "query:" .. v)
          end
          add { keys = keys, kind = "predicate", name = v, srow = token.row, erow = erow }
        end
        i = after.v == "{" and closing(tokens, close + 1) + 1 or close + 2
      else
        i = i + 1
      end
    else
      i = i + 1
    end
  end
  return defs
end

-- the key of the compiled relation NAME if it comes from the query module
-- MODULE, like "C.p/1" for `#M::C.p/1#dispred#1234Merge`, nil otherwise
function M.key(name, module)
  name = name:gsub("`", "")
  local pattern = module .. "#?%x*::"
  local from = 1
  while true do
    local s, e = name:find(pattern, from)
    if not s then
      break
    end
    -- the query module starts the name, but for prefixes like "project#",
    -- and is not a library module of the same name, like "Lib::Query::p"
    if s == 1 or name:sub(s - 1, s - 1) == "#" then
      local rest = name:sub(e + 1)
      -- instantiations of parameterized modules
      local stripped
      repeat
        stripped = rest
        rest = rest:gsub("%b<>", "")
      until rest == stripped
      return (rest:match "^[^#]+")
    end
    from = e + 1
  end
  if name:match "^#select" then
    return "#select"
  end
  local base = name:match "^([%w_]+)#query" or name:match "^([%w_]+)$"
  return base and "query:" .. base or nil
end

-- the name of the relation defined by the head LINE of a dump
local function relation_name(line)
  local tick = line:find("`", 1, true)
  local paren = line:find("(", 1, true)
  if tick and (not paren or tick < paren) then
    return line:match("`([^`]+)`", tick)
  end
  return line:match "([^%s(]+)%("
end

-- the blocks of the DIL or RA dump LINES, as the ranges of their lines and
-- the names of the relations they define
function M.blocks(lines, kind)
  local blocks = {}
  local current
  if kind == "RA" then
    for i, line in ipairs(lines) do
      if line ~= "" and not line:match "^%s" then
        current = { first = i, last = i, names = {} }
        blocks[#blocks + 1] = current
      elseif current and line ~= "" then
        current.last = i
        if line:match "^  %S" and line:match ":%-%s*$" then
          table.insert(current.names, relation_name(line))
        end
      end
    end
  else
    for i, line in ipairs(lines) do
      if line == "" then
        current = nil
      else
        if not current then
          current = { first = i, last = i, names = {} }
          blocks[#blocks + 1] = current
        end
        current.last = i
        if #current.names == 0 and not line:match "^%s" and line:find("(", 1, true) then
          table.insert(current.names, relation_name(line))
        end
      end
    end
  end
  return blocks
end

-- the definition of DEFS a compiled KEY belongs to, the innermost one
-- defining a prefix of it when none defines it
local function lookup(by_key, key)
  while key and key ~= "" do
    if by_key[key] then
      return by_key[key]
    end
    key = key:match "^(.*)%.[^.]*$" or key:match "^(.*)::[^:]*$"
  end
end

-- the BLOCKS of a dump defining the relations of the query module MODULE,
-- with the definitions of DEFS they come from
function M.map(blocks, module, defs)
  local by_key, by_shape = {}, {}
  for _, def in ipairs(defs) do
    for _, key in ipairs(def.keys) do
      by_key[key] = by_key[key] or def
    end
    if def.shape then
      by_shape[def.shape] = by_shape[def.shape] or def
    end
  end
  local mapped = {}
  for _, block in ipairs(blocks) do
    for _, name in ipairs(block.names) do
      local key = M.key(name, module)
      local def = key and lookup(by_key, key)
      if not def and next(by_shape) and name:find("<", 1, true) then
        -- the relations of a module the query instantiates, named after
        -- the module and its fully qualified arguments
        for _, shape in ipairs(shapes((name:gsub("`", ""):gsub("^[%l_]*#", "")))) do
          def = def or by_shape[shape]
        end
      end
      if def then
        mapped[#mapped + 1] = { block = block, def = def }
        break
      end
    end
  end
  return mapped
end

-- the innermost definition of DEFS at the 0-based ROW
function M.def_at(defs, row)
  local best
  for _, def in ipairs(defs) do
    if def.srow <= row and row <= def.erow and (not best or def.erow - def.srow <= best.erow - best.srow) then
      best = def
    end
  end
  return best
end

-- the definitions of DEFS using each of them by name in the QL source LINES,
-- the innermost definitions around the uses, but the definition itself
function M.users(lines, defs)
  local by_name = {}
  for _, def in ipairs(defs) do
    by_name[def.name] = by_name[def.name] or {}
    table.insert(by_name[def.name], def)
  end
  local users = {}
  for _, token in ipairs(tokenize(lines)) do
    local user = token.id and by_name[token.v] and M.def_at(defs, token.row)
    for _, def in ipairs(user and by_name[token.v] or {}) do
      if user.srow < def.srow or user.erow > def.erow then
        users[def] = users[def] or {}
        if not vim.tbl_contains(users[def], user) then
          table.insert(users[def], user)
        end
      end
    end
  end
  return users
end

-- the x-rays, by the buffer of their query, each with its views, the
-- buffers showing the DIL or RA of the query
local xrays = {}

local function window(bufnr)
  local win = bufnr and vim.fn.bufwinid(bufnr)
  return win and win ~= -1 and win or nil
end

local function view_of(state, bufnr)
  for _, view in ipairs(state.views) do
    if view.buf == bufnr then
      return view
    end
  end
end

local function other_kind(kind)
  return kind == "DIL" and "RA" or "DIL"
end

local function set_winbar(state, view)
  local win = window(view.buf)
  if not win then
    return
  end
  local parts = { " " .. view.kind }
  if state.compiling then
    table.insert(parts, "compiling…")
  elseif state.result then
    table.insert(parts, string.format("%d of %d blocks", #state.mapped[view.kind], #state.blocks[view.kind]))
    table.insert(parts, string.format("%.1fs", state.elapsed or 0))
    local counts = { changed = 0, new = 0 }
    for _, m in ipairs(state.mapped[view.kind]) do
      if m.block.diff then
        counts[m.block.diff] = counts[m.block.diff] + 1
      end
    end
    local gone = state.gone and state.gone[view.kind] or 0
    if view.cost then
      local text = string.format("⏱ %s of %s", milliseconds(view.cost), milliseconds(state.costs.total))
      if state.costs.entry and state.costs.entry.cold then
        text = text .. " cold"
      end
      if view.cost_before then
        text = text
          .. string.format(
            ", %s %s of %s",
            performance.is_baseline(state.before.entry) and "baseline" or "was",
            milliseconds(view.cost_before),
            milliseconds(state.before.total)
          )
        if state.before.entry.cold then
          text = text .. " cold"
        end
      end
      table.insert(parts, text)
    end
    counts.gone = gone
    local diffs = {}
    for _, diff in ipairs { "changed", "new", "gone" } do
      if counts[diff] > 0 then
        table.insert(diffs, counts[diff] .. " " .. diff)
      end
    end
    if #diffs > 0 then
      table.insert(parts, table.concat(diffs, ", "))
    end
  end
  table.insert(parts, "<Tab> " .. other_kind(view.kind))
  local escaped = vim.tbl_map(function(part)
    return (part:gsub("%%", "%%%%"))
  end, parts)
  -- a narrow window cuts the bar after the kind, not before it
  vim.wo[win][0].winbar = escaped[1] .. "  ·  %<" .. table.concat(escaped, "  ·  ", 2)
end

-- the definitions with code in either dump, numbered by their colors, one
-- color each
local function colors(state)
  local numbers, n = {}, 0
  for _, def in ipairs(state.defs) do
    for _, kind in ipairs { "DIL", "RA" } do
      if (state.coded[kind][def] or state.regioned and state.regioned[def]) and not numbers[def] then
        n = n + 1
        numbers[def] = n
      end
    end
  end
  for i = defined + 1, n do
    define_color(i)
  end
  defined = math.max(defined, n)
  return numbers
end

local function mark_lines(bufnr, namespace, first, last, group, priority)
  vim.api.nvim_buf_set_extmark(bufnr, namespace, first, 0, {
    end_row = last + 1,
    hl_group = group,
    hl_eol = true,
    priority = priority,
    strict = false,
  })
end

-- shows the 0-based ROW in the window WIN when it's out of view
local function reveal(win, row)
  local top, bottom = vim.fn.line("w0", win), vim.fn.line("w$", win)
  if row + 1 < top or row + 1 > bottom then
    vim.api.nvim_win_set_cursor(win, { row + 1, 0 })
    vim.api.nvim_win_call(win, function()
      vim.cmd "normal! zt"
    end)
  end
end

-- the comments of the code in VIEW, with their 0-based rows and columns, the
-- definition of their code and the shapes of the modules instantiated along them
local function comments(view)
  if not view.comments then
    view.comments = {}
    for _, span in ipairs(view.spans) do
      for row = span.first, span.last do
        for first, body, last in (view.lines[row + 1] or ""):gmatch "()/%*(.-)%*/()" do
          if body:find("<", 1, true) then
            local _, found = shapes((body:gsub("%s", "")))
            table.insert(
              view.comments,
              { row = row, first = first - 1, last = last - 1, def = span.def, shapes = found }
            )
          end
        end
      end
    end
  end
  return view.comments
end

-- highlights DEF in the query and its code in every view, revealing them in
-- the windows but the one of ORIGIN, "source" or a view, it was picked in
local function activate(state, def, origin)
  vim.api.nvim_buf_clear_namespace(state.src, active_ns, 0, -1)
  for _, view in ipairs(state.views) do
    vim.api.nvim_buf_clear_namespace(view.buf, active_ns, 0, -1)
  end
  state.active = def
  if not def then
    return
  end
  mark_lines(state.src, active_ns, def.srow, def.erow, "CodeqlXrayActive", 5000)
  local src_win = window(state.src)
  if origin and origin ~= "source" and src_win then
    reveal(src_win, def.srow)
  end
  for _, view in ipairs(state.views) do
    local first, marked = nil, {}
    local function mark(row, col, end_col)
      if not marked[row .. ":" .. col] then
        marked[row .. ":" .. col] = true
        vim.api.nvim_buf_set_extmark(view.buf, active_ns, row, col, {
          end_col = end_col,
          hl_group = "CodeqlXrayActive",
          priority = 5000,
          strict = false,
        })
      end
    end
    for _, span in ipairs(view.spans) do
      if span.def == def then
        mark_lines(view.buf, active_ns, span.first, span.last, "CodeqlXrayActive", 5000)
        first = first or span.first
      end
    end
    -- the code of its users it went into
    for _, region in ipairs(state.regions and state.regions[view] or {}) do
      if region.def == def then
        mark(region.row, region.first, region.last)
        first = first or region.row
      end
    end
    -- the DIL names a class inlined into its users in the types of their variables
    local mentions = vim.tbl_map(function(key)
      return "/* " .. state.module .. "::" .. key .. " */"
    end, def.keys)
    for row, line in ipairs(#mentions > 0 and view.lines or {}) do
      for _, mention in ipairs(mentions) do
        local col = line:find(mention, 1, true)
        if col then
          mark(row - 1, col - 1, col - 1 + #mention)
          first = first or row - 1
        end
      end
    end
    -- and the types of the modules the query instantiates, in other code
    if def.shape then
      for _, c in ipairs(comments(view)) do
        if c.def ~= def and vim.tbl_contains(c.shapes, def.shape) then
          mark(c.row, c.first, c.last)
          first = first or c.row
        end
      end
    end
    local win = window(view.buf)
    if origin and origin ~= view and win and first then
      reveal(win, first)
    end
  end
end

-- the kinds of the views a definition has no code in, nor its inner ones
local function uncoded(state, def)
  local kinds = {}
  for _, view in ipairs(state.views) do
    local coded = false
    for _, other in ipairs(state.defs) do
      if state.coded[view.kind][other] and other.srow >= def.srow and other.erow <= def.erow then
        coded = true
      end
    end
    if not coded then
      table.insert(kinds, view.kind)
    end
  end
  return kinds
end

-- the definitions with code in any of KINDS a definition was inlined into,
-- through the ones without code using it
local function inlined_into(state, def, kinds)
  local users, seen = {}, { [def] = true }
  local function visit(d)
    for _, user in ipairs(state.users[d] or {}) do
      if not seen[user] then
        seen[user] = true
        local missing = uncoded(state, user)
        local coded = #vim.tbl_filter(function(kind)
          return not vim.tbl_contains(missing, kind)
        end, kinds) > 0
        if coded then
          table.insert(users, user)
        else
          visit(user)
        end
      end
    end
  end
  visit(def)
  return users
end

-- the relation names in a LINE of a dump, each with its columns
local function names_in(line)
  local out, quoted = {}, {}
  for first, last in line:gmatch "()/%*.-%*/()" do
    for i = first, last - 1 do
      quoted[i] = true
    end
  end
  for first, name, last in line:gmatch "()`([^`]+)`()" do
    out[#out + 1] = { first = first - 1, last = last - 1, name = name }
    for i = first, last - 1 do
      quoted[i] = true
    end
  end
  for first, name, last in line:gmatch "()([%w_#@$][%w_#:.@$/]*)()" do
    if not quoted[first] and (name:find("::", 1, true) or name:find("#", 1, true) or name:find "/%d") then
      out[#out + 1] = { first = first - 1, last = last - 1, name = name }
    end
  end
  return out
end

-- the name of the predicate or class a relation NAME is of, like getFile of
-- `#AST::AstNode.getFile/0#dispred#dec40f60Merge`
local function component(name)
  name = name:gsub("^#+", ""):gsub("<.*>", ""):match "^[^/#]*"
  return name:match "([%w_]+)$"
end

-- words followed by a parenthesis that aren't calls of predicates
local not_calls = set {
  "exists",
  "forall",
  "forex",
  "count",
  "strictcount",
  "sum",
  "strictsum",
  "min",
  "max",
  "avg",
  "concat",
  "strictconcat",
  "rank",
  "any",
  "not",
  "if",
  "unique",
  "pragma",
  "bindingset",
  "language",
}

-- the names of the predicates DEF calls in its own code, not in the
-- definitions inside it
local function calls(state, lines, def)
  local names = {}
  local tokens = tokenize(vim.list_slice(lines, def.srow + 1, def.erow + 1))
  for i, token in ipairs(tokens) do
    local nxt = tokens[i + 1]
    if
      token.id
      and nxt
      and nxt.v == "("
      and token.v ~= def.name
      and not not_calls[token.v]
      and M.def_at(state.defs, def.srow + token.row) == def
    then
      names[token.v] = true
    end
  end
  return names
end

-- the parts of the code of their users a definition without code in a dump
-- went into there, for each view: the relation of the definition, those of
-- the predicates it calls, and for a class the types naming it in the DIL
-- and the columns of the variables of those types in the RA
local function find_regions(state)
  local regions, regioned = {}, {}
  local by_kind = {}
  for _, view in ipairs(state.views) do
    regions[view] = {}
    by_kind[view.kind] = view
  end
  if not state.result then
    return regions, regioned
  end
  local lines = vim.api.nvim_buf_get_lines(state.src, 0, -1, false)
  for _, def in ipairs(state.defs) do
    local kinds = uncoded(state, def)
    if #kinds > 0 and not state.unused[def.name] then
      local into = inlined_into(state, def, kinds)
      local called, keys, vars = calls(state, lines, def), set(def.keys), {}
      local mentions = def.kind == "class"
          and vim.tbl_map(function(key)
            return "/* " .. state.module .. "::" .. key .. " */"
          end, def.keys)
        or {}
      for _, kind in ipairs { "DIL", "RA" } do
        local view = by_kind[kind]
        for _, span in ipairs(view and vim.tbl_contains(kinds, kind) and view.spans or {}) do
          local inside = span.def
            and #vim.tbl_filter(function(user)
                return span.def.srow >= user.srow and span.def.erow <= user.erow
              end, into)
              > 0
          for row = span.first, inside and span.last or -1 do
            local line = view.lines[row + 1]
            local function add(first, last)
              table.insert(regions[view], { row = row, first = first, last = last, def = def })
              regioned[def] = true
            end
            for _, mention in ipairs(mentions) do
              local init = 1
              while true do
                local first, last = line:find(mention, init, true)
                if not first then
                  break
                end
                add(first - 1, last)
                -- the variable of the type, like input of
                -- /* Q::RouteInput */ DataFlowNode#4b85de1 input,
                local var = (line:sub(last + 1):match "^([^,)|]*)" or ""):match "([%w_]+)%s*$"
                if var then
                  vars[var] = true
                end
                init = last + 1
              end
            end
            for _, n in ipairs(names_in(line)) do
              if keys[M.key(n.name, state.module) or ""] or called[component(n.name) or ""] then
                add(n.first, n.last)
              end
            end
            if kind == "RA" then
              local head = line:find ":%-%s*$"
              for var in pairs(vars) do
                for _, pattern in ipairs { "()'" .. var .. "'()", head and "()%f[%w_]" .. var .. "%f[^%w_]()" } do
                  for first, last in line:gmatch(pattern) do
                    add(first - 1, last - 1)
                  end
                end
              end
            end
          end
        end
      end
    end
  end
  return regions, regioned
end

-- the definition of the region of VIEW at ROW and COL, if any
local function region_at(state, view, row, col)
  for _, region in ipairs(state.regions and state.regions[view] or {}) do
    if region.row == row and region.first <= col and col < region.last then
      return region.def
    end
  end
end

-- colors the definitions of the query and their code in the views
local function paint(state)
  vim.api.nvim_buf_clear_namespace(state.src, ns, 0, -1)
  state.regions, state.regioned = find_regions(state)
  local numbers = colors(state)
  for _, def in ipairs(state.defs) do
    local n = numbers[def]
    if n then
      -- inner definitions outshine the ones around them
      mark_lines(state.src, ns, def.srow, def.erow, "CodeqlXray" .. n, 4096 - math.min(def.erow - def.srow, 4000))
    end
  end
  for _, view in ipairs(state.views) do
    vim.api.nvim_buf_clear_namespace(view.buf, ns, 0, -1)
    for _, span in ipairs(view.spans) do
      if span.def and numbers[span.def] then
        mark_lines(view.buf, ns, span.first, span.last, "CodeqlXray" .. numbers[span.def], 100)
      end
    end
    for _, region in ipairs(state.regions[view] or {}) do
      vim.api.nvim_buf_set_extmark(view.buf, ns, region.row, region.first, {
        end_col = region.last,
        hl_group = "CodeqlXray" .. numbers[region.def],
        priority = 200,
        strict = false,
      })
    end
  end
  if not state.result then
    return
  end
  for _, def in ipairs(state.defs) do
    local kinds = uncoded(state, def)
    if #kinds > 0 then
      local why = state.unused[def.name] and "unused" or "inlined"
      local into = why == "inlined"
          and vim.tbl_map(function(user)
            return user.name
          end, inlined_into(state, def, kinds))
        or {}
      if #into > 0 then
        why = why .. " into " .. table.concat(into, ", ")
      end
      vim.api.nvim_buf_set_extmark(state.src, ns, def.srow, 0, {
        virt_text = { { "no " .. table.concat(kinds, " or ") .. ": " .. why, "CodeqlXrayNone" } },
        strict = false,
      })
    end
  end
end

-- TEXT right-aligned in INDENT columns, a space short of what follows if it
-- fits, nil if it doesn't
local function pad(text, indent)
  local width = vim.api.nvim_strwidth(text)
  if width > indent then
    return nil
  end
  local gap = width < indent and 1 or 0
  return string.rep(" ", indent - width - gap) .. text .. string.rep(" ", gap)
end

-- puts TEXT over the indentation of LINE at ROW, or after it when too narrow
local function gutter(buf, row, line, text, group)
  local padded = pad(text, #line:match "^%s*")
  group = group or "CodeqlXrayCost"
  if padded then
    vim.api.nvim_buf_set_extmark(buf, cost_ns, row, 0, {
      virt_text = { { padded, group } },
      virt_text_pos = "overlay",
    })
  else
    vim.api.nvim_buf_set_extmark(buf, cost_ns, row, 0, { virt_text = { { "  " .. text, group } } })
  end
end

-- the highlight of the tuple count N of a step of PIPELINE, telling it blows up
local function count_group(n, pipeline)
  local scale = pipeline.scale
  return scale and n / scale >= performance.threshold() and "CodeqlXrayBlowup" or "CodeqlXrayCost"
end

-- the time, rows and blowup of the relations NAMES in COSTS, nil if none
local function sum_costs(costs, names)
  local found, sum = {}, { millis = 0, rows = 0, computed = false }
  for _, name in ipairs(names) do
    local cost = costs.by[name] or costs.bare[bare(name)]
    if cost and not vim.tbl_contains(found, cost) then
      found[#found + 1] = cost
      sum.millis, sum.rows = sum.millis + cost.millis, sum.rows + cost.rows
      sum.computed, sum.how = sum.computed or cost.computed, sum.how or cost.how
      sum.blowup = math.max(sum.blowup or 0, cost.blowup or 0)
    end
  end
  return #found > 0 and sum or nil, found
end

local function cost_text(sum)
  if sum.computed then
    return string.format("%s · %s rows", milliseconds(sum.millis), count(sum.rows))
  elseif sum.how == "cached" then
    return string.format("cached · %s rows", count(sum.rows))
  end
  return "skipped: an input is empty"
end

local function blowup_text(sum)
  return sum.blowup >= performance.threshold() and " · " .. performance.times(sum.blowup) .. " blowup" or ""
end

-- the cost SUM of relations, with its blowup, beside the cost BEFORE
local function cost_chunks(sum, before)
  local text = { { "⏱ " .. cost_text(sum), "CodeqlXrayCost" } }
  if blowup_text(sum) ~= "" then
    text[#text + 1] = { blowup_text(sum), "CodeqlXrayBlowup" }
  end
  if before then
    text[#text + 1] = { "  was " .. cost_text(before) .. blowup_text(before), "CodeqlXrayWas" }
  end
  return text
end

-- tells at the end of each definition of the query what its relations cost
-- in the last run, and in the run before
local function decorate_source(state)
  vim.api.nvim_buf_clear_namespace(state.src, cost_ns, 0, -1)
  if not state.costs or not state.result then
    return
  end
  local names = {}
  for _, kind in ipairs { "DIL", "RA" } do
    for _, m in ipairs(state.mapped[kind] or {}) do
      names[m.def] = names[m.def] or {}
      vim.list_extend(names[m.def], m.block.names)
    end
  end
  for _, def in ipairs(state.defs) do
    local sum = names[def] and sum_costs(state.costs, names[def])
    if sum then
      local before = state.before and sum_costs(state.before, names[def])
      -- at its end, like at the ends of the blocks in the dumps
      vim.api.nvim_buf_set_extmark(state.src, cost_ns, def.erow, 0, {
        virt_text = cost_chunks(sum, before),
        strict = false,
      })
    end
  end
end

-- tells the time, rows and tuples of the relations of VIEW the last run of
-- the query took, showing the plan it evaluated where it isn't the dumped one
local function decorate(state, view)
  vim.api.nvim_buf_clear_namespace(view.buf, cost_ns, 0, -1)
  view.cost = nil
  local costs = state.costs
  if not costs or not state.result then
    return
  end
  view.cost, view.cost_before, view.blowups, view.hot = 0, state.before and 0 or nil, {}, {}
  -- the row of the dump each evaluated step was matched with
  view.step_rows = {}
  local function chunk(text)
    return { text, "CodeqlXrayCost" }
  end
  for _, span in ipairs(view.spans) do
    local sum, found = sum_costs(costs, span.block.names)
    local before = state.before and sum_costs(state.before, span.block.names)
    span.cost = sum and sum.millis
    if span.def then
      view.cost = view.cost + (sum and sum.millis or 0)
      if before then
        view.cost_before = view.cost_before + before.millis
      end
    end
    if sum then
      -- the return line of an RA block, the closing brace of a DIL one: the
      -- header is too long to see the end of in a column
      vim.api.nvim_buf_set_extmark(view.buf, cost_ns, span.last, 0, { virt_text = cost_chunks(sum, before) })
    end
    if sum and view.kind == "RA" then
      local pipelines = {}
      for _, cost in ipairs(found) do
        vim.list_extend(pipelines, cost.pipelines)
      end
      local pipelines_before = {}
      for _, cost in ipairs(state.before and select(2, sum_costs(state.before, span.block.names)) or {}) do
        vim.list_extend(pipelines_before, cost.pipelines)
      end
      -- the runs of steps up to each return, each told the counts of the
      -- evaluated pipeline of the same shape
      local segments, segment = {}, {}
      for row = span.first, span.last do
        local line = view.lines[row + 1]
        if is_step(line) then
          segment[#segment + 1] = { row = row, skeleton = skeleton(line) }
        elseif vim.trim(line):match "^return" and #segment > 0 then
          segments[#segments + 1], segment = segment, {}
        end
      end
      if #segment > 0 then
        segments[#segments + 1] = segment
      end
      -- the first pipeline of PIPELINES not USED with the steps of SEG
      local function shaped(seg, list, used)
        for _, pipeline in ipairs(list) do
          if not used[pipeline] and #pipeline.steps == #seg then
            local same = true
            for i, s in ipairs(seg) do
              if pipeline.steps[i].skeleton ~= s.skeleton then
                same = false
                break
              end
            end
            if same then
              return pipeline
            end
          end
        end
      end
      local used, used_before = {}, {}
      for _, seg in ipairs(segments) do
        local match = shaped(seg, pipelines, used)
        local was = match and shaped(seg, pipelines_before, used_before)
        if was then
          used_before[was] = true
        end
        if match then
          used[match] = true
          for i, s in ipairs(seg) do
            local evaluated = match.steps[i]
            view.step_rows[evaluated.line] = view.step_rows[evaluated.line] or s.row
            if evaluated.count then
              local group = count_group(evaluated.count, match)
              gutter(view.buf, s.row, view.lines[s.row + 1], count(evaluated.count), group)
              if group == "CodeqlXrayBlowup" then
                view.blowups[#view.blowups + 1] = s.row
              end
              view.hot[#view.hot + 1] = { row = s.row, count = evaluated.count }
              -- the tuples of the same step in the run compared with
              local before = was and was.steps[i].count
              if before and before ~= evaluated.count then
                vim.api.nvim_buf_set_extmark(view.buf, cost_ns, s.row, 0, {
                  virt_text = { { "  was " .. count(before), "CodeqlXrayWas" } },
                })
              end
            end
            -- the same step on other relations
            if evaluated.relations ~= relations(view.lines[s.row + 1]) then
              local indent = #evaluated.line:match "^%s*"
              vim.api.nvim_buf_set_extmark(view.buf, cost_ns, s.row, 0, {
                virt_lines = { { chunk(pad("≠", indent) or "≠ "), { evaluated.line:sub(indent + 1), "Comment" } } },
              })
            end
          end
        end
      end
      -- the pipelines the dump has no steps of the shape of
      local unused = vim.tbl_filter(function(pipeline)
        return not used[pipeline]
      end, pipelines)
      if #unused > 0 then
        local virt = { { chunk "    evaluated with the statistics of the database:" } }
        for _, pipeline in ipairs(unused) do
          if #unused > 1 then
            table.insert(virt, { chunk("    [" .. pipeline.ref .. "]") })
          end
          for _, l in ipairs(pipeline.lines) do
            if l.line ~= "" then
              local indent = #l.line:match "^%s*"
              local text = l.count and count(l.count) or ""
              local group = l.count and count_group(l.count, pipeline) or "CodeqlXrayCost"
              local padded = pad(text, indent)
              if padded then
                table.insert(virt, { { padded, group }, { l.line:sub(indent + 1), "Comment" } })
              else
                table.insert(virt, { { l.line, "Comment" }, { "  " .. text, group } })
              end
              if group == "CodeqlXrayBlowup" and view.blowups[#view.blowups] ~= span.last then
                view.blowups[#view.blowups + 1] = span.last
              end
            end
          end
        end
        vim.api.nvim_buf_set_extmark(view.buf, cost_ns, span.last, 0, { virt_lines = virt })
      end
    end
  end
  table.sort(view.hot, function(a, b)
    return a.count > b.count or a.count == b.count and a.row < b.row
  end)
  for _, fold in ipairs(view.folds or {}) do
    fold.cost = 0
    for _, span in ipairs(view.spans) do
      if span.first >= fold.first and span.last <= fold.last then
        fold.cost = fold.cost + (span.cost or 0)
      end
    end
  end
end

-- draws the code of the definitions of the query in VIEW, then the blocks peeked at
local function draw(state, view)
  local lines, spans = {}, {}
  local dump = state.result and state.result[view.kind] or {}
  local function add(block, def)
    if #lines > 0 then
      lines[#lines + 1] = ""
    end
    local first = #lines
    vim.list_extend(lines, dump, block.first, block.last)
    spans[#spans + 1] = { first = first, last = #lines - 1, def = def, block = block }
  end
  local groups = {}
  if state.error then
    lines = state.error
  else
    -- the code of each definition together, in the order of the query
    local order = {}
    for i, def in ipairs(state.defs) do
      order[def] = i
    end
    local mapped = {}
    for i, m in ipairs(state.mapped[view.kind]) do
      mapped[i] = { m = m, i = i }
    end
    table.sort(mapped, function(a, b)
      local x, y = order[a.m.def] or 0, order[b.m.def] or 0
      return x ~= y and x < y or (x == y and a.i < b.i)
    end)
    for _, entry in ipairs(mapped) do
      local m = entry.m
      local group = groups[#groups]
      if not group or group.def ~= m.def then
        group = { def = m.def, first = #lines + (#lines > 0 and 1 or 0), count = 0 }
        groups[#groups + 1] = group
      end
      add(m.block, m.def)
      group.last = #lines - 1
      group.count = group.count + 1
      if m.block.diff then
        group[m.block.diff] = (group[m.block.diff] or 0) + 1
      end
    end
    for _, block in ipairs(state.peeks[view.kind]) do
      add(block)
    end
    if state.result and #lines == 0 then
      lines = { "-- no " .. view.kind .. " comes from " .. state.module .. ".ql" }
    end
  end
  view.spans = spans
  view.lines = lines
  view.comments = nil
  view.current = nil
  vim.api.nvim_buf_clear_namespace(view.buf, peer_ns, 0, -1)
  local win = window(view.buf)
  local open = {}
  if win then
    for _, fold in ipairs(view.folds or {}) do
      if vim.api.nvim_win_call(win, function()
        return vim.fn.foldclosed(fold.first + 1)
      end) == -1 then
        open[fold.def.name] = true
      end
    end
  end
  vim.bo[view.buf].modifiable = true
  vim.api.nvim_buf_set_lines(view.buf, 0, -1, false, lines)
  vim.bo[view.buf].modifiable = false
  vim.bo[view.buf].modified = false
  vim.api.nvim_buf_clear_namespace(view.buf, diff_ns, 0, -1)
  for _, span in ipairs(spans) do
    local diff = span.block and span.block.diff
    if diff then
      local group = diff == "new" and "CodeqlXrayNew" or "CodeqlXrayChanged"
      vim.api.nvim_buf_set_extmark(view.buf, diff_ns, span.first, 0, {
        sign_text = diff == "new" and "+" or "~",
        sign_hl_group = group,
        virt_text = { { diff, group } },
      })
    end
  end
  -- the many relations of a module the query instantiates fold into one line
  view.folds = vim.tbl_filter(function(group)
    return group.def.kind == "instance"
  end, groups)
  if win then
    vim.api.nvim_win_call(win, function()
      vim.wo[0][0].foldmethod = "manual"
      vim.wo[0][0].foldtext = "v:lua.require'codeql.xray'.foldtext()"
      vim.wo[0][0].foldenable = true
      vim.wo[0][0].signcolumn = "yes:2"
      vim.cmd "normal! zE"
      for _, fold in ipairs(view.folds) do
        vim.cmd(string.format("%d,%dfold", fold.first + 1, fold.last + 1))
        if open[fold.def.name] then
          vim.cmd(string.format("%dfoldopen", fold.first + 1))
        end
      end
    end)
  end
  decorate(state, view)
  set_winbar(state, view)
end

-- the line of a closed fold of the relations of an instantiated module
function M.foldtext()
  local buf, first = vim.api.nvim_get_current_buf(), vim.v.foldstart - 1
  for _, state in pairs(xrays) do
    local view = view_of(state, buf)
    for _, fold in ipairs(view and view.folds or {}) do
      if fold.first == first then
        local n = colors(state)[fold.def]
        local group = state.active == fold.def and "CodeqlXrayActive" or n and "CodeqlXray" .. n or "Folded"
        local chunks = { { string.format("▸ %s  ·  %d blocks", fold.def.name, fold.count), group } }
        for _, diff in ipairs { "changed", "new" } do
          if fold[diff] then
            table.insert(chunks, { "  ·  ", group })
            table.insert(
              chunks,
              { fold[diff] .. " " .. diff, diff == "new" and "CodeqlXrayNew" or "CodeqlXrayChanged" }
            )
          end
        end
        if fold.cost then
          table.insert(chunks, { "  ·  ", group })
          table.insert(chunks, { "⏱ " .. milliseconds(fold.cost), "CodeqlXrayCost" })
        end
        table.insert(chunks, { string.format("  ·  %s  ·  zo opens", fold.def.expr), group })
        return chunks
      end
    end
  end
  return vim.fn.foldtext()
end

local function render(state)
  for _, view in ipairs(state.views) do
    draw(state, view)
  end
  paint(state)
  decorate_source(state)
  activate(state, state.active, "source")
end

-- maps the blocks of both dumps to the current definitions of the query
local function remap(state)
  local lines = vim.api.nvim_buf_get_lines(state.src, 0, -1, false)
  state.defs = M.outline(lines)
  state.users = M.users(lines, state.defs)
  state.coded = { DIL = {}, RA = {} }
  -- an edit seldom changes what the blocks map to, the keys of the definitions
  local signature = table.concat(
    vim.tbl_map(function(def)
      return def.kind .. " " .. table.concat(def.keys, " ") .. " " .. (def.shape or "")
    end, state.defs),
    "\n"
  )
  local cache = state.map_cache
  local same = cache and cache.blocks == state.blocks and cache.signature == signature
  local index = {}
  for i, def in ipairs(same and cache.defs or {}) do
    index[def] = i
  end
  for _, kind in ipairs { "DIL", "RA" } do
    if same then
      state.mapped[kind] = vim.tbl_map(function(m)
        return { block = m.block, def = state.defs[index[m.def]] }
      end, state.mapped[kind])
    else
      state.mapped[kind] = state.blocks[kind] and M.map(state.blocks[kind], state.module, state.defs) or {}
    end
    for _, m in ipairs(state.mapped[kind]) do
      state.coded[kind][m.def] = true
    end
  end
  state.map_cache = { blocks = state.blocks, signature = signature, defs = state.defs }
  -- the active definition is the one at the same place
  if state.active then
    state.active = M.def_at(state.defs, state.active.srow)
  end
end

-- shows the decoded RESULT of `codeql query compile` with the dumps of the query
-- the code of BLOCK of LINES without the hashes, which change with any edit
local function body(lines, block)
  local text = table.concat(lines, "\n", block.first, block.last)
  return (text:gsub("#%x+%f[^%w_]", ""))
end

local function identity(block)
  local names = vim.tbl_map(bare, block.names)
  table.sort(names)
  return table.concat(names, " ")
end

-- marks the BLOCKS of LINES new or changed since the OLD_BLOCKS of OLD_LINES,
-- telling the relation, by its name without hashes, and returns how many
-- of the old ones are gone
function M.diff(old_lines, old_blocks, lines, blocks)
  local old, seen = {}, {}
  for _, block in ipairs(old_blocks) do
    local id = identity(block)
    old[id] = old[id] or {}
    old[id][body(old_lines, block)] = true
  end
  for _, block in ipairs(blocks) do
    local id = identity(block)
    seen[id] = true
    block.diff = not old[id] and "new" or not old[id][body(lines, block)] and "changed" or nil
  end
  local gone = 0
  for _, block in ipairs(old_blocks) do
    if not seen[identity(block)] then
      gone = gone + 1
    end
  end
  return gone
end

local function mapped_blocks(state, kind)
  return vim.tbl_map(function(m)
    return m.block
  end, state.mapped[kind])
end

function M.show(state, result)
  state.result, state.error = nil, nil
  state.blocks = {}
  state.unused = {}
  state.index = {}
  state.peeks = { DIL = {}, RA = {} }
  if not result or not result.success then
    local lines = { "-- " .. state.module .. ".ql doesn't compile" }
    for _, message in ipairs(result and result.messages or {}) do
      local p = message.position or {}
      table.insert(
        lines,
        string.format(
          "%s:%s:%s: %s",
          (message.severity or ""):lower(),
          p.line or "?",
          p.column or "?",
          message.message or ""
        )
      )
    end
    state.error = lines
  else
    state.result = { DIL = result.DIL or {}, RA = result.RA or {} }
    -- the compiler warns about what it drops for being unused
    for _, message in ipairs(result.messages or {}) do
      local name = (message.message or ""):match "^unused %a+ '([^']+)'"
      if name then
        state.unused[name] = true
      end
    end
    for _, kind in ipairs { "DIL", "RA" } do
      state.blocks[kind] = M.blocks(state.result[kind], kind)
    end
  end
  remap(state)
  -- what changed since the last time the query compiled
  if state.result then
    local last = state.last
    state.gone = {}
    for _, kind in ipairs { "DIL", "RA" } do
      local blocks = mapped_blocks(state, kind)
      if last then
        state.gone[kind] = M.diff(last.result[kind], last.blocks[kind], state.result[kind], blocks)
      end
    end
    state.last = {
      result = state.result,
      blocks = { DIL = mapped_blocks(state, "DIL"), RA = mapped_blocks(state, "RA") },
    }
  end
  render(state)
end

local function compile(state)
  if state.job then
    state.job:kill(15)
  end
  local cmd = { "codeql", "query", "compile", "--dump-dil", "--dump-ra", "--format=json", "--threads=0" }
  local packs = util.get_additional_packs()
  if packs then
    table.insert(cmd, "--additional-packs=" .. packs)
  end
  table.insert(cmd, "--")
  table.insert(cmd, state.path)
  state.compiling = vim.uv.hrtime()
  for _, view in ipairs(state.views) do
    set_winbar(state, view)
  end
  local job
  job = vim.system(cmd, { text = true }, function(res)
    vim.schedule(function()
      if state.job ~= job or not xrays[state.src] then
        return
      end
      state.job = nil
      state.elapsed = (vim.uv.hrtime() - state.compiling) / 1e9
      state.compiling = nil
      local ok, decoded = pcall(vim.json.decode, res.stdout or "", { luanil = { object = true, array = true } })
      local result = ok and type(decoded) == "table" and decoded[1] or nil
      if not result then
        result = { success = false, messages = { { severity = "ERROR", message = vim.trim(res.stderr or "") } } }
      end
      M.show(state, result)
    end)
  end)
  state.job = job
end

-- the name of the relation under the cursor of a view
local function name_at_cursor()
  local line = vim.api.nvim_get_current_line()
  local col = vim.api.nvim_win_get_cursor(0)[2] + 1
  for s, name, e in line:gmatch "()`([^`]+)`()" do
    if s <= col and col < e then
      return name
    end
  end
  local s = col
  while s > 1 and line:sub(s - 1, s - 1):match "[^%s(),`]" do
    s = s - 1
  end
  local name = line:match("^[^%s(),`]+", s)
  return name and not name:match "^#*$" and name or nil
end

-- the block of the dump of KIND defining the relation NAME, or else one of
-- the same bare name when SIMILAR
local function find_block(state, kind, name, similar)
  if not state.index[kind] then
    local index = {}
    for _, block in ipairs(state.blocks[kind]) do
      for _, n in ipairs(block.names) do
        index[n] = index[n] or block
        index["bare:" .. bare(n)] = index["bare:" .. bare(n)] or block
      end
    end
    state.index[kind] = index
  end
  local index = state.index[kind]
  return index[name]
    or index[(name:gsub("#prev_delta$", ""):gsub("#prev$", ""))]
    or similar and index["bare:" .. bare(name)]
    or nil
end

local function span_at(view, row)
  for _, span in ipairs(view.spans) do
    if span.first <= row and row <= span.last then
      return span
    end
  end
end

-- jumps to the block defining the relation under the cursor, showing the
-- block below the others when it doesn't come from the query
local function peek(state, view)
  local name = name_at_cursor()
  local block = name and state.result and find_block(state, view.kind, name)
  if not block then
    util.message("No " .. view.kind .. " defines " .. (name or "anything here"))
    return
  end
  local function jump()
    for _, span in ipairs(view.spans) do
      if span.block == block then
        vim.cmd "normal! m'"
        vim.api.nvim_win_set_cursor(0, { span.first + 1, 0 })
        vim.cmd "normal! zv"
        return true
      end
    end
  end
  if not jump() then
    table.insert(state.peeks[view.kind], block)
    render(state)
    jump()
  end
end

local function goto_source(state, view)
  local span = span_at(view, vim.api.nvim_win_get_cursor(0)[1] - 1)
  local win = window(state.src)
  if span and span.def and win then
    vim.api.nvim_set_current_win(win)
    vim.cmd "normal! m'"
    vim.api.nvim_win_set_cursor(win, { span.def.srow + 1, 0 })
  end
end

-- goes to the next or previous step blowing up in the last run
-- goes to the step making the most tuples after the one at the cursor in
-- DIRECTION, by their number
local function jump_hot(view, direction)
  local hot = view.hot or {}
  if #hot == 0 then
    util.message "No counts of the steps: p runs the query"
    return
  end
  local row = vim.api.nvim_win_get_cursor(0)[1] - 1
  local at
  for i, step in ipairs(hot) do
    if step.row == row then
      at = i
    end
  end
  local i = at and at + direction or (direction > 0 and 1 or #hot)
  if i < 1 or i > #hot then
    util.message(direction > 0 and "No step makes fewer tuples" or "No step makes more tuples")
    return
  end
  vim.cmd "normal! m'"
  vim.api.nvim_win_set_cursor(0, { hot[i].row + 1, 0 })
  vim.cmd "normal! zv"
  util.message(string.format("Step %d of %d by tuples: %s", i, #hot, count(hot[i].count)))
end

local function jump_blowup(view, direction)
  local row = vim.api.nvim_win_get_cursor(0)[1] - 1
  local rows = view.blowups or {}
  local target
  for i = direction > 0 and 1 or #rows, direction > 0 and #rows or 1, direction do
    if (rows[i] - row) * direction > 0 then
      target = rows[i]
      break
    end
  end
  if not target then
    util.message(#rows == 0 and "No step blows up" or "No more steps blow up")
    return
  end
  vim.cmd "normal! m'"
  vim.api.nvim_win_set_cursor(0, { target + 1, 0 })
  vim.cmd "normal! zv"
end

-- goes to the next or previous block, a closed fold counting as one
-- goes to the next block new or changed since the last compile, opening its fold
local function jump_changed(view, direction)
  local row = vim.api.nvim_win_get_cursor(0)[1] - 1
  local target
  for _, span in ipairs(view.spans) do
    if span.block and span.block.diff then
      if direction > 0 and span.first > row and not target then
        target = span.first
      elseif direction < 0 and span.first < row then
        target = span.first
      end
    end
  end
  if target then
    vim.api.nvim_win_set_cursor(0, { target + 1, 0 })
    vim.cmd "normal! zv"
  end
end

local function jump_block(view, direction)
  local function shown(row)
    local fold = vim.fn.foldclosed(row + 1)
    return fold == -1 and row or fold - 1
  end
  local row = shown(vim.api.nvim_win_get_cursor(0)[1] - 1)
  local target
  for _, span in ipairs(view.spans) do
    local first = shown(span.first)
    if direction > 0 and first > row and not target then
      target = first
    elseif direction < 0 and first < row then
      target = first
    end
  end
  if target then
    vim.api.nvim_win_set_cursor(0, { target + 1, 0 })
  end
end

-- the span of SPANS with the code of the definition of the span HERE,
-- preferring the one of the same relation, then of the same bare relation
local function counterpart(spans, here, strict)
  local first, similar
  local bares = vim.tbl_map(bare, here.block.names)
  for _, span in ipairs(spans) do
    if span.def == here.def then
      for _, name in ipairs(span.block.names) do
        if vim.tbl_contains(here.block.names, name) then
          return span
        end
        if not similar and vim.tbl_contains(bares, bare(name)) then
          similar = span
        end
      end
      first = first or span
    end
  end
  return similar or not strict and first or nil
end

-- marks the block of the relation at the cursor in VIEW, and the block of
-- the same relation in the other views, showing it
local function follow(state, view, span)
  for _, v in ipairs(state.views) do
    vim.api.nvim_buf_clear_namespace(v.buf, peer_ns, 0, -1)
  end
  if not span then
    return
  end
  local function mark(v, target)
    for row = target.first, target.last do
      vim.api.nvim_buf_set_extmark(v.buf, peer_ns, row, 0, {
        sign_text = "▌",
        sign_hl_group = "CodeqlXrayPeer",
        priority = 100,
        strict = false,
      })
    end
  end
  mark(view, span)
  for _, v in ipairs(state.views) do
    local target = v ~= view and counterpart(v.spans, span, true)
    local win = target and window(v.buf)
    if target then
      mark(v, target)
    end
    if win then
      vim.api.nvim_win_call(win, function()
        if vim.fn.foldclosed(target.first + 1) ~= -1 then
          vim.api.nvim_win_set_cursor(win, { target.first + 1, 0 })
          vim.cmd "normal! zv"
        end
      end)
      reveal(win, target.first)
    end
  end
end

-- goes to the view of the other dump at the code of the same definition,
-- or shows the other dump in VIEW when it's the only one
local function other(state, view)
  local kind = other_kind(view.kind)
  for _, v in ipairs(state.views) do
    local win = v.kind == kind and window(v.buf)
    if win then
      local here = span_at(view, vim.api.nvim_win_get_cursor(0)[1] - 1)
      local target
      if here and here.def then
        target = counterpart(v.spans, here)
      elseif here and state.result then
        -- a block of the libraries peeked at, peeked at in the other dump too
        local block
        for _, similar in ipairs { false, true } do
          for _, name in ipairs(here.block.names) do
            block = block or find_block(state, kind, name, similar)
          end
        end
        local function shown()
          for _, span in ipairs(v.spans) do
            if span.block == block then
              return span
            end
          end
        end
        if block and not shown() then
          table.insert(state.peeks[kind], block)
          render(state)
        end
        target = block and shown()
      end
      for _, span in ipairs(v.spans) do
        if not target and state.active and span.def == state.active then
          target = span
        end
      end
      vim.api.nvim_set_current_win(win)
      if target then
        vim.api.nvim_win_set_cursor(win, { target.first + 1, 0 })
        vim.cmd "normal! zv"
      end
      return
    end
  end
  view.kind = kind
  render(state)
end

local function set_keymaps(state, view)
  local function map(lhs, fn, desc)
    vim.keymap.set("n", lhs, function()
      fn(state, view)
    end, { buffer = view.buf, nowait = true, desc = desc })
  end
  map("<Tab>", other, "go to the other dump, DIL or RA")
  map("gd", peek, "go to the block defining the relation under the cursor")
  map("<CR>", goto_source, "go to the definition of the block")
  map("]]", function(_, v)
    jump_block(v, 1)
  end, "next block")
  map("]c", function(_, v)
    jump_changed(v, 1)
  end, "next block changed since the last compile")
  map("[c", function(_, v)
    jump_changed(v, -1)
  end, "previous block changed since the last compile")
  map("[[", function(_, v)
    jump_block(v, -1)
  end, "previous block")
  map("]x", function(_, v)
    jump_blowup(v, 1)
  end, "next step making many times as many tuples as its relation reads or makes")
  map("[x", function(_, v)
    jump_blowup(v, -1)
  end, "previous step blowing up")
  map("H", function()
    performance.hotspots()
  end, "show the relations of the last run by their blowup, beside the run before")
  map("r", compile, "recompile the query")
  map("p", function(s)
    vim.api.nvim_buf_call(s.src, function()
      require("codeql").run_query()
    end)
  end, "run the query, telling where its time goes")
  map("P", function(s)
    vim.api.nvim_buf_call(s.src, function()
      require("codeql").run_query_cold()
    end)
  end, "run the query with an empty cache, for times to compare with another cold run")
  map("B", function(s)
    local last = performance.last(s.path)
    if last then
      performance.pin(last)
    else
      util.message "No run of the query to pin yet: p runs it"
    end
  end, "pin the last run as the baseline the later runs compare with, or unpin it")
  map("]h", function(_, v)
    jump_hot(v, 1)
  end, "next step by the tuples it makes, the most first")
  map("[h", function(_, v)
    jump_hot(v, -1)
  end, "previous step by the tuples it makes")
  map("q", function(s)
    M.close(s.src)
  end, "close the x-ray")
end

local function set_syntax(bufnr)
  vim.api.nvim_buf_call(bufnr, function()
    vim.cmd [[
      syntax clear
      syntax keyword CodeqlXrayKeyword EVALUATE NONRECURSIVE RECURSIVE RELATION LAYER JOIN WITH ON FIRST OUTPUT SCAN AND NOT REWRITE TEST KEEPING SENTINEL return rec SYNTHETIC UNION EMPTY PROJECT STREAM DEDUP AGGREGATE INVOKE HIGHER-ORDER RELATION
      syntax keyword CodeqlXrayKeyword exists and or not forall forex if then else none any result this
      syntax match CodeqlXrayName /`[^`]\+`/
      syntax match CodeqlXrayComment "/\*.\{-}\*/"
      syntax match CodeqlXrayComment "\[\[\[.*\]\]\]"
      syntax match CodeqlXrayNumber /{\d\+}/
      syntax region CodeqlXrayString start=/"/ skip=/\\"/ end=/"/ oneline
      highlight default link CodeqlXrayKeyword Keyword
      highlight default link CodeqlXrayName Identifier
      highlight default link CodeqlXrayComment Comment
      highlight default link CodeqlXrayNumber Number
      highlight default link CodeqlXrayString String
    ]]
  end)
end

local function teardown(src)
  local state = xrays[src]
  if not state then
    return
  end
  xrays[src] = nil
  if state.job then
    state.job:kill(15)
  end
  pcall(vim.api.nvim_del_augroup_by_id, state.group)
  if vim.api.nvim_buf_is_valid(src) then
    vim.api.nvim_buf_clear_namespace(src, ns, 0, -1)
    vim.api.nvim_buf_clear_namespace(src, active_ns, 0, -1)
  end
end

function M.close(src)
  local state = xrays[src or vim.api.nvim_get_current_buf()]
  if not state then
    return
  end
  local views = state.views
  teardown(state.src)
  for _, view in ipairs(views) do
    if vim.api.nvim_buf_is_valid(view.buf) then
      vim.api.nvim_buf_delete(view.buf, { force = true })
    end
  end
end

-- a new view of the dump of KIND, in a buffer named NAME
local function add_view(state, kind, name)
  local view = { kind = kind, spans = {} }
  view.buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_name(view.buf, name)
  vim.bo[view.buf].bufhidden = "wipe"
  vim.bo[view.buf].modifiable = false
  vim.bo[view.buf].filetype = "codeql_xray"
  set_syntax(view.buf)
  set_keymaps(state, view)
  table.insert(state.views, view)
  vim.api.nvim_create_autocmd("CursorMoved", {
    group = state.group,
    buffer = view.buf,
    callback = function()
      local cursor = vim.api.nvim_win_get_cursor(0)
      local span = span_at(view, cursor[1] - 1)
      local def = region_at(state, view, cursor[1] - 1, cursor[2]) or span and span.def
      if def and def ~= state.active then
        activate(state, def, view)
      end
      if span and vim.fn.foldclosed(span.first + 1) ~= -1 then
        span = nil
      end
      if span ~= view.current then
        view.current = span
        follow(state, view, span)
      end
    end,
  })
  vim.api.nvim_create_autocmd("BufWipeout", {
    group = state.group,
    buffer = view.buf,
    callback = function()
      -- closing one view keeps the others
      state.views = vim.tbl_filter(function(v)
        return v ~= view
      end, state.views)
      if #state.views == 0 then
        teardown(state.src)
      elseif xrays[state.src] then
        vim.schedule(function()
          if xrays[state.src] then
            paint(state)
          end
        end)
      end
    end,
  })
  return view
end

-- the state of a new x-ray of the query in buffer SRC, without compiling
-- it, with a view of each of KINDS, DIL and RA by default
-- shows where the time of a run of the query, a history ENTRY, went
-- beside those of the run of the query before it
local function load_costs(state, entry)
  if entry.query ~= state.path or entry.quick_eval or not entry.log_path then
    return
  end
  local function load(before)
    performance.summary_events(entry, function(events)
      if xrays[state.src] ~= state then
        return
      end
      state.costs = M.costs(events)
      state.costs.entry = entry
      state.before = before
      for _, view in ipairs(state.views) do
        decorate(state, view)
        set_winbar(state, view)
      end
      decorate_source(state)
    end)
  end
  local previous = performance.previous(entry)
  if not previous then
    load(nil)
  elseif state.costs and performance.same_run(state.costs.entry, previous) then
    load(state.costs)
  elseif state.before and performance.same_run(state.before.entry, previous) then
    load(state.before)
  else
    performance.summary_events(previous, function(events)
      local before = M.costs(events)
      before.entry = previous
      load(before)
    end)
  end
end

function M.attach(src, kinds)
  local path = vim.api.nvim_buf_get_name(src)
  local state = {
    src = src,
    path = path,
    module = vim.fn.fnamemodify(path, ":t:r"),
    views = {},
    defs = {},
    peeks = { DIL = {}, RA = {} },
    blocks = {},
    coded = { DIL = {}, RA = {} },
    mapped = { DIL = {}, RA = {} },
    unused = {},
    index = {},
  }
  xrays[src] = state
  state.group = vim.api.nvim_create_augroup("codeql_xray_" .. src, {})
  kinds = kinds or { "DIL", "RA" }
  local name = "codeql-xray://" .. vim.fn.fnamemodify(path, ":t")
  for _, kind in ipairs(kinds) do
    -- the columns are named after their dumps, the single view after the query
    add_view(state, kind, #kinds > 1 and name .. "/" .. kind or name)
  end

  vim.api.nvim_create_autocmd("CursorMoved", {
    group = state.group,
    buffer = src,
    callback = function()
      local def = M.def_at(state.defs, vim.api.nvim_win_get_cursor(0)[1] - 1)
      if def ~= state.active then
        activate(state, def, "source")
      end
    end,
  })
  vim.api.nvim_create_autocmd({ "TextChanged", "InsertLeave" }, {
    group = state.group,
    buffer = src,
    callback = function()
      remap(state)
      render(state)
    end,
  })
  vim.api.nvim_create_autocmd("BufWritePost", {
    group = state.group,
    buffer = src,
    callback = function()
      compile(state)
    end,
  })
  vim.api.nvim_create_autocmd("User", {
    group = state.group,
    pattern = "CodeqlQueryRun",
    callback = function(event)
      load_costs(state, event.data)
    end,
  })
  vim.api.nvim_create_autocmd("User", {
    group = state.group,
    pattern = "CodeqlBaseline",
    callback = function()
      -- the costs compare with another run now
      if state.costs then
        load_costs(state, state.costs.entry)
      end
    end,
  })
  local runs = require("codeql.history").entries()
  for i = #runs, 1, -1 do
    if runs[i].query == path and not runs[i].quick_eval then
      load_costs(state, runs[i])
      break
    end
  end
  vim.api.nvim_create_autocmd("BufWipeout", {
    group = state.group,
    buffer = src,
    callback = function()
      M.close(src)
    end,
  })
  return state
end

function M.get(src)
  return xrays[src or vim.api.nvim_get_current_buf()]
end

function M.all()
  return xrays
end

-- goes to the block of the relation NAME in the RA of an x-ray of QUERY,
-- at the line of its step STEP, an evaluated one, if it has it; false
-- without an RA of the query in a window
function M.reveal(query, name, step)
  for _, state in pairs(xrays) do
    local view
    for _, v in ipairs(state.views) do
      if v.kind == "RA" and window(v.buf) then
        view = v
      end
    end
    if state.path == query and state.result and view then
      local block = find_block(state, "RA", name, true)
      if not block then
        return false
      end
      local function span_of()
        for _, span in ipairs(view.spans) do
          if span.block == block then
            return span
          end
        end
      end
      if not span_of() then
        table.insert(state.peeks.RA, block)
        render(state)
      end
      local span = span_of()
      if not span then
        return false
      end
      -- the step the evaluated one was matched with, the same step, or one of
      -- its shape, naming relations otherwise
      local row = step and view.step_rows and view.step_rows[step]
      if row and (row < span.first or row > span.last) then
        row = nil
      end
      for _, same in ipairs { true, false } do
        for r = span.first, span.last do
          local line = view.lines[r + 1]
          if
            not row
            and step
            and (same and line == step or not same and is_step(line) and skeleton(line) == skeleton(step))
          then
            row = r
          end
        end
      end
      local win = window(view.buf)
      vim.api.nvim_set_current_win(win)
      vim.cmd "normal! m'"
      vim.api.nvim_win_set_cursor(win, { (row or span.first) + 1, 0 })
      vim.cmd "normal! zv"
      return true
    end
  end
  return false
end

-- shows the x-ray of the query in the current buffer beside it, or closes it
function M.toggle()
  local src = vim.api.nvim_get_current_buf()
  for s, state in pairs(xrays) do
    if view_of(state, src) then
      src = s
    end
  end
  if xrays[src] then
    M.close(src)
    return
  end
  local path = vim.api.nvim_buf_get_name(src)
  if not path:match "%.ql$" then
    util.err_message "The x-ray shows what a query compiles to, open a .ql file"
    return
  end
  if vim.bo[src].modified then
    vim.cmd "silent write"
  end
  local opts = require("codeql.config").values.xray or {}
  local first = opts.kind == "RA" and "RA" or "DIL"
  local kinds = opts.layout == "single" and { first } or { first, other_kind(first) }
  local state = M.attach(src, kinds)
  local win = vim.api.nvim_get_current_win()
  for _, view in ipairs(state.views) do
    vim.cmd "rightbelow vsplit"
    vim.api.nvim_win_set_buf(0, view.buf)
    vim.wo[0][0].wrap = false
    vim.wo[0][0].list = false
    vim.wo[0][0].spell = false
  end
  if #state.views > 1 then
    -- the query and its views side by side, as wide as each other
    local width = math.floor(vim.o.columns / (#state.views + 1))
    vim.api.nvim_win_set_width(win, width)
    for _, view in ipairs(state.views) do
      vim.api.nvim_win_set_width(window(view.buf), width)
    end
  end
  vim.api.nvim_set_current_win(win)
  remap(state)
  render(state)
  compile(state)
end

return M
