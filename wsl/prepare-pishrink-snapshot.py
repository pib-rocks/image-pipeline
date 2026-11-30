#!/usr/bin/env python3
"""Prepare a checked PiShrink adapter for a disposable block snapshot."""
import sys
from pathlib import Path

source, destination = map(Path, sys.argv[1:])
text = source.read_text(encoding="utf-8")
changes = {
    'version="v26.03.16"': 'version="v26.03.16"',
    'if [[ ! -f "$img" ]]; then': 'if [[ ! -b "$img" ]]; then',
    'truncate -s "$endresult" "$img"': 'printf "%s\\n" "$endresult" > "$PIB_PISHRINK_SIZE_FILE"',
}
for old, new in changes.items():
    if text.count(old) != 1:
        raise SystemExit(f"Unsupported PiShrink: expected exactly one occurrence of {old!r}")
    text = text.replace(old, new, 1)
destination.write_text(text, encoding="utf-8")
