import json
import os
import platform
import socket
import subprocess
import sys
import time

registry_arg, kitty_bin, osascript_bin, xdotool_bin, root = sys.argv[1:6]
pressing_window_arg = sys.argv[6]
now = time.time()

sys.path.insert(0, os.path.join(root, "bin"))
import dl_repl_paths  # noqa: E402  (path set above)
import dl_kitty  # noqa: E402  (shared layer; see its docstring for what is NOT shared)
import dl_repl_gate  # noqa: E402  (the backend policy, single Python authority)

# Resolver-owned paths, resolved in-process; see mac/kitty-focus-slime-target for
# why TMPDIR is never consulted. An explicit registry arg wins over the default.
state_file = dl_repl_paths.state_file()
registry_file = registry_arg or dl_repl_paths.registry_file()

runtime = dl_repl_paths.runtime_dir()
MAX_STATE_BYTES = 1024 * 1024

REPL_SOCKETS = {dl_repl_paths.socket(family) for family in dl_repl_paths.FAMILIES}
load_json = dl_kitty.load_json
active_window_in_os_window = dl_kitty.active_window_in_os_window


def try_kitty_ls(socket):
    return dl_kitty.try_kitty_ls(kitty_bin, socket)


def known_sockets(registry, state):
    sockets = set(REPL_SOCKETS)
    sockets.update("unix:" + path for path in dl_repl_paths.discoverable_sockets(runtime))
    if state.get("listen_on"):
        sockets.add(state["listen_on"])
    entries = list(registry["_pairs"].values())
    entries.extend(entry for family, entry in registry.items() if not family.startswith("_"))
    for entry in entries:
        if isinstance(entry, dict):
            for side in ("source", "target"):
                address = (entry.get(side) or {}).get("listen_on")
                if address:
                    sockets.add(address)
    return sorted(address for address in sockets if address.startswith("unix:"))


# Platform layer -- mirrors bin/kitty-focus-slime-target. DL_FOCUS_PLATFORM
# overrides the uname probe so either branch is testable from either host.
PLATFORM = os.environ.get("DL_FOCUS_PLATFORM") or platform.system()
IS_DARWIN = PLATFORM == "Darwin"


def _input_focus_platform_window_id_linux():
    try:
        output = subprocess.check_output(
            [xdotool_bin, "getwindowfocus"], text=True, stderr=subprocess.DEVNULL
        ).strip()
    except (OSError, subprocess.SubprocessError):
        return None
    return int(output) if output.isdigit() else None


def raise_os_window(platform_window_id):
    if IS_DARWIN:
        subprocess.run(
            [osascript_bin, "-e", 'tell application "kitty" to activate'],
            check=False,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            timeout=2,
        )
        return
    if platform_window_id:
        subprocess.run(
            [xdotool_bin, "windowactivate", "--sync", str(platform_window_id)],
            check=True,
            timeout=2,
        )


def kitty_socket_path(listen_on):
    path = listen_on[len("unix:"):] if listen_on.startswith("unix:") else listen_on
    if path[:1] == "@":
        return "\0" + path[1:]
    return path


def send_focus(connection, window_id):
    # Same escape the Neovim side uses (focus_kitty_child): no_response means
    # there is nothing to read back on the connection.
    command = "\033P@kitty-cmd" + json.dumps({
        "cmd": "focus-window",
        "no_response": True,
        "payload": {"match": f"id:{window_id}"},
        "version": [0, 14, 2],
    }) + "\033\\"
    connection.sendall(command.encode("utf-8"))


def focus_window(listen_on, window_id, platform_window_id=None):
    window_id = str(window_id)
    # Validate the control socket before changing OS focus.
    connection = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    connection.connect(kitty_socket_path(listen_on))
    try:
        send_focus(connection, window_id)
        raise_os_window(platform_window_id)
        send_focus(connection, window_id)
    finally:
        connection.close()


def detect_active_target(sockets, expected_window_id=None):
    if IS_DARWIN:
        # macOS has no _NET_ACTIVE_WINDOW; kitty's own os_window `is_focused`
        # is the platform-neutral equivalent.
        matches = lambda os_window: bool(os_window.get("is_focused"))  # noqa: E731
    else:
        active_platform_id = _input_focus_platform_window_id_linux()
        if not active_platform_id:
            return None
        matches = lambda os_window: (  # noqa: E731
            int(os_window.get("platform_window_id") or -1) == active_platform_id
        )

    for socket in sockets:
        tree = try_kitty_ls(socket)
        if tree is None:
            continue
        for os_window in tree:
            if not matches(os_window):
                continue
            window = active_window_in_os_window(os_window)
            if not window:
                continue
            if expected_window_id and int(window.get("id") or -1) != expected_window_id:
                continue
            return {
                "listen_on": socket,
                "window_id": int(window.get("id")),
                "platform_window_id": os_window.get("platform_window_id"),
            }
    return None


