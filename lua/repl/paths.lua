-- Runtime naming is mirrored by bin/dl_repl_paths.py and tested for parity.
local M = {}

M.families = { "python", "r", "lua", "octave", "sage" }

local function env(name)
	local value = vim.env[name]
	if type(value) == "string" and value ~= "" then
		return value
	end
	return nil
end

function M.sysname()
	-- DL_REPL_PATHS_SYSNAME lets one host exercise the other's branch in tests.
	return env("DL_REPL_PATHS_SYSNAME") or (vim.uv or vim.loop).os_uname().sysname
end

function M.is_darwin()
	return M.sysname() == "Darwin"
end

-- TMPDIR is private to a login session on macOS.
function M.runtime_dir()
	return env("DL_RUNTIME_DIR") or env("XDG_RUNTIME_DIR") or "/tmp"
end

function M.uid()
	local override = env("DL_REPL_PATHS_UID")
	if override then
		return tonumber(override) or 0
	end
	return (vim.uv or vim.loop).getuid()
end

function M.namespace()
	local raw = env("DL_SESSION_NAMESPACE")
	if not raw or not M.is_darwin() then
		return nil
	end
	local safe = raw:gsub("[^A-Za-z0-9._-]+", "-")
	safe = safe:gsub("^%-+", ""):gsub("%-+$", "")
	if safe == "" then
		return nil
	end
	return safe
end

local function socket_for(base, variable)
	local pinned = env(variable .. "_OVERRIDE") or env(variable)
	if pinned then return pinned end
	local name = base .. "-kitty"
	if M.is_darwin() then
		name = name .. "-" .. tostring(M.uid())
		local namespace = M.namespace()
		if namespace then name = name .. "-" .. namespace end
	end
	return "unix:" .. M.runtime_dir() .. "/" .. name .. ".sock"
end

function M.socket(family)
	if not vim.list_contains(M.families, family) then return end
	local suffix = family == "python" and "" or "-" .. family
	local name = family == "python" and "DL_REPL_SOCKET" or ("DL_" .. family:upper() .. "_REPL_SOCKET")
	return socket_for("dl" .. suffix .. "-repl", name)
end

function M.edit_socket()
	return socket_for("dl-edit", "DL_EDIT_SOCKET")
end

function M.peek_dir()
	return M.runtime_dir() .. "/nvim-peek"
end

function M.peek_socket(target, pane)
	local dir = M.peek_dir()
	if target then
		return string.format("%s/k%d-%d.sock", dir, target.kitty_pid, target.window_id)
	end
	if pane then
		return string.format("%s/t%s.sock", dir, pane:gsub("^%%", ""))
	end
end

function M.state_file()
	return env("DL_FOCUS_SLIME_STATE_FILE") or (M.runtime_dir() .. "/kitty-focus-slime-target.json")
end

function M.registry_file()
	return env("DL_FOCUS_SLIME_REGISTRY_FILE")
		or env("DL_FOCUS_SLIME_PAIR_FILE")
		or (M.runtime_dir() .. "/kitty-focus-slime-pair.json")
end

-- CCC control sockets are never REPL candidates.
M.socket_excludes = { "kitty-focus.sock" }

--- Glob patterns for "other kitty sockets worth probing".
function M.socket_globs()
	return { "/*kitty*.sock", "/*kitty*.sock-*" }
end

--- True for sockets that must never be probed.
function M.socket_excluded(path)
	local name = vim.fn.fnamemodify(path, ":t")
	for _, prefix in ipairs(M.socket_excludes) do
		if name:sub(1, #prefix) == prefix then
			return true
		end
	end
	return false
end

function M.tmux_target()
	local explicit = env("NVIM_SLIME_TMUX_REPL_TARGET")
	if explicit then
		return explicit
	end
	local namespace = M.namespace()
	if namespace then
		return "dlmain-" .. namespace .. ":1"
	end
	return "dlmain:1"
end

--- Everything the parity test compares against bin/dl_repl_paths.py.
function M.dump()
	local sockets = {}
	for _, family in ipairs(M.families) do
		sockets[family] = M.socket(family)
	end
	return {
		sysname = M.sysname(),
		runtime_dir = M.runtime_dir(),
		namespace = M.namespace() or "",
		sockets = sockets,
		edit_socket = M.edit_socket(),
		state_file = M.state_file(),
		registry_file = M.registry_file(),
		socket_globs = M.socket_globs(),
		tmux_target = M.tmux_target(),
	}
end

return M
