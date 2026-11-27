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
    assert.same("Alert 1/2: Short.", echoed[1])
    local space = vim.v.echospace
    assert.equals(space, vim.api.nvim_strwidth(echoed[2]))
    assert.equals("Alert 2/2: long long", echoed[2]:sub(1, 20))
    assert.equals("…", vim.fn.strcharpart(echoed[2], vim.fn.strchars(echoed[2]) - 1))
  end)

  it("counts its locations when it has more than one", function()
    local alert = issue(1, "Flows.")
    local step = vim.deepcopy(alert.node)
    step.line, step.url.startLine, step.url.endLine = 5, 5, 5
    table.insert(alert.paths[1], 1, step)
    panel.render { issues = { alert }, mode = "tree" }
    alerts.next_alert()
    alerts.next_location()
    assert.same({ "Alert 1/1, location 1/2: Flows.", "Alert 1/1, location 2/2: Flows." }, echoed)
  end)

  it("waits for no key when picked from the prompt of vim.ui.select", function()
    -- prompts to press enter only happen with a UI, so attach one to a child
    local chan = vim.fn.jobstart({ vim.v.progpath, "--embed", "-u", "tests/minimal_init.lua" }, { rpc = true })
    vim.rpcrequest(chan, "nvim_ui_attach", 80, 24, {})
    vim.rpcrequest(
      chan,
      "nvim_exec_lua",
      [[
      local panel = require "codeql.panel"
      panel.jump_to_node = function() end
      local function issue(line)
        local node = { label = "x", filename = "/tmp/a.js", line = line, visitable = true,
          url = { uri = "file:///tmp/a.js", startLine = line, endLine = line, startColumn = 1, endColumn = 2 } }
        return { paths = { { node } }, node = node, query_id = "js/q", is_folded = true, hidden = false }
      end
      panel.render { issues = { issue(1), issue(2) }, mode = "tree" }
    ]],
      {}
    )
    vim.rpcrequest(chan, "nvim_input", ":lua require('codeql.alerts').pick_location()<CR>")
    vim.wait(500)
    vim.rpcrequest(chan, "nvim_input", "2<CR>")
    vim.wait(500)
    local mode = vim.rpcrequest(chan, "nvim_get_mode")
    vim.fn.jobstop(chan)
    assert.same({ mode = "n", blocking = false }, mode)
  end)
end)
