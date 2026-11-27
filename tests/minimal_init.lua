-- Run the tests with
--   nvim --headless --noplugin -u tests/minimal_init.lua -c "PlenaryBustedDirectory tests {minimal_init = 'tests/minimal_init.lua'}"
-- plenary.nvim, nui.nvim and telescope.nvim are looked up in $PLENARY_DIR,
-- $NUI_DIR and $TELESCOPE_DIR, or next to this plugin.
local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
local plenary = vim.env.PLENARY_DIR or vim.fn.fnamemodify(root, ":h") .. "/plenary.nvim"
local nui = vim.env.NUI_DIR or vim.fn.fnamemodify(root, ":h") .. "/nui.nvim"
local telescope = vim.env.TELESCOPE_DIR or vim.fn.fnamemodify(root, ":h") .. "/telescope.nvim"
vim.opt.runtimepath:prepend(plenary)
vim.opt.runtimepath:prepend(nui)
vim.opt.runtimepath:prepend(telescope)
vim.opt.runtimepath:prepend(root)
vim.opt.swapfile = false
-- leave the ShaDa file of the user alone, which tests running at once share
vim.opt.shadafile = "NONE"
vim.cmd "runtime plugin/plenary.vim"
require("codeql.config").setup {}
