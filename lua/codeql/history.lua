local util = require "codeql.util"

-- the query runs of this session, oldest first
local history = {}

local M = {}

function M.save_bqrs(entry, query_path, db_path, kind, id, count, bufnr)
  if type(entry) ~= "table" then
    -- the old positional arguments
    entry = {
      bqrs = entry,
      query = query_path,
      database = db_path,
      kind = kind,
      id = id,
      count = count,
      bufnr = bufnr,
    }
  end
  entry.epoch = vim.fn.localtime()
  entry.time = vim.fn.strftime "%c"
  table.insert(history, entry)
  vim.api.nvim_exec_autocmds("User", { pattern = "CodeqlQueryRun", data = entry, modeline = false })
end

function M.entries()
  return history
end

local function entry_label(entry)
  local what = entry.count_only and "quick eval count" or (entry.quick_eval and "quick eval" or nil)
  return string.format(
    "%s%s (%s results) (%s) %s",
    vim.fn.fnamemodify(entry.query, ":t"),
    what and (" [" .. what .. "]") or "",
    entry.count or "?",
    entry.time,
    entry.database
  )
end

-- asks for an entry of the history, newest first, among those passing FILTER
function M.select(prompt, filter, cb)
  local entries = {}
  for i = #history, 1, -1 do
    local entry = history[i]
    if util.is_file(entry.bqrs) and (not filter or filter(entry)) then
      table.insert(entries, entry)
    end
  end
  if #entries == 0 then
    util.err_message "No query runs in the history"
    return
  end
  vim.ui.select(entries, { prompt = prompt, format_item = entry_label }, function(entry)
    if entry then
      cb(entry)
    end
  end)
end

-- shows the results of a history ENTRY
function M.load(entry)
  util.bqrs_info({
    bqrs_path = entry.bqrs,
    bufnr = entry.bufnr,
    db_path = entry.database,
    query_path = entry.query,
    query_kind = entry.kind,
    query_id = entry.id,
    save_bqrs = false,
  }, require("codeql.loader").process_results)
end

function M.menu()
  M.select("Query history", nil, M.load)
end

local function is_problem(entry)
  return entry.id ~= nil and (entry.kind == "problem" or entry.kind == "path-problem")
end

-- compares the results of two query runs on the same database, showing the
-- results that are only in the first one, or only in the second one
function M.compare()
  local cli = require "codeql.cliserver"
  M.select("Compare results of", nil, function(from)
    M.select("With the results of", function(entry)
      return entry ~= from and entry.database == from.database
    end, function(to)
      if is_problem(from) ~= is_problem(to) then
        util.err_message "Problem results can only be compared with problem results"
        return
      end
      util.bqrs_info({ bqrs_path = from.bqrs, query_path = from.query }, function(_, from_info)
        util.bqrs_info({ bqrs_path = to.bqrs, query_path = to.query }, function(_, to_info)
          local err = M.check_comparable(from_info["result-sets"], to_info["result-sets"])
          if err then
            util.err_message(err)
            return
          end
          local base = vim.fn.tempname()
          local left, right = base .. ".left.bqrs", base .. ".right.bqrs"
          cli.runAsync(
            { "bqrs", "diff", "--left=" .. left, "--right=" .. right, "--", from.bqrs, to.bqrs },
            function(_, diff_err)
              if diff_err then
                util.err_message("Could not compare the results: " .. diff_err)
                return
              end
              M.show_side(from, to, left, right)
            end
          )
        end)
      end)
    end)
  end)
end

-- returns an error message when result sets FROM and TO can't be compared
function M.check_comparable(from, to)
  local by_name = {}
  for _, rs in ipairs(to or {}) do
    by_name[rs.name] = rs
  end
  for _, rs in ipairs(from or {}) do
    local other = by_name[rs.name]
    if not other then
      return string.format("The result set %s is only in the first run", rs.name)
    end
    if #(rs.columns or {}) ~= #(other.columns or {}) then
      return string.format(
        "The result set %s has %d columns in one run and %d in the other",
        rs.name,
        #(rs.columns or {}),
        #(other.columns or {})
      )
    end
    by_name[rs.name] = nil
  end
  local extra = next(by_name)
  if extra then
    return string.format("The result set %s is only in the second run", extra)
  end
end

-- asks which side of a comparison to show, and shows it
function M.show_side(from, to, left, right)
  local results = require "codeql.results"
  util.bqrs_info({ bqrs_path = left, query_path = from.query }, function(_, left_info)
    util.bqrs_info({ bqrs_path = right, query_path = to.query }, function(_, right_info)
      local only_from = results.count_rows(left_info["result-sets"])
      local only_to = results.count_rows(right_info["result-sets"])
      local sides = {
        {
          label = string.format("%d only in %s", only_from, entry_label(from)),
          bqrs = left,
          entry = from,
          info = left_info,
        },
        {
          label = string.format("%d only in %s", only_to, entry_label(to)),
          bqrs = right,
          entry = to,
          info = right_info,
        },
      }
      util.message(string.format("%d results only in the first run, %d only in the second", only_from, only_to))
      vim.ui.select(sides, {
        prompt = "Show the results",
        format_item = function(side)
          return side.label
        end,
      }, function(side)
        if side then
          require("codeql.loader").process_results({
            bqrs_path = side.bqrs,
            db_path = side.entry.database,
            query_path = side.entry.query,
            query_kind = side.entry.kind,
            query_id = side.entry.id,
            save_bqrs = false,
          }, side.info)
        end
      end)
    end)
  end)
end

return M
