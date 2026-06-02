#!/usr/bin/env python3
"""Compatibility wrapper for the Codex collector's new adapter path."""

from pathlib import Path
import runpy


PLUGIN_DIR = Path(__file__).resolve().parent.parent
TARGET = PLUGIN_DIR / "adapters" / "codex" / "codex_local_collector.py"

runpy.run_path(str(TARGET), run_name="__main__")
