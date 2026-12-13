local M = {}

local host_paths = require("repl.config")
local focus_state = require("repl.focus_state")
local uv = vim.uv
local kitty_rpc = require("repl.kitty_rpc")

local instances = require("repl.instances")
local router = require("repl.router")
local attempt = 0

local function focus_kitty_child(binding, callback)
  kitty_rpc.request_async(binding.listen_on, "focus-window", { match = "id:" .. tostring(binding.window_id) },
    function(_, err) callback(err) end)
end

--- Front the OS window holding the bound REPL.
---
--- On X11 the preferred command is the compiled helper's `--raise`, which sends
--- the window manager an _NET_ACTIVE_WINDOW message in-process and waits at
--- 0.5ms granularity. `xdotool windowactivate --sync` reaches the same end
--- state but waits in 30ms sleeps, so it bills a full 30ms even when the raise
--- completed in one, and misses several ticks on a real cross-window switch.
--- Measured on Sinclair: ~52ms through the helper against ~115ms through
--- xdotool for the same switch. xdotool stays as the fallback for a host that
--- never built the helper.
local function activate_os_window(binding, callback)
  local sysname = uv.os_uname().sysname
  local command
  if sysname == "Darwin" then
    command = { "osascript", "-e", 'tell application "kitty" to activate' }
  else
    local focus_back = host_paths.focus_back_bin()
    if focus_back then
      command = { focus_back, "--raise", tostring(binding.platform_window_id) }
    else
      command = { "xdotool", "windowactivate", "--sync", tostring(binding.platform_window_id) }
    end
  end
  if vim.fn.executable(command[1]) ~= 1 then
    callback(command[1] .. " is not executable")
    return
  end
  local ok, error_message = pcall(vim.system, command, { text = true }, vim.schedule_wrap(function(result)
    if result.code == 0 then
      callback(nil)
    else
      callback(vim.trim(result.stderr or ("exit " .. tostring(result.code))))
    end
  end))
  if not ok then
    callback(tostring(error_message))
  end
end

--- Focus only the binding already published for the current buffer.
--- No path resolution, target discovery, launch, transcript read, or state-file
--- read is permitted here: this function is the latency-sensitive <M-h> path.
function M.focus_ready_target(bufnr)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  local binding = instances.binding(bufnr)
  local context = vim.b[bufnr].ub_repl_context
  if not binding or not context or context.repl_spec.backend ~= "slime"
    or context.binding.fingerprint ~= context.repl_spec.fingerprint
  then
    return false
  end

  attempt = attempt + 1
  local token, generation = attempt, binding.generation
  local source_generation = instances.source_generation()
  local function current()
    return token == attempt and binding.generation == generation
      and bufnr == vim.api.nvim_get_current_buf() and instances.binding(bufnr) == binding
      and instances.source_generation() == source_generation
  end
  local function fail(detail)
    if not current() then return end
    instances.failed(binding)
    if detail and detail ~= "" then
      vim.notify("REPL focus failed: " .. detail .. "; use the explicit bind command", vim.log.levels.WARN)
    end
  end
  local function finish(final_error)
    if final_error then fail(final_error); return end
    if current() then focus_state.claim_route(binding) end
  end

  if uv.os_uname().sysname == "Darwin" then
    -- Kitty can own several OS windows. Select the child before application
    -- activation, then reassert it after macOS raises kitty.
    focus_kitty_child(binding, function(first_error)
      if first_error then
        fail(first_error)
        return
      end
      if not current() then return end
      activate_os_window(binding, function(activation_error)
        if activation_error then
          fail(activation_error)
          return
        end
        if current() then focus_kitty_child(binding, finish) end
      end)
    end)
  else
    -- X11 can raise the exact stored OS-window id. One child selection after
    -- the raise is sufficient; Oracle verifies both the OS window and latency.
    activate_os_window(binding, function(activation_error)
      if activation_error then
        fail(activation_error)
        return
      end
      if current() then focus_kitty_child(binding, finish) end
    end)
  end
  return true
end

function M.resolve(bufnr)
  bufnr = bufnr or vim.api.nvim_get_current_buf()

  -- A live debug sidecar owns alt+h before anything else does: the kitty REPL
  -- is not where a stopped frame's names live. Asked through the router's
  -- `package.loaded` probe, so no debug module is pulled in when nobody is
  -- debugging. Deliberately broader than `dap_sidecar_owns(family)` used by the
  -- send keys -- alt+h is "show me the thing I am debugging in", whatever the
  -- buffer under the cursor happens to be.
  if router.dap_sidecar_live() then
    return { dest = "sidecar", reason = "session_live" }
  end

  local path = vim.api.nvim_buf_get_name(bufnr)
  if router.lab_buffer(path, bufnr) then
    if router.neopyter_buffer(bufnr) then return { dest = "lab", reason = "lab" } end
    if vim.b[bufnr].neopyter_managed_ipynb then return { dest = "lab_pending", reason = "lab_pending" } end
  end
  local context = vim.b[bufnr].ub_repl_context
  if context and context.repl_spec.backend == "neopyter" then
    return { dest = "lab_pending", reason = "configured" }
  end
  return { dest = "slime", reason = "binding" }
end

--- One handler per destination. Each returns whether focus actually moved, and
--- each owns the message for its own failure -- the single slime-worded notice
--- this replaced was wrong for two of the four destinations.
local HANDLERS = {
  sidecar = function()
    require("dap-sidecar.engine.dap2").focus_debug_window()
    return true
  end,

  lab = function(bufnr)
    local focus_lab = require("repl.config").get().focus_lab
    if type(focus_lab) == "function" then return focus_lab(bufnr) end
    vim.notify("No focus_lab callback is configured", vim.log.levels.WARN)
    return false
  end,

  lab_pending = function()
    vim.notify("Neopyter is not connected for this notebook; press <leader>ij", vim.log.levels.WARN)
    return false
  end,

  slime = function()
    if M.focus_ready_target() then
      return true
    end
    vim.notify(
      "No ready Slime REPL binding for this buffer; use <M-x> to bind or <leader>in to launch",
      vim.log.levels.WARN
    )
    return false
  end,
}

--- Resolve, then act. The `<M-h>` keymap is this call and nothing else.
---@param bufnr integer|nil
---@return boolean focused
---@return { dest: ReplFocusDest, reason: string } route
function M.focus(bufnr)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  local route = M.resolve(bufnr)
  return HANDLERS[route.dest](bufnr) == true, route
end

M._test = { handlers = HANDLERS }

return M
