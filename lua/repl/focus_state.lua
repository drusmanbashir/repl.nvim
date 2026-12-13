local M = {}

local repl_paths = require("repl.paths")
local uv = vim.uv or vim.loop

local function focus_state_path()
  return repl_paths.state_file()
end

local function source_key(family)
  local listen_on = vim.env.KITTY_LISTEN_ON
  if type(listen_on) ~= "string" or listen_on == "" then
    return nil
  end
  local window_id = tonumber(vim.env.KITTY_WINDOW_ID or "") or 0
  local platform_window_id = tonumber(vim.env.WINDOWID or "") or 0
  return table.concat({ family or "", listen_on, tostring(window_id), tostring(platform_window_id) }, "::")
end

local function read_json(path)
  if vim.fn.filereadable(path) ~= 1 then
    return nil
  end
  local lines = vim.fn.readfile(path)
  if not lines or not lines[1] or lines[1] == "" then
    return nil
  end
  local ok, decoded = pcall(vim.fn.json_decode, table.concat(lines, "\n"))
  return ok and type(decoded) == "table" and decoded or nil
end

local function atomic_write_json(path, value)
  vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
  local temporary = path .. ".tmp." .. tostring(vim.fn.getpid())
  local ok_write = pcall(vim.fn.writefile, { vim.fn.json_encode(value) }, temporary)
  if not ok_write then
    return false
  end
  local ok_rename, renamed = pcall(uv.fs_rename, temporary, path)
  if not ok_rename or not renamed then
    pcall(os.remove, temporary)
    return false
  end
  return true
end

local function editor_source()
  local listen_on = vim.env.KITTY_LISTEN_ON
  local platform_window_id = tonumber(vim.env.WINDOWID or "")
  local window_id = tonumber(vim.env.KITTY_WINDOW_ID or "")
  if type(listen_on) ~= "string" or listen_on == "" or not platform_window_id or not window_id then
    return nil
  end
  return {
    listen_on = listen_on,
    platform_window_id = platform_window_id,
    window_id = window_id,
  }
end

local function route_path(target)
  local platform_window_id = tonumber(target.platform_window_id or "")
  local window_id = tonumber(target.window_id or "")
  if not platform_window_id or not window_id then
    return nil
  end
  return string.format("%s.routes/%d.%d.json", focus_state_path(), platform_window_id, window_id)
end

--- True when this Neovim is the kitty-scrollback pager rather than an editor.
--- Guarded at both durable-state chokepoints: slime and r-nvim publish, and
--- binds, sends, and successful focus actions claim routes, so per-caller
--- checks would miss a path. A pager must stamp neither focus state nor route;
--- doing so repoints M-h / dl-repl at whatever family the scrollback buffer
--- happens to have.
---
--- The marker is the env var the kitty_scrollback_nvim kitten exports into the
--- pager it launches, never the control socket's name. The socket name is a
--- per-host kitty.conf setting, not a pager property: Sinclair's kitty.conf sets
--- `listen_on unix:/run/user/1000/kitty-scrollback.sock` for EVERY kitty window,
--- so a name test classified every editor on that host as a pager and silently
--- disabled focus publishing there -- M-h / dl-repl never saw a target, and the
--- python-buffer gate read a backend-less state and fail-opened under iron.
--- (On this Mac the same test was inert: kitty.conf uses kitty-focus.sock, so it
--- never fired, which is why only the live Sinclair oracle caught it.)
local function is_scrollback_pager()
  local marker = vim.env.KITTY_SCROLLBACK_NVIM
  return type(marker) == "string" and marker ~= "" and marker ~= "0"
end

function M.claim_route(target)
  if is_scrollback_pager() then
    return false
  end
  local path = route_path(target)
  local source = editor_source()
  if target.backend ~= "slime" or not path or not source then
    return false
  end
  return atomic_write_json(path, {
    family = target.family,
    nvim_pid = vim.fn.getpid(),
    schema_version = 1,
    source = source,
    updated_at = os.time(),
  })
end

--- The way back from a raised JupyterLab browser window.
---
--- Same registry, same `source` shape, and therefore the same reader
--- (`bin/kitty_focus_slime_source.py` hands both kinds to one `focus_entry`):
--- reverse routes keep ONE writer, which is this module. Only the key differs,
--- because a browser window is an X11 window with no kitty child behind it --
--- `lab.<x11-window-id>.json` beside the kitty `<platform>.<child>.json`.
---
--- Written only by a `<M-h>` raise that succeeded; `cleanup_routes` sweeps it
--- with the rest when this editor exits.
---@param lab_window_id string|number  the raised browser window's X11 id
---@return boolean claimed
function M.claim_lab_route(lab_window_id)
  if is_scrollback_pager() then
    return false
  end
  local window_id = tonumber(lab_window_id or "")
  local source = editor_source()
  if not window_id or not source then
    return false
  end
  return atomic_write_json(string.format("%s.routes/lab.%d.json", focus_state_path(), window_id), {
    backend = "neopyter",
    nvim_pid = vim.fn.getpid(),
    schema_version = 1,
    source = source,
    updated_at = os.time(),
  })
