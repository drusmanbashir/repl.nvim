-- Run one association contract per fresh editor. Each row prints its purpose and verdict.
local root = assert(vim.env.REPL_NVIM_ROOT)
local runtime = assert(vim.env.XDG_RUNTIME_DIR)
local row = assert(arg[1])
vim.opt.runtimepath:prepend(root)
vim.env.DL_RUNTIME_DIR = runtime
vim.env.DL_REPL_PATHS_SYSNAME = "Darwin"
vim.env.DL_REPL_SOCKET_OVERRIDE = "unix:" .. runtime .. "/kitty.sock"
vim.g.slime_target = "kitty"
vim.bo.filetype = "python"

local launch = require("repl.kitty_launch")
local discovery = require("repl.kitty_discovery")
local rpc = require("repl.kitty_rpc")
local focus = require("repl.focus_state")
local instances = require("repl.instances")
local paths = require("repl.paths")
local address = vim.env.DL_REPL_SOCKET_OVERRIDE
local active, held, hold_next, list_count = {}, nil, false, 0
local complete_launch
local children = {}
local helper_pids = runtime .. "/helper-pids"
local purposes = {
  launcher_stdout = "split launcher stdout must name only the complete child ID",
  listing_after_launch = "a listing taken before confirmation must not erase a launched child",
  peek_replacement = "quiet peek must neither evaluate nor paste in a replacement interpreter",
  launcher_deadline = "one hung launcher must fail all waiters, reap its process group, and allow retry",
  newer_bind = "a delayed Initialize must not displace a newer Bind in the same buffer",
  fresh_bind = "the explicit picker must see newly opened sessions without FocusGained",
  failed_restart = "a failed restart must retain the still-live binding",
}

local function check(ok, detail)
  if not ok then error("RED " .. row .. " " .. detail, 0) end
end

local function wait_for(condition, what, milliseconds)
  assert(vim.wait(milliseconds or 3000, condition, 5), "fixture did not observe " .. what)
end

local function write_helper(lines)
  local path = runtime .. "/launcher"
  vim.fn.writefile(vim.list_extend({ "#!/bin/sh" }, lines), path)
  assert(vim.uv.fs_chmod(path, 448))
  return path
end

local function record(id, pid)
  return {
    family = "python", listen_on = address, kitty_pid = 900, interpreter_pid = pid or 1000 + id,
    window_id = id, platform_window_id = id, created_at = id, title = "dl-repl-" .. id,
    os_title = "dl-repl", tab_index = 1,
  }
end

