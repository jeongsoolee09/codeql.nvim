# CodeQL.nvim

Neovim plugin to help writing and testing CodeQL queries.

## Features

- Syntax highlighting for the CodeQL query language
- Query execution
- Quick query evaluation, and counting the results of a predicate
- Query history, comparing the results of two runs
- Performance summaries of query runs, from their evaluator logs
- Result browser, paginated and sortable, with results as diagnostics
- Graph viewer for `@kind graph` results and control flow graphs, drawn as text like `undo-tree-visualize`
- Query x-ray, the DIL and RA a query compiles to beside it, like Compiler Explorer
- Data flow exploration, how far flow gets from a source and to a sink, to find where an expected alert gets lost
- Local data flow graphs of functions, each step labelled as value, taint, store or read
- Alert and location navigation from source buffers
- Database history per project
- Query formatting
- Source archive grepper
- Source archive explorer
- SARIF viewer
- MRVA results browser (requires [`gh-mrva`](https://github.com/GitHubSecurityLab/gh-mrva))

## Requirements

- [neovim](https://github.com/neovim/neovim)
- [ugrep](https://github.com/Genivia/ugrep) (optional): to grep the source archive with `:QL database grep`
- [graphviz](https://graphviz.org) (optional): to render graphs as images

## Install

<details>
<summary>Using lazy.nvim</summary>

```lua
{
  "pwntester/codeql.nvim",
  dependencies = {
    "MunifTanjim/nui.nvim",
    "nvim-lua/telescope.nvim",
    "kyazdani42/nvim-web-devicons",
    {
      's1n7ax/nvim-window-picker',
      version = 'v1.*',
      opts = {
        autoselect_one = true,
        include_current = false,
        filter_rules = {
          bo = {
            filetype = {
              "codeql_panel",
              "codeql_explorer",
              "qf",
              "TelescopePrompt",
              "TelescopeResults",
              "notify",
              "noice",
              "NvimTree",
              "neo-tree",
            },
            buftype = { 'terminal' },
          },
        },
        current_win_hl_color = '#e35e4f',
        other_win_hl_color = '#44cc41',
      },
    }
  },
  opts = {}
}
```
</details>

<details>
<summary>Using packer.nvim</summary>

```lua
use {
  "pwntester/codeql.nvim",
  requires = {
    "MunifTanjim/nui.nvim",
    "nvim-lua/telescope.nvim",
    "kyazdani42/nvim-web-devicons",
    {
      's1n7ax/nvim-window-picker',
      tag = 'v1.*',
      config = function()
        require'window-picker'.setup({
          autoselect_one = true,
          include_current = false,
          filter_rules = {
            bo = {
              filetype = {
                "codeql_panel",
                "codeql_explorer",
                "qf",
                "TelescopePrompt",
                "TelescopeResults",
                "notify",
                "noice",
                "NvimTree",
                "neo-tree",
              },
              buftype = { 'terminal' },
            },
          },
          current_win_hl_color = '#e35e4f',
          other_win_hl_color = '#44cc41',
        })
      end,
    }
  },
  config = function()
    require("codeql").setup {}
  end
}
```
</details>

## Usage

### Query

### Database

Use `QL database set <path to db>` to let the plugin know what DB to work with.
Use `QL database unset` to unregister the current registered database.

### Run query or eval predicates

Use `QL query run` or `QL query quick-eval` commands or `qr`, `qp` shortcuts respectively to run the query or evaluate the predicate under the cursor.

## Configuration options

- additional_packs: List of CodeQL qlpacks to use
- max_ram: Max RAM memory to be used by CodeQL
- job_timeout: Timeout for running sync jobs (default: 15000)
- results.page_size: Rows of raw results shown per page (default: 200)
- results.sarif_page_size: Alerts of problem and path-problem queries shown per page (default: 100)
- results.page_cache_size: Pages of decoded results kept in memory (default: 50)
- results.large_threshold: Ask before sorting or filtering raw result sets of more rows than this, `false` to never ask (default: 50000)
- results.diagnostics: Show the results of the current page as diagnostics (default: false)
- evaluator_log: Write an evaluator log for each query run, for `QL history performance` (default: true)
- performance.max_predicates: Predicates shown in a performance summary (default: 300)
- performance.blowup: How many times as many tuples as its relation reads or makes a step must make to blow up, like VS Code's join order warning (default: 50)
- database_history.file: Where the databases of each project are remembered, `false` to disable
- database_history.register_last: Register the last database of the project when running a query without one (default: true)
- panel.highlight_visited: How to highlight a visited location: `"range"`, `"pulse"` or `false` (default: `"range"`)
- panel.pulse_duration: How long a `"pulse"` lasts in milliseconds (default: 600)
- graph.format: How graph results are shown at first: `"text"`, `"dot"` or an image format of graphviz (default: `"text"`)
- graph.image_format: The image format `f` cycles to in the graph viewer, when graphviz is installed (default: `"svg"`)
- graph.follow_source: Show and highlight the source of the selected node of the graph viewer in another window (default: `true`)
- graph.ast_direction: `"right"` to draw ASTs from left to right, or `"down"` to draw them top down (default: `"right"`)
- graph.ast_sync: Select the node at the cursor of the source of an AST graph (default: `true`)
- xref.resolve_on_visit: Resolve the definitions and references of a `ql:/` file as soon as it is opened, rather than when first looked up (default: `false`)
- xref.timeout: Milliseconds `gd` and `gr` wait for definitions or references to be resolved (default: `120000`)
- xray.layout: How the query x-ray shows the dumps: `"columns"`, the query, its DIL and its RA side by side, or `"single"`, one dump beside the query (default: `"columns"`)
- xray.kind: The dump of the column beside the query, or the one shown at first in the single layout: `"DIL"` or `"RA"` (default: `"DIL"`)

eg:

```lua
require("codeql").setup {
  results = {
    max_paths = 10,
    max_path_depth = nil,
    page_size = 200,
    diagnostics = true,
  },
  flow = {
    exploration_limit = 3,
  },
  panel = {
    width = 50,
    pos = "botright",
    group_by = "sink", -- "source"
    show_filename = true,
    long_filename = false,
    context_lines = 3,
    highlight_visited = "pulse",
  },
  max_ram = 32000,
  job_timeout = 15000,
  format_on_save = true,
  additional_packs = {
    "/Users/pwntester/codeql-home/codeql",
    "/Users/pwntester/codeql-home/codeql-go",
    "/Users/pwntester/codeql-home/codeql-ruby",
    "./codeql",
  },
  mappings = {
    run_query = { modes = { "n" }, lhs = "<space>qr", desc = "run query" },
    quick_eval = { modes = { "x", "n" }, lhs = "<space>qe", desc = "quick evaluate" },
    quick_eval_predicate = { modes = { "n" }, lhs = "<space>qp", desc = "quick evaluate enclosing predicate" },
  },
}
```

## Commands

- `QL database set <path to db>`: Required before running any query.
- `QL database unset`: Unregister current database.
- `QL database clear-cache`: Clears the evaluation cache of the database in the query server, so the next run computes every relation again.
- `QL database browse`: Shows source archive tree explorer
- `QL database history`: Picks a database used before, the ones of the current project first.
- `QL database forget`: Removes a database from the database history.
- `QL database copy-path`: Copies the path of the current database.
- `QL database open`: Opens the directory of the current database.
- `QL database unlock [path]`: Deletes the lock files a crashed query server left in the current database, or in the one at `path`.
- `QL query run`: Runs the query on the current buffer. Without a database, the last database of the project is registered first.
- `QL query run-cold`: Clears the evaluation cache of the database, then runs the query, so nothing is read from the cache and its times compare with those of another cold run. The run is marked `cold` in the hotspots and the x-ray.
- `QL query eval`: Quick evals the predicate or selection under cursor.
- `QL query count`: Counts the results of the predicate or selection under cursor, without decoding them.
- `QL query xray`: Shows the DIL and RA the query compiles to beside it, or closes them, see [Query X-Ray](#query-x-ray).
- `QL query format`: Formats the query with `codeql query format`. With a range, e.g. `:'<,'>QL query format`, formats those lines only.
- `QL query cancel`: Cancels current query.
- `QL history list`: Shows a menu to render results of previous queries (on the same nvim session).
- `QL history compare`: Compares the results of two runs on the same database, showing the results only in one of them.
- `QL history performance`: Shows the predicates a query run spent the most time on, with their tuple counts. `<CR>` goes to a predicate, `r` shows its RA.
- `QL history performance-compare`: Compares the predicate timings of two query runs.
- `QL history hotspots`: Lists the relations of the last run of the current query by their blowup: the most tuples a step of the relation made, its peak, over the larger of the relation's largest input and its result, beside the same relation in the run before, hashes aside, with the times faster (`DiagnosticOk`) and slower (`DiagnosticError`) than before. A relation the run before computed shows `cached` when this run read it from the cache, and `gone` when it didn't need it, after the others. `s` sorts by blowup, time or change in time, `<CR>` goes to the QL of the relation, and `r` to the step of its peak in the RA of the x-ray, or else in its own RA. `b` pins the run as the baseline: the later runs of the query compare with it rather than with the run before them, `(baseline)` in the title, until `b` on it again unpins it. A warm run reading from the cache what the other computed suggests `QL query run-cold`, and a cold run says `cold`.
- `QL results next|prev|first|last`: Shows another page of results.
- `QL results page [n]`: Shows the page `n` of results.
- `QL results sort [keys]`: Sorts raw results by columns, like `name, count desc`, each named or 0-based and ascending by default. No keys restore the original order.
- `QL results filter [condition]`: Shows only the raw results that also meet a condition, like `count >= 10` or `name ~ ^get`. `=`, `!=`, `<`, `<=`, `>` and `>=` compare numbers when both sides are numbers and text otherwise, `~` and `!~` match a Vim regexp. Entities compare by their label. Values with spaces or quotes can be quoted, like `name = "a b"`.
- `QL results unfilter [n|all]`: Removes a condition of the filter.
- `QL results columns [columns]`: Shows only some columns of raw results, in the given order, like `count, name`. Filters can still use the hidden ones. No columns show all of them.
- `QL results reset`: Shows raw results unsorted, unfiltered and with all their columns.

Raw results are sorted, then filtered, then projected to the columns chosen, and the panel header shows each. Sorting writes a sorted copy of the result set next to the BQRS file, reused later, and filtering decodes the whole result set once. Choosing another result set starts over.
- `QL results set [name]`: Chooses the result set of raw results to show.
- `QL results diagnostics`: Toggles diagnostics for the results of the current page.
- `QL results locations`: Picks one of the locations of the current page to go to.
- `QL results path-graph`: Shows the paths of the path-problem result at the cursor of the panel as a graph, see [Graph Viewer](#graph-viewer).
- `QL flow explore [module] [limit]`: Explores the partial flow of the flow module of the query buffer from sources and to sinks, then shows the flow from a source and to a sink you pick as a graph, see [Data Flow Exploration](#data-flow-exploration).
- `QL flow pick`: Picks another source and sink of the last flow exploration.
- `QL alert next|prev`: Goes to the next or previous alert, from any window.
- `QL alert next-location|prev-location`: Goes to the next or previous location of the current alert.
- `QL alert copy-location`: Copies the current location as `file:line:column`.
- `QL server stop`: Stops the query server associated with the query buffer. A new one will be started upon query evaluation.
- `QL server clear-cache`: Forgets the cached metadata, definitions and pages of results.
- `QL ast print`: On a `ql:/` buffer, prints the AST of the current file.
- `QL view ast-graph`: On a `ql:/` buffer, shows the AST of the current file in the graph viewer, with the innermost node at the cursor selected.
- `QL view flow`: On a `ql:/` buffer, shows the local data flow graph of the function or toplevel at the cursor in the graph viewer, see [Local Data Flow](#local-data-flow). JavaScript and TypeScript only, with a query that comes with codeql.nvim like printCfg's.
- `QL view cfg`: On a `ql:/` buffer, shows the control flow graph of the function or toplevel at the cursor in the graph viewer. JavaScript and TypeScript use a printCfg query that comes with codeql.nvim, run with the packs of a query pack you have open, or of the working directory.
- `QL sarif load <path to SARIF file>`: Loads the issues of a SARIF file. To browse the results, use `QL db set` before.
- `QL sarif permalink`: Copies a permalink to the current line of a SARIF file.
- `QL sarif browse`: Open the file in GitHub.
- `QL mrva load <name of MRVA session>`: Loads results of MRVA scan.

## Mappings

- `gd`: On a `ql:/` file, jumps to the symbol definition.
- `gr`: On a `ql:/` file, show symbol references in the QuickFix window.

The definitions and references of a `ql:/` file are resolved by running the `localDefinitions` or `localReferences` query the first time `gd` or `gr` is used in it, waiting for the query, and cached from then on. Set `xref.resolve_on_visit = true` to resolve both whenever a file is opened instead.

- `<leader>qr`: Runs the current query.
- `<leader>qe`: Quick evaluate the selected predicate.
- `<leader>qp`: Quick evaluate the enclosing predicate.
- `<Plug>(CodeQLGrepSource)`: shows a telescope menu to grep the source archive
- `<Plug>(CodeQLNextAlert)`, `<Plug>(CodeQLPrevAlert)`: go to the next or previous alert
- `<Plug>(CodeQLNextAlertLocation)`, `<Plug>(CodeQLPrevAlertLocation)`: go to the next or previous location of the alert
- `<Plug>(CodeQLGoToLocation)`: pick one of the locations of the current page to go to

## Result Browser

After running a query or quick evaluating a predicate, results will be rendered in a special panel.

- `o`: collapses/Expands result
- `Enter` (on a visitable result node): opens node file in nvim and moves cursor to window with source code file
- `p`: similar to `Enter` but keeps cursor on the results panel
- `N`: change to next path
- `gG`: show the paths of the result as a graph
- `P`: change to previous path
- `f`: filter issues by issue label
- `F`: filter issues
- `s`: show only the shortest paths
- `x`: clear filter
- `O`: open all folds
- `C`: closes all folds
- `m`: toggle between tree and table mode
- `q`: closes result panel
- `K`: show context snippet
- `>` / `<`: next / previous page of results
- `gp`: go to a page of results
- `S`: sort the results by columns
- `W` / `gW`: add a condition to the results filter / remove one
- `V`: choose the columns of the results to show
- `X`: reset the sort, filter and columns of the results
- `R`: choose the result set
- `D`: toggle diagnostics for the results
- `]a` / `[a`: next / previous alert
- `]l` / `[l`: next / previous location of the alert
- `gl`: pick a location of the current page to go to

## Graph Viewer

Results of `@kind graph` queries, like those of `QL view cfg`, are drawn as text in a `codeql-graph://` buffer:

```
  x-.  if (x)  a.js:1
  | |
  o o  then  a.js:2 │ else  a.js:3
  | |
  o-'  join  a.js:4
```

Branches run side by side, so the nodes at the same depth of each branch share a row, with their labels listed from left to right. Separate parts of a graph are drawn one below the other. `.` starts the lane of another successor and `'` ends that of another predecessor, edges pointing up the diagram are listed after the label as `^ LABEL`. Nodes are bold (`CodeqlGraphNode`). The selected node is drawn as `x`, it and its label in bold red (`CodeqlGraphSelected`), brighter on dark backgrounds, and described below the diagram, with its predecessors and successors.

As the selection moves, the source location of the selected node is shown in another window, without leaving the diagram, and highlighted with `CodeqlFollowSource`. Set `graph.follow_source = false` to turn this off.

`<Tab>` or `za` folds the nodes below the selected node into it, or unfolds them, and `<S-Tab>` or `zR` unfolds all of them. Only the nodes that can't be reached without going through a folded node are hidden, so in an AST that's the subtree of the node, and folding one branch of a CFG keeps the nodes after the branches join. A folded node is drawn as `+`, its label followed by how many nodes it hides, like `if (x) [+3]`. Moving into what a folded node hides, with `j`, `g<CR>` or a button, unfolds it, like moving into a fold in Vim.

`s` or `/` searches the full labels of the nodes shown, selecting the first match from the selected node on, from top to bottom and left to right, as you type. While typing, `<C-g>` / `<C-t>` select the next or previous match like `'incsearch'`, the input turns red when nothing matches, and cancelling goes back to the node selected before. Case is ignored unless the input has upper case letters, and an empty input searches for the next match of the last search.

`QL results path-graph`, or `gG` in the panel, shows the paths of the path-problem result at the cursor as a graph, its sources at the top and its sink at the bottom. Steps at the same location are a single node, so you can see where the paths of a result part ways and join again. With the cursor on a step of a path, its node is selected, and visiting a node goes to its step like the panel.

`QL view ast-graph` shows the AST of the current file as a tree drawn from left to right: each top-level node at the left, its children at its right, one below the other. Since ASTs are dense, nodes only show their types like `[IfStmt]`, and the winbar and the description below the diagram show the full label and location of the selected node. In these trees, `l` / `h` select the first child or the parent, and `j` / `k` the next or previous sibling. Folding the selected node folds its subtree, and `l` moves into a folded subtree. `t` turns the diagram to draw it top down like other graphs, and back; any graph that is a tree can be turned. Set `graph.ast_direction = "down"` to draw ASTs top down at first.

While an AST graph is shown, moving the cursor in its source file selects the innermost node at the cursor, or the folded node hiding it, and highlights its location there, leaving the cursor where it is. Set `graph.ast_sync = false` to turn this off.

- `j` / `n` / `<C-n>` / `<Down>`: select a successor, the one below the node if any
- `k` / `p` / `<C-p>` / `<Up>`: go back to the node the selected one was reached from
- `l` / `<C-f>` / `<Right>`, `h` / `<C-b>` / `<Left>`: select the node beside it on the same row
- `J` / `<M-n>`, `K` / `<M-p>`: jump to the next or previous root, a node no edge leads down the diagram to, like the entry of a graph or of a separate part; `K` from inside a part selects its root
- `<CR>`: visit the location of the node at the cursor, or select the node of a predecessor or successor in the description
- `g<CR>`: pick a node to visit by its label
- `s` / `/`: search the labels of the nodes, `<C-g>` / `<C-t>` for the next or previous match
- `<LeftMouse>`: select the node of the label or lane clicked, or visit it when it is selected
- `f`: cycle between the text diagram, the dot source and an image rendered by graphviz
- `t`: turn a tree to draw it from left to right, or top down
- `L`: show the local data flow graph of the function of the selected node, with the node selected, see [Local Data Flow](#local-data-flow)
- `<Tab>` / `za`, `zc`, `zo`: toggle, fold or unfold the nodes below the selected node, like folds in Vim
- `<S-Tab>` / `zR`, `zM`: unfold or fold all nodes
- `gr`: redraw
- `q`: close

## Data Flow Exploration

When a path-problem query misses an alert you expect, `QL flow explore` shows how far flow gets. It runs a copy of the query buffer, unsaved changes included, with partial flow predicates of its flow module appended: `FlowExplorationFwd` from every source and `FlowExplorationRev` to every sink, up to `flow.exploration_limit` callables away (3 by default). The flow module is the one the query defines as a `Global` data flow or taint tracking module, or whose `PathGraph` it imports or whose `flowPath` / `flow` it asks for; give another name, or a limit, as arguments. The copy is a hidden `.codeql-nvim-flow-*.ql` file next to the query, so that its pack and imports resolve, and is removed after the run. Everything runs in the query server, no other process is involved.

Then you pick a source, a sink, or both, and the [graph viewer](#graph-viewer) shows the flow forward from the source and backward to the sink. Node labels show the access paths of the flow there, the head content and the length, like `[password]` or `[body, ... (2)]`, forward ones where there are, else the ones the sink needs, shortest first. Nodes are marked:

- `<source>`, `<sink>`: the picked source and sink
- `<path>`: reached both from the source and backward from the sink, with the same access path
- `<content mismatch>`: reached both ways, but with other contents than the sink needs, shown as `has [] needs [body, ... (2)]`; `[]` is no contents
- `<stops>`: forward flow ends there short of the sink
- `<starts>`: backward flow ends there short of the source
- `<implicit read>`: contents are read implicitly there, as configured for sinks and additional steps

The gap between the `stops` of the source and the `starts` of the sink is where a missing step, or a model of it, would go. A `content mismatch` is where flow arrives without the contents the sink needs, like a plain `DataFlow::Global` from `req` to `eval(req.body.x)`, which needs taint tracking or a read step. `QL flow pick` picks another pair without running again.

Edges are labelled with the kinds of steps flow takes along them, told from the partial path nodes at either end, so it works for any language:

- `store c`, `read c`: the access path gains or loses `c` at its head
- `call`, `return`, `return/jump`: forward flow enters a callable, returns to a call, or leaves a callable without telling which, by the call context of the flow (the `CcSomeCall`, `CcReturn(...)` of `toStringWithContext`) and the distance of the callable from the source
- `across callables`: backward flow, which has no call context, moves to a callable at another distance from the sink
- no label: a step within a callable that keeps the contents, value preserving or not

The description of the selected node tells the whole stacks of contents of the flow there, rebuilt along the edges by pushing stores and popping reads: `Contents: [body, preTax]` forward from the source, `Contents needed: [body, preTax]` backward from the sink, where the label only has `[body, ... (2)]`. Its `Predecessors` and `Successors` show the kinds of their edges.

## Local Data Flow

`QL view flow` shows the data flow nodes of the function or toplevel at the cursor and the local steps between them in the [graph viewer](#graph-viewer), with the node at the cursor selected. Each edge is labelled with the kind of step, which is what a flow configuration builds on:

- `value`: a value-preserving step, what `DataFlow` follows
- `taint`: a step only taint tracking follows, like from `x` to `x + y`
- `store c`: the value is stored into content `c` of the successor, like an array element or a property
- `read c`: content `c` of the predecessor is read, like `req.body` from `req`

A pair of nodes may have more than one, like `read body | taint`: a plain data flow configuration needs `req` to carry `body` content to get to `req.body`, while taint tracking steps over it. Nodes that path explanations leave out, like SSA nodes, are skipped, and so are their steps, merged into the ones around them.

`L` in any graph whose nodes have locations, like those of `QL flow explore`, shows the local flow of the function of the selected node, with it selected, to see which steps there are around where flow stops.

## Query X-Ray

`QL query xray` compiles the query with `codeql query compile --dump-dil --dump-ra` and shows beside it, like [Compiler Explorer](https://godbolt.org), the optimized DIL and RA of the predicates, classes and select clause of the query, without the ones of the libraries, in three columns: the query, its DIL and its RA. With `xray.layout = "single"`, one column shows either dump. Each definition and its code have the same background color, `CodeqlXray1`, `CodeqlXray2`, and so on, one for each definition, so no two share one: past the six of the palette, more are made with other hues, of the same lightness. Moving the cursor over any of them highlights the definition and its code in all of them with `CodeqlXrayActive`, scrolling the others into view. In a dump, a bar in the sign column, `CodeqlXrayPeer`, marks the block of the relation at the cursor, and the block of the same relation in the other dump, which scrolls to it as the cursor goes from block to block, opening its fold. A definition the compiler inlined, or dropped for being unused, is marked at the end of its line with the dumps it has no code in, like `no DIL or RA: unused`, and the definitions of the query using it that it went into, like `no DIL or RA: inlined into select`. Every predicate and class still gets its own color, and the code of its users it went into, found at best, gets that color within their blocks: the relations of the predicates it calls, like `isRouteFile` and `getFile` for a characteristic predicate `RouteInput() { isRouteFile(this.getFile()) }`, and for a class, the types of the variables the DIL still names it in, like `/* Query::RouteInput */`, and the columns of those variables in the RA, like `'input'`. The cursor on an inlined definition highlights that code too, and the cursor on that code highlights the definition. The many relations of a module the query instantiates, like `module Flow = TaintTracking::Global<Config>;`, belong to its alias, and fold into one line per alias, like `▸ Flow  ·  1197 blocks  ·  TaintTracking::Global<Config>`, which `zo` opens. The cursor on such an alias also highlights the DIL types naming the module it instantiates in the other code, like the variables of the select clause. Writing the query compiles it again. Then the blocks whose code changed since the last compile, hashes aside, are marked `~ changed` (`CodeqlXrayChanged`), the ones of relations it didn't have `+ new` (`CodeqlXrayNew`), with their counts and the ones gone in the bar and on the folds, and `]c` and `[c` go to them.

Running the query, with `p` in the x-ray or `QL query run`, tells what its last run cost, from the summary of its evaluator log (`evaluator_log = true`): the time and rows of each relation at the end of its block (`CodeqlXrayCost`), like `⏱ 12 ms · 2.8k rows`, or `⏱ cached · 14 rows`, or `⏱ skipped: an input is empty`, their sums on the folds and at the end of each definition in the query, and the time of the relations of the query out of the whole run in the bar, like `⏱ 377 ms of 2.9 s`. The tuple count of each step of the RA is written over its indentation. `codeql query compile` plans without the statistics of the database, so the plan evaluated can differ from the one dumped: a step reading other relations is followed by the evaluated one, marked `≠`, and a block evaluated in a plan of another shape is followed by that plan, with its counts. A count blowing up, `performance.blowup` times as many tuples as its relation reads or makes or more, is highlighted `CodeqlXrayBlowup`, and the block's mark tells the largest blowup, like `⏱ 1.2 s · 30 rows · ×250 blowup`; `]x` and `[x` go to them. Beside it, the cost of the same relations in the run of the query before (`CodeqlXrayWas`), like `was 40 ms · 30 rows`, and in the bar, like `⏱ 3 ms of 4 ms, was 44 ms of 342 ms`, to tell what a change of the query did, and beside each step of the RA making another number of tuples than the same step did, like `was 1.4M`. `]h` and `[h` go to the steps by the tuples they make, the most first. `B` pins the last run as the baseline to compare the later ones with, `baseline 44 ms of 342 ms` in the bar, and `B` again unpins it; `P` runs the query cold (`QL query run-cold`), for times to compare, `cold` in the bar. Cold runs still vary with the caches of the system and the warming up of the JVM, so compare several. `H` lists the hotspots of the run (`QL history hotspots`).

In the x-ray:

- `<Tab>`: go to the other column at the code of the same relation, or else of the same definition, or toggle DIL and RA in the single layout
- `<CR>`: go to the definition of the block at the cursor
- `gd`: go to the block of the relation at the cursor, showing a relation of the libraries below the others, which `<Tab>` then shows in the other column too
- `]]`, `[[`: go to the next or previous block, a closed fold counting as one
- `r`: compile the query again
- `p`: run the query, telling what each relation cost
- `]c`, `[c`: go to the next or previous block changed since the last compile
- `q`: close

## Language Server Protocol

This plugin does not provide any support for the Language Server Protocol (LSP). But in order to have the best CodeQL writing experience it is recommended to configure a LSP client to connect to the CodeQL Language Server.

There are many LSP clients in the Neovim ecosystem. The following clients have been tested with CodeQL Language Server:

### Neovim Built-In LSP

It is possible to configure the built-in LSP client without any additional plugins, but a configuration for the CodeQL Language Server is included in [nvim-lspconfig](https://github.com/neovim/nvim-lspconfig). If you are using `packer`, it is a matter of adding following line to your neovim config:

```lua
use 'neovim/nvim-lspconfig'
```

Using this client, it is only required to configure the client with:

```lua
local lspconfig = require'lspconfig'

lspconfig.codeqlls.setup{
    on_attach = on_attach_callback;
    settings = {
        additional_packs = {'~/codeql-home/codeql-repo'};
    };
}
```

NOTE: change `additional_packs` to the path where the [CodeQL](https://github.com/github/codeql) repo has been installed to.

It is also recommended to add an `on_attach` callback to define LSP mappings. E.g:

```lua
local function on_attach_callback(client, bufnr)
    api.nvim_buf_set_keymap(bufnr, "n", "gD", "<Cmd>lua show_diagnostics_details()<CR>", { silent = true; })
    api.nvim_buf_set_keymap(bufnr, "n", "gd", "<Cmd>lua vim.lsp.buf.definition()<CR>", { silent = true; })
    api.nvim_buf_set_keymap(bufnr, "n", "gi", "<Cmd>lua vim.lsp.buf.implementation()<CR>", { silent = true; })
    api.nvim_buf_set_keymap(bufnr, "n", "gK", "<Cmd>lua vim.lsp.buf.hover()<CR>", { silent = true; })
    api.nvim_buf_set_keymap(bufnr, "n", "gh", "<Cmd>lua vim.lsp.buf.signature_help()<CR>", { silent = true; })
    api.nvim_buf_set_keymap(bufnr, "n", "gr", "<Cmd>lua vim.lsp.buf.references()<CR>", { silent = true; })
    api.nvim_buf_set_keymap(bufnr, "n", "gF", "<Cmd>lua vim.lsp.buf.formatting()<CR>", { silent = true; })
    api.nvim_command [[autocmd CursorHold  <buffer> lua vim.lsp.buf.document_highlight()]]
    api.nvim_command [[autocmd CursorHoldI <buffer> lua vim.lsp.buf.document_highlight()]]
    api.nvim_command [[autocmd CursorMoved <buffer> lua vim.lsp.util.buf_clear_references()]]
end

local lspconfig = require'lspconfig'

lspconfig.codeqlls.setup{
    on_attach = on_attach_callback;
    settings = {
        additional_packs = {'~/codeql-home/codeql-repo'};
    };
}
```

Check my [dotfiles](https://github.com/pwntester/dotfiles/blob/master/config/nvim/lua/lsp_config.lua) for examples on how to configure the NVIM LSP client.

### Coc.nvim

It is possible to add codeql language server to `coc.nvim` using `coc-settings.json` as an
[executable language server](https://github.com/neoclide/coc.nvim/wiki/Language-servers)

```json
{
  "languageserver": {
    "codeql": {
      "command": "<path to codeql binary>",
      "args": [
        "execute",
        "language-server",
        "--check-errors=ON_CHANGE",
        "--search-path=./:<path to semmle/ql repo maybe>:<any more paths>",
        "-q"
      ],
      "filetypes": ["ql"],
      "rootPatterns": ["qlpack.yml"],
      "requireRootPattern": true
    }
  }
}
```

## 🙏 Say Thanks

If you like this plugin and would like to buy me a coffee, you can!

[<img src="https://cdn.buymeacoffee.com/buttons/v2/default-violet.png" alt="BuyMeACoffee" width="140">](https://www.buymeacoffee.com/pwntester)

[![GitHub Sponsors](https://img.shields.io/github/sponsors/pwntester?style=social)](https://github.com/sponsors/pwntester)
