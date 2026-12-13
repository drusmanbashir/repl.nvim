local M = {}
local config = require("repl.config")
local paths = require("repl.paths")
local python_env = require("repl.python_env")
local project_paths = require("repl.python.project_paths")

local registry = require("repl.registry")

function M.resolve(family, backend, bufnr)
  local strategy = registry.strategy(family)
  local language = config.language(family) or config.language("python")
  local python = family == "python"
  local env = family ~= "octave" and family ~= "sage" and python_env.resolve_for_buffer(bufnr or 0) or nil
  local env_name = env and env.env_name or (python and python_env.buffer_env_name(bufnr) or nil)
  local title = language.title
    or (python and env_name .. "-repl"
      or strategy and strategy.title or "repl-" .. family)
  local spec = {
    family = family,
    backend = backend or "slime",
    namespace = paths.namespace() or "",
    env_name = env_name,
    env_prefix = env and env.prefix,
    executable = env and env.ipython,
    project_root = env and env.root,
    launcher = language.launcher or config.root() .. "/bin/repl-launch",
    listen_on = language.listen_on or paths.socket(family),
    title = title,
    window_class = language.window_class or strategy and strategy.class or title,
    start_command = language.command,
  }
  if python then
    local helper = vim.env.NVIM_SLIME_REPL_RESTART_HELPER or config.get().repl_restart_helper
    local command = {
      "NVIM_REPL_ENVS_CONFIG=" .. vim.fn.shellescape(config.get().python_envs),
    }
    if type(language.command) == "string" and language.command ~= "" then
      spec.python_command = language.command
      command[#command + 1] = "NVIM_REPL_COMMAND=" .. vim.fn.shellescape(language.command)
    end
    if spec.executable then
      command[#command + 1] = "NVIM_SLIME_IPYTHON_EXECUTABLE=" .. vim.fn.shellescape(spec.executable)
    end
    command[#command + 1] = vim.fn.shellescape(helper) .. " start-ipython"
    spec.start_command = table.concat(command, " ")
    spec.restart_helper = helper
  end
  spec.fingerprint = vim.fn.sha256(vim.json.encode({
    family, spec.backend, spec.namespace, spec.env_name or vim.NIL, spec.listen_on or vim.NIL, title,
  }))
  return spec
end

function M.child_env(spec, title)
  local env = vim.fn.environ()
  env.NVIM_SLIME_KITTY_BIN = config.kitty_bin()
  env.NVIM_REPL_COMMAND = spec.python_command
  env.NVIM_REPL_ENVS_CONFIG = config.get().python_envs
  env.NVIM_SLIME_IPYTHON_EXECUTABLE = spec.family == "python" and spec.executable or nil
  if spec.family ~= "octave" and spec.family ~= "sage" then
    env.PYTHONPATH = project_paths.prepend_for(spec.project_root, env.PYTHONPATH)
  end
  if title then
    env.DL_REPL_FAMILY = spec.family
    env.DL_REPL_PLACE_WINDOW = config.get().place_window_helper
    env.DL_FOCUS_SLIME_STATE_FILE = paths.state_file()
    env.DL_FOCUS_SLIME_REGISTRY_FILE = paths.registry_file()
    env.DL_FOCUS_BACK_BIN = env.DL_FOCUS_BACK_BIN or config.focus_back_bin()
    env.DL_REPL_COMMAND = spec.start_command
    env.DL_REPL_SOCKET = spec.listen_on
    env.DL_REPL_WINDOW_TITLE = title
    env.DL_REPL_WINDOW_CLASS = spec.window_class
    env.DL_REPL_NO_FOCUS = "1"
  end
  return env
end

return M
