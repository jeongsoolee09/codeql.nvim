local util = require "codeql.util"
local queryserver = require "codeql.queryserver"
local config = require "codeql.config"
local Path = require "plenary.path"
local vim = vim

local M = {}

function M.list_databases()
  local pok, pickers = pcall(require, "telescope.pickers")
  local fok, finders = pcall(require, "telescope.finders")
  local cok, conf = pcall(require, "telescope.config")
  local aok, actions = pcall(require, "telescope.actions")
  local sok, action_state = pcall(require, "telescope.actions.state")
  local uok, utils = pcall(require, "telescope.utils")
  if not (pok and fok and cok and aok and sok) then
    util.err_message "Telescope is not installed"
    return
  end
  local cmd = config.values.find_databases_cmd
  if not cmd then
    util.err_message "No find_databases_cmd set in config"
    return
  end
  if not type(cmd) == "table" then
    util.err_message "find_databases_cmd should be a list of strings"
    return
  end
  local opts = config.values.telescope_opts
  local entry_maker = config.values.database_list_entry_maker
  local previewer = config.values.database_list_previewer

  local results = utils.get_os_command_output(cmd)
  pickers
    .new(opts, {
      prompt_title = "CodeQL Databases",
      finder = finders.new_table {
        results = results,
        entry_maker = entry_maker,
      },
      previewer = previewer(opts),
      sorter = conf.values.generic_sorter(opts),
      attach_mappings = function(prompt_bufnr)
        actions.select_default:replace(function()
          actions.close(prompt_bufnr)
          local selection = action_state.get_selected_entry()
          M.set_database(selection.value)
        end)
        return true
      end,
    })
    :find()
end

function M.set_database(dbpath, cb)
  local conf = config.values
  conf.ram_opts = util.resolve_ram()
  dbpath = vim.fn.fnamemodify(vim.trim(dbpath), ":p")
  local database
  if not dbpath then
    util.err_message("Incorrect database: " .. dbpath)
  elseif Path:new(dbpath):is_file() and vim.endswith(dbpath, ".zip") then
    -- extract the zip file
    local db_dir = string.format("%s/codeql_dbs/%s", vim.fn.stdpath "data", vim.fn.fnamemodify(dbpath, ":t:r"))
    -- make sure db_dir exists
    vim.fn.mkdir(vim.fn.fnamemodify(db_dir, ":h"), "p", 0777)
    -- extract the zip file
    vim.fn.system(string.format("unzip -q %s -d %s", dbpath, db_dir))
    local db_name = vim.trim(vim.fn.system(string.format('unzip -Z1 %s | head -n 1 | cut -d "/" -f 1', dbpath)))
    database = string.format("%s/%s/", db_dir, db_name)
  elseif util.is_dir(dbpath) then
    database = dbpath
    if not vim.endswith(database, "/") then
      database = database .. "/"
    end
  else
    util.err_message("Incorrect database: " .. dbpath)
  end
  if database then
    util.debug("Database set to " .. database)
    local metadata = util.database_info(database)
    if not metadata then
      util.err_message("Could not load the database " .. vim.inspect(database))
      return
    end
    metadata.path = database
    require("codeql.dbhistory").add(database, metadata.languages and metadata.languages[1])

    if not util.is_blank(config.database) then
      queryserver.unregister_database(function()
        queryserver.register_database(metadata, cb)
      end)
    else
      queryserver.register_database(metadata, cb)
    end
  end
end

function M.unset_database(dbpath)
  if not util.is_blank(config.database) then
    queryserver.unregister_database(function() end)
  end
end

local function is_predicate_node(node)
  return node:type() == "charpred" or node:type() == "memberPredicate" or node:type() == "classlessPredicate"
end

local function is_predicate_identifier_node(parent, node)
  if parent then
    return (parent:type() == "charpred" and node:type() == "className")
      or (parent:type() == "classlessPredicate" and node:type() == "predicateName")
      or (parent:type() == "memberPredicate" and node:type() == "predicateName")
  end
end

---@return TSNode?, TSNode?
function M.get_node_at_cursor()
  local winnr = vim.api.nvim_get_current_win()
  local bufnr = vim.api.nvim_get_current_buf()
  local cursor = vim.api.nvim_win_get_cursor(winnr)
  local cursor_range = { cursor[1] - 1, cursor[2] }
  local ok, root_lang_tree = pcall(vim.treesitter.get_parser, bufnr, vim.treesitter.language.get_lang(vim.bo.filetype))
  if not ok then
    return
  end
  local root = root_lang_tree:trees()[1]:root()
  return root:named_descendant_for_range(cursor_range[1], cursor_range[2], cursor_range[1], cursor_range[2]), root
