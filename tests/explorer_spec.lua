local config = require "codeql.config"
local explorer = require "codeql.explorer"

describe("the archive explorer", function()
  local database, dir

  before_each(function()
    database = config.database
    dir = vim.fn.resolve(vim.fn.tempname())
    vim.fn.mkdir(dir .. "/src/app", "p")
    vim.fn.writefile({ "first", "second" }, dir .. "/src/app/a.js")
    vim.fn.writefile({}, dir .. "/src/app/b.js")
    vim.fn.writefile({}, dir .. "/src/c.js")
    -- like source archives, without entries for directories
    vim.fn.system { "sh", "-c", "cd " .. dir .. " && zip -qrD src.zip src" }
    config.database = { path = dir .. "/db/", sourceArchiveZip = dir .. "/src.zip", sourceLocationPrefix = "/src" }
  end)

  after_each(function()
    config.database = database
    if explorer.split then
      pcall(explorer.split.unmount, explorer.split)
      explorer.split = nil
    end
    vim.cmd "silent! only!"
    vim.cmd "silent! %bwipeout!"
    vim.fn.delete(dir, "rf")
  end)

  local function enter_on(text)
    vim.fn.search(text)
    vim.api.nvim_feedkeys(vim.keycode "<CR>", "x", false)
  end

  it("opens directories and files from the archive in another window", function()
    local source = vim.api.nvim_get_current_win()
    explorer.draw()
    local tree = vim.api.nvim_get_current_win()
    enter_on "app/"
    assert.equals(tree, vim.api.nvim_get_current_win())
    assert.truthy(vim.fn.search("a.js", "n") > 0)
    enter_on "a.js"
    assert.equals(source, vim.api.nvim_get_current_win())
    assert.same({ "first", "second" }, vim.api.nvim_buf_get_lines(0, 0, -1, false))
  end)

  it("splits a window off when it is alone", function()
    explorer.draw()
    vim.cmd "only"
    enter_on "app/"
    enter_on "a.js"
    assert.equals(2, vim.fn.winnr "$")
    assert.equals("first", vim.fn.getline(1))
  end)
end)
