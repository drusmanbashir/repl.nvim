local M = {}
local rpc = require("repl.kitty_rpc")
local discovery = require("repl.kitty_discovery")
local config = require("repl.config")
local specs = require("repl.specs")
local paths = require("repl.paths")

local timeout = 15000
local prompts = {
  python = "In %[%d+%]:",
  octave = "octave:1>",
  sage = "sage: ",
}
local restart_command = {
  octave = 'builtin ("exec", "/bin/bash", {"-lc", %s});\r',
  sage = 'import os; os.execv("/bin/bash", ["/bin/bash", "-lc", %s])\r',
}

local function log(line)
  local path = vim.env.DL_REPL_LOG_FILE or (vim.fn.stdpath("log") .. "/dl-repl.log")
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  local handle = io.open(path, "a")
  if handle then
    handle:write(os.date("%Y-%m-%dT%H:%M:%S") .. " " .. line:gsub("%s+", " ") .. "\n")
    handle:close()
  end
end

local function notify_failure(message)
  vim.notify(message, vim.log.levels.WARN)
  log("failure " .. message)
end

function M.title(record, title)
  local match = "id:" .. record.window_id
  local _, err = rpc.request_pair(record.listen_on,
    { "set-window-title", { match = match, title = title } },
    { "set-tab-title", { match = "window_id:" .. record.window_id, title = title } })
  if not paths.is_darwin() then
    local helper = config.root() .. "/bin/repl-x11-title"
    local result = vim.system({ helper, tostring(record.platform_window_id), title }, { text = true }):wait()
    if result.code ~= 0 then err = vim.trim(result.stderr) end
  end
  if err then vim.notify(err, vim.log.levels.WARN) end
end

local function before_deadline(deadline, retry, fail)
  if vim.uv.hrtime() / 1e6 < deadline then
    vim.defer_fn(retry, 40)
  else
    fail()
  end
end

local function confirm_prompt(spec, target, callback, cancelled)
  local pattern = prompts[spec.family]
  if not pattern then return callback(target) end
  local deadline = vim.uv.hrtime() / 1e6 + timeout
  local function poll()
    rpc.request_async(target.listen_on, "get-text", { match = "id:" .. target.window_id, extent = "screen" },
      function(text)
        if cancelled and cancelled() then return end
        if type(text) == "string" and text:match(pattern) then return callback(target) end
        before_deadline(deadline, poll, function()
          if spec.family == "python" then
            log("timeout waiting for IPython prompt on " .. target.listen_on .. " id=" .. target.window_id)
            callback(target)
          else
            callback(nil, "Interpreter did not reach a prompt")
          end
        end)
      end)
  end
  poll()
end

local function confirm(spec, child_id, callback, previous_pid, cancelled)
  local deadline = vim.uv.hrtime() / 1e6 + timeout
  local function poll()
    discovery.list(spec.listen_on, child_id, function(records)
      if cancelled and cancelled() then return end
      local record = records and records[1]
      if record and record.window_id == child_id and record.kitty_pid
        and record.interpreter_pid and record.interpreter_pid ~= previous_pid
        and discovery.compatible(record, spec)
      then
        confirm_prompt(spec, record, callback, cancelled)
        return
      end
      before_deadline(deadline, poll, function()
        callback(nil, "Kitty child " .. child_id .. " did not report a matching interpreter")
      end)
    end)
  end
  poll()
end

