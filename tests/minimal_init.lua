-- Run the tests with
--   nvim --headless --noplugin -u tests/minimal_init.lua -c "PlenaryBustedDirectory tests {minimal_init = 'tests/minimal_init.lua'}"
-- plenary.nvim is looked up in $PLENARY_DIR, or next to this plugin.
local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
local plenary = vim.env.PLENARY_DIR or vim.fn.fnamemodify(root, ":h") .. "/plenary.nvim"
vim.opt.runtimepath:prepend(plenary)
vim.opt.runtimepath:prepend(root)
vim.opt.swapfile = false
vim.cmd "runtime plugin/plenary.vim"
require("codeql.config").setup {}