end

function M.get_eval_position()
  local bufnr = vim.api.nvim_get_current_buf()
  if vim.treesitter.highlighter.active[bufnr] == nil then
    util.err_message "No treesitter parser"
    return
  end
  local node, root = M.get_node_at_cursor()
  local orig_node = node
  if not node then
    util.err_message "Error getting node at cursor. Make sure treesitter CodeQL parser is installed"
    return
  end
  local parent = node:parent()
  -- ascend the AST until we get to a predicate node
  while parent and parent ~= root and not is_predicate_node(node) and not is_predicate_identifier_node(parent, node) do
    node = parent
    parent = node:parent()
  end
  if parent == root then
    -- We got to the root node, evaluate the whole query
    return
  elseif is_predicate_identifier_node(parent, node) then
    local srow, scol, erow, ecol = node:range()
    local midname = math.floor((scol + ecol) / 2)
    return { srow + 1, midname, erow + 1, midname }
  elseif is_predicate_node(node) then
    -- descend the predicate node till we find the name node
    for child in node:iter_children() do
      if is_predicate_identifier_node(node, child) then
        --util.message(string.format("Evaluating '%s' predicate", vim.treesitter.get_node_text(child, bufnr)[1]))
        local srow, scol, erow, ecol = child:range()
        local midname = math.floor((scol + ecol) / 2)
        return { srow + 1, midname, erow + 1, midname }
      end
    end
    vim.notify("No predicate identifier node found", 2)
    return
  else
    vim.notify("No predicate node found " .. vim.inspect(orig_node:type()), 2)
  end
end

-- quick evaluates the selection or the predicate at the cursor, only counting its results
function M.quick_evaluate_count()
  local mode = vim.fn.mode()
  local position
  if mode == "v" or mode == "V" or mode == "\22" then
    position = util.get_current_position()
  else
    position = M.get_eval_position() or util.get_current_position()
  end
  M.query(true, position, { count_only = true })
end

function M.smart_quick_evaluate()
  local position = M.get_eval_position()
  if position then
    M.query(true, position)
  else
    M.query(false, util.get_current_position())
  end
end

function M.quick_evaluate()
  M.query(true, util.get_current_position())
end

function M.run_query()
  M.query(false, util.get_current_position())
end

function M.query(quick_eval, position, extra)
  -- quick evaluation works in libraries too
  local ext = vim.fn.expand "%:e"
  if ext ~= "ql" and ext ~= "qll" then
    util.err_message "Not a QL buffer"
    return
  end

  local db = config.database
  if not db or not db.path then
    local conf = config.values.database_history
    local last = conf and conf.register_last and require("codeql.dbhistory").last()
    if last then
      util.message("Registering " .. last .. ", the last database of this project")
      local bufnr = vim.api.nvim_get_current_buf()
      M.set_database(last, function()
        if vim.api.nvim_buf_is_valid(bufnr) then
          vim.api.nvim_buf_call(bufnr, function()
            M.query(quick_eval, position, extra)
          end)
        end
      end)
      return
    end
    util.err_message "Missing database. Use `:QL db set` command"
    return
  end

  local dbPath = db.path
  local queryPath = vim.fn.expand "%:p"

  local libPaths = util.resolve_library_path(queryPath)
  if not libPaths then
    vim.notify(string.format("Cannot resolve QL library paths for %s", queryPath), 2)
    return
  end

  local opts = {
    quick_eval = quick_eval,
    bufnr = vim.api.nvim_get_current_buf(),
    query = queryPath,
    dbPath = dbPath,
    startLine = position[1],
    startColumn = position[2],
    endLine = position[3],
    endColumn = position[4],
    metadata = util.query_info(queryPath),
    libraryPath = libPaths.libraryPath,
    dbschemePath = libPaths.dbscheme,
    count_only = extra and extra.count_only,
    cold = extra and extra.cold,
  }

  if opts.cold then
    -- nothing read from the cache, for times to compare with another cold run
    queryserver.clear_cache(dbPath, function(cleared)
      if cleared then
        queryserver.run_query(opts)
      end
    end)
    return
  end
  queryserver.run_query(opts)
