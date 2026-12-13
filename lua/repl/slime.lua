local M = {}

function M.init()
    local target = vim.env.NVIM_SLIME_TARGET or require("repl.config").get().target or "kitty"
    local tmux_repl_target = vim.env.NVIM_SLIME_TMUX_REPL_TARGET or "dlmain:1"
    vim.g.slime_target = target
    vim.g.slime_no_mappings = 1
    vim.g.slime_bracketed_paste = 1
    vim.g.slime_preserve_curpos = 1
    -- IPython needs bracketed paste, otherwise pasted blocks get auto-indented line by line.
    vim.g.slime_python_ipython = 0
    -- Ruling 2026-10-02: an indented `# %%` splits cells too (repl.cell).
    vim.g.slime_cell_delimiter = [[^\s*#\s*%%]]
    vim.g.slime_tmux_repl_target = vim.g.slime_tmux_repl_target or tmux_repl_target
    vim.g.slime_default_config = target == "tmux" and { socket_name = "default", target_pane = "{last}" } or nil
    vim.g.slime_dont_ask_default = 1
end

local instances = require("repl.instances")
local registry = require("repl.registry")
local specs = require("repl.specs")
local repl_sections = require("repl.sections")
local tmux_pane_format = "#{pane_id}\t#{pane_current_command}\t#{pane_start_command}"
local kitty_rpc = require("repl.kitty_rpc")
local slime_format = require("repl.python.slime_format")
-- Set by send_cell for the one payload slime#send_cell is about to make:
-- the next cell continues this cell's block (repl_cell.next_cell_continues).
local cell_continues_next = false
-- REPL_ROUTING.md § `M-x` cell-send contract: a block a payload leaves open
-- is continued by the next payload to the SAME REPL, so the formatter is
-- told which REPL this buffer's payload goes to (vim-slime calls this after
-- resolving b:slime_config).
function M.escape_python(text)
  local config = vim.b.slime_config or {}
  local target = tostring(config.listen_on or config.socket_name or "")
    .. "#" .. tostring(config.window_id or config.target_pane or "")
  local bracketed = (vim.b.slime_bracketed_paste or vim.g.slime_bracketed_paste or 0) ~= 0
  return slime_format.ipython_text(text, target, bracketed, cell_continues_next)
end

function M.send(config, text)
  local target = vim.fn["slime#config#resolve"]("target")
  local hold = vim.bo.filetype == "python" and cell_continues_next
  if target == "kitty" then
    local bracketed, paste, has_crlf = unpack(vim.fn["slime#common#bracketed_paste"](text))
    if bracketed ~= 0 then
      text = "\27[200~" .. (hold and text or paste) .. "\27[201~"
    end
    local execute = not hold and has_crlf ~= 0 and "\n" or nil
    local sent, err, before_delivery = kitty_rpc.send_text(config.listen_on, config.window_id, text, execute)
    if sent then return end
    local record = instances.binding()
    if record then
      instances.failed(record, true)
      if before_delivery and (err:match("^ENOENT") or err:match("^ECONNREFUSED")) then
        local replacement = instances.ensure(instances.spec())
        if replacement then
          sent, err = kitty_rpc.send_text(replacement.listen_on, replacement.window_id, text, execute)
          if sent then return end
          instances.failed(replacement, true)
        end
      end
    end
    error("Slime Kitty send failed: " .. err, 0)
  end
  local send = vim.fn["slime#targets#" .. target .. "#send"]
  if not hold or vim.fn["slime#config#resolve"]("bracketed_paste") == 0 then return send(config, text) end
  -- vim-slime converts a trailing LF into Enter even without a CR.
  -- Keep every held newline inside one paste; let the target send it raw.
  local bracketed = vim.b.slime_bracketed_paste
  vim.b.slime_bracketed_paste = 0
  local ok, err = pcall(send, config, "\27[200~" .. text .. "\27[201~")
  vim.b.slime_bracketed_paste = bracketed
  if not ok then
    error(err, 0)
  end
end

local function current_slime_family()
  return require("repl.registry").family_for_filetype(vim.bo.filetype or "")
end

local function parse_pane_line(line)
  return (line or ""):match("^([^\t]+)\t([^\t]*)\t(.*)$")
end

function M.is_ipython_pane(text)
  return text:find("ipython", 1, true) ~= nil
end

local function find_ipython_pane(target)
  local lines = vim.fn.systemlist({ "tmux", "list-panes", "-t", target, "-F", tmux_pane_format })
  for _, line in ipairs(lines) do
    local pane_id, cmd, start = parse_pane_line(line)
    if pane_id and M.is_ipython_pane(line) then
      return pane_id, cmd, start
    end
  end
end

local function pane_info(target)
  local lines = vim.fn.systemlist({ "tmux", "display-message", "-p", "-t", target, tmux_pane_format })
  if vim.v.shell_error ~= 0 then
    return nil
  end
  return parse_pane_line(lines[1])
end

function M.tmux_repl_pane()
  local target = vim.g.slime_tmux_repl_target or vim.env.NVIM_SLIME_TMUX_REPL_TARGET or "dlmain:1"
  local pane_id, cmd, start = find_ipython_pane(target)
  if pane_id then
    return pane_id, cmd, start
  end
  pane_id, cmd, start = pane_info(target)
  if pane_id then
    return pane_id, cmd, start
  end
  pane_id, cmd, start = find_ipython_pane(":repl")
  if pane_id then
    return pane_id, cmd, start
  end
  return pane_info(":repl")
end

local function ensure_tmux_repl_pane()
  local pane_id = M.tmux_repl_pane()

  if not pane_id or pane_id == "" then
    vim.notify("Could not find tmux repl pane for vim-slime", vim.log.levels.WARN)
    return false
  end

  vim.b.slime_config = {
    socket_name = "default",
    target_pane = pane_id,
  }

  return true
end

local function ensure_slime_target(spec)
  if vim.g.slime_target == "kitty" then
    local record, err = instances.ensure(spec or instances.spec())
    if err then vim.notify(err, vim.log.levels.WARN) end
    return record ~= nil
  end
  local strategy = registry.strategy(current_slime_family())
  if strategy and strategy.kitty_only then
    vim.notify(strategy.label .. " requires the Kitty Slime target", vim.log.levels.WARN)
    return false
  end
  return ensure_tmux_repl_pane()
end

local function feed(keys)
  vim.api.nvim_feedkeys(vim.keycode(keys), "mx", false)
end

local pending, sending = {}, false

local function delivery(job)
  if not ensure_slime_target(job.spec) then return false end
  if vim.api.nvim_get_current_buf() == job.spec.bufnr then
    job.action()
  elseif vim.api.nvim_buf_is_loaded(job.spec.bufnr) then
    vim.api.nvim_buf_call(job.spec.bufnr, function()
      vim.api.nvim_win_set_cursor(0, job.cursor)
      job.action()
    end)
  end
  return true
end

local function send_with_target(action)
  if vim.g.slime_target ~= "kitty" then
    if not ensure_slime_target() then return false end
    action()
    return true
  end
  local job = { action = action, spec = instances.spec(), cursor = vim.api.nvim_win_get_cursor(0) }
  if sending then
    pending[#pending + 1] = job
    return true
  end
  sending = true
  local ok, result = pcall(delivery, job)
  while #pending > 0 do
    local queued = table.remove(pending, 1)
    local delivered, err = pcall(delivery, queued)
    if not delivered then vim.notify(err, vim.log.levels.ERROR) end
  end
  sending = false
  if not ok then error(result, 0) end
  return result
end

local function send_slime_text(text)
  return send_with_target(function() vim.fn["slime#send"](text) end)
end

local function ensure_then(action)
  return function() return send_with_target(action) end
end

local function send_plug(keys)
  return ensure_then(function()
    feed(keys)
  end)
end

local function send_selection()
  local repl_send_motion = require("repl.send_motion")
  send_with_target(function()
    feed("<Plug>SlimeRegionSend")
    repl_send_motion.move_below_visual_selection()
  end)
end

local function move_cursor_down_after_send(win, row, buf)
  if vim.api.nvim_win_get_buf(win) ~= buf then return end
  local target = math.min(row + 1, vim.api.nvim_buf_line_count(buf))
  vim.api.nvim_win_set_cursor(win, { target, 0 })
  vim.api.nvim_win_call(win, function() vim.cmd("normal! zz") end)
end

local function send_motion_range(kind)
  send_with_target(function() require("repl.send_motion").slime_send_op(kind) end)
end

local function send_motion()
  -- Expression mappings run under textlock. Launch only after g@ receives
  -- its motion so startup notifications can update their windows.
  vim.o.operatorfunc = send_motion_range
  return "g@"
end

local function send_import_for_symbol()
  local win, row = vim.api.nvim_get_current_win(), vim.fn.line(".")
  local buf = vim.api.nvim_get_current_buf()
  if vim.bo.filetype ~= "python" then
    vim.notify("Auto-import send only works in python buffers", vim.log.levels.WARN)
    return
  end

  local symbol = vim.fn.expand("<cword>")
  local import_block = require("repl.send_context").import_block(symbol)
  if import_block == nil or #import_block == 0 then
    vim.notify("Import statement not found for " .. symbol, vim.log.levels.WARN)
    return
  end

  if send_slime_text(table.concat(import_block, "\n") .. "\r") then
    move_cursor_down_after_send(win, row, buf)
    vim.cmd("normal! ^")
  end
end

local function send_current_line_and_move()
  local win, row = vim.api.nvim_get_current_win(), vim.fn.line(".")
  local buf = vim.api.nvim_get_current_buf()
  local line = vim.api.nvim_get_current_line()

  if send_slime_text(line .. "\r") then
    move_cursor_down_after_send(win, row, buf)
  end
end

local function send_text_snippet(text)
  if text == nil or text == "" then
    vim.notify("Nothing to send at cursor", vim.log.levels.WARN)
    return false
  end

  return send_slime_text(text .. "\r")
end

local function send_word_under_cursor()
  local repl_send_context = require("repl.send_context")
  send_text_snippet(repl_send_context.word_under_cursor())
end

local function send_rest_of_line_from_cursor()
  local repl_send_context = require("repl.send_context")
  send_text_snippet(repl_send_context.rest_of_line_from_cursor())
end

local repl_cell = require("repl.cell")

local function send_cell(move_after_send)
  send_with_target(function()
    cell_continues_next = vim.bo.filetype == "python" and repl_cell.next_cell_continues()
    local ok, err = pcall(vim.fn["slime#send_cell"])
    cell_continues_next = false
    if not ok then error(err, 0) end
    if move_after_send then repl_cell.move_below_next_delimiter() end
  end)
end

local function send_cell_and_move()
  send_cell(true)
end

local function send_until_cursor()
  local line = vim.fn.line(".")
  return send_with_target(function() vim.cmd(("1,%dSlimeSend"):format(line)) end)
end

local function move_to_section_line(line)
  vim.api.nvim_win_set_cursor(0, { line, 0 })
  vim.cmd("normal! zz")
end

local function send_current_section(move_after_send)
  local payload = repl_sections.current_section_lines(0)
  if payload == nil then
    vim.notify("Could not resolve current SECTION block", vim.log.levels.WARN)
    return
  end
  if not payload.has_marker then
    vim.notify("No SECTION markers found in current buffer", vim.log.levels.WARN)
    return
  end
  if #payload.lines == 0 then
    vim.notify("Current SECTION block is empty", vim.log.levels.WARN)
    return
  end

  if send_slime_text(table.concat(payload.lines, "\n") .. "\r") and move_after_send then
    move_to_section_line(payload.range.move_line)
  end
end

function M.use_repl_target()
  ensure_slime_target()
end

function M.configure_target()
  if vim.g.slime_target == "kitty" then
    return instances.bind_existing(instances.spec(), true) ~= nil
  end
  vim.fn["slime#targets#tmux#config"]()
end

local function run_python_restart(args)
  local spec = specs.resolve("python")
  local command = vim.list_extend({ spec.restart_helper }, args)
  local result = vim.system(command, { env = specs.child_env(spec), clear_env = true, text = true }):wait()
  local output = (result.stdout or "") .. (result.stderr or "")
  vim.notify(vim.trim(output), result.code == 0 and vim.log.levels.INFO or vim.log.levels.ERROR)
  return result.code == 0
end

local function restart_tmux_python_process()
  local pane_id = M.tmux_repl_pane()
  if not pane_id or pane_id == "" then
    vim.notify("Could not find tmux repl pane for vim-slime", vim.log.levels.WARN)
    return
  end

  vim.b.slime_config = {
    socket_name = "default",
    target_pane = pane_id,
  }

  run_python_restart({ "tmux", pane_id })
end

local function restart_slime_process()
  local spec = instances.spec()
  local strategy = registry.strategy(spec.family)
  slime_format.forget()
  if not strategy or not strategy.restart then
    vim.notify("Slime " .. spec.family .. " restart is not implemented yet", vim.log.levels.WARN)
    return
  end
  if vim.g.slime_target == "kitty" then
    local target = instances.ensure(spec)
    if not target then return end
    local _, err = instances.restart(spec, target)
    if err then vim.notify(err, vim.log.levels.ERROR) end
  elseif strategy.kitty_only then
    vim.notify(strategy.label .. " requires the Kitty Slime target", vim.log.levels.WARN)
  else
    restart_tmux_python_process()
  end
end

local function quit_slime_repl()
  if current_slime_family() == "r" then
    send_slime_text('quit(save = "no")\r')
    return
  end
  send_slime_text("quit()\r")
end

local function send_file()
  vim.cmd("%SlimeSend")
end

local function configure_slime_buffer(buf)
  vim.b[buf].slime_cell_delimiter = vim.b[buf].slime_cell_delimiter or vim.g.slime_cell_delimiter
  if vim.bo[buf].filetype == "python" then
    vim.b[buf].slime_python_ipython = 0
    vim.b[buf].slime_bracketed_paste = 1
  end
end

local function peek_target_bound()
  if vim.g.slime_target == "kitty" then
    return instances.binding() or instances.bind_existing(instances.spec())
  end
  local config = vim.b.slime_config
  return config and config.target_pane and config.target_pane ~= ""
end

--- REPL_ROUTING.md § `<M-k>` peek. The probe text is built by
--- repl.peek; all this backend owns is putting it on the wire.
local function peek_value(context)
  local text = context and context.text
  if type(text) ~= "string" or text == "" then
    return false
  end
  if not peek_target_bound() then
    vim.notify(
      "REPL peek: no REPL bound for this buffer; use <M-x> to bind or <leader>in to launch",
      vim.log.levels.WARN
    )
    return false
  end
  vim.fn["slime#send"](text .. "\r")
  return true
end

M.actions = {
    send_selection = send_selection,
    peek_value = peek_value,
    send_line = send_current_line_and_move,
    send_word = send_word_under_cursor,
    send_rest_of_line = send_rest_of_line_from_cursor,
    send_text = function(ctx)
      return send_text_snippet(ctx.text)
    end,
    send_import = send_import_for_symbol,
    send_motion = send_motion,
    send_cell = function()
      send_cell(false)
    end,
    send_cell_and_move = send_cell_and_move,
    send_block_and_move = send_cell_and_move,
    use_repl_target = M.use_repl_target,
    restart_repl = restart_slime_process,
    quit_repl = quit_slime_repl,
    send_paragraph = send_plug("<Plug>SlimeParagraphSend"),
    send_section = function()
      send_current_section(false)
    end,
    send_section_and_move = function()
      send_current_section(true)
    end,
    send_file = ensure_then(send_file),
    send_until_cursor = send_until_cursor,
  }

function M.setup()
  if M._setup then return true end
  vim.cmd([[
    function! SlimeOverride_EscapeText_python(text) abort
      return v:lua.require'repl.slime'.escape_python(a:text)
    endfunction
    function! SlimeOverrideSend(config, text) abort
      call v:lua.require'repl.slime'.send(a:config, a:text)
    endfunction
    function! SlimeOverrideConfig() abort
      call v:lua.require'repl.slime'.configure_target()
    endfunction
  ]])

  local slime_group = vim.api.nvim_create_augroup("ub_slime", { clear = true })

  configure_slime_buffer(0)

  vim.api.nvim_create_autocmd("FileType", {
    group = slime_group,
    pattern = { "python", "sh", "zsh", "bash", "r", "rmd", "quarto", "rnoweb" },
    callback = function(args)
      configure_slime_buffer(args.buf)
    end,
  })

  vim.keymap.set("n", "<leader>rc", "<cmd>SlimeConfig<CR>", { silent = true, desc = "Slime Config" })
  M._setup = true
  return true
end

return M
