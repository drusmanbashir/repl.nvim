local M = {}
local discovery = require("repl.kitty_discovery")
local launch = require("repl.kitty_launch")
local focus_state = require("repl.focus_state")
local specs = require("repl.specs")
local paths = require("repl.paths")
local registry = require("repl.registry")

local sockets, buffers, choices, launches = {}, {}, {}, {}
local sequence = 0
local policy, in_lab
local seeded, namespace
local active_buffer, source_generation

local function next_generation()
  sequence = sequence + 1
  return sequence
end

local function source(bufnr)
  local entry = buffers[bufnr]
  if not entry then
    entry = { inherit_allowed = true }
    buffers[bufnr] = entry
  end
  return entry
end

local function member(entry, record)
  if entry.record then entry.record.members[entry.spec.bufnr] = nil end
  entry.record = record
  if record then record.members[entry.spec.bufnr] = true end
end

local function ready(record)
  return record and record.state == "confirmed"
end

function M.binding(bufnr)
  local entry = buffers[bufnr or vim.api.nvim_get_current_buf()]
  local record = entry and entry.record
  return ready(record) and record or nil
end

local function project(entry, force)
  if not entry.spec or entry.spec.bufnr ~= vim.api.nvim_get_current_buf() then return end
  local record = M.binding(entry.spec.bufnr)
  focus_state.publish(entry.spec, record, force)
end

local function retire(record)
  if record.state ~= "dead" and record.kitty_pid and record.interpreter_pid then
    local socket = paths.peek_socket(record)
    if vim.uv.fs_stat(socket) then launch.reap_peek_sockets({ socket }) end
  end
  record.state = "dead"
  record.generation = next_generation()
  if record.monitor then
    vim.fn.jobstop(record.monitor)
    record.monitor = nil
  end
  for bufnr in pairs(record.members) do
    local entry = buffers[bufnr]
    member(entry, nil)
    project(entry)
  end
end

local function same_process(left, right)
  return left.kitty_pid == right.kitty_pid and left.created_at == right.created_at
    and left.interpreter_pid == right.interpreter_pid
end

local function socket_state(address)
  local state = sockets[address]
  if not state then
    state = { records = {}, order = {}, revision = 0 }
    sockets[address] = state
  end
  return state
end

local function watch(state, observation)
  if observation.monitor then return end
  local generation = observation.generation
  observation.monitor = launch.watch(observation, function()
    if observation.generation == generation then
      observation.monitor = nil
      state.revision = state.revision + 1
      retire(observation)
    end
  end)
end

local function store(state, observation, origin)
  local old = state.records[observation.window_id]
  if old and old.state ~= "dead" and same_process(old, observation) then
    old.title, old.os_title, old.class = observation.title, observation.os_title, observation.class
    if old.state == "uncertain" then
      old.state = observation.family and observation.interpreter_pid and observation.kitty_pid
        and "confirmed" or "unready"
    end
    if origin == "own" then
      old.origin = origin
      watch(state, old)
    end
    return old
  end
  if old then retire(old) end
  observation.members = {}
  observation.state = observation.family and observation.interpreter_pid and observation.kitty_pid
    and "confirmed" or "unready"
  observation.origin = origin
  observation.backend = "slime"
  observation.bound_at = os.time()
  observation.generation = next_generation()
  state.records[observation.window_id] = observation
  if origin == "own" then watch(state, observation) end
  return observation
end

