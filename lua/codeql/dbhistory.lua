-- The databases used in each project, remembered across sessions.
--
-- Each entry is { path, project, language, added, used }, where the project
-- is the version control root of the current directory, or else the root of
-- its CodeQL pack, or else the directory itself.

local util = require "codeql.util"
local config = require "codeql.config"

local M = {}

local function history_file()
  local conf = config.values.database_history
  return conf and conf.file or nil
end

function M.project(dir)
  dir = dir or vim.fn.getcwd()
  local root = vim.fs.root(dir, { ".git", ".hg", ".jj", ".svn" })
    or vim.fs.root(dir, { "qlpack.yml", "codeql-pack.yml" })
    or dir
  return vim.fn.fnamemodify(root, ":p")
end

-- returns the entries of the history file
function M.read()
  local file = history_file()
  if not file or not util.is_file(file) then
    return {}
  end
  local f = io.open(file, "r")
  if not f then
    return {}
  end
  local text = f:read "*a"
  f:close()
  local ok, entries = pcall(vim.json.decode, text)
  if not ok or type(entries) ~= "table" then
    util.err_message("Cannot read the database history in " .. file)
    return {}
  end
  return entries
end

function M.write(entries)
  local file = history_file()
  if not file then
    return
  end
  vim.fn.mkdir(vim.fn.fnamemodify(file, ":h"), "p")
  local f = io.open(file, "w")
  if not f then
    util.err_message("Cannot write the database history in " .. file)
    return
  end
  f:write(vim.json.encode(entries))
  f:close()
end

local function normalize(path)
  return (string.gsub(vim.fn.fnamemodify(path, ":p"), "/$", ""))
end

-- records that the database PATH of LANGUAGE is used in the current project
function M.add(path, language)
  if not history_file() then
    return
  end
  -- other sessions may have added databases in the meantime
  local entries = M.read()
  local project = M.project()
  path = normalize(path)
  local now = os.time()
  for _, entry in ipairs(entries) do
    if entry.path == path and entry.project == project then
      entry.used = now
      entry.language = language or entry.language
      M.write(entries)
      return
    end
  end
  table.insert(entries, { path = path, project = project, language = language, added = now, used = now })
  M.write(entries)
end

-- returns the entries, the ones of PROJECT first, each group most recently used first
function M.sorted(entries, project)
  local sorted = vim.list_extend({}, entries)
  table.sort(sorted, function(a, b)
    local a_here, b_here = a.project == project, b.project == project
    if a_here ~= b_here then
      return a_here
    end
    return (a.used or 0) > (b.used or 0)
  end)
  return sorted
end

-- returns the path of the database used last in the current project
function M.last()
  local project = M.project()
  for _, entry in ipairs(M.sorted(M.read(), project)) do
    if entry.project == project and util.is_dir(entry.path) then
      return entry.path
    end
  end
end

local function format_entry(entry, project)
  local missing = util.is_dir(entry.path) and "" or " [missing]"
  local where = entry.project == project and "" or ("  (" .. vim.fn.fnamemodify(entry.project, ":~") .. ")")
  return string.format(
    "%s  %s%s  %s%s",
    entry.language or "?",
    vim.fn.fnamemodify(entry.path, ":~"),
    missing,
    os.date("%Y-%m-%d %H:%M", entry.used or 0),
    where
  )
end

local function select_entry(prompt, cb)
  local project = M.project()
  local entries = M.sorted(M.read(), project)
  if #entries == 0 then
    util.err_message "No databases in the history"
    return
  end
  vim.ui.select(entries, {
    prompt = prompt,
    format_item = function(entry)
      return format_entry(entry, project)
    end,
  }, function(entry)
    if entry then
      cb(entry)
    end
  end)
end

-- picks a database from the history and sets it
function M.pick()
  select_entry("CodeQL databases", function(entry)
    if not util.is_dir(entry.path) then
      util.err_message("The database no longer exists: " .. entry.path)
      return
    end
    require("codeql").set_database(entry.path)
  end)
end

-- picks a database to forget from the history
function M.remove()
  select_entry("Remove from the database history", function(chosen)
    local entries = vim.tbl_filter(function(entry)
      return not (entry.path == chosen.path and entry.project == chosen.project)
    end, M.read())
    M.write(entries)
    util.message("Removed " .. chosen.path .. " from the database history")
  end)
end

local function database_path(path)
  path = path and path ~= "" and path or (config.database and config.database.path)
  if not path then
    util.err_message "No database set, use `:QL database set`"
    return
  end
  return normalize(path)
end

-- copies the path of the current database
function M.copy_path()
  local path = database_path()
  if path then
    vim.fn.setreg("+", path)
    vim.fn.setreg('"', path)
    util.message("Copied " .. path)
  end
end

-- opens the directory of the current database
function M.open()
  local path = database_path()
  if path then
    vim.cmd("edit " .. vim.fn.fnameescape(path))
  end
end

-- returns the lock files of the database PATH
function M.lock_files(path)
  return vim.fn.glob(path .. "/db-*/default/cache/.lock", true, true)
end

-- deletes the lock files a crashed query server left in the database PATH,
-- the current one by default
function M.delete_lock(path)
  path = database_path(path)
  if not path then
    return
  end
  local locks = M.lock_files(path)
  if #locks == 0 then
    util.message("No lock files in " .. path)
    return
  end
  local warnings = {}
  local queryserver = require "codeql.queryserver"
  if queryserver.client and config.database and config.database.path and normalize(config.database.path) == path then
    table.insert(warnings, "the running query server uses this database")
  end
  if vim.fn.executable "lsof" == 1 then
    local holders = {}
    for _, lock in ipairs(locks) do
      local pids = vim.fn.systemlist { "lsof", "-t", lock }
      if vim.v.shell_error == 0 then
        vim.list_extend(holders, pids)
      end
    end
    if #holders > 0 then
      table.insert(warnings, "it is held by the process " .. table.concat(holders, ", "))
    end
  end
  local question = "Delete " .. table.concat(locks, ", ") .. "?"
  if #warnings > 0 then
    question = "Careful, " .. table.concat(warnings, " and ") .. ". " .. question
  end
  if vim.fn.confirm(question, "&Yes\n&No", 2) ~= 1 then
    return
  end
  for _, lock in ipairs(locks) do
    vim.fn.delete(lock)
  end
  util.message("Deleted " .. #locks .. " lock file(s)")
end

return M
