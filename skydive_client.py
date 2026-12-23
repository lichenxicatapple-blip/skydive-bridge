#!/usr/bin/env python3
"""Re-export of the authoritative Skydive Python SDK in skills/skydive/scripts/skydive_client.py."""

from __future__ import annotations

import pathlib
import sys

_SKILL_SCRIPTS = pathlib.Path(__file__).resolve().parent / "skills" / "skydive" / "scripts"
if str(_SKILL_SCRIPTS) not in sys.path:
    sys.path.insert(0, str(_SKILL_SCRIPTS))

from skydive_client import *  # noqa: F401,F403,E402
