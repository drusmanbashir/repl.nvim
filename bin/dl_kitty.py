"""Shared Kitty identity and pair-registry readers."""

from __future__ import annotations

import json
import os
import subprocess

def load_json(path):
    with open(path, "r", encoding="utf-8") as handle:
        return json.load(handle)


def window_key(payload):
    """Stable `listen_on::window_id` identity for one kitty window."""
    if not isinstance(payload, dict):
        return None
    listen_on = payload.get("listen_on")
    window_id = payload.get("window_id")
    if not listen_on or window_id in (None, ""):
        return None
    return f"{listen_on}::{int(window_id)}"



def load_registry(registry_file):
    """The pair registry with its three index dicts guaranteed present.

    A missing or non-dict file yields an empty registry rather than raising --
    callers treat "no pairs" as a miss, never as an error.
    """
    registry = {}
    if os.path.exists(registry_file):
        loaded = load_json(registry_file)
        if isinstance(loaded, dict):
            registry = loaded
    pairs = registry.get("_pairs")
    by_source = registry.get("_by_source")
    by_target = registry.get("_by_target")
    registry["_pairs"] = pairs if isinstance(pairs, dict) else {}
    registry["_by_source"] = by_source if isinstance(by_source, dict) else {}
    registry["_by_target"] = by_target if isinstance(by_target, dict) else {}
    return registry


def kitty_ls(kitty_bin, socket):
    raw = subprocess.check_output(
        [kitty_bin, "@", "--to", socket, "ls"],
        text=True,
        stderr=subprocess.DEVNULL,
    )
    return json.loads(raw)


def try_kitty_ls(kitty_bin, socket):
    """`kitty_ls` or None. A dead socket is an ordinary outcome here: both
    helpers probe several sockets and expect most of them not to answer."""
    try:
        return kitty_ls(kitty_bin, socket)
    except Exception:
        return None


def active_entry(entries, history):
    if not entries:
        return None
    active = next((entry for entry in entries if entry.get("is_active")), None)
    if active is not None:
        return active
    if history:
        return next((entry for entry in entries if entry.get("id") == history[0]), entries[0])
    return entries[0]


def active_window_in_os_window(os_window):
    tab = active_entry(os_window.get("tabs", []), os_window.get("active_tab_history"))
    if tab:
        return active_entry(tab.get("windows", []), tab.get("active_window_history"))
