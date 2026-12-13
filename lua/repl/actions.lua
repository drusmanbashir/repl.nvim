local M = {}
local policy = require("repl.backend")
local router = require("repl.router")
local loaders = {}

function M.register_loader(name, load)
  loaders[name] = load
end

M.index = {
  { id = "send_selection", mode = "x", lhs = "<M-e>", desc = "REPL Send Selection" },
  { id = "send_line", mode = "n", lhs = "<M-e>", desc = "REPL Send Line" },
  { id = "send_word", mode = "n", lhs = "<M-w>", desc = "REPL Send Word" },
  { id = "send_rest_of_line", mode = "n", lhs = "<M-Y>", desc = "REPL Send Rest Of Line" },
  { id = "send_import", mode = "n", lhs = "<M-i>", desc = "REPL Send Import" },
  { id = "send_motion", mode = "n", lhs = "<M-c>", desc = "REPL Send Motion", expr = true },
  { id = "send_block_and_move", mode = "n", lhs = "<M-x>", desc = "REPL Send Cell And Move" },
  { id = "send_section_and_move", mode = "n", lhs = "<M-X>", desc = "REPL Send SECTION And Move" },
  { id = "send_paragraph", mode = "n", lhs = "<M-P>", desc = "REPL Send Paragraph" },
  { id = "restart_repl", mode = "n", lhs = "<M-R>", desc = "REPL Restart" },
}

local backends = {}

local Backend = {}
Backend.__index = Backend

function Backend:new(name, actions)
  return setmetatable({
    name = name,
    actions = actions,
  }, self)
end

function Backend:run(action_id, context)
  local handler = self.actions[action_id]
  if type(handler) ~= "function" then
    vim.notify(
      string.format("REPL action %s unavailable for backend %s", tostring(action_id), self.name),
      vim.log.levels.WARN
    )
    return ""
  end

  return handler(context)
end

function M.register_backend(name, actions)
  if type(name) ~= "string" or type(actions) ~= "table" then
    return
  end

  local existing = backends[name] and backends[name].actions or {}
  backends[name] = Backend:new(name, vim.tbl_extend("force", existing, actions))
end

function M.backend_registered(name)
  return backends[name] ~= nil
end

function M.current_context()
  local filetype = vim.bo.filetype
  local family = policy.family_for_filetype(filetype)
  local configured = policy.current()
  return {
    backend = configured,
    family = family,
    filetype = filetype,
    bufnr = vim.api.nvim_get_current_buf(),
    path = vim.api.nvim_buf_get_name(0),
  }
end

function M.resolve_backend(context)
  return router.resolve(context)
end

function M.run(action_id, context)
  context = context or M.current_context()
  if action_id == "use_repl_target" or action_id == "quit_repl" then
    context = vim.tbl_extend("force", context, { dap_route = false })
  end
  local resolve = action_id == "restart_repl" and router.resolve_restart or router.resolve
  local backend = resolve(context)

  local load = loaders[backend]
  if load and not load() then
    vim.notify("REPL backend " .. backend .. " is not ready", vim.log.levels.WARN)
    return ""
  end

  local backend_impl = backends[backend]
  if not backend_impl then
    vim.notify(
      string.format("REPL backend %s is not registered", tostring(backend)),
      vim.log.levels.WARN
    )
    return ""
  end

  local ok, result = pcall(backend_impl.run, backend_impl, action_id, context)
  if not ok then
    vim.notify(
      string.format("REPL action %s failed for backend %s: %s", tostring(action_id), backend, result),
      vim.log.levels.ERROR
    )
    return ""
  end

  return result == nil and "" or result
end

function M.run_block_and_move(context)
  return M.run("send_cell_and_move", context)
end

function M.setup_keymaps()
  for _, spec in ipairs(M.index) do
    local action = spec.id == "send_block_and_move" and M.run_block_and_move or function()
      -- Leaving visual mode updates '< and '> before the backend reads them.
      if spec.mode == "x" then
        vim.api.nvim_feedkeys(vim.keycode("<Esc>"), "nx", false)
      end
      return M.run(spec.id)
    end
    vim.keymap.set(spec.mode, spec.lhs, action, { silent = true, desc = spec.desc, expr = spec.expr })
  end
end

return M
