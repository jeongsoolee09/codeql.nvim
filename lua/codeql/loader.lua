local util = require "codeql.util"
local panel = require "codeql.panel"
local cli = require "codeql.cliserver"
local config = require "codeql.config"
local sarif = require "codeql.sarif"
local vim = vim

local M = {}

function M.process_results(opts, info)
  local bqrsPath = opts.bqrs_path
  local queryPath = opts.query_path
  local dbPath = opts.db_path
  local kind = opts.query_kind
  local id = opts.query_id
  local save_bqrs = opts.save_bqrs
  local bufnr = opts.bufnr
  local ram_opts = config.ram_opts
  local resultsPath = vim.fn.tempname()
  local on_done = opts.on_done or function() end
  if not info or info == vim.NIL or not info["result-sets"] then
    return on_done(false)
  end

  local query_kinds = info["compatible-query-kinds"]

  -- a counting quick evaluation yields tables of counts: read the total first
  if opts.count_only and opts.counted == nil then
    local first = info["result-sets"][1]
    if first then
      local args = { "bqrs", "decode", "--format=json", "--result-set=" .. first.name, bqrsPath }
      cli.runAsync(args, function(json)
        local decoded = json and util.json_decode(json)
        local total = false
        for _, tuple in ipairs(decoded and decoded.tuples or {}) do
          if tuple[1] == "Total tuples" then
            total = tuple[2]
          end
        end
        opts.counted = total
        M.process_results(opts, info)
      end)
      return
    end
  end

  local count, total_count = 0, 0
  local found_select_rs = false
  for _, resultset in ipairs(info["result-sets"]) do
    if resultset.name == "#select" then
      found_select_rs = true
      count = resultset.rows
      break
    else
      total_count = total_count + resultset.rows
    end
  end
  if not found_select_rs then
    count = total_count
  end
  if opts.counted then
    count = opts.counted
  end

  -- the definitions and references of a source file are looked up in the
  -- background, and the results of templated queries don't go to the panel
  local xref = vim.endswith(queryPath, "/localDefinitions.ql") or vim.endswith(queryPath, "/localReferences.ql")
  local templated = xref or vim.endswith(queryPath, "/printAst.ql")
  if save_bqrs and not templated then
    require("codeql.history").save_bqrs {
      bqrs = bqrsPath,
      query = queryPath,
      database = dbPath,
      kind = kind,
      id = id,
      count = count,
      bufnr = bufnr,
      log_path = opts.log_path,
      quick_eval = opts.quick_eval,
      count_only = opts.count_only,
      cold = opts.cold,
    }
  end

  if opts.counted then
    util.message(string.format("%d results for the quick evaluation in %s", count, queryPath))
    count = total_count
  end

  local message = xref and util.debug or util.message
  if count == 0 then
    on_done(true)
    message(string.format("No results for %s", queryPath))
    if not templated then
      panel.render()
    end
    return
  elseif not opts.counted then
    -- the results of templated queries show up by themselves
    local graphed = vim.endswith(queryPath, "/printCfg.ql") or vim.endswith(queryPath, "/printLocalFlow.ql")
    local processing = (templated or graphed) and util.debug or util.message
    processing(string.format("Processing %d results for %s", count, queryPath))
  end

  -- process ASTs, definitions and references
  if templated then
    local cmd = {
      "bqrs",
      "decode",
      "-v",
      "--log-to-stderr",
      "--format=json",
      "-o=" .. resultsPath,
      "--entities=id,url,string",
      bqrsPath,
    }
    vim.list_extend(cmd, ram_opts)
    cli.runAsync(
      cmd,
      vim.schedule_wrap(function(_)
        if not util.is_file(resultsPath) then
          util.err_message("Error: Failed to decode results for " .. queryPath)
          return on_done(false)
        end
        if vim.endswith(string.lower(queryPath), "/localdefinitions.ql") then
          require("codeql.defs").process_defs(resultsPath)
        elseif vim.endswith(string.lower(queryPath), "/localreferences.ql") then
          require("codeql.defs").process_refs(resultsPath)
        elseif vim.endswith(string.lower(queryPath), "/printast.ql") then
          require("codeql.ast").build_ast(resultsPath, bufnr)
        end
        on_done(true)
      end)
    )
    return
  end

  if vim.tbl_contains(query_kinds, "Graph") and kind == "graph" and id ~= nil then
    if count > 1000 then
      local continue = vim.fn.input(string.format("Too many results (%d). Open it? (Y/N): ", count))
      if string.lower(continue) ~= "y" then
        return
      end
    end
    -- process GRAPH results
    local cmd = {
      "bqrs",
      "interpret",
      "-v",
      "--log-to-stderr",
      "--output=" .. resultsPath,
      "--format=dot",
      "-t=id=" .. id,
      "-t=kind=" .. kind,
      "--no-group-results",
      bqrsPath,
    }
    vim.list_extend(cmd, ram_opts)
    cli.runAsync(
      cmd,
      vim.schedule_wrap(function(_)
        local path = resultsPath .. "/" .. id .. ".dot"
        if util.is_file(path) then
          M.load_dot_results(path, bqrsPath, info, opts.position)
        else
          util.err_message("Error: Cant find DOT results at " .. path)
        end
      end)
    )
    return
  end

  -- problems and path problems are shown as alerts, other results as tables,
  -- a page at a time
  require("codeql.results").load(opts, info)
end

function M.load_raw_results(path)
  if not util.is_file(path) then
    return
  end
  local results = util.read_json_file(path)
  if results then
    local issues = {}
    local col_names = {}
    for name, v in pairs(results) do
      vim.list_extend(issues, require("codeql.results").tuples_to_issues(v.tuples, name))
      col_names[name] = {}
      for i, col in ipairs(v.columns or {}) do
        col_names[name][i] = col.name or "---"
      end
    end
    if vim.tbl_isempty(issues) then
      panel.render()
      return
    else
      panel.render {
        source = "raw",
        mode = "table",
        issues = issues,
        columns = col_names,
      }
      vim.api.nvim_command "redraw"
    end
  end
end

function M.load_sarif_results(path)
  path = vim.fn.expand(path)
  if not util.is_file(path) then
    util.err_message("Cannot find " .. path)
    return
  end
  local conf = config.values
  local issues = sarif.process_sarif {
    path = path,
    max_length = conf.results.max_path_depth,
    group_by = conf.panel.group_by,
  }
  panel.render {
    source = "sarif",
    mode = "tree",
    issues = issues,
  }
  vim.api.nvim_command "redraw"
end

-- shows the graph of the dot file at PATH, with the locations of its nodes
-- read from the `nodes` result set of the graph results at BQRS_PATH, and the
-- node at POSITION, if any, selected, see `codeql.graph.located`
function M.load_dot_results(path, bqrs_path, info, position)
  local graph = require "codeql.graph"
  local has_nodes = false
  for _, resultset in ipairs(info and info["result-sets"] or {}) do
    has_nodes = has_nodes or resultset.name == "nodes"
  end
  if not bqrs_path or not has_nodes then
    graph.open(path)
    return
  end
  local cmd = { "bqrs", "decode", "--format=json", "--result-set=nodes", "--entities=id,url,string", bqrs_path }
  vim.list_extend(cmd, config.ram_opts)
  cli.runAsync(
    cmd,
    vim.schedule_wrap(function(json)
      local decoded = json and util.json_decode(json)
      graph.open(path, decoded and graph.bqrs_nodes(decoded), { position = position })
    end)
  )
end

return M
