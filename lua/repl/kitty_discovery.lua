local M = {}
local rpc = require("repl.kitty_rpc")
local registry = require("repl.registry")

local r_programs = { R = true, arf = true, radian = true }
local sage_programs = { sage = true, ["sage-ipython"] = true }
local sage_modules = { sage = true, ["sage.cli"] = true, ["sage.cli.__main__"] = true }

local function program(argv)
  if not argv[1] then return end
  local name = vim.fs.basename(argv[1])
  if name:match("^python[%d.]*$") and argv[2] then
    if argv[2] == "-m" then
      name = sage_modules[argv[3]] and "sage" or argv[3]
    else
      name = vim.fs.basename(argv[2])
    end
  end
  return name
end

local function process_family(process)
  local argv = process.cmdline or {}
  local name = program(argv)
  if not name then return end
  if sage_programs[name] then return "sage" end
  if name == "ipython" or name == "IPython" or name:match("^ipython[%d.]+$") then return "python" end
  if r_programs[name] then return "r" end
  if name:match("^lua[%d.]*$") or name == "luajit" then return "lua" end
  if name:match("^octave%-cli[%d.%-]*$") or name == "octave"
    or (name == "octave-gui" and vim.list_contains(argv, "--no-gui"))
  then
    return "octave"
  end
end

local function interpreter(window)
  for _, process in ipairs(window.foreground_processes or {}) do
    local family = process_family(process)
    if family then return family, process.pid, process.cmdline[1] end
  end
  local family = process_family(window)
  if family then return family, window.pid, window.cmdline[1] end
end

function M.title_matches(candidate, base)
  local escaped = vim.pesc(base)
  return candidate == base or candidate:match("^" .. escaped .. "[%-%s]+%d+$") ~= nil
end

function M.compatible(target, spec)
  if target.family ~= spec.family then return false end
  if spec.namespace ~= "" and target.listen_on ~= spec.listen_on then return false end
  local executable = target.executable
  if spec.family == "python" and spec.env_prefix and executable and executable:sub(1, 1) == "/"
    and not vim.startswith(executable, spec.env_prefix .. "/")
  then
    return false
  end
  if M.title_matches(target.title, spec.title) then return true end
  if spec.family == "sage" then
    return target.listen_on == spec.listen_on and target.class == spec.window_class
  end
  return not target.title:match("%-repl[%-%s%d]*$") and M.title_matches(target.os_title, spec.title)
end

local function unpack_tree(payload, listen_on)
  local ok, tree = pcall(vim.json.decode, payload)
  if not ok or type(tree) ~= "table" then return nil, "Invalid Kitty window listing" end
  local records = {}
  for os_index, os_window in ipairs(tree) do
    for tab_index, tab in ipairs(os_window.tabs) do
      for child_index, window in ipairs(tab.windows) do
        local family, interpreter_pid, executable = interpreter(window)
        local env = window.env or {}
        records[#records + 1] = {
          family = family,
          listen_on = listen_on,
          kitty_pid = tonumber(env.KITTY_PID),
          interpreter_pid = interpreter_pid,
          executable = executable,
          window_id = window.id,
          platform_window_id = os_window.platform_window_id,
          created_at = window.created_at,
          title = window.title or "",
          os_title = os_window.wm_name or "",
          class = os_window.wm_class,
          os_index = os_index,
          tab_index = tab_index,
          child_index = child_index,
        }
      end
    end
  end
  table.sort(records, function(a, b)
    if a.tab_index ~= b.tab_index then return a.tab_index < b.tab_index end
    if a.os_index ~= b.os_index then return a.os_index < b.os_index end
    return a.child_index < b.child_index
  end)
  return records
end

function M.list(listen_on, child_id, callback)
  local payload = { all_env_vars = true, match = child_id and "id:" .. child_id or nil }
  rpc.request_async(listen_on, "ls", payload, function(raw, err)
    if not raw then return callback(nil, err) end
    callback(unpack_tree(raw, listen_on))
  end)
end

function M.label(record)
  local label = registry.strategy(record.family).label
  if record.family ~= "python" then
    return (record.os_title ~= "" and record.os_title or record.title) .. " " .. label
  end
  local parts = {}
  if record.os_title ~= "" then parts[#parts + 1] = record.os_title end
  parts[#parts + 1] = "tab " .. record.tab_index
  if record.title ~= "" and not record.title:find("IPython", 1, true) then
    parts[#parts + 1] = record.title
  end
  return table.concat(parts, " - ") .. " " .. label
end

function M.sockets(primary)
  local sockets, seen = {}, {}
  local function add(socket)
    if socket and socket ~= "" and not seen[socket] then
      sockets[#sockets + 1] = socket
      seen[socket] = true
    end
  end
  add(primary)
  local runtime = require("repl.paths").runtime_dir()
  for _, pattern in ipairs({ "/*kitty*.sock", "/kitty-scrollback.sock-*" }) do
    for _, path in ipairs(vim.fn.glob(runtime .. pattern, false, true)) do
      add("unix:" .. path)
    end
  end
  return sockets
end

return M