end

local function cleanup_routes()
  local source = editor_source()
  if not source then
    return
  end
  for _, path in ipairs(vim.fn.glob(focus_state_path() .. ".routes/*.json", false, true)) do
    local route = read_json(path)
    local candidate = route and route.source or nil
    if type(candidate) == "table"
      and tonumber(route.nvim_pid or "") == vim.fn.getpid()
      and candidate.listen_on == source.listen_on
      and tonumber(candidate.platform_window_id or "") == source.platform_window_id
      and tonumber(candidate.window_id or "") == source.window_id
    then
      pcall(os.remove, path)
    end
  end
end

function M.read_state()
  return read_json(focus_state_path()) or {}
end

function M.register_pair(spec, target)
  local source = editor_source()
  if not source or is_scrollback_pager() then return end
  local config = require("repl.config")
  local helper = vim.env.NVIM_SLIME_FOCUS_TARGET_HELPER or config.get().focus_target_helper
  if vim.fn.executable(helper) ~= 1 then return end
  local entry = {
    family = spec.family,
    source = source,
    target = {
      family = spec.family,
      listen_on = target.listen_on,
      window_id = target.window_id,
      platform_window_id = target.platform_window_id,
    },
  }
  local output = vim.fn.system({ helper, "--register" }, vim.json.encode(entry))
  if vim.v.shell_error ~= 0 then
    vim.notify("Could not register slime source focus pair: " .. vim.trim(output), vim.log.levels.WARN)
  end
end

function M.configure_buffer(spec, record)
  if spec.kitty then
    vim.b[spec.bufnr].slime_config = record and {
      family = spec.family,
      listen_on = record.listen_on,
      window_id = record.window_id,
    } or nil
  end
end

local committed = {}

function M.publish(spec, record, force)
  if is_scrollback_pager() then return end
  local path = focus_state_path()
  local previous = committed[path]
  local bufnr = spec.bufnr
  local source = {
    nvim_server = vim.v.servername,
    buffer_id = bufnr,
    filetype = vim.bo[bufnr].filetype,
    nvim_pid = vim.fn.getpid(),
    path = vim.api.nvim_buf_get_name(bufnr),
    project_root = spec.project_root,
    kitty_listen_on = vim.env.KITTY_LISTEN_ON,
    kitty_window_id = tonumber(vim.env.KITTY_WINDOW_ID),
    platform_window_id = tonumber(vim.env.WINDOWID),
  }
  local binding = {
    status = record and "ready" or "unbound",
    bound_at = record and record.bound_at,
    fingerprint = record and spec.fingerprint,
    listen_on = record and record.listen_on,
    window_id = record and record.window_id,
    platform_window_id = record and record.platform_window_id,
    kitty_pid = record and record.kitty_pid,
    interpreter_pid = record and record.interpreter_pid,
  }
  local policy = {
    backend = spec.backend,
    family = spec.family,
    namespace = spec.namespace,
    env_name = spec.env_name,
    env_prefix = spec.env_prefix,
    executable = spec.executable,
    fingerprint = spec.fingerprint,
    launcher = spec.launcher,
    socket = spec.listen_on,
    start_command = spec.start_command,
    title_base = spec.title,
    window_class = spec.window_class,
  }
  local projection = { source = source, repl_spec = policy, binding = binding, schema_version = 2 }
  if not force and previous and vim.deep_equal(previous.projection, projection) then
    return
  end

  local disk = M.read_state()
  local updated_at = os.time()
  local state = vim.tbl_extend("force", projection, {
    backend = spec.backend,
    family = spec.family,
    namespace = spec.namespace,
    nvim_pid = source.nvim_pid,
    target = record and "kitty",
    listen_on = binding.listen_on,
    window_id = binding.window_id,
    platform_window_id = binding.platform_window_id,
    sender_listen_on = source.kitty_listen_on,
    sender_platform_window_id = source.platform_window_id,
    sender_window_id = source.kitty_window_id,
    publisher = "nvim",
    generation = (tonumber(disk.generation) or 0) + 1,
    updated_at = updated_at,
    _source_targets = type(disk._source_targets) == "table" and disk._source_targets or {},
  })

  local key = record and source_key(spec.family)
  if key then
    state._source_targets[key] = {
      backend = spec.backend, family = spec.family, listen_on = binding.listen_on,
      window_id = binding.window_id, platform_window_id = binding.platform_window_id, updated_at = updated_at,
    }
  end
  local context = vim.tbl_extend("force", projection, { generation = state.generation, updated_at = updated_at })
  vim.b[bufnr].ub_repl_context = context
  M.configure_buffer(spec, record)
  if atomic_write_json(path, state) then committed[path] = { projection = projection } end
end

local focus_group = vim.api.nvim_create_augroup("ub_repl_focus_state", { clear = true })
vim.api.nvim_create_autocmd("VimLeavePre", {
  group = focus_group,
  callback = cleanup_routes,
})

return M
