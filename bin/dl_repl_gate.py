"""Deny Python focus only when fresh state confirms another backend."""

from __future__ import annotations

import json
import os
import time

DEFAULT_MAX_AGE = 3600

# Backends that own Python focus themselves; their presence is not a denial.
FOCUSABLE_PYTHON_BACKENDS = ("slime", "neopyter")


def max_age_from_env():
    """`DL_FOCUS_SLIME_MAX_AGE`, or the default. A non-numeric value falls back
    rather than raising: the gate may not fail closed on its own confusion."""
    raw = os.environ.get("DL_FOCUS_SLIME_MAX_AGE", "")
    try:
        return int(raw)
    except (TypeError, ValueError):
        return DEFAULT_MAX_AGE


def denies(state_file, now=None, max_age=None, expected_namespace=None):
    if now is None:
        now = time.time()
    if max_age is None:
        max_age = max_age_from_env()
    if expected_namespace is None:
        expected_namespace = os.environ.get("DL_SESSION_NAMESPACE", "")

    try:
        with open(state_file, encoding="utf-8") as handle:
            state = json.load(handle)
        if not isinstance(state, dict) or now - float(state.get("updated_at", 0)) > max_age:
            return False
    except (OSError, ValueError, TypeError):
        return False

    namespace = state.get("namespace")
    if expected_namespace and namespace and namespace != expected_namespace:
        return False
    backend = state.get("backend")
    return state.get("family") == "python" and backend not in (None, "", *FOCUSABLE_PYTHON_BACKENDS)
