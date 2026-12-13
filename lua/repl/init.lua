local backend = require("repl.backend")
local M = setmetatable({}, { __index = backend })
local actions = require("repl.actions")
local config = require("repl.config")
local instances = require("repl.instances")
local router = require("repl.router")
local slime = require("repl.slime")

local function current_family()
  return backend.family_for_filetype(vim.bo.filetype)
end

function M.setup(opts)
  config.setup(opts)
  require("repl.python_env").setup()
  slime.init()
  instances.setup(function(bufnr)
    return backend.current(bufnr), backend.family_for_filetype(vim.bo[bufnr].filetype)
  end, router.neopyter_buffer)
  M.setup_keymaps()
  return M
end

local function lazy_plugin_loaded(name)
  local ok_config, lazy_config = pcall(require, "lazy.core.config")
  if not ok_config then
    return false
  end

  local plugin = lazy_config.plugins[name]
  return plugin ~= nil and plugin._ ~= nil and plugin._.loaded ~= nil
end

local function load_lazy_plugin(name)
  local ok_lazy, lazy = pcall(require, "lazy")
  if not ok_lazy then
    vim.notify("Could not switch REPL backend: lazy.nvim is not loaded", vim.log.levels.ERROR)
    return false, false
  end

  local was_loaded = lazy_plugin_loaded(name)
  local ok_load, err = pcall(lazy.load, { plugins = { name } })
  if not ok_load then
    vim.notify("Could not load " .. name .. ": " .. tostring(err), vim.log.levels.ERROR)
    return false, was_loaded
  end

  return true, was_loaded
end

local function sync_slime_editor_title()
  local callback = require("repl.config").get().callbacks.sync_editor_title
  if type(callback) == "function" then callback() end
end

local function ensure_slime_runtime()
  local installed = #vim.api.nvim_get_runtime_file("autoload/slime.vim", false) > 0
  if not installed then
    local ok_load = load_lazy_plugin("vim-slime")
    if not ok_load then return false end
  end
  local ok, err = pcall(slime.setup)
  if not ok then
    vim.notify("Could not configure REPL Slime integration: " .. tostring(err), vim.log.levels.ERROR)
    return false
  end
  actions.register_backend("slime", slime.actions)
  return slime._setup == true
end

function M.ensure_iron_runtime()
  local family = current_family()
  if family == "r" then
    return false
  end

  local ok_load = load_lazy_plugin("iron.nvim")
  if not ok_load then
    return false
  end

  local callback = require("repl.config").get().callbacks.ensure_iron
  return type(callback) == "function" and callback() == true and pcall(require, "iron.core")
end

actions.register_loader("dap", function()
  actions.register_backend("dap", require("repl.dap_sidecar_backend").actions)
  return true
end)
actions.register_loader("iron", M.ensure_iron_runtime)
actions.register_loader("slime", ensure_slime_runtime)
actions.register_loader("r_nvim", function()
  return load_lazy_plugin("R.nvim") and pcall(require, "r")
end)
actions.register_loader("neopyter", function()
  return pcall(require, "neopyter")
end)

function M.use_iron()
  local family = current_family()
  if family == "r" then
    vim.notify("Iron is not available for R buffers", vim.log.levels.WARN)
    return false
  end

  if not M.ensure_iron_runtime() then
    vim.notify("Could not switch REPL backend: iron.nvim is unavailable", vim.log.levels.ERROR)
    return false
  end

  M.set_current("iron", family)
  actions.setup_keymaps()
  sync_slime_editor_title()

  vim.notify("REPL backend switched to iron", vim.log.levels.INFO)
  return true
end

function M.use_slime()
  local family = current_family()
  M.set_current("slime", family)

  if not ensure_slime_runtime() then return false end

  actions.setup_keymaps()
  sync_slime_editor_title()
  vim.notify("REPL backend switched to slime", vim.log.levels.INFO)
  return true
end

function M.use_r_nvim()
  if current_family() ~= "r" then
    vim.notify("R.nvim is only available for R buffers", vim.log.levels.WARN)
    return false
  end

  local ok_load = load_lazy_plugin("R.nvim")
  if not ok_load then
    return false
  end

  if not pcall(require, "r") then
    vim.notify("Could not switch REPL backend: R.nvim is unavailable", vim.log.levels.ERROR)
    return false
  end

  M.set_current("r_nvim", "r")
  actions.setup_keymaps()
  sync_slime_editor_title()
  vim.notify("REPL backend switched to R.nvim", vim.log.levels.INFO)
  return true
end

function M.select_slime_target()
  if not M.use_slime() then
    return false
  end

  slime.configure_target()
  return true
end

function M.use_slime_target()
  if not ensure_slime_runtime() then
    vim.notify("Could not open Slime target", vim.log.levels.WARN)
    return false
  end

  slime.use_repl_target()
  return true
end

function M.toggle()
  local family = current_family()
  local configured = M.current()

  if family == "r" then
    if configured == "r_nvim" then
      return M.use_slime()
    end
    return M.use_r_nvim()
  end

  if configured == "iron" then
    return M.use_slime()
  end

  return M.use_iron()
end

function M.setup_keymaps()
  if M._keymaps_installed then return end
  M._keymaps_installed = true
  actions.setup_keymaps()

  vim.keymap.set("n", "<leader>ii", M.toggle, {
    silent = true,
    desc = "REPL toggle backend (Slime/Iron or Slime/R.nvim)",
  })
  vim.keymap.set("n", "<leader>it", M.select_slime_target, {
    silent = true,
    desc = "REPL select Slime kitty target",
  })
  -- Admin key, not a send key: it picks how `<M-k>` SHOWS a value, so it is
  -- backend-independent and lives with the other <leader>i… admin controls.
  vim.keymap.set({ "n", "i", "v", "s" }, "<M-h>", function()
    require("repl.focus").focus()
  end, { silent = true, desc = "Focus this buffer's REPL (debug sidecar / JupyterLab / Slime)" })
  vim.keymap.set("n", "<leader>ip", function()
    require("repl.peek").toggle_style()
  end, {
    silent = true,
    desc = "REPL peek style (inline/popup)",
  })
  vim.api.nvim_create_user_command("ReplPeekStyle", function(args)
    require("repl.peek").set_style(args.args)
  end, {
    nargs = "?",
    complete = function()
      return { "inline", "popup", "toggle" }
    end,
    desc = "Set the REPL peek style (inline/popup/toggle)",
  })
  vim.keymap.set("n", "<leader>in", function()
    if vim.bo.filetype ~= "python" then
      return
    end
    if ensure_slime_runtime() then
      local _, err = instances.initialize(instances.spec())
      if err then vim.notify(err, vim.log.levels.WARN) end
    end
  end, {
    silent = true,
    desc = "REPL launch new Slime kitty window (python only)",
  })
  -- Neopyter <leader>ij / ic / ie are buffer-local (REPL_ROUTING.md matrix);
  -- installed by the host Neopyter integration on BufEnter.

  vim.keymap.set("n", "<leader>rp", M.use_slime_target, {
    silent = true,
    desc = "Use configured Slime REPL target",
  })
end

return M
