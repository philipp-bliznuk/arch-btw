--- Shared helpers for autocommands, keymaps and Python tool lookup.

local M = {}

--- Create a named augroup with `clear = true`.
---@param name string
---@return integer augroup_id
function M.augroup(name)
  return vim.api.nvim_create_augroup(name, { clear = true })
end

--- Set a keymap, silent unless opts says otherwise.
---@param mode string|string[]
---@param lhs string
---@param rhs string|function
---@param opts? table
function M.map(mode, lhs, rhs, opts)
  opts = vim.tbl_extend("keep", opts or {}, { silent = true })
  vim.keymap.set(mode, lhs, rhs, opts)
end

--- Root markers of the ruff language server; conform looks ruff up from the same root.
M.ruff_root_markers = { "pyproject.toml", "ruff.toml", ".ruff.toml", ".git" }

--- Python environment of a project: the nearest .venv at or above `root`, else
--- the activated one. A .venv that belongs to another user is ignored.
---@param root? string
---@return string? env
function M.py_env(root)
  local venv_root = root and vim.fs.root(root, ".venv")
  -- Resolved once: repointing a .venv symlink after this check changes nothing
  local venv = venv_root and vim.uv.fs_realpath(venv_root .. "/.venv")
  local stat = venv and vim.uv.fs_stat(venv)
  if stat and stat.uid == vim.uv.getuid() and vim.uv.fs_stat(venv .. "/bin/python") then
    return venv
  end
  return vim.env.VIRTUAL_ENV
end

--- A Python tool: the project's own (<env>/bin/<tool>) before the one on PATH.
---@param root? string
---@param tool string
---@return string cmd
function M.py_tool(root, tool)
  local env = M.py_env(root)
  local project_tool = env and env .. "/bin/" .. tool
  return project_tool and vim.fn.executable(project_tool) == 1 and project_tool or tool
end

return M
