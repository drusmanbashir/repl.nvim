local repl = require("repl")
local inventory = require("repl.instances")
local state = require("repl.focus_state")
local function count()
  return tonumber(vim.fn.readfile(vim.env.REPL_LIST_COUNT)[1])
end

local function buffer(name)
  local id = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(id, name)
  return id
end

local first = buffer("/tmp/repl-instances-first.py")
vim.bo[first].filetype = "python"
vim.api.nvim_set_current_buf(first)
repl.setup()
local binding = assert(inventory.bind_existing(inventory.spec()))
assert(binding.window_id == 2 and binding.kitty_pid == 200 and binding.interpreter_pid == tonumber(vim.env.REPL_FIXTURE_PID))
assert(count() == 1, "the first bind did not join the pending listing")
local snapshot = state.read_state()
assert(snapshot.binding.status == "ready")
vim.api.nvim_exec_autocmds("BufEnter", { buffer = first })
assert(state.read_state().generation == snapshot.generation, "unchanged projection rewrote JSON")

vim.cmd("filetype on")
vim.cmd.edit(vim.env.DL_RUNTIME_DIR .. "/sibling.py")
local sibling = vim.api.nvim_get_current_buf()
assert(inventory.binding(sibling) == binding, "a matching sibling did not inherit membership")
assert(state.read_state().source.buffer_id == sibling)
assert(count() == 1, "buffer entry issued a listing")

vim.cmd.edit(vim.env.DL_RUNTIME_DIR .. "/distinct.lua")
local distinct = vim.api.nvim_get_current_buf()
assert(inventory.binding(distinct) == nil)
assert(state.read_state().binding.status == "unbound")

vim.api.nvim_set_current_buf(sibling)
local exe = vim.v.progpath
local old = state.read_state()
local second = vim.system({ exe, "--headless", "-u", "NONE", "--cmd", "set ft=python",
  "--cmd", "lua require('repl').setup()", "+qa!" }, {
  env = { LUA_PATH = package.path }, text = true,
}):wait()
assert(second.code == 0, second.stderr)
assert(state.read_state().nvim_pid ~= old.nvim_pid, "second editor did not replace the projection")
vim.api.nvim_exec_autocmds("FocusGained", { modeline = false })
assert(state.read_state().nvim_pid == old.nvim_pid, "focus did not reconfirm projection ownership")
assert(vim.wait(1500, function() return count() >= 2 end), "focus did not refresh the listing")
print("OK all inventory, membership, projection and ownership assertions")
