local M = {}

local function window_process_matcher(matches_argv)
  local function matches_process(process)
    for _, key in ipairs({ "cmdline", "argv", "command", "cmd", "exe" }) do
      local value = process[key]
      local argv = type(value) == "table" and value
        or type(value) == "string" and vim.split(value, "%s+", { trimempty = true })
      if argv and argv[1] and matches_argv(vim.fs.basename(argv[1]), argv) then
        return true
      end
    end
    return false
  end

  return function(window)
    return matches_process(window) or vim.iter(window.foreground_processes or {}):any(matches_process)
  end
end

local sage_programs = { sage = true, ["sage-ipython"] = true }
local sage_modules = { sage = true, ["sage.cli"] = true, ["sage.cli.__main__"] = true }

M.window_process_matchers = {
  octave = window_process_matcher(function(name, argv)
    name = name:gsub("%-%d[%d.]*$", "")
    return name == "octave" or name == "octave-cli"
      or (name == "octave-gui" and vim.list_contains(argv, "--no-gui"))
  end),
  sage = window_process_matcher(function(name, argv)
    if sage_programs[name] then return true end
    if not name:match("^python[%d.]*$") or not argv[2] then return false end
    return sage_programs[vim.fs.basename(argv[2])] == true
      or (argv[2] == "-m" and sage_modules[argv[3]] == true)
  end),
}

local function nonempty(value)
  if type(value) == "string" and value ~= "" then
    return value
  end
  return nil
end


function M.repl_title_matches(candidate, base_title)
  if type(candidate) ~= "string" or candidate == "" then
    return false
  end
  if candidate == base_title then
    return true
  end
  local escaped = vim.pesc(base_title)
  return candidate:match("^" .. escaped .. "%-%d+$") ~= nil
    or candidate:match("^" .. escaped .. "%s+%d+$") ~= nil
end

-- Class match finds every ipython-repl; keep only titles for current env (`{env}-repl`).
function M.filter_windows_matching_env(windows, base_title, sage_socket, sage_class)
  local out = {}
  for _, window in ipairs(windows or {}) do
    local context = window._ub_repl_context or {}
    if M.repl_title_matches(context.window_title, base_title)
      or M.repl_title_matches(context.os_window_name, base_title)
      or (sage_socket and context.listen_on == sage_socket and context.os_window_class == sage_class
        and M.window_process_matchers.sage(window)) then
      table.insert(out, window)
    end
  end
  return out
end

function M.window_matches_env(window, base_title)
  if not window then
    return false
  end
  return M.repl_title_matches(window.title, base_title)
end

function M.repl_kitty_windows(tree, title, listen_on, window_class)
  local windows = {}

  for os_index, os_window in ipairs(tree or {}) do
    local os_window_matches = M.repl_title_matches(os_window.wm_name, title)
      or (window_class and os_window.wm_class == window_class)
      or (not window_class and M.repl_title_matches(os_window.wm_class, title))
    local os_window_name = nonempty(os_window.wm_name) or nonempty(os_window.wm_class)
    for tab_index, tab in ipairs(os_window.tabs or {}) do
      local tab_matches = M.repl_title_matches(tab.title, title)
      for window_index, window in ipairs(tab.windows or {}) do
        local window_matches = M.repl_title_matches(window.title, title)
        if window.id then
          window._ub_repl_sort = {
            (os_window_matches or tab_matches or window_matches) == true,
            tab_index,
            os_index,
            window_index,
          }
          window._ub_repl_context = {
            tab_index = tab_index,
            window_id = window.id,
            platform_window_id = os_window.platform_window_id,
            window_title = nonempty(window.title),
            os_window_name = os_window_name,
            os_window_class = os_window.wm_class,
            listen_on = listen_on,
          }
          windows[#windows + 1] = window
        end
      end
    end
  end

  table.sort(windows, function(a, b)
    local left = a._ub_repl_sort
    local right = b._ub_repl_sort
    if left[1] ~= right[1] then return left[1] end
    if left[2] ~= right[2] then return left[2] < right[2] end
    if left[3] ~= right[3] then return left[3] < right[3] end
    return left[4] < right[4]
  end)
  return windows
end

local function process_text(process)
  if type(process) ~= "table" then return tostring(process or "") end
  local parts = {}
  for _, key in ipairs({ "cmdline", "argv", "command", "cmd", "exe", "pid", "cwd" }) do
    local value = process[key]
    if type(value) == "table" then
      parts[#parts + 1] = table.concat(value, " ")
    elseif value ~= nil then
      parts[#parts + 1] = tostring(value)
    end
  end
  return table.concat(parts, " ")
end

local function is_ipython(process)
  return process_text(process):find("ipython", 1, true) ~= nil
end

local function is_r(process)
  local text = process_text(process)
  return text:match("%f[%w]R%f[^%w]") ~= nil
    or text:match("%f[%w]arf%f[^%w]") ~= nil
    or text:match("%f[%w]radian%f[^%w]") ~= nil
end

local function matches_family(window, family)
  local matches_window = M.window_process_matchers[family]
  if matches_window then return matches_window(window) end
  if family == "python" and M.window_process_matchers.sage(window) then return false end
  local matches = family == "python" and is_ipython or family == "r" and is_r
  return not matches or matches(window) or vim.iter(window.foreground_processes or {}):any(matches)
end

local function ipython_label(context)
  local parts = {}
  if context.os_window_name then parts[#parts + 1] = context.os_window_name end
  if context.tab_index then parts[#parts + 1] = "tab " .. tostring(context.tab_index) end
  if context.window_title and not context.window_title:find("IPython", 1, true) then
    parts[#parts + 1] = context.window_title
  end
  return #parts == 0 and "IPython" or table.concat(parts, " - ") .. " IPython"
end

function M.session(window, family, unverified)
  local context = window._ub_repl_context or {}
  local name = context.os_window_name or context.window_title or "kitty window"
  if not unverified and family == "python" then
    name = ipython_label(context)
  elseif not unverified and family == "r" then
    name = name .. " R"
  else
    name = name .. " " .. family
  end
  return { window_id = window.id, listen_on = context.listen_on, label = name }
end

function M.sessions(windows, family)
  local sessions = {}
  for _, window in ipairs(windows) do
    if matches_family(window, family) then
      sessions[#sessions + 1] = M.session(window, family)
    end
  end
  return sessions
end

return M
