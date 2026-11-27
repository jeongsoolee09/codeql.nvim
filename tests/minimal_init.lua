-- Run the tests with
--   nvim --headless --noplugin -u tests/minimal_init.lua -c "PlenaryBustedDirectory tests {minimal_init = 'tests/minimal_init.lua'}"
-- plenary.nvim, nui.nvim, telescope.nvim and nvim-web-devicons are looked up
-- in $PLENARY_DIR, $NUI_DIR, $TELESCOPE_DIR and $DEVICONS_DIR, or next to this
-- plugin.
local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
for variable, plugin in pairs {
  PLENARY_DIR = "plenary.nvim",
  NUI_DIR = "nui.nvim",
  TELESCOPE_DIR = "telescope.nvim",
  DEVICONS_DIR = "nvim-web-devicons",
} do
  vim.opt.runtimepath:prepend(vim.env[variable] or vim.fn.fnamemodify(root, ":h") .. "/" .. plugin)
end
vim.opt.runtimepath:prepend(root)
vim.opt.swapfile = false
-- leave the ShaDa file of the user alone, which tests running at once share
vim.opt.shadafile = "NONE"
vim.cmd "runtime plugin/plenary.vim"
require("codeql.config").setup {}
