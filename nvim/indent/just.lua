-- Replaces the runtime indent/just.vim; see lua/config/just_indent.lua
if vim.b.did_indent then
  return
end
vim.b.did_indent = 1

vim.opt_local.indentexpr = "v:lua.require'config.just_indent'.expr()"
vim.opt_local.indentkeys = "!^F,o,O"
-- every line of a recipe has to start with the same whitespace: copy tabs as
-- they are instead of rebuilding the indent under 'expandtab'
vim.opt_local.copyindent = true
vim.opt_local.preserveindent = true
vim.b.undo_indent = "setlocal indentexpr< indentkeys< copyindent< preserveindent<"
