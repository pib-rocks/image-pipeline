# Seekable Zstandard for PIB images

## Purpose

The optional seekable image lets Linux tools inspect a compressed PIB disk image through random reads without first writing the full uncompressed `.img` to storage. This is useful for checking partition tables, filesystems, and image contents. Raspberry Pi Imager writes the image sequentially; seekability is primarily an analysis feature.

Ordinary Zstandard compression normally produces one large frame. A reader that seeks into the middle must decode from the start of that frame. Seekable Zstandard splits the payload into independent frames and appends a seek table that maps uncompressed offsets to compressed frame offsets. A standard Zstandard decoder can still decompress the file sequentially because the table is stored as a skippable frame.

## Reader stack

The project uses separate tools to create and to inspect seekable images. `t2sz` remains the selected encoder. **Preferred reader: `ratarmount`**, which exposes a compressed non-TAR file as a virtual uncompressed file through FUSE. Attach that file as a read-only loop device so Linux tools can inspect its partition table and files without writing the full raw image to disk.

1. **Create: `t2sz`.** The opt-in pipeline mode uses `t2sz` in raw mode at compression level 3, with 8 MiB frames and all available CPU cores. It writes the seek table, then records the compressed size and SHA-256 in the Imager manifest. A full readback with `zstd -t` runs only when `-VerifyArchive` (`--verify-archive`) is enabled. `t2sz` was selected because it is a small standalone CLI with an official Debian package and controls both frame size and parallel workers. See the [t2sz project](https://github.com/martinellimarco/t2sz).
2. **Inspect: `ratarmount` + FUSE + Linux loop devices.** Mount the compressed raw image with `ratarmount`; it exposes the uncompressed view as a virtual file. Attach that file to a read-only loop device, then mount its partitions read-only. Random access is efficient at Zstandard frame boundaries, so use multi-frame seekable output. The existing single-frame `.zst` needs sequential decoding from the beginning for later offsets; re-encode it as seekable before relying on random-read performance. See the [ratarmount project](https://github.com/mxmlnkn/ratarmount).

Other candidates:

- **`ratarmount-rs`:** a newer Rust implementation that can FUSE-mount ordinary `.zst` and seekable tables. For a single-frame image, its documented behavior requires materializing the decompressed stream in memory or a temporary file, so it does not meet the no-full-extraction goal for this image.
- **NBDKit with a custom plugin:** could expose requested blocks from userspace, but no ready-made plugin for this format and disk-image use was identified. It would require a maintained plugin and an available NBD kernel interface.
- **`lzopfs`:** another FUSE option that exposes supported compressed files as virtual uncompressed files. Keep it as an alternative, not the selected reader candidate; its README warns that error handling is limited. See the [lzopfs project](https://github.com/vasi/lzopfs).

This is a userspace decompression stack. FUSE and loop devices are existing kernel interfaces; it does not require WSL's unavailable `ublk_drv` or a custom kernel. Before mounting, confirm that `/dev/fuse` and `/dev/loop-control` are available in the selected WSL distribution; availability can differ between installations.

`ratarmount` is an optional analysis dependency, not a requirement for building images. Install it in the selected WSL distribution following the [upstream installation instructions](https://github.com/mxmlnkn/ratarmount#installation); confirm `/dev/fuse` and loop-device support before attempting a mount.

## Pipeline interface

Seekable output is opt-in:

- Windows: `-SeekableZstd`
- Bash: `--seekable-zstd`

The option writes the existing `NAME.img.zst` artifact and manifest in seekable format. The default remains the current `zstd -T0 -3` output and does not require `t2sz`. The selected WSL distribution must have `t2sz` installed before the launcher starts the image capture or processing.

The output is still a standard Zstandard stream. Raspberry Pi Imager 2.0.12 added support for multi-frame `.img.zst` images. The seek table is an additional skippable frame; see the [Zstandard seekable format description](https://github.com/facebook/zstd/tree/dev/contrib/seekable_format) and [Imager 2.0.12 release notes](https://github.com/raspberrypi/rpi-imager/releases). Write the prepared image to a separate SD card and complete the first-boot procedure before distribution.

## Frame-size and performance notes

An 8 MiB frame is the current fixed compromise between random-read cost and compression ratio. On a cache miss, a small read may decode up to one containing frame; a larger frame can improve compression but makes cold random reads more expensive. Repeated reads may be served from caches. For a 64 GiB image, 8 MiB frames produce roughly 8,192 seek-table entries, so table size is negligible compared with the image.

The seekable output still requires a full sequential compression pass. Converting an existing single-frame `.zst` requires sequential decompression and recompression; appending a table alone cannot make that single frame independently seekable. Recover a raw image with `zstd -dc NAME.img.zst > NAME.img` when needed; seekable output remains a standard Zstandard stream.

## Inspect a seekable image

Install `ratarmount` in the selected WSL distribution and confirm `/dev/fuse` and loop-device support. Use a persistent index path outside the image directory so later inspections can reuse it; an in-memory or omitted index is rebuilt by scanning the compressed file on each mount.

```bash
IMAGE=/path/to/NAME.img.zst
MOUNT=/mnt/pib-image
INDEX="$HOME/.cache/ratarmount/NAME.img.zst.index.sqlite"
mkdir -p "$(dirname "$INDEX")" "$MOUNT"
ratarmount --fuse ro --index-file "$INDEX" "$IMAGE" "$MOUNT"
```

Ratarmount exposes the virtual `.img` inside the mount directory. Attach it with `losetup --read-only --partscan`, inspect the partition table, then mount FAT with `ro` and ext4 with `ro,noload`. After inspection, unmount the filesystems, detach the loop device, and run `ratarmount --unmount "$MOUNT"`. Keep the index for subsequent inspections of the same image; Ratarmount checks whether it matches the source.

Other seekable encoders exist, including [zstdseek](https://github.com/SaveTheRbtz/zstd-seekable-format-go), [zeekstd](https://github.com/rorosen/zeekstd), and the upstream [Zstandard seekable C API](https://github.com/facebook/zstd/tree/dev/contrib/seekable_format). The project currently standardizes on `t2sz`; changing encoders should preserve the seek-table format, sequential Zstandard compatibility, frame sizing, output verification, and Imager compatibility.
