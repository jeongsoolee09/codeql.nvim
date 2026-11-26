-- The results of the current page as diagnostics in source buffers.
--
-- Raw result rows and alerts are warnings at their locations, the other
-- steps of a path and related locations are hints.

local config = require "codeql.config"

local M = {}

M.ns = vim.api.nvim_create_namespace "codeql_results"

-- diagnostics by the source file they are in
local by_file = {}

local function enabled()
  return config.values.results and config.values.results.diagnostics
end

-- returns the source file that the buffer BUFNR shows, like the filename of
-- a result node, or nil when it shows none
function M.buffer_file(bufnr)
  local name = vim.api.nvim_buf_get_name(bufnr)
  if name == "" then
    return
  end
  local archived = string.match(name, "^ql://(.*)$")
  if archived then
    return "/" .. string.gsub(archived, "^/", "")
  end
  local root = config.database and config.database.sourceArchiveRoot
  if root and vim.startswith(name, root .. "/") then
    return string.sub(name, #root + 1)
  end
  return name
end

local function node_key(node)
  if not node or not node.visitable or not node.filename or not node.url then
    return
  end
  return "/" .. string.gsub(node.filename, "^/", "")
end

local function to_diagnostic(node, severity, message)
  local url = node.url
  local line = math.max((url.startLine or 1) - 1, 0)
  local col = math.max((url.startColumn or 1) - 1, 0)
  local end_line = math.max((url.endLine or url.startLine or 1) - 1, line)
  -- node end columns are exclusive and 1-based
  local end_col = math.max((url.endColumn or 1) - 1, 0)
  if (url.startLine or 0) < 1 then
    line, col, end_line, end_col = 0, 0, 0, 0
  end
  return {
    lnum = line,
    col = col,
    end_lnum = end_line,
    end_col = end_col,
    severity = severity,
    message = message,
    source = "CodeQL",
  }
end

local function same_location(a, b)
  return a
    and b
    and a.filename == b.filename
    and a.url
    and b.url
    and a.url.startLine == b.url.startLine
    and a.url.startColumn == b.url.startColumn
    and a.url.endLine == b.url.endLine
    and a.url.endColumn == b.url.endColumn
end

local function add(node, severity, message)
  local key = node_key(node)
  if not key then
    return
  end
  by_file[key] = by_file[key] or {}
  table.insert(by_file[key], to_diagnostic(node, severity, message))
end

local function flat(text)
  return (string.gsub(tostring(text or ""), "%s*\n%s*", " "))
end

-- returns the message of a raw result row, naming its columns
local function row_message(issue, columns)
  local parts = {}
  for i, node in ipairs(issue.paths[1]) do
    local name = columns and columns[i]
    local value = flat(node.label)
    table.insert(parts, name and name ~= "---" and (name .. ": " .. value) or value)
  end
  return table.concat(parts, ", ")
end

-- returns the message of an alert: its message node, or its primary location
local function alert_message(issue)
  local path = issue.paths[issue.active_path or 1] or {}
  local last = path[#path]
  if last and last.mark == "≔" then
    return flat(last.label)
  end
  return flat(issue.node and issue.node.label)
end

-- collects the diagnostics of the issues shown in the panel in BUFNR
function M.collect(panel)
  by_file = {}
  if not panel then
    return by_file
  end
  for _, query in ipairs(panel.queries or {}) do
    for _, issue in ipairs(query.issues) do
      if not issue.hidden then
        if panel.source == "raw" then
          local message = row_message(issue, query.columns)
          for _, node in ipairs(issue.paths[1]) do
            add(node, vim.diagnostic.severity.WARN, message)
          end
        else
          local message = alert_message(issue)
          add(issue.node, vim.diagnostic.severity.WARN, message)
          for _, node in ipairs(issue.paths[issue.active_path or 1] or {}) do
            if not same_location(node, issue.node) then
              add(node, vim.diagnostic.severity.HINT, flat(node.label) .. " (" .. message .. ")")
            end
          end
        end
      end
    end
  end
  return by_file
end

-- sets the diagnostics of the buffer BUFNR
function M.apply(bufnr)
  if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) then
    return
  end
  local file = M.buffer_file(bufnr)
  local diagnostics = enabled() and file and by_file[file] or {}
  vim.diagnostic.set(M.ns, bufnr, diagnostics)
end

-- refreshes the diagnostics of every loaded buffer from the panel
function M.update()
  local panel = require "codeql.panel"
  local bufnr = panel.get_panel_bufnr()
  if enabled() then
    M.collect(bufnr and panel.panels[bufnr])
  else
    by_file = {}
  end
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(b) then
      M.apply(b)
    end
  end
end

function M.toggle()
  config.values.results.diagnostics = not config.values.results.diagnostics
  M.update()
  require("codeql.util").message(
    "Diagnostics for CodeQL results " .. (config.values.results.diagnostics and "enabled" or "disabled")
  )
end

function M.setup()
  local group = vim.api.nvim_create_augroup("codeql_diagnostics", { clear = true })
  vim.api.nvim_create_autocmd({ "BufReadPost", "BufWinEnter" }, {
    group = group,
    callback = function(args)
      if enabled() then
        M.apply(args.buf)
      end
    end,
  })
end

return M
