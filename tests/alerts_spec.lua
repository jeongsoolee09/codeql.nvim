local alerts = require "codeql.alerts"
local panel = require "codeql.panel"

local function issue(line, message)
  local node = {
    label = "x",
    mark = "⦿",
    filename = "/tmp/a.js",
    line = line,
    visitable = true,
    url = { uri = "file:///tmp/a.js", startLine = line, endLine = line, startColumn = 1, endColumn = 2 },
  }
  return {
    is_folded = true,
    paths = { { node, { mark = "≔", label = message, visitable = false } } },
    active_path = 1,
    hidden = false,
    node = node,
    query_id = "js/q",
  }
end

describe("visiting an alert", function()
  local jump_to_node, nvim_echo, echoed

  before_each(function()
    jump_to_node, nvim_echo, echoed = panel.jump_to_node, vim.api.nvim_echo, {}
    panel.jump_to_node = function() end
    vim.api.nvim_echo = function(chunks)
      table.insert(echoed, chunks[1][1])
    end
    alerts.current = nil
  end)

  after_each(function()
    panel.jump_to_node, vim.api.nvim_echo = jump_to_node, nvim_echo
    vim.cmd "silent! %bwipeout!"
  end)

  it("tells its message, cut short to fit the command line", function()
    panel.render { issues = { issue(1, "Short."), issue(2, string.rep("long ", 100)) }, mode = "tree" }
    alerts.next_alert()
    alerts.next_alert()
    assert.same("Alert 1/2, location 1/1: Short.", echoed[1])
    local space = vim.v.echospace
    assert.equals(space, vim.fn.strdisplaywidth(echoed[2]))
    assert.equals("Alert 2/2, location 1/1: long long", echoed[2]:sub(1, 34))
    assert.equals("…", vim.fn.strcharpart(echoed[2], vim.fn.strchars(echoed[2]) - 1))
  end)
end)
