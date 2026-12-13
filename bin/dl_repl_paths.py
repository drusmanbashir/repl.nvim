#!/usr/bin/env python3
"""Runtime naming is mirrored by lua/repl/paths.lua and tested for parity."""

from __future__ import annotations

import argparse
import json
import os
import platform
import re
import sys

FAMILIES = ["python", "r", "lua", "octave", "sage"]

_NAMESPACE_UNSAFE = re.compile(r"[^A-Za-z0-9._-]+")


def _env(name):
    value = os.environ.get(name)
    if value:
        return value
    return None


def sysname():
    # DL_REPL_PATHS_SYSNAME lets one host exercise the other's branch in tests.
    return _env("DL_REPL_PATHS_SYSNAME") or platform.system()


def is_darwin():
    return sysname() == "Darwin"


def runtime_dir():
    # TMPDIR is private to a login session on macOS.
    return _env("DL_RUNTIME_DIR") or _env("XDG_RUNTIME_DIR") or "/tmp"


def uid():
    override = _env("DL_REPL_PATHS_UID")
    if override is not None:
        try:
            return int(override)
        except ValueError:
            return 0
    return os.getuid()


def namespace():
    raw = _env("DL_SESSION_NAMESPACE")
    if not raw or not is_darwin():
        return None
    safe = _NAMESPACE_UNSAFE.sub("-", raw).strip("-")
    return safe or None


def _socket_for(base, variable):
    pinned = _env(variable + "_OVERRIDE") or _env(variable)
    if pinned:
        return pinned
    name = f"{base}-kitty"
    if is_darwin():
        name = f"{name}-{uid()}"
        ns = namespace()
        if ns:
            name = f"{name}-{ns}"
    return f"unix:{runtime_dir()}/{name}.sock"


def socket(family):
    if family not in FAMILIES:
        return None
    suffix = "" if family == "python" else f"-{family}"
    name = "DL_REPL_SOCKET" if family == "python" else f"DL_{family.upper()}_REPL_SOCKET"
    return _socket_for(f"dl{suffix}-repl", name)


def edit_socket():
    return _socket_for("dl-edit", "DL_EDIT_SOCKET")


def state_file():
    return _env("DL_FOCUS_SLIME_STATE_FILE") or (runtime_dir() + "/kitty-focus-slime-target.json")


def registry_file():
    return (
        _env("DL_FOCUS_SLIME_REGISTRY_FILE")
        or _env("DL_FOCUS_SLIME_PAIR_FILE")
        or (runtime_dir() + "/kitty-focus-slime-pair.json")
    )


# CCC control sockets are never REPL candidates.
SOCKET_EXCLUDES = ("kitty-focus.sock",)


def socket_globs():
    """Globs for "other kitty sockets worth probing"."""
    return ["/*kitty*.sock", "/*kitty*.sock-*"]


def socket_excluded(path):
    """True for sockets that must never be probed (see SOCKET_EXCLUDES)."""
    name = os.path.basename(path)
    return any(name.startswith(prefix) for prefix in SOCKET_EXCLUDES)


def discoverable_sockets(runtime=None):
    """Every probe-worthy kitty socket under `runtime`, CCC's excluded."""
    import glob as _glob

    base = runtime if runtime is not None else runtime_dir()
    found = set()
    for pattern in socket_globs():
        for path in _glob.glob(base + pattern):
            if not socket_excluded(path):
                found.add(path)
    return sorted(found)


def tmux_target():
    explicit = _env("NVIM_SLIME_TMUX_REPL_TARGET")
    if explicit:
        return explicit
    ns = namespace()
    if ns:
        return f"dlmain-{ns}:1"
    return "dlmain:1"


def dump():
    return {
        "sysname": sysname(),
        "runtime_dir": runtime_dir(),
        "namespace": namespace() or "",
        "sockets": {family: socket(family) for family in FAMILIES},
        "edit_socket": edit_socket(),
        "state_file": state_file(),
        "registry_file": registry_file(),
        "socket_globs": socket_globs(),
        "tmux_target": tmux_target(),
    }


def _get(path):
    data = dump()
    parts = path.split(":", 1)
    if parts[0] == "socket" and len(parts) == 2:
        return data["sockets"].get(parts[1]) or ""
    value = data.get(parts[0])
    if isinstance(value, list):
        return " ".join(value)
    return "" if value is None else str(value)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--json", action="store_true", help="print the full resolved table")
    parser.add_argument("--get", metavar="KEY", help="print one value (e.g. socket:python)")
    args = parser.parse_args(argv)

    if args.get:
        print(_get(args.get))
        return 0
    json.dump(dump(), sys.stdout, sort_keys=True)
    sys.stdout.write("\n")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