local function reconcile(state, snapshot)
  if not snapshot then
    for _, old in pairs(state.records) do
      if old.state ~= "dead" then old.state = "uncertain" end
    end
    return
  end
  local order, seen = {}, {}
  for _, observation in ipairs(snapshot) do
    local record = store(state, observation, "found")
    order[#order + 1] = record
    seen[record.window_id] = true
  end
  for id, record in pairs(state.records) do
    if not seen[id] then
      retire(record)
      state.records[id] = nil
    end
  end
  state.order = order
end

local function request_listing(address, state, ticket)
  local revision = state.revision
  discovery.list(address, nil, function(snapshot, err)
    if state.revision ~= revision then
      request_listing(address, state, ticket)
      return
    end
    reconcile(state, snapshot)
    state.pending, ticket.done, ticket.err = nil, true, err
    local entry = buffers[vim.api.nvim_get_current_buf()]
    if entry then project(entry) end
  end)
end

local function refresh(address)
  local state = socket_state(address)
  if state.pending then return state.pending end
  local ticket = {}
  state.pending = ticket
  request_listing(address, state, ticket)
  return ticket
end

local function seed(spec)
  if seeded or not spec.listen_on then return end
  seeded = true
  for _, family in ipairs(paths.families) do refresh(paths.socket(family)) end
  for _, address in ipairs(discovery.sockets(spec.listen_on)) do refresh(address) end
end

local function prepare(bufnr)
  local entry = source(bufnr)
  if entry.spec and not entry.dirty then return entry.spec end
  local backend, family = policy(bufnr)
  local spec = specs.resolve(family, backend, bufnr)
  spec.bufnr = bufnr
  spec.kitty = vim.g.slime_target == "kitty"
  spec.in_lab = in_lab(bufnr)
  if spec.in_lab then spec.kitty = false end
  if entry.spec and entry.spec.family ~= "other" and entry.spec.fingerprint ~= spec.fingerprint then
    entry.inherit_allowed = false
    member(entry, nil)
  elseif entry.record and not spec.kitty then
    member(entry, nil)
  end
  entry.spec, entry.dirty = spec, false
  if vim.bo[bufnr].buftype == "" and registry.strategy(family) then seed(spec) end
  return spec
end

function M.spec()
  return prepare(vim.api.nvim_get_current_buf())
end

local function inherit(entry)
  local spec = entry.spec
  if not entry.inherit_allowed or not spec.kitty or spec.backend ~= "slime" or spec.in_lab then return end
  local record = choices[spec.fingerprint]
  if ready(record) and not entry.record then member(entry, record) end
end

local function enter(force)
  local bufnr = vim.api.nvim_get_current_buf()
  if active_buffer ~= bufnr then
    active_buffer, source_generation = bufnr, next_generation()
  end
  if vim.bo[bufnr].buftype ~= "" then return end
  local current_namespace = paths.namespace()
  if namespace ~= current_namespace then
    M.invalidate()
    namespace = current_namespace
  end
  prepare(bufnr)
  local entry = buffers[bufnr]
  inherit(entry)
  project(entry, force)
end

function M.source_generation()
  return source_generation
end

function M.invalidate(bufnr)
  if bufnr then
    local entry = buffers[bufnr]
    if entry then entry.dirty = true end
    return
  end
  for id in pairs(buffers) do M.invalidate(id) end
end

function M.setup(read_policy, lab_buffer)
  if policy then return end
  policy, in_lab = read_policy, lab_buffer
  local group = vim.api.nvim_create_augroup("repl_instances", { clear = true })
  vim.api.nvim_create_autocmd({ "FileType", "BufFilePost" }, {
    group = group,
    callback = function(event)
      M.invalidate(event.buf)
      if event.buf == vim.api.nvim_get_current_buf() then
        if event.event == "BufFilePost" then source_generation = next_generation() end
        enter()
      end
    end,
  })
  vim.api.nvim_create_autocmd("BufEnter", { group = group, callback = function() enter() end })
  vim.api.nvim_create_autocmd("FocusGained", {
    group = group,
    callback = function()
      enter(true)
      for address in pairs(sockets) do refresh(address) end
    end,
  })
  vim.api.nvim_create_autocmd({ "DirChanged", "User" }, {
    group = group,
    pattern = { "*", "ReplSpecInvalidated" },
    callback = function(event)
      if event.event == "DirChanged" or event.match == "ReplSpecInvalidated" then
        M.invalidate()
        enter(true)
      end
    end,
  })
  vim.api.nvim_create_autocmd("BufWipeout", {
    group = group,
    callback = function(event)
      local entry = buffers[event.buf]
      if entry then member(entry, nil) end
      buffers[event.buf] = nil
    end,
  })
  enter()
end

function M.observations()
  local records = {}
  for _, state in pairs(sockets) do
    vim.list_extend(records, state.order)
  end
  return records
end

local function candidates(spec)
  local matches = {}
  local function add(state)
    for _, record in ipairs(state.order) do
      if ready(record) and discovery.compatible(record, spec) then matches[#matches + 1] = record end
    end
  end
  if sockets[spec.listen_on] then add(sockets[spec.listen_on]) end
  local addresses = vim.tbl_keys(sockets)
  table.sort(addresses)
  for _, address in ipairs(addresses) do
    if address ~= spec.listen_on then add(sockets[address]) end
  end
  return matches
end

local function pick(spec, matches, force)
  if #matches == 1 and not force then return matches[1] end
  if #matches == 0 then return end
  local choices_text = { "Select " .. registry.strategy(spec.family).label .. " session:" }
  for index, record in ipairs(matches) do
    choices_text[#choices_text + 1] = string.format("%d. %s", index, discovery.label(record))
  end
  return matches[vim.fn.inputlist(choices_text)]
end

local function bind(spec, record)
  local entry = buffers[spec.bufnr]
  if not entry or entry.spec ~= spec or entry.dirty or not ready(record) then return end
  if entry.record ~= record then
    member(entry, record)
    focus_state.configure_buffer(spec, record)
    watch(socket_state(record.listen_on), record)
    choices[spec.fingerprint] = record
    record.fingerprint = spec.fingerprint
    focus_state.register_pair(spec, record)
    project(entry)
    vim.api.nvim_exec_autocmds("User", { pattern = "ReplChanged", modeline = false, data = {
      backend = spec.backend, family = spec.family, target = "kitty",
      listen_on = record.listen_on, window_id = record.window_id,
    } })
  end
  focus_state.claim_route(record)
  return record
end

local function select_record(spec, force)
  local matches = candidates(spec)
  if #matches == 0 then
    local ticket = refresh(spec.listen_on)
    vim.wait(2100, function() return ticket.done end, 5)
    matches = candidates(spec)
  end
  return pick(spec, matches, force), #matches > 0
end

function M.bind_existing(spec, force)
  if not spec.listen_on then return end
  local record = select_record(spec, force)
  return record and bind(spec, record)
end

local function next_title(spec, state)
  local highest = 0
  for _, record in ipairs(state.order) do
    if discovery.title_matches(record.title, spec.title) then
      highest = math.max(highest, tonumber(record.title:match("(%d+)$")) or 1)
    end
  end
  return spec.title .. "-" .. (highest + 1)
end

function M.initialize(spec)
  local address = spec.listen_on
  if not address then return end
  local state = socket_state(address)
  local request = launches[spec.fingerprint]
  if not request then
    request = {}
    launches[spec.fingerprint] = request
    state.revision = state.revision + 1
    launch.start(spec, next_title(spec, state), function(record, err)
      if record then
        local confirmed = store(state, record, "own")
        if not vim.tbl_contains(state.order, confirmed) then state.order[#state.order + 1] = confirmed end
        request.record = confirmed
      end
      request.err, request.done = err, true
      launches[spec.fingerprint] = nil
    end)
  end
  vim.wait(32000, function() return request.done end, 5)
  return request.record and bind(spec, request.record), request.err
end

function M.ensure(spec)
  local record = M.binding(spec.bufnr)
  if record then return bind(spec, record) end
  if not spec.listen_on then return end
  if launches[spec.fingerprint] then return M.initialize(spec) end
  local selected, had_candidates = select_record(spec, false)
  if selected then return bind(spec, selected) end
  if not had_candidates then return M.initialize(spec) end
end

function M.failed(record, send_failure)
  if not ready(record) then return end
  record.state = "uncertain"
  project(source(vim.api.nvim_get_current_buf()))
  if send_failure then refresh(record.listen_on) end
end

function M.restart(spec, record)
  local state = socket_state(record.listen_on)
  retire(record)
  state.revision = state.revision + 1
  local result, failure, done
  launch.restart(spec, record, function(observation, err)
    if observation then result = store(state, observation, record.origin) end
    failure, done = err, true
  end)
  vim.wait(32000, function() return done end, 5)
  return result and bind(spec, result), failure
end

return M
