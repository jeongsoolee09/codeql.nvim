local sarif = require "codeql.sarif"
local panel = require "codeql.panel"

local function location(uri, line, message)
  return {
    physicalLocation = {
      artifactLocation = { uri = uri },
      region = { startLine = line, startColumn = 3, endColumn = 9 },
    },
    message = message and { text = message } or nil,
  }
end

-- a result with a path and one without, both linking to related locations
local function results()
  local related = location("re.js", 2, "regular expression")
  related.id = 1
  local source = location("a.js", 5, "input")
  source.id = 2
  local missing = location("a.js", 9, "unlocated")
  missing.id = 3
  missing.physicalLocation.region = nil
  return sarif.process_sarif {
    path = "results.sarif",
    decoded = {
      runs = {
        {
          results = {
            {
              ruleId = "js/redos",
              message = { text = "This [regular expression](1) depends on [input](2) and [this](3)." },
              relatedLocations = { related, source, missing },
              codeFlows = {
                {
                  threadFlows = {
                    {
                      locations = { { location = location("a.js", 5, "x") }, { location = location("re.js", 3, "y") } },
                    },
                  },
                },
              },
            },
            {
              ruleId = "js/redirect",
              message = { text = "Redirect to a [user-provided\nvalue](2)." },
              relatedLocations = { source },
              locations = { location("b.js", 7) },
            },
          },
        },
      },
    },
  }
end

describe("SARIF messages", function()
  it("are split into their text and the links to related locations", function()
    assert.same({
      "This regular expression depends on a value.",
      { { from = 5, to = 23, id = 1 }, { from = 35, to = 42, id = 12 } },
    }, { sarif.parse_message "This [regular expression](1) depends on [a value](12)." })
  end)

  it("are on a single line without the escapes of brackets", function()
    assert.same({
      [=[[n](5) a [b] c]d [x\y](4) [e](f) on two lines]=],
      { { from = 13, to = 16, id = 3 } },
    }, { sarif.parse_message "\\[n](5) a \\[b\\] [c\\]d](3) [x\\y](4) [e](f) on two  \n  lines" })
  end)

  it("link the nodes of results to their related locations", function()
    local issues = results()
    local message = issues[1].paths[1][3]
    assert.equals("≔", message.mark)
    assert.equals("This regular expression depends on input and this.", message.label)
    -- the unlocated one is shown as text
    assert.equals(2, #message.links)
    assert.same({ 5, 23, "re.js", 2 }, {
      message.links[1].from,
      message.links[1].to,
      message.links[1].node.filename,
      message.links[1].node.url.startLine,
    })
    assert.same({ 35, 40, "a.js", 5 }, {
      message.links[2].from,
      message.links[2].to,
      message.links[2].node.filename,
      message.links[2].node.line,
    })
    local primary = issues[2].node
    assert.equals("Redirect to a user-provided value.", primary.label)
    assert.equals("a.js", primary.links[1].node.filename)
  end)
end)

describe("panel links", function()
  local jumped, jump_to_node

  before_each(function()
    jumped = {}
    jump_to_node = panel.jump_to_node
    panel.jump_to_node = function(node)
      table.insert(jumped, node)
    end
  end)

  after_each(function()
    panel.jump_to_node = jump_to_node
    vim.cmd "silent! %bwipeout!"
  end)

  it("are highlighted and visit their related location", function()
    local issues = results()
    panel.render { issues = issues, mode = "tree" }
    local bufnr = panel.get_panel_bufnr()
    vim.api.nvim_set_current_win(vim.fn.bufwinid(bufnr))
    -- unfold the query and the result to show the message of the path
    local function line_of(pattern)
      for i, line in ipairs(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)) do
        if line:find(pattern) then
          return i, line
        end
      end
    end
    for _, pattern in ipairs { "js/redos", "↔" } do
      vim.api.nvim_win_set_cursor(0, { line_of(pattern), 0 })
      panel.toggle_fold()
    end
    local row, line = line_of "≔"
    local from = line:find("regular expression", 1, true) - 1
    local marks = vim.api.nvim_buf_get_extmarks(bufnr, -1, { row - 1, 0 }, { row - 1, -1 }, { details = true })
    local linked = {}
    for _, mark in ipairs(marks) do
      if mark[4].hl_group == "CodeqlPanelLink" then
        table.insert(linked, line:sub(mark[3] + 1, mark[4].end_col))
      end
    end
    assert.same({ "regular expression", "input" }, linked)
    vim.api.nvim_win_set_cursor(0, { row, from + 3 })
    panel.jump_to_code()
    assert.equals(issues[1].paths[1][3].links[1].node, jumped[1])
    -- the rest of the message has no location
    for _, column in ipairs { from - 1, from + #"regular expression" } do
      vim.api.nvim_win_set_cursor(0, { row, column })
      panel.jump_to_code()
    end
    assert.equals(1, #jumped)
  end)
end)
