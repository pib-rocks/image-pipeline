#!/usr/bin/env python3
"""Copy stdin to stdout, recording SHA-256 only after successful completion."""
import hashlib
import sys
from pathlib import Path

digest_path = Path(sys.argv[1])
expected_size = int(sys.argv[2]) if len(sys.argv) > 2 else None
digest = hashlib.sha256()
size = 0
while chunk := sys.stdin.buffer.read(4 * 1024 * 1024):
    sys.stdout.buffer.write(chunk)
    digest.update(chunk)
    size += len(chunk)
sys.stdout.buffer.flush()
if expected_size is not None and size != expected_size:
    raise SystemExit(f"stream length mismatch: expected {expected_size}, got {size}")
digest_path.write_text(f"{digest.hexdigest()}\n", encoding="ascii")