end

-- runs the query of the current buffer with an empty cache
function M.run_query_cold()
  M.query(false, util.get_current_position(), { cold = true })
end

-- clears the cache of the evaluation of queries on the current database
function M.clear_database_cache()
  local db = config.database
  if not db or not db.path then
    util.err_message "Missing database. Use `:QL db set` command"
    return
  end
  require("codeql.queryserver").clear_cache(db.path, function() end)
end

-- formats the lines FIRST to LAST of the current buffer, all of them by default
function M.format(first, last)
  local bufnr = vim.api.nvim_get_current_buf()
  first = first or 1
  last = last or vim.api.nvim_buf_line_count(bufnr)
  local lines = vim.api.nvim_buf_get_lines(bufnr, first - 1, last, false)
  local result = vim
    .system({ "codeql", "query", "format", "--no-syntax-errors", "--", "-" }, { stdin = table.concat(lines, "\n") .. "\n" })
    :wait()
  if result.code ~= 0 then
    util.err_message("codeql query format failed: " .. (result.stderr or ""))
    return
  end
  local formatted = vim.split(result.stdout, "\n", { plain = true })
  if formatted[#formatted] == "" then
    table.remove(formatted)
  end
  if not vim.deep_equal(formatted, lines) then
    local view = vim.fn.winsaveview()
    vim.api.nvim_buf_set_lines(bufnr, first - 1, last, false, formatted)
    vim.fn.winrestview(view)
  end
end

-- forgets the cached metadata, definitions and pages of results
function M.clear_cache()
  util.clear_cache()
  require("codeql.results").clear_cache()
  local ok, defs = pcall(require, "codeql.defs")
  if ok and defs.clear_cache then
    defs.clear_cache()
  end
  util.message "Cleared the CodeQL caches"
end

local templated_queries = {
  c = { qlpack = "codeql/cpp-all" },
  cpp = { qlpack = "codeql/cpp-all" },
  java = { qlpack = "codeql/java-all" },
  cs = { qlpack = "codeql/csharp-all" },
  javascript = { qlpack = "codeql/javascript-all" },
  js = { qlpack = "codeql/javascript-all" },
  jsx = { qlpack = "codeql/javascript-all" },
  mjs = { qlpack = "codeql/javascript-all" },
  cjs = { qlpack = "codeql/javascript-all" },
  ts = { qlpack = "codeql/javascript-all" },
  tsx = { qlpack = "codeql/javascript-all" },
  python = { qlpack = "codeql/python-all" },
  py = { qlpack = "codeql/python-all" },
  rb = { qlpack = "codeql/ruby-all", path = "ide-contextual-queries/" },
  ql = { qlpack = "codeql/ql", path = "ide-contextual-queries/" },
  ruby = { qlpack = "codeql/ruby-all", path = "ide-contextual-queries/" },
  go = { qlpack = "codeql/go-all" },
  yaml = { qlpack = "codeql/actions-all", path = "ql/lib/ide-contextual-queries/" },
  yml = { qlpack = "codeql/actions-all", path = "ql/lib/ide-contextual-queries/" },
  swift = { qlpack = "codeql/swift-all", path = "ide-contextual-queries/" },
}

function M.run_print_cfg()
  local bufnr = vim.api.nvim_get_current_buf()
  local bufname = vim.fn.bufname(bufnr)

  -- not a ql:/ buffer
  if not vim.startswith(bufname, "ql:/") then
    util.err_message "Not a ql:/ buffer"
    return
  end

  local fname = vim.split(bufname, "://")[2]
  util.message(string.format("Cooking up CFG for %s, please hold.", vim.fs.basename(fname)))
  M.run_templated_query("printCfg", fname)
end

-- shows the local data flow graph of the function at POSITION, a { line,
-- column } pair, 1-based, of the source archive file FNAME, or else at the
-- cursor of the current ql:/ buffer, with the node at the position selected
function M.run_print_local_flow(fname, position)
  if not fname then
    local bufname = vim.fn.bufname(vim.api.nvim_get_current_buf())
    if not vim.startswith(bufname, "ql:/") then
      util.err_message "Not a ql:/ buffer"
      return
    end
    fname = vim.split(bufname, "://")[2]
    local cursor = vim.api.nvim_win_get_cursor(0)
    position = { cursor[1], cursor[2] + 1 }
  end
  util.message(string.format("Cooking up local flow for %s:%d, please hold.", vim.fs.basename(fname), position[1]))
  return M.run_templated_query("printLocalFlow", fname, nil, { position = position })
end

-- prints the AST of the current ql:/ buffer, or shows it AS_GRAPH, with the
-- innermost node at the cursor selected
function M.run_print_ast(as_graph)
  local bufnr = vim.api.nvim_get_current_buf()
  local bufname = vim.fn.bufname(bufnr)

  -- not a ql:/ buffer
  if not vim.startswith(bufname, "ql:/") then
    util.err_message "Not a ql:/ buffer"
    return
  end

  local cursor = vim.api.nvim_win_get_cursor(0)
  require("codeql.ast")._entries[bufnr].as_graph = as_graph and { cursor[1], cursor[2] + 1 } or nil

  local fname = vim.split(bufname, "://")[2]
  util.message(string.format("Cooking up AST for %s, please hold.", vim.fs.basename(fname)))
  M.run_templated_query("printAst", fname)
end

-- the templated queries that come with codeql.nvim, for library packs that
-- lack them, like printCfg for JavaScript, in a query pack per language
local bundled_queries = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h:h") .. "/queries"

-- returns the packs to run a bundled query depending on the library pack
-- QLPACK with, as a list of directories for --additional-packs: those of the
-- library path of a query pack depending on it, of a loaded query or of the
-- working directory, since the versions it pins are known to work with the
-- CLI, unlike the latest ones in the package cache
local function bundled_query_packs(qlpack)
  local dirs = {}
  for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
    local name = vim.api.nvim_buf_get_name(bufnr)
    if vim.bo[bufnr].buflisted and name:match "%.qll?$" and not name:match "^%a[%w+.-]*:/" then
      table.insert(dirs, vim.fs.dirname(name))
    end
  end
  table.insert(dirs, vim.fn.getcwd())
  local seen = {}
  for _, dir in ipairs(dirs) do
    local pack = vim.fs.root(dir, { "qlpack.yml", "codeql-pack.yml" })
    if pack and not seen[pack] and not vim.startswith(pack, bundled_queries) then
      seen[pack] = true
      local paths = util.resolve_pack_library_path(pack)
      for _, path in ipairs(paths and paths.libraryPath or {}) do
        if path:find("/" .. qlpack .. "/", 1, true) or vim.endswith(path, "/" .. qlpack) then
          return paths.libraryPath
        end
      end
    end
  end
end

-- runs the templated query QUERY_NAME, like printAst, for the source archive
-- file FNAME.  ON_DONE, if any, is called with whether its results were
-- processed.  OPTS may give the selected `position`, a { line, column } pair,
-- 1-based, instead of the cursor's, whose node is then selected in graph
-- results.  Returns whether the query was started.
function M.run_templated_query(query_name, fname, on_done, opts)
  opts = opts or {}
  local bufnr = vim.api.nvim_get_current_buf()
  local dbPath = config.database.path
  local ft = vim.fn.fnamemodify(fname, ":e")
  if not templated_queries[ft] then
    util.err_message(string.format("%s does not support %s file type", query_name, ft))
    return false
  end
  local qlpack = templated_queries[ft].qlpack
  local path_modifier = templated_queries[ft].path or ""
  local qlpacks = util.resolve_qlpacks()
  local path
  if qlpacks and qlpacks[qlpack] then
    path = qlpacks[qlpack][1]
  else
    path = vim.fn.getcwd()
  end
  local position = opts.position
  if not position then
    local cursor = vim.api.nvim_win_get_cursor(0)
    position = { cursor[1], cursor[2] + 1 }
  end
  local queryPath = string.format("%s/%s%s.ql", path, path_modifier, query_name)
  local additional_packs
  -- library packs of the package cache have no lock file to resolve their
  -- dependencies with, so the query is run from the version a query pack
  -- depends on instead, with its packs
  if not util.is_file(path .. "/codeql-pack.lock.yml") then
    local packs = bundled_query_packs(qlpack)
    for _, dir in ipairs(packs or {}) do
      local candidate = string.format("%s/%s%s.ql", dir, path_modifier, query_name)
      if (dir:find("/" .. qlpack .. "/", 1, true) or vim.endswith(dir, "/" .. qlpack)) and util.is_file(candidate) then
        queryPath, additional_packs = candidate, packs
        break
      end
    end
  end
  if not util.is_file(queryPath) then
    local language = qlpack:match "^codeql/(.-)%-all$" or ""
    queryPath = string.format("%s/%s/%s.ql", bundled_queries, language, query_name)
    if not util.is_file(queryPath) then
      util.err_message(
        string.format("%s does not support %s files: %s has no %s query", query_name, ft, qlpack, query_name)
      )
      return false
    end
    local packs = bundled_query_packs(qlpack)
    if not packs and qlpacks and qlpacks[qlpack] then
      packs = { qlpacks[qlpack][1], util.get_additional_packs() or nil }
    end
    if not packs then
      util.err_message(
        string.format("Cannot find %s for the %s query: open a query of a pack depending on it", qlpack, query_name)
      )
      return false
    end
    additional_packs = packs
  end
  local libPaths = additional_packs and {} or util.resolve_library_path(queryPath)
  if not libPaths then
    vim.notify("Cannot resolve QL library paths for: " .. query_name, 2)
    return false
  end
  return require("codeql.queryserver").run_query {
    additional_packs = additional_packs,
    quick_eval = false,
    bufnr = bufnr,
    query = queryPath,
    dbPath = dbPath,
    metadata = util.query_info(queryPath),
    libraryPath = libPaths.libraryPath,
    dbschemePath = libPaths.dbscheme,
    templateValues = {
      selectedSourceFile = "/" .. fname,
      selectedSourceLine = tostring(position[1]),
      selectedSourceColumn = tostring(position[2]),
    },
    position = opts.position,
    on_done = on_done,
  }
end

function M.get_permalink()
  local bufnr = vim.api.nvim_get_current_buf()
  local bufname = vim.api.nvim_buf_get_name(bufnr)
  local line = vim.api.nvim_win_get_cursor(0)[1]
  local uri = string.match(bufname, "ql://(.*)")
  if not uri then
    util.err_message "Cannot copy permalink for this buffer"
    return
  end
  local chunks = vim.split(uri, "/")
  if #chunks < 4 then
    util.err_message "Cannot copy permalink for this buffer"
    return
  end
  local owner = chunks[1]
  local name = chunks[2]
  local revisionId = chunks[3]
  local path = table.concat(chunks, "/", 4, #chunks)
  return string.format("https://github.com/%s/%s/blob/%s/%s#L%d", owner, name, revisionId, path, line)
end

function M.copy_permalink()
  local permalink = M.get_permalink()
  vim.fn.setreg("+", permalink)
end

function M.open_in_browser()
  local permalink = M.get_permalink()
  -- replace github.com with github.dev
  permalink = string.gsub(permalink, "github.com", "github.dev")
  vim.fn.system(string.format("open %s", permalink))
end

function M.deprecated(cmd, replacement)
  if not replacement then
    replacement = ":QL"
  end
  vim.notify("'" .. cmd .. "'command is deprecated. Please use `" .. replacement .. "` instead.")
end

function M.setup(opts)
  if vim.fn.executable "codeql" then
    config.setup(opts or {})

    -- highlight groups
    vim.cmd [[highlight default link CodeqlAstFocus CursorLine]]
    vim.cmd [[highlight default link CodeqlRange Error]]
    vim.cmd [[highlight default link CodeqlPulse IncSearch]]
    require("codeql.diagnostics").setup()

    -- deprecated commands
    vim.cmd [[command! -nargs=1 -complete=file SetDatabase lua require'codeql'.deprecated("SetDatabase");require'codeql'.set_database(<f-args>)]]
    vim.cmd [[command! UnsetDatabase lua require'codeql'.deprecated("UnsetDatabase");require'codeql.queryserver'.unregister_database()]]
    vim.cmd [[command! CancelQuery lua require'codeql'.deprecated("CancelQuery");require'codeql.queryserver'.cancel_query()]]
    vim.cmd [[command! RunQuery lua require'codeql'.deprecated("RunQuery");require'codeql'.run_query()]]
    vim.cmd [[command! QuickEvalPredicate require'codeql'.deprecated("QuickEvalPredicate");lua require'codeql'.smart_quick_evaluate()]]
    vim.cmd [[command! -range QuickEval lua require'codeql'.deprecated("QuickEval");require'codeql'.quick_evaluate()]]
    vim.cmd [[command! StopServer lua require'codeql'.deprecated("StopServer");require'codeql.queryserver'.stop_server()]]
    vim.cmd [[command! History lua require'codeql'.deprecated("History");require'codeql.history'.menu()]]
    vim.cmd [[command! PrintAST lua require'codeql'.deprecated("PrintAST");require'codeql'.run_print_ast()]]
    vim.cmd [[command! -nargs=1 -complete=file LoadSarif lua require'codeql'.deprecated("LoadSarif");require'codeql.loader'.load_sarif_results(<f-args>)]]
    vim.cmd [[command! ArchiveTree lua require'codeql'.deprecated("ArchiveTree");require'codeql.explorer'.draw()]]
    vim.cmd [[command! -nargs=1 LoadMRVAScan lua require'codeql'.deprecated("LoadMRVAScan");require'codeql.mrva.panel'.load(<f-args>)]]
    vim.cmd [[command! CopyPermalink lua require'codeql'.deprecated("CopyPermalink");require'codeql'.copy_permalink()]]
    -- new QL command
    vim.api.nvim_create_user_command("QL", function(copts)
      M.command_range = copts.range > 0 and { copts.line1, copts.line2 } or nil
      require("codeql").command(unpack(copts.fargs))
    end, { complete = require("codeql").command_complete, nargs = "*", range = true })
    -- autocommands
    vim.cmd [[augroup codeql]]
    vim.cmd [[au!]]
    vim.cmd [[au BufEnter * if &ft ==# 'codeql_panel' | execute("lua require'codeql.panel'.apply_mappings()") | endif]]
    vim.cmd [[autocmd FileType ql lua require'codeql.util'.apply_mappings()]]

    if require("codeql.config").values.format_on_save then
      vim.cmd [[autocmd FileType ql autocmd BufWrite <buffer> lua vim.lsp.buf.format()]]
    end
    vim.cmd [[augroup END]]

    -- mappings
    vim.cmd [[nnoremap <Plug>(CodeQLGoToDefinition) <cmd>lua require'codeql.defs'.find_at_cursor('definitions')<CR>]]
    vim.cmd [[nnoremap <Plug>(CodeQLFindReferences) <cmd>lua require'codeql.defs'.find_at_cursor('references')<CR>]]
    vim.cmd [[nnoremap <Plug>(CodeQLNextAlert) <cmd>lua require'codeql.alerts'.next_alert()<CR>]]
    vim.cmd [[nnoremap <Plug>(CodeQLPrevAlert) <cmd>lua require'codeql.alerts'.prev_alert()<CR>]]
    vim.cmd [[nnoremap <Plug>(CodeQLNextAlertLocation) <cmd>lua require'codeql.alerts'.next_location()<CR>]]
    vim.cmd [[nnoremap <Plug>(CodeQLPrevAlertLocation) <cmd>lua require'codeql.alerts'.prev_location()<CR>]]
    vim.cmd [[nnoremap <Plug>(CodeQLGoToLocation) <cmd>lua require'codeql.alerts'.pick_location()<CR>]]
  end
end

local commands = {
  database = {
    set = {
      description = "Set the database to use for CodeQL queries",
      args = {
        {
          name = "database",
          description = "The path to the database to use",
          type = "string",
        },
      },
      handler = function(args)
        M.set_database(args)
      end,
    },
    unset = {
      description = "Unset the database to use for CodeQL queries",
      handler = function()
        M.unset_database()
      end,
    },
    ["clear-cache"] = {
      description = "Clear the evaluation cache of the database, so the next run computes everything",
      handler = function()
        M.clear_database_cache()
      end,
    },
    browse = {
      description = "Browse the CodeQL database",
      handler = function()
        require("codeql.explorer").draw()
      end,
    },
    grep = {
      description = "Grep the CodeQL database",
      handler = function()
        require("codeql.grepper").grep_source()
      end,
    },
    list = {
      description = "List the CodeQL databases known to CodeQL.nvim",
      handler = function()
        M.list_databases()
      end,
    },
    history = {
      description = "Pick a database used before, this project's first",
      handler = function()
        require("codeql.dbhistory").pick()
      end,
    },
    forget = {
      description = "Remove a database from the database history",
      handler = function()
        require("codeql.dbhistory").remove()
      end,
    },
    ["copy-path"] = {
      description = "Copy the path of the current database",
      handler = function()
        require("codeql.dbhistory").copy_path()
      end,
    },
    open = {
      description = "Open the directory of the current database",
      handler = function()
        require("codeql.dbhistory").open()
      end,
    },
    unlock = {
      description = "Delete the lock files left in a database by a crashed query server",
      handler = function(path)
        require("codeql.dbhistory").delete_lock(path)
      end,
    },
  },
  query = {
    run = {
      description = "Run the current query",
      handler = function()
        M.run_query()
      end,
    },
    ["run-cold"] = {
      description = "Run the current query with an empty evaluation cache, for times to compare",
      handler = function()
        M.run_query_cold()
      end,
    },
    cancel = {
      description = "Cancel the current query",
      handler = function()
        require("codeql.queryserver").cancel_query()
      end,
    },
    eval = {
      description = "Evaluate the current predicate or statements",
      handler = function()
        M.smart_quick_evaluate()
      end,
    },
    count = {
      description = "Count the results of the current predicate or selection",
      handler = function()
        M.quick_evaluate_count()
      end,
    },
    xray = {
      description = "Show the DIL and RA the query compiles to beside it, or close them",
      handler = function()
        require("codeql.xray").toggle()
      end,
    },
    format = {
      description = "Format the query, or the lines of the range",
      handler = function()
        local range = M.command_range
        if range then
          M.format(range[1], range[2])
        else
          M.format()
        end
      end,
    },
  },
  server = {
    stop = {
      description = "Stop the CodeQL query server",
      handler = function()
        require("codeql.queryserver").stop_server()
      end,
    },
    ["clear-cache"] = {
      description = "Forget the cached metadata and pages of results",
      handler = function()
        M.clear_cache()
      end,
    },
  },
  history = {
    list = {
      description = "View the CodeQL query history",
      handler = function()
        require("codeql.history").menu()
      end,
    },
    compare = {
      description = "Compare the results of two query runs",
      handler = function()
        require("codeql.history").compare()
      end,
    },
    performance = {
      description = "Show where the time of a query run went",
      handler = function()
        require("codeql.performance").summary()
      end,
    },
    hotspots = {
      description = "Show the relations of the last run of the query by how their tuples blow up, beside the run before",
      handler = function()
        require("codeql.performance").hotspots()
      end,
    },
    ["performance-compare"] = {
      description = "Compare where the time of two query runs went",
      handler = function()
        require("codeql.performance").compare()
      end,
    },
  },
  results = {
    next = {
      description = "Show the next page of results",
      handler = function()
        require("codeql.results").next_page()
      end,
    },
    prev = {
      description = "Show the previous page of results",
      handler = function()
        require("codeql.results").prev_page()
      end,
    },
    first = {
      description = "Show the first page of results",
      handler = function()
        require("codeql.results").first_page()
      end,
    },
    last = {
      description = "Show the last page of results",
      handler = function()
        require("codeql.results").last_page()
      end,
    },
    page = {
      description = "Show a page of results",
      handler = function(page)
        require("codeql.results").goto_page(page)
      end,
    },
    sort = {
      description = "Sort the results by columns, like `name, count desc`",
      handler = function(...)
        local spec = table.concat({ ... }, " ")
        require("codeql.results").sort(spec ~= "" and spec or nil)
      end,
    },
    filter = {
      description = "Filter the results by a condition, like `count >= 10` or `name ~ ^get`",
      handler = function(...)
        local spec = table.concat({ ... }, " ")
        require("codeql.results").filter(spec ~= "" and spec or nil)
      end,
    },
    unfilter = {
      description = "Remove a condition of the results filter, or `all` of them",
      handler = function(index)
        require("codeql.results").unfilter(index)
      end,
    },
    columns = {
      description = "Choose the columns of the results to show, like `name, count`",
      handler = function(...)
        local spec = table.concat({ ... }, " ")
        require("codeql.results").columns(spec ~= "" and spec or nil)
      end,
    },
    reset = {
      description = "Reset the sort, filter and columns of the results",
      handler = function()
        require("codeql.results").reset()
      end,
    },
    set = {
      description = "Choose the result set to show",
      handler = function(name)
        require("codeql.results").choose_result_set(name)
      end,
    },
    diagnostics = {
      description = "Toggle diagnostics for the results",
      handler = function()
        require("codeql.diagnostics").toggle()
      end,
    },
    locations = {
      description = "Go to one of the locations of the current page",
      handler = function()
        require("codeql.alerts").pick_location()
      end,
    },
    ["path-graph"] = {
      description = "Show the paths of the path-problem result at the cursor as a graph",
      handler = function()
        require("codeql.panel").path_graph()
      end,
    },
  },
  flow = {
    explore = {
      description = "Explore how far flow gets from a source and to a sink, `[MODULE] [LIMIT]`",
      handler = function(...)
        require("codeql.flow").explore(...)
      end,
    },
    pick = {
      description = "Pick another source and sink of the last flow exploration",
      handler = function()
        require("codeql.flow").pick()
      end,
    },
  },
  alert = {
    next = {
      description = "Go to the next alert",
      handler = function()
        require("codeql.alerts").next_alert()
      end,
    },
    prev = {
      description = "Go to the previous alert",
      handler = function()
        require("codeql.alerts").prev_alert()
      end,
    },
    ["next-location"] = {
      description = "Go to the next location of the alert",
      handler = function()
        require("codeql.alerts").next_location()
      end,
    },
    ["prev-location"] = {
      description = "Go to the previous location of the alert",
      handler = function()
        require("codeql.alerts").prev_location()
      end,
    },
    ["copy-location"] = {
      description = "Copy the location of the alert as FILE:LINE:COLUMN",
      handler = function()
        require("codeql.alerts").copy_location()
      end,
    },
  },
  view = {
    ast = {
      description = "Print the AST for the current query",
      handler = function()
        M.run_print_ast()
      end,
    },
    ["ast-graph"] = {
      description = "Show the AST of the current file as a graph",
      handler = function()
        M.run_print_ast(true)
      end,
    },
    cfg = {
      description = "Print the CFG for the current scope",
      handler = function()
        M.run_print_cfg()
      end,
    },
    flow = {
      description = "Show the local data flow graph of the function at the cursor",
      handler = function()
        M.run_print_local_flow()
      end,
    },
  },
  ast = {
    print = {
      description = "Print the AST for the current query",
      handler = function()
        M.deprecated("QL ast print", "QL view ast")
      end,
    },
  },
  sarif = {
    load = {
      description = "Load a SARIF file",
      args = {
        {
          name = "sarif",
          description = "The path to the SARIF file to load",
          type = "string",
        },
      },
      handler = function(args)
        require("codeql.loader").load_sarif_results(args)
      end,
    },
    ["permalink"] = {
      description = "Copy a permalink to the current SARIF result",
      handler = function()
        M.copy_permalink()
      end,
    },
    ["browse"] = {
      description = "Copy a permalink to the current SARIF result",
      handler = function()
        M.open_in_browser()
      end,
    },
  },
  mrva = {
    list = {
      description = "List the MRVA scans",
      handler = function()
        require("codeql.mrva.panel").list_sessions()
      end,
    },
    load = {
      description = "Load an MRVA scan",
      args = {
        {
          name = "scan",
          description = "The path to the MRVA scan to load",
          type = "string",
        },
      },
      handler = function(args)
        require("codeql.mrva.panel").load(args)
      end,
    },
  },
}
-- define an alias for database
commands["db"] = commands["database"]

function M.command_complete(argLead, cmdLine)
  -- ArgLead		the leading portion of the argument currently being completed on
  -- CmdLine		the entire command line
  -- CursorPos	the cursor position in it (byte index)
  local command_keys = vim.tbl_keys(commands)
  local parts = vim.split(vim.trim(cmdLine), " ")

  local get_options = function(options)
    local valid_options = {}
    for _, option in pairs(options) do
      if string.sub(option, 1, #argLead) == argLead then
        table.insert(valid_options, option)
      end
    end
    return valid_options
  end

  if #parts == 1 then
    return command_keys
  elseif #parts == 2 and not vim.tbl_contains(command_keys, parts[2]) then
    return get_options(command_keys)
  elseif #parts == 2 and vim.tbl_contains(command_keys, parts[2]) or #parts == 3 then
    local obj = commands[parts[2]]
    if obj then
      return get_options(vim.tbl_keys(obj))
    end
  end
end

function M.command(object, action, ...)
  if not object or not action then
    util.err_message "Missing arguments"
    return
  end
  local command = commands[object] and commands[object][action]
  if command then
    command.handler(...)
  else
    util.err_message "Unknown command"
  end
end

return M
