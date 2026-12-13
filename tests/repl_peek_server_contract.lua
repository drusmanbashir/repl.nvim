-- The real quiet-peek server answers two colliding Kitty child IDs independently.
local root = vim.fs.dirname(vim.fs.dirname(debug.getinfo(1, "S").source:sub(2)))
vim.opt.runtimepath:prepend(root)

local peek = require("repl.peek")
local paths = require("repl.paths")
local launch = require("repl.kitty_launch")
local uv = vim.uv
local runtime = vim.fn.tempname()
vim.fn.mkdir(runtime, "p", 448)
vim.env.DL_RUNTIME_DIR = runtime
local left = { kitty_pid = 5100, window_id = 424242 }
local right = { kitty_pid = 5200, window_id = 424242 }
local socket = paths.peek_socket(left)
local peer = paths.peek_socket(right)
local server_py = root .. "/python/repl_peek_server.py"

local function python(target, value)
  local code = table.concat({
    "alpha = " .. value,
    "class Boom:",
    "    def __repr__(self): raise ValueError('nope')",
    "boom = Boom()",
    "exec(open(" .. string.format("%q", server_py) .. ").read())",
    "import sys; sys.stdin.readline()",
  }, "\n")
  return vim.system({ "python3", "-c", code }, {
    stdin = true,
    env = {
      KITTY_PID = tostring(target.kitty_pid), KITTY_WINDOW_ID = tostring(target.window_id),
      TMUX_PANE = "",
    },
  })
end

local function ask(path, process, expression)
  local answer, done
  peek._test.ask_server(path, process.pid, expression, function(data) answer, done = data, true end)
  assert(vim.wait(2500, function() return done end, 5), "peek did not complete")
  return peek.parse(answer)
end

local function wait_for(path)
  assert(vim.wait(3000, function() return uv.fs_stat(path) end, 5), "missing " .. path)
end

local function reap(...)
  local job = launch.reap_peek_sockets({ ... })
  assert(vim.fn.jobwait({ job }, 3000)[1] == 0, "peek reaper failed")
end

local a, b = python(left, 42), python(right, 19)
wait_for(socket)
wait_for(peer)
assert(socket ~= peer)
assert(ask(socket, a, "alpha") == "42")
assert(ask(peer, b, "alpha * 2") == "38")
assert(ask(socket, a, "missing") == nil)
assert(select(2, ask(socket, a, "boom")) == "err:ValueError")
assert(peek._test.server_socket({ family = "python", peek_target = left }) == socket)
assert(peek._test.server_socket({ family = "python", peek_pane = "%7" }) == nil)
print("PASS independent servers and exact editor address")

a:kill(9)
a:wait()
assert(uv.fs_stat(socket), "fixture did not leave an orphan")
reap(socket, peer)
assert(not uv.fs_stat(socket) and ask(peer, b, "alpha") == "19")
a = python(left, 64)
wait_for(socket)
reap(socket, peer)
assert(ask(socket, a, "alpha") == "64" and ask(peer, b, "alpha") == "19")
print("PASS SIGKILL reaps only the orphan and preserves a reopened socket")

for _, server in ipairs({ a, b }) do
  server:write("\n")
  assert(server:wait(3000).code == 0)
end
assert(not uv.fs_stat(socket) and not uv.fs_stat(peer))
assert(ask(socket, a, "alpha") == nil)
print("PASS graceful close removes both owned sockets")
vim.fn.delete(runtime, "rf")
