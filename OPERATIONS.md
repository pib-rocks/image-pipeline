# Build and operator workflow

## Start the build from Windows

Use the shortcut configured during [workstation setup](SETUP.md#desktop-shortcut), or invoke the launcher directly. Prefer the external SSD for routine runs when it is available. The following external-workspace example lets the launcher attach the configured VHDX when needed. Replace the repository path if needed, and use `-WorkspaceVhdxPath` if the VHDX is stored elsewhere:

Show the launcher's parameters with `Get-Help .\start-pib-image-build.ps1 -Full` or run it with `-Help`. The Linux script also accepts `--help`.

From Command Prompt, the path-independent wrapper forwards all arguments to the same PowerShell launcher, displays whether the run succeeded or failed, waits for a key before closing, and returns the launcher's exit code:

```cmd
"C:\path\to\PIB\start-pib-image-build.cmd" -Distro Ubuntu -WorkspaceDirectory /mnt/pib-storage/pib-work -CompressedOutputDirectory "D:\PIB-ImageBuild\PIB-images" -SeekableZstd -VerifyArchive
```

```text
powershell.exe -NoProfile -NoExit -ExecutionPolicy Bypass -File "C:\path\to\PIB\start-pib-image-build.ps1" -Distro Ubuntu -WorkspaceDirectory /mnt/pib-storage/pib-work -CompressedOutputDirectory "D:\PIB-ImageBuild\PIB-images" -SeekableZstd -VerifyArchive
```

This is the external-SSD shortcut. It deliberately stops if the requested SSD workspace is unavailable; it does not silently redirect large files to local WSL storage. For a run that intentionally omits the SSD, use a separate command or shortcut with `-WorkspaceDirectory /var/lib/pib-image-work`; the launcher then uses local WSL storage and asks for confirmation. Simply omitting `-WorkspaceDirectory` is not enough to force local storage: if `/mnt/pib-storage` is already mounted, the launcher selects it automatically. On the local-storage prompt, Enter or `y` continues by default and `n` cancels. Check the local WSL physical-space budget first.

If the configured SSD seems unavailable, first check whether its Windows volume and VHDX file are accessible. When the VHDX exists but is not mounted in WSL, the external-workspace launcher can attach it. If the SSD or VHDX is unavailable, reconnect it and retry, or choose the local workspace `/var/lib/pib-image-work` for this run. The compressed image and manifest still default to Windows Downloads. Keep the existing external-SSD shortcut unchanged for later use.

The launcher opens a visible Administrator PowerShell when it needs to attach the workspace VHDX. It closes automatically after a successful attach. If the attach fails, the window remains open until Enter is pressed so the error and exit code can be reviewed; do not rerun the entire pipeline as Administrator. See [workspace and storage](WORKSPACE.md) for physical free-space estimates; WSL `df` reports virtual capacity and cannot show remaining host space for a dynamic VHDX.

The same window behavior applies when the launcher needs administrator rights to share a USB reader: success closes the administrator window, while failure keeps its diagnostic visible until Enter is pressed.

The launcher honors `-Distro` when specified. Otherwise it selects the only installed distribution; if several are installed, it selects the only one that passes the repository and tool check, or prompts when the choice remains ambiguous. The PowerShell probe does not test the kernel target. Bash checks `dm-snapshot` before capture. For physical-card runs, it prefers the only mass-storage/card-reader device already shared with WSL. It starts the selected WSL distribution before USB attachment and stops only its temporary keep-alive process after the run; other WSL processes are left alone. The launcher then scans the attached disk for Raspberry Pi boot files, and the disk selection shows only media that pass that scan. If no device is already shared, it filters `usbipd list` to mass-storage/card-reader rows and asks for a bus ID when several match. A previously unshared reader needs a one-time UAC bind; the launcher attaches it if not already attached.

After attachment, the launcher scans supported USB/removable disks and requires an MBR/DOS partition table with exactly two partitions before mounting anything. Partition 1 must be FAT/vfat and contain Raspberry Pi boot files (`config.txt`, `cmdline.txt`, a `kernel*.img`, and a root `.dtb`); partition 2 must be ext4 and contain a supported `/etc/pib_hardware_variant`. The ext4 root is mounted read-only with `noload`, so its journal is not replayed. Only supported PIB image candidates are listed; when none match, the warning explains the required table, partition layout, or missing files. A manually preselected `-Device` is checked the same way by the Linux pipeline before it reads the card. The source identity and full capacity are recorded in the build report; use `-Verbose` to display detailed pipeline messages. The physical device remains read-only.

For an explicitly requested `/mnt/pib-storage` workspace, the configured VHDX file must exist at the default path `D:\PIB-ImageBuild\pib-workspace.vhdx` or the path set with `-WorkspaceVhdxPath`, even if a filesystem is already mounted. The launcher accepts an existing ext4 mount labelled `pib-storage`; it does not verify that an already-mounted filesystem came from the configured VHDX. If `/mnt/pib-storage` is not mounted, it uses a uniquely labelled ext4 filesystem already visible to WSL or attaches the configured VHDX from a visible Administrator PowerShell if none is visible, then mounts by UUID and verifies the workspace path. It stops if the VHDX is missing, the filesystem is absent or ambiguous, or the workspace path is not on the expected filesystem. The launcher does not create a VHDX. With no workspace option, it uses `/mnt/pib-storage/pib-work` if that mount point is already mounted; this automatic selection checks for a mount point but does not check the filesystem label or its association with the configured VHDX. Otherwise it uses local WSL storage and asks for confirmation. See [workspace and storage](WORKSPACE.md) for paths, mount behavior, and capacity planning. The launcher detaches the reader if it attached it for this run.

To rerun validation and image processing against a saved raw capture, use `-SourceImage`. This skips `usbipd`, does not require a card reader, and does not modify the supplied image. The launcher accepts either a Windows path or an absolute WSL path; direct Bash runs accept a path in WSL or on a Windows-mounted drive. The pipeline records the resolved path and size in its report, then processes it after preflight checks. Use `-Verbose` to display those details before processing. The supplied image is opened read-only. Each run needs a fresh artifact name; existing outputs are never overwritten.

```powershell
.\start-pib-image-build.ps1 -Distro Ubuntu -SourceImage "/var/lib/pib-image-work/captures/NAME-source.img"
```

A raw image stored in WSL's Linux filesystem can also be passed through the Windows launcher:

```powershell
.\start-pib-image-build.ps1 -Distro Ubuntu -SourceImage "/home/<linux-user>/PIB-images/NAME-source.img"
```

The pipeline defaults to offline sanitation. Use `-CompactTemplate` (`--compact-template`) for compact sanitation; `-TemplateOffline` (`--template-offline`) is retained as a compatibility alias. Use `-Comment TEXT` (`--comment TEXT`) to set the manifest comment or `-SkipComment` (`--skip-comment`) to suppress the optional prompt. `-VerifyArchive` (`--verify-archive`) enables a full compressed-file readback with a progress indicator when the installed zstd supports it; otherwise verification runs without progress.

By default, the launcher shows pipeline stages, progress from external tools, and errors. Add `-Verbose` to the Windows launcher or `--verbose` to a direct Bash run to include detailed launcher, pipeline, and sanitation messages.

After compression and any requested archive verification, the pipeline prints the compressed file's path and size in GB and GiB. After the optional comment and successful catalog update, it prints the path to the individual `NAME.rpi-imager-manifest`. The shared `pib-images.rpi-imager-manifest` remains beside it and is the catalog to open in Raspberry Pi Imager.

The workspace root is a path inside the WSL Linux filesystem:

```powershell
.\start-pib-image-build.ps1 -BusId 2-3 -Distro Debian -WorkspaceDirectory /var/lib/pib-image-work
```

To use a mounted Linux filesystem for the whole workspace and put the compressed image plus Imager manifest on an external Windows drive:

```powershell
.\start-pib-image-build.ps1 -Distro Ubuntu -WorkspaceDirectory /mnt/pib-storage/pib-work -CompressedOutputDirectory 'E:\PIB-images'
```

Add `-SeekableZstd` to that command to create seekable Zstandard output.

The workspace creates `captures`, `work`, and `prepared` subdirectories; `prepared/` contains build reports. `CompressedOutputDirectory` accepts either a Windows drive path or an absolute WSL path. The Windows launcher defaults it to `%USERPROFILE%\Downloads\PIB-images`; direct Bash defaults it to `prepared/`. When it points to a Windows drive, the pipeline creates a local file URL in the manifest. The image destination must have room for the worst-case compressed image; the workspace capacity is checked separately.

`-Device` can preselect the Linux disk path. The pipeline records its identity and size, then processes it automatically after preflight checks; use `-Verbose` to display those details. `-SourceImage` accepts a saved raw image instead of a physical card and runs without selecting a USB bus. No PIB variant is requested; it is read from the image.

For routine shortcuts, leave `-BusId` unset so the launcher can select a unique reader from current `usbipd list` output. A bus ID can change after reconnecting. Set `-Distro` explicitly if the WSL distribution should be fixed. Avoid hard-coding `-Device` unless the Linux device path is known to remain stable; `/dev/sdX` names can change after reattachment.

## Attach and identify the card manually

For a manual build, open the prepared WSL2 distribution and leave its terminal running. In PowerShell, run `usbipd list` and identify the reader by its device description and VID:PID. Set the variable below to the bus ID from your own output.

```powershell
usbipd list
```

If the reader is marked `Not shared`, open an elevated PowerShell session and bind it once using the bus ID from the list.

```powershell
usbipd bind --busid <BUSID>
```

From regular PowerShell, attach the reader if needed and verify its state with `usbipd list`. While attached, the reader is available to WSL and Windows releases it. [Microsoft USB sharing instructions](https://learn.microsoft.com/windows/wsl/connect-usb)

```powershell
usbipd attach --wsl --busid <BUSID>
usbipd list
```

In WSL, use the model, serial if available, and byte capacity to identify the expected card. The model and serial can describe the reader itself. A reader can expose multiple logical units (LUNs), including a zero-capacity entry for an empty slot. Choose the positive-capacity `TYPE=disk` entry with the expected card size and its FAT boot and ext4 root partitions. Use the whole-disk path, such as `/dev/sdX`, for the build. Device paths can change on reattachment.

```sh
lsblk --bytes --paths -o NAME,TYPE,SIZE,MODEL,SERIAL,TRAN,RM,FSTYPE,MOUNTPOINTS
```

## Build

The workspace for captures and the copy-on-write snapshot must be on one persistent WSL Linux filesystem. The snapshot uses a sparse overlay whose allocation grows as blocks change; preflight conservatively allows up to the full source size for it. For a 64 GB physical-card source, the exact preflight budget is about 121 GiB in the Linux workspace (full capture + worst-case overlay + 1 GiB reserve) and about 61 GiB on the separate compressed-output filesystem (worst-case compressed image + 1 GiB reserve). Actual snapshot allocation and compressed output can be smaller. If output is on the same Linux filesystem as the workspace, the combined preflight is about 180 GiB (three source-sized files plus one 1 GiB reserve). Reprocessing an existing raw source needs about 61 GiB in the workspace for the overlay and about 61 GiB for output when the filesystems are separate. WSL VHDX host free space remains the physical limit; if the VHDX and a Windows-drive output share a host volume, that volume must have room for both to grow.

By default the pipeline stores all local WSL working data under `/var/lib/pib-image-work`: immutable physical-card captures in `captures/`, build reports and prepared images in `prepared/`, and temporary snapshot work in `work/`. `--workspace-dir PATH` uses the same layout below PATH. It hashes the card while writing the immutable archive to a `.part` file, checks its byte count, then promotes the complete capture to `.img` and writes its adjacent `.capture-report`; an interrupted capture remains a `.part` and is never treated as a complete source. Changes are written separately to a snapshot. After compression, immediately before manifest generation, it optionally prompts for a free-form image comment; pressing Enter skips it. Pass `--comment TEXT` to set it without prompting or `--skip-comment` to suppress the prompt. The comment is recorded in the report and Imager description, which is visible to anyone who loads or receives the manifest; do not enter credentials or other secrets. After mounting the snapshot, the pipeline identifies the PIB hardware variant, Raspberry Pi OS release, and `pib-backend`/`cerebra` Git versions using the installer's release-tag precedence. These values are written to the report and Imager description; a missing Git checkout or unavailable Git metadata is reported as `unknown`. Git lookup is limited to the two image repositories and disables system/global config and fsmonitor. It records the full HEAD commit and a modified yes/no/unknown flag alongside the display version; ignored files and submodule contents are excluded, and configured Git filters or errors produce unknown. After shrinking and filesystem usage measurement, it streams the reduced snapshot through Zstandard level 3 and calculates raw and compressed hashes during the stream. The pipeline does not save a second raw `.img`; decompress the `.img.zst` to recover it when needed. Pass `--seekable-zstd` to produce independent 8 MiB frames and a seek table instead; this requires `t2sz`, while the default keeps using `zstd -T0 -3`. `--compressed-output-dir PATH` places the `.img.zst` and matching manifest in that directory; otherwise they go to the selected Linux output directory (`prepared/` by default). The manifest includes image hashes, detected PIB hardware variant, OS and software versions, `cloudinit-rpi` customization format, and a URL appropriate to the image path. On success the temporary WSL work directory is removed; the immutable source archive remains. On failure the working directory is retained and its path is recorded in the report.

### Capture a card without processing

The launcher has no capture-only mode. For an explicitly requested capture, verify the exact whole-disk device and capacity, confirm its partitions are unmounted, and ensure a full capture fits on a persistent Linux filesystem. The source contains unsanitized data. Replace the example values and use a unique output name:

```bash
set -Eeuo pipefail
umask 077
DEVICE=/dev/sdX                    # whole-disk path verified with lsblk
EXPECTED_BYTES=63998787584         # exact capacity from blockdev --getsize64
FINAL=/var/lib/pib-image-work/captures/pib-template-YYYYMMDD-source.img # unique run name
PART="$FINAL.part"
REPORT="$FINAL.capture-report"
test -b "$DEVICE"
test "$(blockdev --getsize64 "$DEVICE")" = "$EXPECTED_BYTES"
if lsblk -nrpo MOUNTPOINT "$DEVICE" | grep -q '[^[:space:]]'; then
  echo 'Source device has mounted filesystems; refusing capture' >&2
  exit 1
fi
test ! -e "$FINAL" && test ! -e "$PART" && test ! -e "$REPORT"
mkdir -p "$(dirname "$FINAL")"
STREAM_SHA="$(dd if="$DEVICE" bs=4M iflag=fullblock status=progress | tee -- "$PART" | sha256sum | awk '{print $1}')"
sync -- "$PART"
test "$(stat -c '%s' "$PART")" = "$EXPECTED_BYTES"
FILE_SHA="$(sha256sum "$PART" | awk '{print $1}')"
test "$STREAM_SHA" = "$FILE_SHA"
mv -- "$PART" "$FINAL"
sync -- "$FINAL"
printf 'captured_at_utc=%s\nbytes=%s\nsha256=%s\n' "$(date -u +%FT%TZ)" "$EXPECTED_BYTES" "$FILE_SHA" > "$REPORT"
chmod 0600 "$REPORT"
```

### Resume an interrupted physical-card capture

An interrupted capture remains a `.img.part`; do not process it as a source image or overwrite it with a new run. The current resume helper requires the external `pib-storage` filesystem mounted at `/mnt/pib-storage`; local WSL captures cannot be resumed with this helper. With the same card reinserted and attached to WSL, resume it from Windows using the wrapper below. Supply the WSL whole-disk path, exact `.part` path, and the expected capacity and serial from the original card-identification output:

```powershell
.\resume-pib-image-capture.ps1 `
  -Device /dev/sdX `
  -PartialImage /mnt/pib-storage/pib-work/captures/NAME-source.img.part `
  -ExpectedBytes 63998787584 `
  -ExpectedSerial 0123456789ABCDE
```

The wrapper makes one foreground WSL call and passes helper arguments separately, avoiding PowerShell 5.1 shell-string quoting; the helper mounts the unique attached ext4 filesystem labelled `pib-storage` and keeps WSL active for the whole operation. This supports alternate workspace VHDX files whose filesystem UUID differs; zero or multiple matching filesystems stop the resume rather than selecting one ambiguously. It checks source capacity and serial, confirms no card partition is mounted, then compares SHA-256 for the saved file's final 4 MiB against the same byte range read from the card. The USB serial may describe the reader rather than the card. Keep the same physical card inserted throughout: the boundary check proves continuity at that point, not that every earlier byte in a partial file came from this card. On a match, the helper reads only the remaining range, syncs it, checks the exact total size, hashes the complete capture, and writes a temporary `.capture-report.part`. It then promotes `.img.part` to `.img` and publishes the final `.capture-report`. If interrupted after the image was promoted but before the report was published, the helper can verify the final block and finish report publication. A shared `flock` prevents the normal capture pipeline and resume helper from writing the same partial image concurrently. The report stores the resume offset, checked block size/hash, final image hash, and elapsed milliseconds for block verification, resumed read plus sync, whole-file hashing, and the full resume operation. Keep the card attached and the terminal open until the wrapper exits successfully.

Run from a terminal in WSL:

```sh
sudo bash wsl/build-pib-image.sh \
  --device /dev/sdX \
  --workspace-dir /var/lib/pib-image-work
```

Replace `/dev/sdX` with the verified whole-disk path. The script resolves it, records its model, serial, transport and byte size in the report, rejects mounted devices and the WSL root disk, then reads it automatically after preflight checks. Use `--verbose` to display the source details. It only passes the physical device as the input to `dd`; all filesystem changes are made to the captured working image.

To use an existing raw capture directly from WSL, omit `--device` and pass its WSL or Windows-mounted path with `--source-image`. Physical captures from the pipeline are already stored at the default WSL-local path:

```sh
sudo bash wsl/build-pib-image.sh \
  --source-image /var/lib/pib-image-work/captures/NAME-source.img \
  --workspace-dir /var/lib/pib-image-work
```

The script verifies that the source is a non-empty regular file, records its resolved path and size in the report, then processes it after preflight checks. Use `--verbose` to display those source details. By default it records the SHA-256 from an adjacent `NAME-source.img.capture-report` as unverified without rereading the whole source, and validates that the recorded byte size matches. If the report is absent, the hash is recorded as unknown. Add `--verify-source` to read the whole source and compare its SHA-256 with that report; verification fails if the report is missing or the hash differs. The source image is opened read-only and snapshot changes are stored separately. Use a new `--name` for each rerun because existing output artifacts are never overwritten.

Before the full physical-card capture, the launcher checks for an MBR/DOS table with exactly two partitions: Raspberry Pi boot files on partition 1 and one of these values on the ext4 root in partition 2: `pib4edu`, `pib4advanced`, `pib5edu`, `pib5advanced`, or `pib5museum`. This matches the layout the image pipeline can process and prevents a long capture before rejecting a differently arranged card. The pipeline then verifies the complete image layout: Raspberry Pi OS Trixie 64-bit, the expected FAT/ext4 partition layout, cloud-init Raspberry Pi integration, and the installed PIB app. It checks that `/etc/cloud/cloud.cfg.d/99_raspberry-pi.cfg` enables NoCloud and points its seed directory to `file:///boot/firmware`; the boot `cmdline.txt` does not need a `ds=nocloud` argument for this Raspberry Pi OS configuration. It derives the Pi 4 or Pi 5 Imager tag from the recorded variant and records the OS release plus `pib-backend` and `cerebra` Git versions. If full layout validation fails, the report names the missing or unsupported requirement; do not edit the tag mapping to make an unrecognized value pass without checking the installed software and hardware support.

After the report is created, it records elapsed preflight time and each major pipeline stage (capture/snapshot, validation, sanitation, FAT zeroing, PiShrink, filesystem measurement, compression/hashing, and manifest generation), plus total elapsed time. Failures before report creation are shown in the terminal. Compact sanitation includes a Docker reset; the cleanup report records its total duration and, in compact mode, Docker-reset duration. These timings support later optimization and exclude time spent before the pipeline starts.

After PiShrink, the build remounts the final image read-only and logs root/boot filesystem size, used, free (`size - used`), and available (`df`'s non-root availability) bytes, plus totals. Used space includes filesystem metadata; available space excludes ext4-reserved blocks, so it can be lower than free space. The build streams the reduced snapshot through Zstandard level 3 and records hashes for the raw stream and compressed file. It verifies the compressed file only when `-VerifyArchive` is enabled. If the compressed destination is a Windows-mounted drive, the adjacent manifest uses a local Windows file URL that Imager can load.

## Open the image in Raspberry Pi Imager

Use Raspberry Pi Imager 2.x; Imager 1.x does not support the image `cloudinit-rpi` customization format. Imager 2.0.12 supports the multi-frame `.img.zst` images created with `-SeekableZstd`. Keep the compressed image on a Windows-accessible drive. In Windows Explorer, double-click `pib-images.rpi-imager-manifest` to open the generated catalog in Imager. If the file association is unavailable, select it from **App Options → Content Repository → Edit → Use custom file**, then apply and restart Imager. The Windows launcher defaults to `%USERPROFILE%\\Downloads\\PIB-images`; set `-CompressedOutputDirectory` to choose another drive. Do not select **Use custom image** if you need Imager customization; that path writes the image without using manifest metadata.

The shared catalog contains multiple `os_list` entries and merges device definitions. Each entry retains its own image URL, sizes, hashes, and compatible device tags. Removing an image file does not automatically remove its catalog entry.

When the manifest loads, Imager should list the local PIB template and show its standard customization wizard. The wizard can set hostname, network/Wi-Fi, SSH, locale and other supported Raspberry Pi settings. To use SSH without installing a client key, enable SSH and choose **Use password authentication**; **Allow public-key authentication only** requires an authorized key for login. Because this is an already-prepared PIB image, leave the username and password fields empty to keep its existing `pib` account. The local PIB SSH helper can then install the workstation public key on first access. The manifest cannot lock the username to `pib`; arbitrary usernames remain unsupported while PIB services use hard-coded `/home/pib` paths. The global **Skip customisation** action skips all settings. No settings are embedded as defaults in the manifest.

After a manual build has finished, detach the reader from PowerShell using the same bus ID.

```powershell
usbipd detach --busid <BUSID>
```

## Inspect a freshly written card read-only

For a cleanup dry-run on the physical card, first inventory Windows disks and USB devices (`Get-Disk`, `Get-Partition`, `Get-Volume`, `usbipd list`) and identify the reader by model, serial, and exact byte capacity. Confirm the matching USB bus ID and Linux block device independently; never infer `/dev/sdX` from a prior session. Binding a reader with `usbipd bind` can require Administrator PowerShell. Attach only the verified bus ID with `usbipd attach --wsl --busid <BUSID>`, then confirm `lsblk -b -o NAME,SIZE,MODEL,SERIAL,TYPE,FSTYPE,LABEL,PARTUUID,MOUNTPOINTS` matches the same capacity and partition layout. Run WSL root commands as `wsl.exe -d Ubuntu -u root -- ...`; avoid noninteractive `sudo` in a process without a PTY, which can hang waiting for a password. Mount only the identified Linux root partition read-only with journal replay disabled, for example `mount -t ext4 -o ro,noload /dev/<verified-root-partition> /mnt/pib-card-root`, then verify `findmnt -no SOURCE,FSTYPE,OPTIONS /mnt/pib-card-root` includes `ro` and `noload`/`norecovery`. Confirm the mounted root's `etc/os-release`, `usr`, and `var` identify a real Linux root filesystem. A valid fresh Raspberry Pi OS root may not have `/home/pib`; `cleanup-pib.sh --root ... --template-offline` must accept it for dry-run and must not create that account. This relaxed rule applies only to offline root mode; live cleanup still requires `/home/pib`, while the full image-build pipeline separately requires its PIB application tree. Run the exact cleanup command without `--apply`, inspect the candidate paths and estimated bytes, then unmount the root partition and detach the same USB bus ID. Confirm no card partition remains mounted and `usbipd list` shows the reader detached. Never run `--apply`, filesystem repair, or PiShrink on the physical source card.

## First-boot verification

Write the already-prepared image to a separate test card using the generated manifest. Verify that Imager opens the customization wizard; that leaving the username and password fields empty retains the existing `pib` account and that requested hostname/network/SSH/locale settings apply; and that cloud-init completes, root expands, and PIB services start. For SSH, verify host keys exist (`/etc/ssh/ssh_host_*_key`) even when the SSH step was skipped in Imager. If the daemon logs `no hostkeys available`, inspect the `pib-ssh-hostkeys.service` journal; the unit must be enabled by `multi-user.target` and complete before `ssh.service`. Verify password authentication when that mode was selected; distinguish a stopped/unreachable daemon from `Permission denied (publickey)`, which indicates key-only authentication or an account/authentication issue. Confirm the report hashes. The source card must remain unchanged.


## Recovery and data handling

If the external `pib-storage` VHDX reports ext4 I/O errors, a journal abort, `emergency_ro`, or refuses to mount, use the dedicated [PIB workspace recovery skill](.agents/skills/pib-workspace-recovery/SKILL.md) and run `repair-pib-workspace.ps1` only when recovery is requested. The helper shuts down WSL, attaches the selected VHDX bare, checks the unmounted filesystem by UUID, and restores the selected distro's `/etc/fstab`. It does not repair physical SD cards, source images, or the WSL distro disk, and it does not restart a failed image build.

On failure, the script prints the specific reason and stage, attempts to unmount paths and detach loop devices it created, writes the failing stage to the report, and preserves the raw input/archive and WSL working directory for diagnosis. If a shell command fails without a specific handler, the error names its script line, exit code, and stage and points to the command diagnostic immediately above. Ctrl+C and SIGTERM are identified as interruptions. If a mount cannot be released, the script preserves the mount directory and loop device and reports that state for manual recovery. A completed `.img.zst` is published only after shrinking, filesystem measurement, and hashing complete. Use a new `--name` for a later run if output artifacts already exist.

The raw source image retains all source-card data, including secrets that the cleanup removes from the template. Store it in a restricted location and delete it according to the team's retention policy. The cleanup is targeted and does not inspect arbitrary PIB deployment files or Docker volumes for credentials.

No defragmentation is used. PiShrink reduces the ext4 filesystem and partition when possible, and the adapter zero-fills free ext4 blocks in both paths. The pipeline zero-fills free FAT clusters before shrinking. When PiShrink skips shrinking, the WSL pipeline retains the original image length, which can include a tail after the last partition.

## References

- [Raspberry Pi Imager local manifest format](https://github.com/raspberrypi/rpi-imager/tree/main/doc/local_json)
- [Raspberry Pi custom image requirements](https://www.raspberrypi.com/news/how-to-add-your-own-images-to-imager/)
- [Raspberry Pi OS customization in Imager](https://www.raspberrypi.com/documentation/computers/getting-started.html)
- [PiShrink](https://github.com/Drewsif/PiShrink)
