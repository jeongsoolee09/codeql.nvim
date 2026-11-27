local config = require "codeql.config"
local grepper = require "codeql.grepper"
local util = require "codeql.util"

describe("grepping the database", function()
  local database, executable, err_message, errors

  before_each(function()
    database, executable, err_message, errors = config.database, vim.fn.executable, util.err_message, {}
    config.database = { sourceArchiveZip = "/tmp/src.zip", sourceLocationPrefix = "/src" }
    util.err_message = function(message)
      table.insert(errors, message)
    end
  end)

  after_each(function()
    config.database, vim.fn.executable, util.err_message = database, executable, err_message
    vim.cmd "silent! stopinsert"
    vim.cmd "silent! only!"
    vim.cmd "silent! %bwipeout!"
  end)

  local function ugrep(installed)
    vim.fn.executable = function(command)
      if command == "ugrep" then
        return installed and 1 or 0
      end
      return executable(command)
    end
  end

  it("prompts for a pattern", function()
    ugrep(true)
    grepper.grep_source()
    assert.same({}, errors)
    assert.equals("TelescopePrompt", vim.bo.filetype)
  end)

  it("tells that ugrep is missing", function()
    ugrep(false)
    grepper.grep_source()
    assert.equals(1, #errors)
    assert.truthy(errors[1]:find "needs ugrep")
    assert.are_not.equals("TelescopePrompt", vim.bo.filetype)
  end)

  it("visits the line of a match in a file that is already open", function()
    local file = vim.api.nvim_create_buf(true, false)
    vim.api.nvim_buf_set_name(file, "ql://src/app.js")
    vim.api.nvim_buf_set_lines(file, 0, -1, false, vim.fn["repeat"]({ "x" }, 40))
    vim.cmd "vsplit"
    local target = vim.api.nvim_get_current_win()
    vim.cmd "wincmd p"
    grepper.visit_match({ filename = "src/app.js", lnum = 32 }, target)
    assert.equals(file, vim.api.nvim_win_get_buf(target))
    assert.same({ 32, 0 }, vim.api.nvim_win_get_cursor(target))
  end)
end)
