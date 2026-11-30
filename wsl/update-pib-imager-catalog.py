#!/usr/bin/env python3
"""Add a generated image entry to a shared Raspberry Pi Imager catalog."""

import json
import os
import sys
import tempfile
from pathlib import Path

catalog_path, entry_path = map(Path, sys.argv[1:])
entry = json.loads(entry_path.read_text(encoding="utf-8"))
catalog = json.loads(catalog_path.read_text(encoding="utf-8")) if catalog_path.exists() else {"imager": {"url": entry["imager"]["url"], "devices": []}, "os_list": []}
devices = catalog["imager"]["devices"]
entries = catalog["os_list"]
for device in entry["imager"]["devices"]:
    if not any(existing.get("tags") == device.get("tags") for existing in devices):
        devices.append(device)
for image in entry["os_list"]:
    entries[:] = [existing for existing in entries if existing.get("url") != image["url"]]
    entries.append(image)
fd, temporary = tempfile.mkstemp(prefix=catalog_path.name + ".", suffix=".part", dir=catalog_path.parent)
try:
    with os.fdopen(fd, "w", encoding="utf-8", newline="\n") as output:
        json.dump(catalog, output, indent=2, ensure_ascii=False)
        output.write("\n")
        output.flush()
        os.fsync(output.fileno())
    os.replace(temporary, catalog_path)
finally:
    if os.path.exists(temporary):
        os.unlink(temporary)
