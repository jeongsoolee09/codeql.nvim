local panel = { render = function() end }
package.loaded["codeql.panel"] = panel
local loader = require "codeql.loader"

describe("loading SARIF", function()
  local home, rendered, errors
  local notify = vim.notify

  before_each(function()
    home = vim.env.HOME
    vim.env.HOME = vim.fn.tempname()
    vim.fn.mkdir(vim.env.HOME, "p")
    rendered, errors = {}, {}
    panel.render = function(opts)
      table.insert(rendered, opts)
    end
    vim.notify = function(msg, level)
      if level == vim.log.levels.ERROR then
        table.insert(errors, msg)
      end
    end
  end)

  after_each(function()
    vim.env.HOME, vim.notify = home, notify
  end)

  it("expands ~ in the path", function()
    vim.fn.writefile({ vim.json.encode { runs = { { results = {} } } } }, vim.env.HOME .. "/r.sarif")
    loader.load_sarif_results "~/r.sarif"
    assert.equals(1, #rendered)
    assert.same({}, errors)
  end)

  it("tells about missing files rather than showing no results", function()
    loader.load_sarif_results "~/missing.sarif"
    assert.same({}, rendered)
    assert.equals(1, #errors)
    assert.matches("missing%.sarif", errors[1])
  end)
end)
