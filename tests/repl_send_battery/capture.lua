-- REPL send battery, capture half (REPL_ROUTING.md § `M-x` cell-send contract).
--
-- PURPOSE: hands the IPython judge exactly the bytes the editor's real send
-- route gives kitty for one fixture case -- the standalone plugin's direct setup, the real keymaps (<M-x>, <M-X>, visual <M-e>), the
-- real router, cell/section readers, formatter and vim-slime kitty target. The
-- route stops at the Kitty remote-control socket, served by fake_kitty.py
-- (--battery-serve), which records each send-text call's bytes.
--
-- Arranged, not exercised: the REPL is bound before sending (the fake tree supplies a
-- fake window) so no window discovery or launch runs. Keys are fed through the
-- mapping table, not typed in a terminal: key delivery is out of scope here.
--
-- Env: BATTERY_PLUGIN_ROOT (plugin under test), BATTERY_VIM_SLIME_ROOT (installed
-- vim-slime, read-only), BATTERY_LANGKIT_ROOT (langkit.nvim, read-only),
-- BATTERY_PARSER_DIR (runtime dir holding parser/python.so), BATTERY_CASES (cases.json), BATTERY_CASE_ID,
-- BATTERY_FIXTURE (private copy of the fixture), BATTERY_CAPTURE_DIR,
-- BATTERY_FAKE_TREE, BATTERY_WORK.
local env = function(name)
  local value = os.getenv(name)
  assert(value and value ~= "", "capture.lua: missing env " .. name)
  return value
end

local PLUGIN_ROOT = env("BATTERY_PLUGIN_ROOT")
local VIM_SLIME_ROOT = env("BATTERY_VIM_SLIME_ROOT")
local LANGKIT_ROOT = env("BATTERY_LANGKIT_ROOT")
local PARSER_DIR = env("BATTERY_PARSER_DIR")
local CAPTURE_DIR = env("BATTERY_CAPTURE_DIR")
local WORK = env("BATTERY_WORK")
local manifest = { case = env("BATTERY_CASE_ID"), steps = {}, notifications = {} }

local function write_manifest()
  local fh = assert(io.open(CAPTURE_DIR .. "/manifest.json", "w"))
  fh:write(vim.json.encode(manifest))
  fh:close()
end

local function send_files()
  local out = {}
  for _, name in ipairs(vim.fn.readdir(CAPTURE_DIR)) do
    if name:match("^send%-%d+%.bin$") then
      out[#out + 1] = name
    end
  end
  table.sort(out)
  return out
end

local function find_case()
  local fh = assert(io.open(env("BATTERY_CASES"), "r"))
  local cases = vim.json.decode(fh:read("*a"))
  fh:close()
  for _, case in ipairs(cases.cases) do
    if case.id == manifest.case then
      return case
    end
  end
  error("capture.lua: no case " .. manifest.case .. " in cases.json")
end

local function load_route()
  vim.opt.rtp:prepend(PLUGIN_ROOT)
  vim.opt.rtp:prepend(VIM_SLIME_ROOT)
  -- <M-y> picks its code unit with langkit.nvim over the installed python parser.
  vim.opt.rtp:prepend(LANGKIT_ROOT)
  vim.opt.rtp:prepend(PARSER_DIR)
  vim.cmd.runtime("plugin/slime.vim")
  vim.cmd.runtime("plugin/langkit.lua")
  require("repl").setup()
  require("repl.slime").setup()
end

local function start_fake_socket(listen_on)
  local path = listen_on:match("^unix:(.+)$")
  assert(path and path:sub(1, 1) ~= "@", "capture.lua: needs a filesystem Kitty socket, got " .. tostring(listen_on))
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  vim.fn.jobstart({ env("NVIM_SLIME_KITTY_BIN"), "--battery-serve", path })
  assert(vim.wait(5000, function() return vim.uv.fs_stat(path) ~= nil end, 20), "capture.lua: fake Kitty socket never appeared")
end

--- The fake socket writes a send file when the editor's connection closes,
--- after the editor's own write completed: wait for it, then for quiet.
local function settle_sends(before)
  vim.wait(1500, function() return #send_files() > before end, 20)
  local count = #send_files()
  while vim.wait(200, function() return #send_files() ~= count end, 20) do
    count = #send_files()
  end
end

local function bind_fake_repl()
  -- Bind through the public association path before timing the payload.
  local spec = require("repl.specs").resolve("python")
  local tree = {
    {
      id = 1,
      platform_window_id = 4242,
      wm_name = spec.title .. "-1",
      wm_class = spec.window_class,
      tabs = {
        {
          title = spec.title .. "-1",
          windows = { {
            id = 7, title = spec.title .. "-1", pid = 1, created_at = 1,
            env = { KITTY_PID = "2" }, cmdline = { "ipython" }, foreground_processes = {},
          } },
        },
      },
    },
  }
  local fh = assert(io.open(env("BATTERY_FAKE_TREE"), "w"))
  fh:write(vim.json.encode(tree))
  fh:close()
  start_fake_socket(spec.listen_on)
  local inventory = require("repl.instances")
  assert(inventory.bind_existing(inventory.spec()), "capture.lua: fake Kitty target was not bound")
  manifest.binding = { title = spec.title, listen_on = spec.listen_on }
end

local function run_step(index, step)
  if step.cursor then
    vim.api.nvim_win_set_cursor(0, { step.cursor[1], step.cursor[2] or 0 })
  end
  local before_files = send_files()
  local before_cursor = vim.api.nvim_win_get_cursor(0)
  vim.v.errmsg = ""
  vim.api.nvim_feedkeys(vim.keycode(step.keys), "mtx", false)
  settle_sends(#before_files)
  local after_files = send_files()
  local sends = {}
  for i = #before_files + 1, #after_files do
    sends[#sends + 1] = after_files[i]
  end
  manifest.steps[index] = {
    keys = step.keys,
    cursor_before = before_cursor,
    cursor_after = vim.api.nvim_win_get_cursor(0),
    sends = sends,
    errmsg = vim.v.errmsg,
  }
end

local function main()
  local default_notify = vim.notify
  vim.notify = function(msg, level, opts)
    manifest.notifications[#manifest.notifications + 1] = { msg = tostring(msg), level = level }
    return default_notify(msg, level, opts)
  end
  load_route()
  local case = find_case()
  vim.cmd.edit(vim.fn.fnameescape(env("BATTERY_FIXTURE")))
  vim.bo.filetype = "python"
  bind_fake_repl()
  for index, step in ipairs(case.steps) do
    run_step(index, step)
  end
end

local ok, err = xpcall(main, debug.traceback)
if not ok then
  manifest.error = tostring(err)
end
write_manifest()
vim.cmd(ok and "qall!" or "cquit 1")
