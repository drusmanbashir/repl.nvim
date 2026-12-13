local M = {}

local repl_registry = require("repl.registry")

local family_defaults = {
  python = "slime",
  r = "slime",
  lua = "slime",
  octave = "slime",
  sage = "slime",
  other = "slime",
}

local family_backends = {
  python = {
    iron = true,
    slime = true,
    neopyter = true,
  },
  r = {
    r_nvim = true,
    slime = true,
    neopyter = true,
  },
  lua = {
    slime = true,
  },
  octave = {
    slime = true,
  },
  sage = {
    slime = true,
  },
  other = {
    iron = true,
    slime = true,
  },
}

local function normalize_backend(value)
  if type(value) ~= "string" then
    return nil
  end

  local normalized = value:lower()
  if normalized == "iron" or normalized == "slime" or normalized == "r_nvim" or normalized == "neopyter" then
    return normalized
  end

  return nil
end

local function normalize_bool(value)
  if type(value) == "boolean" then
    return value
  end
  if type(value) == "number" then
    return value ~= 0
  end
  if type(value) ~= "string" then
    return nil
  end

  local normalized = value:lower()
  if normalized == "1" or normalized == "true" or normalized == "on" or normalized == "yes" then
    return true
  end
  if normalized == "0" or normalized == "false" or normalized == "off" or normalized == "no" then
    return false
  end

  return nil
end

local function in_tmux()
  return vim.env.TMUX ~= nil and vim.env.TMUX ~= ""
end

function M.family_for_filetype(filetype)
  return repl_registry.family_for_filetype(filetype)
end

local function current_filetype(bufnr)
  return vim.bo[bufnr or 0].filetype or ""
end

local function current_family()
  return M.family_for_filetype(current_filetype())
end

local function family_backend_var(family)
  return "ub_repl_backend_" .. family
end

local function family_backend_env(family)
  return "NVIM_REPL_BACKEND_" .. string.upper(family)
end

local function backend_allowed_for_family(backend, family)
  return backend ~= nil and family_backends[family] ~= nil and family_backends[family][backend] == true
end

local function backend_for_family(family, filetype)
  local override = normalize_backend(vim.g[family_backend_var(family)])
    or normalize_backend(vim.env[family_backend_env(family)])

  if family == "python" then
    override = override
      or normalize_backend(vim.g.ub_repl_backend)
      or normalize_backend(vim.env.NVIM_REPL_BACKEND)
  end

  if backend_allowed_for_family(override, family) then
    return override
  end

  local normalized_filetype = type(filetype) == "string" and filetype:lower() or nil
  local registry_backend = normalized_filetype and repl_registry.backend_for_filetype(normalized_filetype)
    or repl_registry.default_backend_for_family(family)
  if backend_allowed_for_family(registry_backend, family) then
    return registry_backend
  end

  return family_defaults[family] or family_defaults.other
end

function M.registry_default_backend(family)
  local registry_default = require("repl.registry").default_backend_for_family(family)
  if registry_default then
    return registry_default
  end
  return family_defaults[family] or family_defaults.other
end

function M.current(bufnr)
  local filetype = current_filetype(bufnr)
  local family = M.family_for_filetype(filetype)
  return backend_for_family(family, filetype)
end

function M.tmux_enabled()
  local override = normalize_bool(vim.g.ub_repl_tmux)
  if override == nil then
    override = normalize_bool(vim.env.NVIM_REPL_TMUX)
  end
  local enabled = override
  if enabled == nil then
    enabled = in_tmux()
  end

  return enabled
end

function M.set_current(backend, family)
  local normalized = normalize_backend(backend)
  if not normalized then
    return false
  end

  family = family or current_family()
  if not backend_allowed_for_family(normalized, family) then
    return false
  end

  vim.g[family_backend_var(family)] = normalized
  vim.env[family_backend_env(family)] = normalized
  if family == "python" then
    vim.g.ub_repl_backend = normalized
    vim.env.NVIM_REPL_BACKEND = normalized
  end
  vim.api.nvim_exec_autocmds("User", { pattern = "ReplSpecInvalidated", modeline = false })
  return true
end

function M.set_tmux_enabled(enabled)
  local normalized = normalize_bool(enabled)
  if normalized == nil then
    return false
  end

  vim.g.ub_repl_tmux = normalized
  vim.env.NVIM_REPL_TMUX = normalized and "1" or "0"
  vim.api.nvim_exec_autocmds("User", { pattern = "ReplSpecInvalidated", modeline = false })
  return true
end

return M
