#!/usr/bin/env python3
"""Create a local Raspberry Pi Imager 2.x manifest for a prepared PIB image."""

from __future__ import annotations

import argparse
import json
from datetime import datetime, timezone
from pathlib import Path
from urllib.parse import quote


VARIANTS = {
    "pib4edu": ("Raspberry Pi 4", "pi4-64bit", "https://downloads.raspberrypi.com/imager/icons/RPi_4.png"),
    "pib4advanced": ("Raspberry Pi 4", "pi4-64bit", "https://downloads.raspberrypi.com/imager/icons/RPi_4.png"),
    "pib5edu": ("Raspberry Pi 5", "pi5-64bit", "https://downloads.raspberrypi.com/imager/icons/RPi_5.png"),
    "pib5advanced": ("Raspberry Pi 5", "pi5-64bit", "https://downloads.raspberrypi.com/imager/icons/RPi_5.png"),
    "pib5museum": ("Raspberry Pi 5", "pi5-64bit", "https://downloads.raspberrypi.com/imager/icons/RPi_5.png"),
}


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--image", required=True, type=Path, help="compressed .img.zst path")
    parser.add_argument("--output", required=True, type=Path, help="manifest output path")
    parser.add_argument("--distro", required=True, help="WSL distribution name exposed as a Windows UNC share")
    parser.add_argument(
        "--windows-image-path",
        help="Windows-local image path; when supplied the manifest uses a local file URL instead of a WSL UNC URL",
    )
    parser.add_argument("--variant", required=True, choices=sorted(VARIANTS))
    parser.add_argument("--backend-version", required=True)
    parser.add_argument("--cerebra-version", required=True)
    parser.add_argument("--backend-commit", default="unknown")
    parser.add_argument("--backend-modified", choices=["yes", "no", "unknown"], default="unknown")
    parser.add_argument("--cerebra-commit", default="unknown")
    parser.add_argument("--cerebra-modified", choices=["yes", "no", "unknown"], default="unknown")
    parser.add_argument("--os-version", required=True)
    parser.add_argument("--comment", default="")
    parser.add_argument("--raw-size", required=True, type=int)
    parser.add_argument("--raw-sha256", required=True)
    parser.add_argument("--compressed-size", required=True, type=int)
    parser.add_argument("--compressed-sha256", required=True)
    args = parser.parse_args()

    image = args.image.resolve(strict=True)
    output = args.output
    if not image.name.endswith(".img.zst"):
        parser.error("--image must be a prepared .img.zst file")
    if not args.distro or any(c not in "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-" for c in args.distro):
        parser.error("--distro may contain only letters, digits, dot, underscore, and dash")
    if output.exists():
        parser.error(f"refusing to overwrite manifest: {output}")
    if args.raw_size <= 0:
        parser.error("raw image size must be positive")
    if args.compressed_size != image.stat().st_size:
        parser.error("compressed image size does not match the size measured by the pipeline")
    for label, value in (("raw", args.raw_sha256), ("compressed", args.compressed_sha256)):
        if len(value) != 64 or any(c not in "0123456789abcdef" for c in value):
            parser.error(f"{label} SHA-256 must be 64 lowercase hexadecimal characters")

    model, device_tag, icon = VARIANTS[args.variant]

    if args.windows_image_path:
        # wslpath -w returns e.g. E:\\folder name\\image.img.zst.
        windows_path = args.windows_image_path.replace("\\", "/")
        if len(windows_path) < 3 or windows_path[1:3] != ":/":
            parser.error("--windows-image-path must be an absolute drive-letter path")
        image_url = f"file:///{quote(windows_path, safe=':/')}"
    else:
        # A Windows file URL for the WSL UNC path: file://wsl.localhost/<distro>/<path>.
        unc_image_path = f"/{quote(args.distro, safe='')}/{quote(str(image).lstrip('/'), safe='/')}"
        image_url = f"file://wsl.localhost{unc_image_path}"

    entry = {
        "name": f"PIB template ({args.variant}) — {image.name.removesuffix('.img.zst')}",
        "description": (
            f"Prepared PIB image for {model}; {args.os_version}; "
            f"pib-backend {args.backend_version}; Cerebra {args.cerebra_version}. "
            f"Backend HEAD {args.backend_commit} (modified: {args.backend_modified}); "
            f"Cerebra HEAD {args.cerebra_commit} (modified: {args.cerebra_modified}). "
            "When writing this already-prepared PIB image, leave Imager's username and password fields empty to retain the existing pib account. For first-time setup from a fresh Raspberry Pi OS image, configure username pib and its password in Imager."
            + (f" Comment: {args.comment}" if args.comment else "")
        ),
        "icon": icon,
        "url": image_url,
        "extract_size": args.raw_size,
        "extract_sha256": args.raw_sha256,
        "image_download_size": args.compressed_size,
        "image_download_sha256": args.compressed_sha256,
        "release_date": datetime.now(timezone.utc).date().isoformat(),
        "init_format": "cloudinit-rpi",
        "devices": [device_tag],
        "architecture": "armv8",
    }
    manifest = {
        "imager": {
            "url": "https://www.raspberrypi.com/software/",
            "devices": [
                {
                    "name": model,
                    "description": "64-bit PIB-compatible Raspberry Pi model",
                    "icon": icon,
                    "tags": [device_tag],
                    "matching_type": "exclusive",
                    "architecture": "armv8",
                }
            ],
        },
        "os_list": [entry],
    }

    output.parent.mkdir(parents=True, exist_ok=True)
    with output.open("x", encoding="utf-8", newline="\n") as manifest_file:
        json.dump(manifest, manifest_file, indent=2, ensure_ascii=False)
        manifest_file.write("\n")
    print(f"Generated manifest: {output}")
    print(f"Imager image URL: {image_url}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
