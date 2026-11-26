-- A persistent `codeql execute cli-server` process.
--
-- The server reads one command at a time: a JSON array of arguments followed
-- by a NUL byte, and answers with the command's stdout followed by a NUL byte.
-- When a command fails the server prints the error to stderr and exits, so
-- requests are queued and sent one at a time, and the server is restarted
-- for the next request after it exits.

local M = {}

M.client = nil

-- requests waiting for the server, each one is { args, callback }
local queue = {}

local function notify_error(msg)
  vim.schedule(function()
    require("codeql.util").err_message(msg)
  end)
end

local function start()
  local uv = vim.uv or vim.loop
  local stdin = uv.new_pipe(false)
  local stdout = uv.new_pipe(false)
  local stderr = uv.new_pipe(false)

  local server = {
    -- the request being answered, { args, callback }
    current = nil,
    stdout = {},
    stderr = {},
  }

  local function finish(result, err)
    local current = server.current
    server.current = nil
    server.stdout = {}
    server.stderr = {}
    if current and current.callback then
      vim.schedule(function()
        current.callback(result, err)
      end)
    end
  end

  local handle, pid
  handle, pid = uv.spawn("codeql", {
    args = { "execute", "cli-server", "--logdir", vim.fn.stdpath "cache" .. "/codeql_cliserver" },
    stdio = { stdin, stdout, stderr },
  }, function(code, signal)
    -- read whatever the server printed before exiting
    local err = vim.trim(table.concat(server.stderr))
    for _, pipe in ipairs { stdin, stdout, stderr } do
      if not pipe:is_closing() then
        pipe:close()
      end
    end
    if not handle:is_closing() then
      handle:close()
    end
    server.exited = true
    if M.client == server then
      M.client = nil
    end
    if server.current then
      local args = table.concat(server.current.args, " ")
      if err == "" then
        err = string.format("CodeQL CLI server exited (code %s, signal %s)", code, signal)
      end
      if not server.current.callback then
        notify_error(string.format("codeql %s failed: %s", args, err))
      end
      finish(nil, err)
    end
    -- the next queued request restarts the server
    vim.schedule(M.process_queue)
  end)

  if not handle then
    for _, pipe in ipairs { stdin, stdout, stderr } do
      pipe:close()
    end
    notify_error("Could not start the CodeQL CLI server: " .. tostring(pid))
    return nil
  end

  server.handle = handle
  server.pid = pid
  server.stdin = stdin

  stderr:read_start(function(_, data)
    if data and server.current then
      table.insert(server.stderr, data)
    end
  end)

  stdout:read_start(function(_, data)
    if not data then
      return
    end
    -- a response ends with a NUL byte
    local nul = string.find(data, "\0", 1, true)
    if not nul then
      table.insert(server.stdout, data)
      return
    end
    table.insert(server.stdout, string.sub(data, 1, nul - 1))
    finish(vim.trim(table.concat(server.stdout)))
    vim.schedule(M.process_queue)
  end)

  return server
end

-- sends the next queued request when the server is idle
function M.process_queue()
  if #queue == 0 then
    return
  end
  if M.client and (M.client.current or M.client.exited) then
    return
  end
  if not M.client then
    M.client = start()
    if not M.client then
      -- fail everything waiting, the server can't be started
      local waiting = queue
      queue = {}
      for _, request in ipairs(waiting) do
        if request.callback then
          request.callback(nil, "Could not start the CodeQL CLI server")
        end
      end
      return
    end
  end
  local request = table.remove(queue, 1)
  M.client.current = request
  M.client.stdin:write(vim.json.encode(request.args) .. "\0")
end

-- runs codeql ARGS in the server, CALLBACK is called with the command's
-- output, or with nil and the error message when the command failed
function M.runAsync(args, callback)
  table.insert(queue, { args = args, callback = callback })
  M.process_queue()
end

function M.runSync(args)
  local util = require "codeql.util"
  local timeout = require("codeql.config").values.job_timeout or 15000
  local done, result, err = false, nil, nil
  M.runAsync(args, function(res, e)
    result, err, done = res, e, true
  end)
  local ok = vim.wait(timeout, function()
    return done
  end, 50)
  if not ok then
    util.err_message(string.format("'codeql %s' was unable to complete in %s ms", table.concat(args, " "), timeout))
    return nil
  end
  if err then
    util.err_message(string.format("codeql %s failed: %s", table.concat(args, " "), err))
  end
  return result
end

-- returns whether the server is answering a request, or has some waiting
function M.is_busy()
  return #queue > 0 or (M.client ~= nil and M.client.current ~= nil)
end

function M.shutdownServer()
  local client = M.client
  queue = {}
  if client and not client.exited then
    if client.current then
      client.handle:kill "sigterm"
    else
      client.stdin:write(vim.json.encode { "shutdown" } .. "\0")
    end
  end
  M.client = nil
end

return M
