-- Hh gate for the answer half of the `<M-k>` REPL peek
-- (lua/repl/peek.lua): what the module does with the file the REPL
-- writes. Answer rows write that file directly; the DAP row rejects console
-- sends and checks the running notice and ordinary REPL fallback.
--
-- Data-level, not a GUI claim: rows read the extmark and the float's own
-- buffer, not the screen.
--
-- nvim --headless -n -i NONE -u NONE -l tests/repl_peek_paint_contract.lua
-- exit 0 PASS, 1 FAIL.

local source = debug.getinfo(1, "S").source:sub(2)
local root = vim.fs.dirname(vim.fs.dirname(source))
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path
-- langkit.nvim (a required dependency) picks the default peek expression; its
-- python rows need the installed tree-sitter parser ($LANGKIT_PARSER_DIR, else
-- the stdpath("state")/treesitter/*/ directory holding parser/python.so).
local langkit_root = vim.env.REPL_LANGKIT_ROOT or (vim.fs.dirname(root) .. "/langkit.nvim")
vim.opt.rtp:prepend(langkit_root)
local parser_dir = vim.env.LANGKIT_PARSER_DIR
  or vim.fn.fnamemodify(vim.fn.glob(vim.fn.stdpath("state") .. "/treesitter/*/parser/python.so", false, true)[1] or "", ":h:h")
assert(vim.fn.filereadable(parser_dir .. "/parser/python.so") == 1, "no python parser (set LANGKIT_PARSER_DIR)")
vim.opt.rtp:prepend(parser_dir)

local peek = require("repl.peek")

local failures = {}
local passes = 0

local function check(name, ok, detail)
  if ok then
    passes = passes + 1
    print("PASS " .. name)
  else
    failures[#failures + 1] = name
    print("FAIL " .. name .. ": " .. tostring(detail))
  end
end

local function buffer_with(lines)
  local buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.api.nvim_win_set_buf(0, buf)
  vim.api.nvim_win_set_cursor(0, { 1, 0 })
  return buf
end

local function answer(path, text)
  local file = assert(io.open(path, "w"))
  file:write(text)
  file:close()
end

--- The answer file lands while the poll is running, as it does in production.
local function peek_answer(buf, expr, text)
  local path = vim.fn.tempname() .. "-peek"
  peek._test.await(path, { buf = buf, row = 0, expr = expr })
  vim.defer_fn(function()
    if text then
      answer(path, text)
    end
  end, 40)
  vim.wait(1500, function()
    return peek._test.pending() == nil
  end, 10)
  return path
end

local function virt_text(buf)
  local marks = vim.api.nvim_buf_get_extmarks(buf, peek._test.namespace, 0, -1, { details = true })
  if #marks == 0 then
    return nil
  end
  return marks[1][4].virt_text[1][1]
end

local function float_lines()
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_get_config(win).relative ~= "" then
      return vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(win), 0, -1, false), win
    end
  end
  return nil
end

vim.g.ub_repl_peek_timeout_ms = 400

do
  vim.g.ub_repl_peek_style = "inline"
  local buf = buffer_with({ "x = 1", "y = 2" })
  peek_answer(buf, "x", "ok\n42")
  check("inline_paints_value_only", virt_text(buf) == "  42", vim.inspect(virt_text(buf)))

  -- Moving off the line takes the value with it.
  vim.api.nvim_win_set_cursor(0, { 2, 0 })
  vim.api.nvim_exec_autocmds("CursorMoved", {})
  check("inline_clears_on_move", virt_text(buf) == nil, vim.inspect(virt_text(buf)))
end

do
  vim.g.ub_repl_peek_style = "inline"
  local buf = buffer_with({ "x = 1" })
  peek_answer(buf, "x", "err:NameError")
  check("undefined_name_paints_nothing", virt_text(buf) == nil, vim.inspect(virt_text(buf)))
end

do
  vim.g.ub_repl_peek_style = "inline"
  local buf = buffer_with({ "x = 1" })
  local path = peek_answer(buf, "x", nil)
  check("timeout_paints_nothing", virt_text(buf) == nil, vim.inspect(virt_text(buf)))
  check("timeout_stops_polling", peek._test.pending() == nil, "poll still armed")
  os.remove(path)
end

do
  vim.g.ub_repl_peek_style = "inline"
  local buf = buffer_with({ "x = 1" })
  peek_answer(buf, "x", "ok\nline one\nline two")
  check("inline_flattens_to_one_line", virt_text(buf) == "  line one ...", vim.inspect(virt_text(buf)))
end

do
  vim.g.ub_repl_peek_style = "popup"
  local buf = buffer_with({ "x = 1" })
  peek_answer(buf, "x", "ok\nline one\nline two")
  local lines, win = float_lines()
  check("popup_shows_every_line", vim.deep_equal(lines, { "line one", "line two" }), vim.inspect(lines))
  check("popup_titles_the_expression", win and vim.api.nvim_win_get_config(win).title[1][1] == " x ", win and vim.inspect(vim.api.nvim_win_get_config(win).title))
  check("popup_paints_no_extmark", virt_text(buf) == nil, vim.inspect(virt_text(buf)))

  vim.api.nvim_exec_autocmds("CursorMoved", {})
  check("popup_closes_on_move", float_lines() == nil, "float still open")
end

do
  vim.g.ub_repl_peek_style = "nonsense"
  check("unknown_style_falls_back_to_popup", peek.style() == "popup", peek.style())
  vim.g.ub_repl_peek_style = nil
  check("default_style_is_popup", peek.style() == "popup", peek.style())
  peek.toggle_style()
  check("toggle_switches_style", peek.style() == "inline", peek.style())
  peek.toggle_style()
  check("toggle_switches_back", peek.style() == "popup", peek.style())
end

do
  buffer_with({ "x" })
  local sent, shown = 0, nil
  package.loaded["repl.actions"] = {
    current_context = function() return {family="python", bufnr=vim.api.nvim_get_current_buf()} end,
    resolve_backend = function() return "dap", "sidecar" end,
    run = function() sent=sent+1; return false end,
  }
  package.loaded["dap-sidecar.hover.hover"] = {show=function(expr) shown=expr; return true end}
  peek.peek({expr="x"})
  check("peek_dap_no_console", sent == 0 and shown == "x", "console sends=" .. sent)
  local notices, notify = {}, vim.notify
  vim.notify = function(message) notices[#notices+1]=message end
  package.loaded["dap-sidecar.hover.hover"].show = function() return false end
  peek.peek()
  vim.notify = notify
  check("peek_running_notice", sent == 0 and vim.deep_equal(notices,
    {"DAP: values show once the program stops"}), vim.inspect(notices))
  buffer_with({ '        and ("mar" if is_mar(s.header) else "plain") in sel["mar"]]' })
  vim.bo.filetype = "python"
  vim.api.nvim_win_set_cursor(0, { 1, 22 })
  package.loaded["dap-sidecar.hover.hover"].show = function(expr) shown = expr; return true end
  peek.peek()
  check("peek_dap_gets_langkit_unit", shown == "is_mar(s.header)", vim.inspect(shown))
  package.loaded["repl.actions"].resolve_backend = function() return "slime" end
  peek.peek({expr="x"})
  check("peek_without_debugger_keeps_probe", sent == 1, "console sends=" .. sent)
end

print(string.format("%d passed, %d failed", passes, #failures))
os.exit(#failures == 0 and 0 or 1)
