local panel = require "codeql.panel"

describe("the results panel", function()
  after_each(function()
    vim.cmd "silent! only!"
    vim.cmd "silent! %bwipeout!"
  end)

  local function issue(category, count)
    local path = { { label = category }, { label = count } }
    return { query_id = "#select", node = path[1], paths = { path } }
  end

  it("lines up tables whatever the window results arrive in", function()
    -- a narrow window that wraps text, whose widths count the breaks
    vim.cmd "vsplit"
    vim.cmd "vertical resize 3"
    vim.wo.wrap, vim.wo.linebreak, vim.wo.breakindent = true, true, true
    local narrow = vim.api.nvim_get_current_win()
    panel.render {
      issues = { issue("Total tuples", "10"), issue('Distinct values for "f"', "10") },
      columns = { ["#select"] = { "Category", "Count" } },
      mode = "table",
    }
    assert.equals(narrow, vim.api.nvim_get_current_win())
    local widths = {}
    for _, line in ipairs(vim.api.nvim_buf_get_lines(vim.fn.bufnr "__CodeQLPanel__", 0, -1, false)) do
      if
        vim.startswith(line, "│")
        or vim.startswith(line, "┌")
        or vim.startswith(line, "├")
        or vim.startswith(line, "└")
      then
        widths[vim.api.nvim_strwidth(line)] = (widths[vim.api.nvim_strwidth(line)] or 0) + 1
      end
    end
    assert.same({ [#'| Distinct values for "f" | Count |'] = 9 }, widths)
  end)
end)