function M.start(spec, title, callback)
  if vim.fn.executable(spec.launcher) ~= 1 then
    return callback(nil, "REPL launcher not found: " .. spec.launcher)
  end
  local helper = config.root() .. "/bin/repl-x11-title"
  if not paths.is_darwin() and (tonumber(vim.env.WINDOWID) or (vim.env.WAYLAND_DISPLAY or "") == "")
    and vim.fn.executable(helper) ~= 1
  then
    return callback(nil, "Build the X11 title helper with make -C " .. config.root() .. "/bin repl-x11-title")
  end

  local bufname = vim.api.nvim_buf_get_name(0)
  local message = "Launching " .. title .. " for " .. bufname
  vim.notify(message, vim.log.levels.INFO)
  local slot = title:match("%-(%d+)$") or "?"
  log("launch " .. title .. " slot=" .. slot .. " buf=" .. bufname .. " launcher=" .. spec.launcher)
  local done, deadline, pid, exited, stdout_complete
  local stderr = ""
  local function finish(record, err)
    if done then return end
    done = true
    if deadline and not deadline:is_closing() then deadline:close() end
    if err then
      if pid and (not exited or not stdout_complete) then vim.uv.kill(-pid, 9) end
      notify_failure(err)
    end
    callback(record, err)
  end
  local job = vim.fn.jobstart({ spec.launcher }, {
    detach = true,
    clear_env = true,
    stdout_buffered = true,
    stderr_buffered = true,
    env = specs.child_env(spec, title),
    on_stdout = function(_, data)
      stdout_complete = true
      if done then return end
      local child_id = tonumber(table.concat(data, "\n"):match("^([1-9]%d*)\n?$"))
      if not child_id then return finish(nil, spec.launcher .. " did not return one positive Kitty child ID") end
      confirm(spec, child_id, function(record, err)
        if not record then return finish(nil, err) end
        M.title(record, title)
        record.title = title
        finish(record)
      end, nil, function() return done end)
    end,
    on_stderr = function(_, data) stderr = vim.trim(table.concat(data, "\n")) end,
    on_exit = function(_, code)
      exited = true
      if stderr:find("repl-launch: could not place ", 1, true) then notify_failure(stderr) end
      if code ~= 0 then log(spec.launcher .. " exited " .. code .. " " .. stderr) end
    end,
  })
  if job <= 0 then return finish(nil, "Could not start " .. spec.launcher) end
  pid = vim.fn.jobpid(job)
  deadline = vim.defer_fn(function()
    finish(nil, "REPL launch timed out: " .. spec.launcher)
  end, 31000)
end

function M.reap_peek_sockets(files)
  if #files == 0 then return end
  local python = vim.uv.os_uname().sysname == "Linux" and "/usr/bin/python3" or "python3"
  local command = { python, config.root() .. "/python/repl_peek_server.py", "--reap-peek-sockets" }
  return vim.fn.jobstart(vim.list_extend(command, files))
end

function M.watch(target, on_exit)
  return vim.fn.jobstart({ config.root() .. "/bin/repl-launch", "--watch-process", tostring(target.interpreter_pid) }, {
    on_exit = function(_, code)
      if code == 0 then on_exit() end
    end,
  })
end

function M.restart(spec, target, callback)
  if spec.family == "python" then
    local result = vim.system(
      { spec.restart_helper, "kitty", target.listen_on, tostring(target.window_id) },
      { env = specs.child_env(spec), clear_env = true, text = true }
    ):wait()
    local detail = vim.trim((result.stdout or "") .. (result.stderr or ""))
    vim.notify(detail, result.code == 0 and vim.log.levels.INFO or vim.log.levels.ERROR)
    if result.code ~= 0 then return callback(nil, detail) end
  else
    local listen, id = target.listen_on, target.window_id
    local previous = rpc.get_text(listen, id, "screen")
    local interrupt = spec.family == "sage" and "\3\r" or "\3"
    local ok, err = rpc.send_text(listen, id, interrupt)
    if not ok then return callback(nil, err) end
    local idle_pattern = spec.family == "sage" and "sage:%s*$" or "octave:%d+>%s*$"
    local idle = vim.wait(timeout, function()
      local screen = rpc.get_text(listen, id, "screen")
      return screen and screen ~= previous and screen:match(idle_pattern)
    end, 100)
    if not idle then return callback(nil, "Interpreter did not return to its prompt") end
    -- Keep the Kitty child alive as a shell and start a new interpreter PID.
    local command = vim.json.encode(spec.start_command .. "; exit $?")
    local restarted, failure = rpc.send_text(listen, id, restart_command[spec.family]:format(command))
    if not restarted then return callback(nil, failure) end
  end
  local same_window = vim.tbl_extend("force", spec, { listen_on = target.listen_on })
  confirm(same_window, target.window_id, callback, target.interpreter_pid)
end

return M