window_key = dl_kitty.window_key


def load_registry():
    return dl_kitty.load_registry(registry_file)


def read_state():
    if not os.path.exists(state_file):
        return {}, False
    try:
        if os.stat(state_file).st_size > MAX_STATE_BYTES:
            return {}, True
        state = load_json(state_file)
    except (OSError, ValueError, UnicodeDecodeError):
        return {}, True
    if not isinstance(state, dict):
        return {}, True
    return state, False


def route_entry(key):
    try:
        route = load_json(os.path.join(state_file + ".routes", key + ".json"))
    except (OSError, ValueError):
        return None
    source = route.get("source") if isinstance(route, dict) else None
    if isinstance(source, dict) and source.get("listen_on") and str(source.get("window_id")).isdigit():
        return {"source": source}


def lab_route_for_focused_window():
    try:
        names = os.listdir(state_file + ".routes")
    except OSError:
        return None
    if any(name.startswith("lab.") and name.endswith(".json") for name in names):
        focused = _input_focus_platform_window_id_linux()
        if focused:
            return route_entry(f"lab.{focused}")


def pair_for_target(registry, target_state):
    target_key = window_key(target_state)
    if not target_key:
        return None
    pair_key = registry["_by_target"].get(target_key)
    if not pair_key:
        return None
    entry = registry["_pairs"].get(pair_key)
    return entry if isinstance(entry, dict) else None


def _env_window_id(name):
    value = (os.environ.get(name) or "").strip()
    return int(value) if value.lstrip("-").isdigit() else None


def pair_by_identity(registry, platform_window_id, kitty_window_id):
    # Linux supplies an exact X11 and Kitty child pair.
    if not platform_window_id or not kitty_window_id:
        return None
    for entry in registry["_pairs"].values():
        if not isinstance(entry, dict):
            continue
        target = entry.get("target") or {}
        entry_platform = target.get("platform_window_id")
        if entry_platform is None or int(entry_platform) != platform_window_id:
            continue
        entry_window = target.get("window_id")
        if entry_window is not None and int(entry_window) != kitty_window_id:
            continue
        return entry
    return None


def same_source(left, right):
    return (
        left.get("listen_on") == right.get("listen_on")
        and str(left.get("window_id")) == str(right.get("window_id"))
    )


def focus_entry(entry):
    source = (entry or {}).get("source") or {}
    listen_on = source.get("listen_on")
    window_id = source.get("window_id")
    if not listen_on or window_id in (None, ""):
        return False
    try:
        # Deliberate divergence: C keeps a successful Kitty selection when the
        # later OS raise fails; Python still propagates subprocess raise errors.
        focus_window(listen_on, window_id, source.get("platform_window_id"))
    except OSError:
        return False
    return True


# Browser routes are independent of the Python backend gate.
lab_entry = lab_route_for_focused_window()
if lab_entry and focus_entry(lab_entry):
    raise SystemExit(0)

state, state_invalid = read_state()
if state_invalid:
    raise SystemExit(3)
if dl_repl_gate.denies(state_file, now=now):
    raise SystemExit(4)

registry = load_registry()
pressing = None
explicit_window_id = int(pressing_window_arg) if pressing_window_arg else None
if explicit_window_id and IS_DARWIN:
    pressing = detect_active_target(known_sockets(registry, state), explicit_window_id)
    if not pressing:
        raise SystemExit(3)
    platform_window_id = pressing["platform_window_id"]
    kitty_window_id = pressing["window_id"]
elif explicit_window_id:
    platform_window_id = _input_focus_platform_window_id_linux()
    kitty_window_id = explicit_window_id
else:
    platform_window_id = _env_window_id("WINDOWID")
    kitty_window_id = _env_window_id("KITTY_WINDOW_ID")


def entries(platform_id, child_id):
    if not platform_id or not child_id:
        return None, None
    return route_entry(f"{platform_id}.{child_id}"), pair_by_identity(registry, platform_id, child_id)


route, registry_entry = entries(platform_window_id, kitty_window_id)
if not explicit_window_id and not route and not registry_entry:
    pressing = detect_active_target(known_sockets(registry, state))
    if pressing:
        route, registry_entry = entries(pressing["platform_window_id"], pressing["window_id"])
if registry_entry is None and pressing:
    registry_entry = pair_for_target(registry, pressing)

if route and focus_entry(route):
    raise SystemExit(0)
if route and registry_entry and same_source(
        route["source"], registry_entry.get("source") or {}):
    raise SystemExit(3)
if registry_entry and focus_entry(registry_entry):
    raise SystemExit(0)
raise SystemExit(3)
