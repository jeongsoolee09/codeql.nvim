local M = {}

M.values = {}
M.database = {}
M.ram_opts = {}
M.sarif = {}

function M.setup(opts)
  -- user configurable options
  local defaults = {
    additional_packs = {},
    max_ram = nil,
    job_timeout = 15000,
    format_on_save = false,
    -- Command returning list of CodeQL databases (eg: { "gh", "qldb", "list" })
    find_databases_cmd = nil,
    -- Telescope entry maker for the list of databases
    database_list_entry_maker = nil,
    -- Telescope previewer for the list of databases
    database_list_previewer = nil,
    -- Telescope options
    telescope_opts = {},
    results = {
      max_paths = 4,
      max_path_depth = nil,
      -- rows of raw results shown per page
      page_size = 200,
      -- problem and path-problem alerts shown per page
      sarif_page_size = 100,
      -- number of decoded result pages kept in memory
      page_cache_size = 50,
      -- ask before sorting or filtering result sets of more rows, false to never ask
      large_threshold = 50000,
      -- show the results of the current page as diagnostics in source buffers
      diagnostics = false,
    },
    -- write an evaluator log for each query run, used by `:QL history performance`
    evaluator_log = true,
    performance = {
      -- predicates shown in a performance summary
      max_predicates = 300,
      -- how many times as many tuples as a relation reads or makes a step of
      -- it makes to be told it blows up, as by VS Code
      blowup = 50,
    },
    flow = {
      -- how many callables away from sources and sinks `:QL flow explore`
      -- follows partial flow, more takes longer and draws bigger graphs
      exploration_limit = 3,
    },
    graph = {
      -- how `@kind graph` results are shown at first: "text" draws them as a
      -- diagram, "dot" shows their dot source, and image formats of graphviz
      -- such as "svg" render them and open the image, `f` cycles through these
      format = "text",
      -- show the source of the selected node of a text diagram in another
      -- window, highlighted with CodeqlFollowSource, without leaving the graph
      follow_source = true,
      -- "right" draws ASTs from left to right, roots at the left, and "down"
      -- top down like other graphs, `t` turns the diagram
      ast_direction = "right",
      -- moving the cursor in the source of an AST graph selects the innermost
      -- node at the cursor
      ast_sync = true,
      -- the image format cycled to when graphviz is installed
      image_format = "svg",
    },
    xref = {
      -- definitions and references of source archive files are resolved by
      -- running a query the first time they are looked up with gd or gr, true
      -- resolves both whenever a file is opened
      resolve_on_visit = false,
      -- milliseconds a lookup waits for them to be resolved
      timeout = 120000,
    },
    xray = {
      -- "columns" shows the query, its DIL and its RA side by side,
      -- "single" one of them beside the query, <Tab> toggling them
      layout = "columns",
      -- the dump of the column beside the query, or the one shown at first
      kind = "DIL",
    },
    database_history = {
      -- where the databases used in each project are remembered, false to disable
      file = vim.fn.stdpath "state" .. "/codeql/database-history.json",
      -- register the last database of the project when running a query without one
      register_last = true,
    },
    panel = {
      width = 50,
      pos = "botright",
      show_filename = true,
      long_filename = false,
      group_by = "sink",
      context_lines = 5,
      alignment = "left",
      -- how to highlight a visited result location: "range" keeps it
      -- highlighted, "pulse" flashes it briefly, false doesn't highlight it
      highlight_visited = "range",
      -- how long a "pulse" lasts, in milliseconds
      pulse_duration = 600,
    },
    mappings = {
      run_query = { modes = { "n" }, lhs = "<space>qr", desc = "run query" },
      quick_eval = { modes = { "x", "n" }, lhs = "<space>qe", desc = "quick evaluate" },
      quick_eval_predicate = { modes = { "n" }, lhs = "<space>qp", desc = "quick evaluate enclosing predicate" },
    },
  }
  local util = require "codeql.util"
  M.values = util.tableMerge(defaults, opts)
end

return M
