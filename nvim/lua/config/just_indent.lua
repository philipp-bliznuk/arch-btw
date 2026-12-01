--- Typing-only indent for justfiles: it places new and emptied lines and never
--- re-indents a line that has text, so `=` and the move-line maps leave a
--- recipe as it is.
---
--- The runtime indent/just.vim over-indents after a body line with a `:word`
--- token and the tree-sitter indent starts a new recipe at body depth; under
--- `=` both break valid recipes.

local M = {}

--- A recipe header starts at column 0 and its first colon is not part of `:=`.
--- Plain "..." and '...' strings are skipped and a `#` ends the search;
--- escaped quotes, triple quotes and backticks are not understood.
---@param line string
---@return boolean
local function is_recipe_header(line)
  local bare = line:gsub('"[^"]*"', '""'):gsub("'[^']*'", "''")
  local after_colon = bare:match("^@?[%a_][^:#]*:(.?)")
  return after_colon ~= nil and after_colon ~= "="
end

--- Indent of the next non-blank line after `lnum`, 0 when there is none.
---@param lnum integer
---@return integer
local function indent_below(lnum)
  local below = vim.fn.nextnonblank(lnum + 1)
  return below > 0 and vim.fn.indent(below) or 0
end

--- 'indentexpr' for justfiles.
---@return integer indent width, -1 keeps the current indent
function M.expr()
  local lnum = vim.v.lnum
  if vim.fn.getline(lnum):find("%S") then
    return -1
  end
  local prev = vim.fn.getline(lnum - 1)
  local below = indent_below(lnum)
  if not prev:find("%S") then
    -- after a blank line a new recipe starts, unless the body goes on below
    return below > 0 and -1 or 0
  end
  if vim.fn.indent(lnum) > 0 then
    -- autoindent took the indent of an existing line
    return -1
  end
  if is_recipe_header(prev) then
    -- a body that is already there sets the width
    return below > 0 and below or vim.fn.shiftwidth()
  end
  if below > 0 and not vim.fn.getline(lnum + 1):find("%S") then
    -- inside a body, a new or emptied line above a blank one (`O`, `cc`, `S`)
    -- goes on with the line above
    return vim.fn.indent(lnum - 1)
  end
  return -1
end

return M
