local M = {}
local backend_policy = require("repl.backend")
local instances = require("repl.instances")

function M.lab_buffer(path, bufnr)
  if type(path) ~= "string" then
    return false
  end
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  if path:match("%.py$") then
    return vim.api.nvim_buf_is_valid(bufnr)
      and vim.b[bufnr].neopyter_explicit_percent_py == true
  end
  return path:match("%.ipynb$") ~= nil
    and vim.api.nvim_buf_is_valid(bufnr)
    and vim.b[bufnr].neopyter_managed_ipynb == true
end

local lab_buffer = M.lab_buffer

function M.neopyter_connected()
  local ok, jupyter = pcall(require, "neopyter.jupyter")
  if not ok or not jupyter.jupyterlab then
    return false
  end
  return jupyter.jupyterlab:is_connecting()
end

--- True only if neopyter is connected AND this buffer has a synced notebook,
--- so unrelated .py buffers don't get their cells routed to JupyterLab.
function M.neopyter_buffer(bufnr)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  if not M.lab_buffer(vim.api.nvim_buf_get_name(bufnr), bufnr) then
    return false
  end
  if not M.neopyter_connected() then
    return false
  end
  local ok, jupyter = pcall(require, "neopyter.jupyter")
  if not ok or not jupyter.jupyterlab then
    return false
  end
  return jupyter.jupyterlab:get_notebook(bufnr) ~= nil
end

function M.iron_connected(filetype)
  local ok_ll, ll = pcall(require, "iron.lowlevel")
  if not ok_ll then
    return false
  end
  local meta = ll.get(filetype or vim.bo.filetype)
  return meta ~= nil and ll.repl_exists(meta)
end

function M.slime_connected(bufnr)
  if vim.g.slime_target == "kitty" then
    return instances.binding(bufnr) ~= nil
  end

  local target = vim.g.slime_tmux_repl_target or vim.env.NVIM_SLIME_TMUX_REPL_TARGET
  return type(target) == "string" and target ~= ""
end

function M.r_nvim_connected()
  return (tonumber(vim.g.R_Nvim_status or 0) or 0) >= 7
end

function M.is_connected(backend, context)
  context = context or {}
  local filetype = context.filetype or vim.bo.filetype or ""

  if backend == "neopyter" then
    return lab_buffer(context.path, context.bufnr) and M.neopyter_buffer(context.bufnr)
  end
  if backend == "iron" then
    return M.iron_connected(filetype)
  end
  if backend == "slime" then
    return M.slime_connected(context.bufnr)
  end
  if backend == "r_nvim" then
    return M.r_nvim_connected()
  end

  return false
end

local function fallback_order(family)
  if family == "r" then
    return { "r_nvim", "slime" }
  end
  if family == "python" or family == "lua" or family == "other" then
    return { "iron", "slime", "neopyter" }
  end
  return { "slime" }
end

--- Managed `.ipynb` only (not plain `.py`). Never fall through to slime/iron.
local function managed_ipynb_buffer(path, bufnr)
  bufnr = bufnr or 0
  return type(path) == "string"
    and path:match("%.ipynb$") ~= nil
    and vim.api.nvim_buf_is_valid(bufnr)
    and vim.b[bufnr].neopyter_managed_ipynb == true
end

-- Inspect the loaded sidecar without starting a debugger.
function M.dap_sidecar_live()
  local sidecar = package.loaded["dap-sidecar.host.sidecar"]
  if type(sidecar) ~= "table" or type(sidecar.session_live) ~= "function" then
    return false
  end
  local ok, live = pcall(sidecar.session_live)
  return ok and live == true
end

function M.dap_sidecar_adapter()
  local sidecar = package.loaded["dap-sidecar.host.sidecar"]
  if type(sidecar) ~= "table" or type(sidecar.session_adapter_type) ~= "function" then
    return nil
  end
  local ok, kind = pcall(sidecar.session_adapter_type)
  if not ok or type(kind) ~= "string" or kind == "" then
    return nil
  end
  return kind
end

-- An unknown or mismatched adapter cannot evaluate this buffer's code.
local SIDECAR_FAMILY_ADAPTERS = {
  python = { python = true, debugpy = true },
  lua = { nlua = true },
}

function M.dap_sidecar_owns(family)
  local accepts = SIDECAR_FAMILY_ADAPTERS[family]
  if not accepts then
    return false
  end
  if not M.dap_sidecar_live() then
    return false
  end
  local kind = M.dap_sidecar_adapter()
  return kind ~= nil and accepts[kind] == true
end

---@param context table|nil
---@return string backend
---@return string reason configured|connected|lab|lab_pending|sidecar
function M.resolve(context)
  context = context or {}
  local bufnr = context.bufnr or 0
  local path = context.path or vim.api.nvim_buf_get_name(bufnr)
  local family = context.family
    or backend_policy.family_for_filetype(context.filetype or vim.bo.filetype or "")

  -- Managed notebooks and explicitly attached percent files belong only to
  -- their Jupyter kernel, even while a matching debug sidecar is live.
  if managed_ipynb_buffer(path, bufnr) then
    if M.neopyter_buffer(bufnr) then return "neopyter", "lab" end
    return "neopyter", "lab_pending"
  end
  if lab_buffer(path, bufnr) and M.neopyter_buffer(bufnr) then
    return "neopyter", "lab"
  end

  if context.dap_route ~= false and M.dap_sidecar_owns(family) then
    return "dap", "sidecar"
  end

  local preferred = context.backend or backend_policy.current(bufnr)
  local resolve_context = vim.tbl_extend("force", context, { family = family, path = path })

  if M.is_connected(preferred, resolve_context) then
    return preferred, "connected"
  end

  local registry_default = backend_policy.registry_default_backend(family)
  if preferred ~= registry_default then
    return preferred, "configured"
  end

  for _, backend in ipairs(fallback_order(family)) do
    if backend ~= preferred and M.is_connected(backend, resolve_context) then
      return backend, "connected"
    end
  end

  return preferred, "configured"
end

-- Restart follows the configured provider and bypasses the debug sidecar.
function M.resolve_restart(context)
  context = vim.tbl_extend("force", context or {}, { dap_route = false })
  local bufnr = context.bufnr or vim.api.nvim_get_current_buf()
  local filetype = context.filetype or vim.bo.filetype or ""
  local configured = context.backend or backend_policy.current(bufnr)
  local family = context.family or backend_policy.family_for_filetype(filetype)
  if family == "octave" or family == "sage" then
    return "slime", "configured"
  end

  if configured == "iron" then
    return "iron", "configured"
  end
  if configured == "r_nvim" then
    return "r_nvim", "configured"
  end
  if configured == "neopyter" then
    return M.resolve(context)
  end

  local ok_ll, ll = pcall(require, "iron.lowlevel")
  if ok_ll and type(ll.get_repl_ft_for_bufnr) == "function" and ll.get_repl_ft_for_bufnr(bufnr) then
    return "iron", "repl_buffer"
  end

  if M.iron_connected(filetype) and not M.slime_connected() then
    return "iron", "connected"
  end

  return M.resolve(context)
end

return M
