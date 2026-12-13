#!/usr/bin/env bash
# A private Kitty protocol fixture drives the real association API. The fake
# socket owns a single listing and counts requests; no terminal is launched.
set -euo pipefail

plugin_root="${REPL_PLUGIN_ROOT:-$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)}"
nvim_bin="${NVIM_BIN:-nvim}"
command -v "$nvim_bin" >/dev/null || nvim_bin="/home/ub/scripts/bin/nvim-codex"

tmp="$(mktemp -d)"
sock="$tmp/fake-kitty.sock"
export DL_RUNTIME_DIR="$tmp"
export DL_REPL_SOCKET_OVERRIDE="unix:$sock"
export DL_FOCUS_SLIME_STATE_FILE="$tmp/focus.json"
count="$tmp/requests"
export REPL_LIST_COUNT="$count"
server_pid=""
cleanup() { [ -n "$server_pid" ] && kill "$server_pid" 2>/dev/null || true; rm -rf "$tmp"; }
trap cleanup EXIT

python3 - "$sock" "$count" <<'PY' &
import json, os, socket, sys, time
sock_path, count_path = sys.argv[1], sys.argv[2]
TREE = [{
    "id": 1, "platform_window_id": 999, "wm_name": "dl-repl-1",
    "tabs": [{"title": "t", "windows": [{
        "id": 2, "title": "dl-repl-1", "pid": os.getpid(), "created_at": 1,
        "env": {"KITTY_PID": "200"}, "cmdline": ["ipython"],
    }]}],
}]
srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
srv.bind(sock_path); srv.listen(16)
open(count_path, "w").write("0")
while True:
    conn, _ = srv.accept()
    buf = b""
    while b"\x1b\\" not in buf:
        chunk = conn.recv(65536)
        if not chunk:
            break
        buf += chunk
    time.sleep(0.07)
    n = int(open(count_path).read() or 0) + 1
    open(count_path, "w").write(str(n))
    body = json.dumps({"ok": True, "data": json.dumps(TREE)}).encode()
    try:
        conn.sendall(b"\x1bP@kitty-cmd" + body + b"\x1b\\")
    except BrokenPipeError:
        pass
    finally:
        conn.close()
PY
server_pid=$!
export REPL_FIXTURE_PID="$server_pid"

for _ in $(seq 50); do [ -S "$sock" ] && break; sleep 0.1; done
[ -S "$sock" ] || { echo "FAIL fake kitty never bound $sock"; exit 1; }

"$nvim_bin" --headless -u NONE \
  --cmd "lua package.path='$plugin_root/lua/?.lua;$plugin_root/lua/?/init.lua;' .. package.path" \
  -l "$plugin_root/tests/repl_instances_contract.lua" 2>&1 | tee "$tmp/out"

echo "fake kitty served $(cat "$count") request(s)"
grep -q '^FAIL' "$tmp/out" && exit 1
grep -q '^OK all' "$tmp/out" || { echo "FAIL: assertions did not run"; exit 1; }

"$nvim_bin" --headless -u NONE -l "$plugin_root/tests/repl_route_exclusivity_contract.lua"
exit 0