local requested = {}
discovery.list = function(socket, id, callback)
  if socket ~= address then return callback({}) end
  list_count = list_count + 1
  local snapshot = vim.deepcopy(active)
  if id then
    requested[#requested + 1] = id
    snapshot = vim.tbl_filter(function(target) return target.window_id == id end, snapshot)
  end
  if not id and hold_next then
    hold_next = false
    held = function() callback(snapshot) end
  else
    callback(snapshot)
  end
end
discovery.sockets = function() return { address } end
rpc.request_async = function(_, _, _, callback) callback("In [1]:") end
rpc.request_pair = function() return true end
launch.watch = function() return nil end
focus.register_pair = function() end

local function setup()
  instances.setup(function() return "slime", "python" end, function() return false end)
  local spec = instances.spec()
  spec.title = "dl-repl"
  spec.listen_on = address
  return spec
end

local function controlled_launch()
  launch.start = function(_, _, callback) complete_launch = callback end
end

local function start_server(root_dir, target, value)
  local source = string.format("alpha = %d\nexec(open(%q).read())\ninput()\n", value,
    root_dir .. "/python/repl_peek_server.py")
  local process = vim.system({ "python3", "-c", source }, {
    stdin = true,
    env = { KITTY_PID = tostring(target.kitty_pid), KITTY_WINDOW_ID = tostring(target.window_id) },
  })
  children[#children + 1] = process
  local socket = paths.peek_socket(target)
  wait_for(function() return vim.uv.fs_stat(socket) end, "quiet listener")
  return process
end

local tests = {}

function tests.launcher_stdout()
  active = { record(1), record(12) }
  local spec = setup()
  spec.launcher = write_helper({ "printf 1", "sleep 0.20", "printf '2\\n'" })
  local target = instances.initialize(spec)
  check(target and target.window_id == 12 and vim.deep_equal(requested, { 12 }),
    "expected child 12 only, discovered " .. vim.inspect(requested))
end

function tests.listing_after_launch()
  active = { record(1) }
  local spec = setup()
  controlled_launch()
  vim.schedule(function()
    hold_next = true
    vim.api.nvim_exec_autocmds("FocusGained", {})
    assert(held and complete_launch)
    active = { record(1), record(2) }
    complete_launch(record(2))
  end)
  assert(instances.initialize(spec).window_id == 2, "fixture lost launch before the stale listing")
  held()
  local target = instances.binding()
  check(target and target.window_id == 2, "the held listing erased child 2")
end

function tests.peek_replacement()
  local old = start_server(root, record(2), 41)
  active = { record(2, old.pid) }
  local spec = setup()
  assert(instances.bind_existing(spec).interpreter_pid == old.pid)
  local pasted = 0
  package.loaded["repl.actions"] = {
    current_context = function() return { bufnr = spec.bufnr, family = "python" } end,
    resolve_backend = function() return "slime" end,
    run = function() pasted = pasted + 1 end,
  }
  local peek = require("repl.peek")
  assert(peek.peek({ expr = "alpha" }))
  wait_for(peek._test.painted, "positive control on old interpreter")
  old:write("\n")
  assert(old:wait(3000).code == 0)
  local replacement = start_server(root, record(2), 72)
  local marker = runtime .. "/replacement-evaluated"
  local before = list_count
  assert(instances.binding().interpreter_pid ~= replacement.pid)
  assert(peek.peek({ expr = string.format("open(%q, 'w').close() or alpha", marker) }))
  wait_for(function()
    return list_count > before or pasted > 0 or peek._test.painted() or vim.uv.fs_stat(marker)
  end, "terminal verdict on replacement peek")
  check(list_count > before and pasted == 0 and not peek._test.painted() and not vim.uv.fs_stat(marker),
    "old binding reached the replacement interpreter")
end

local function alive(pid)
  local result = vim.system({ "ps", "-o", "stat=", "-p", tostring(pid) }, { text = true }):wait()
  local state = vim.trim(result.stdout)
  return result.code == 0 and state ~= "" and state:sub(1, 1) ~= "Z"
end

function tests.launcher_deadline()
  local spec = setup()
  spec.launcher = write_helper({
    "if [ -f " .. helper_pids .. " ]; then printf '2\\n'; exit; fi",
    "sleep 120 &", "printf '%s\\n' $$ $! > " .. helper_pids, "wait",
  })
  local other_done, other, other_err
  local function join()
    if not vim.uv.fs_stat(helper_pids) then
      vim.defer_fn(join, 5)
      return
    end
    other, other_err = instances.initialize(spec)
    other_done = true
  end
  vim.schedule(join)
  local first, err = instances.initialize(spec)
  assert(other_done and vim.uv.fs_stat(helper_pids), "fixture did not join a running launcher")
  local pids = vim.fn.readfile(helper_pids)
  local live = vim.iter(pids):any(function(pid) return alive(tonumber(pid)) end)
  check(not first and not other and err and err == other_err and not live,
    string.format("waiter errors %s / %s, process group live=%s", tostring(err), tostring(other_err), tostring(live)))
  active = { record(2) }
  check((instances.initialize(spec) or {}).window_id == 2, "timed-out request blocked retry")
end

function tests.newer_bind()
  active = { record(1) }
  local spec = setup()
  controlled_launch()
  vim.schedule(function()
    assert(instances.bind_existing(spec).window_id == 1)
    assert(complete_launch)
    complete_launch(record(2))
  end)
  instances.initialize(spec)
  local target = instances.binding()
  check(target and target.window_id == 1, "older Initialize displaced explicit Bind")
end

function tests.fresh_bind()
  active = { record(1) }
  local spec = setup()
  assert(instances.bind_existing(spec).window_id == 1)
  active[2] = record(2)
  vim.api.nvim_feedkeys("2\n", "n", false)
  local target = instances.bind_existing(spec, true)
  check(target and target.window_id == 2, "the picker omitted the newly opened child 2")
end

function tests.failed_restart()
  active = { record(1) }
  local spec = setup()
  local original = assert(instances.bind_existing(spec))
  spec.restart_helper = write_helper({ "printf 'restart failed\\n' >&2", "exit 1" })
  local target, err = instances.restart(spec, original)
  assert(not target and err and err:find("restart failed", 1, true), "fixture did not fail the real helper")
  check(instances.binding() == original, "restart failure cleared the still-live original")
  active = {}
  instances.restart(spec, original)
  check(instances.binding() == nil, "restart failure kept an interpreter absent from the fresh listing")
end

print("PURPOSE " .. row .. " " .. assert(purposes[row]))
local ok, err = xpcall(assert(tests[row]), debug.traceback)
if vim.uv.fs_stat(helper_pids) then
  local pid = tonumber(vim.fn.readfile(helper_pids)[1])
  if pid and alive(pid) then vim.uv.kill(-pid, 9) end
end
for _, child in ipairs(children) do
  if alive(child.pid) then child:kill(9) end
  child:wait(3000)
end
if not ok then
  io.stderr:write(err .. "\n")
  vim.cmd.cquit()
end
print("PASS " .. row)
