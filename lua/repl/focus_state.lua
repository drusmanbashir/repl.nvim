local M = {}

local state_file = require("repl.paths").state_file
local uv = vim.uv

local function read_json(path)
  local file = io.open(path, "r")
  if not file then return end
  local data = file:read("*a")
  file:close()
  local ok, decoded = pcall(vim.json.decode, data)
  return ok and type(decoded) == "table" and decoded or nil
end

local function atomic_write_json(path, value)
  vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
  local temporary = path .. ".tmp." .. tostring(vim.fn.getpid())
  local ok = pcall(vim.fn.writefile, { vim.fn.json_encode(value) }, temporary)
  if ok and uv.fs_rename(temporary, path) then return true end
  uv.fs_unlink(temporary)
  return false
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

-- Kitty scrollback pagers share the same control socket as ordinary editors.
local function is_scrollback_pager()
  local marker = vim.env.KITTY_SCROLLBACK_NVIM
  return type(marker) == "string" and marker ~= "" and marker ~= "0"
end

local function claim(key, fields)
  if is_scrollback_pager() then return false end
  local source = editor_source()
  if not source then return false end
  fields.source = source
  fields.nvim_pid = vim.fn.getpid()
  fields.schema_version = 1
  fields.updated_at = os.time()
  return atomic_write_json(state_file() .. ".routes/" .. key .. ".json", fields)
end

function M.claim_route(target)
  local platform = tonumber(target.platform_window_id)
  local child = tonumber(target.window_id)
  if target.backend ~= "slime" or not platform or not child then return false end
  return claim(string.format("%d.%d", platform, child), { family = target.family })
end

function M.claim_lab_route(lab_window_id)
  local window_id = tonumber(lab_window_id)
  return window_id ~= nil and claim(string.format("lab.%d", window_id), { backend = "neopyter" })
end

local function cleanup_routes()
  local source = editor_source()
  if not source then
    return
  end
  for _, path in ipairs(vim.fn.glob(state_file() .. ".routes/*.json", false, true)) do
    local route = read_json(path)
    local candidate = route and route.source or nil
    if type(candidate) == "table"
      and tonumber(route.nvim_pid or "") == vim.fn.getpid()
      and candidate.listen_on == source.listen_on
      and tonumber(candidate.platform_window_id or "") == source.platform_window_id
      and tonumber(candidate.window_id or "") == source.window_id
    then
      uv.fs_unlink(path)
    end
  end
end

function M.read_state()
  return read_json(state_file()) or {}
end

function M.register_pair(spec, target)
  local source = editor_source()
  if not source or is_scrollback_pager() then return end
  local config = require("repl.config")
  local helper = vim.env.NVIM_SLIME_FOCUS_TARGET_HELPER or config.get().focus_target_helper
  if vim.fn.executable(helper) ~= 1 then return end
  source.nvim_pid = vim.fn.getpid()
  local seconds, microseconds = uv.gettimeofday()
  local entry = {
    family = spec.family,
    source = source,
    intent_ns = string.format("%d%06d000", seconds, microseconds),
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
  local path = state_file()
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
    generation = (tonumber(disk.generation) or 0) + 1,
    updated_at = updated_at,
    _source_targets = type(disk._source_targets) == "table" and disk._source_targets or {},
  })

  if record and source.kitty_listen_on and source.kitty_listen_on ~= "" then
    local key = table.concat({
      spec.family, source.kitty_listen_on, source.kitty_window_id or 0, source.platform_window_id or 0,
    }, "::")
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
