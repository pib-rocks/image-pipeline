# Linux host capture

After shutting down the prepared robot, connect the card to a separate Linux host. Identify the whole disk with `lsblk` and unmount its partitions. Preview with `sudo bash linux/build-pib-image.sh --device /dev/DISK --output-dir /path/to/new-directory`. Add `--apply` to capture after confirming the device. The directory must not exist.

The host script captures the card, runs PiShrink on the captured file, compresses it with Zstandard, verifies the archive and removes the intermediate image on success. Failed runs leave the output directory for inspection. Install PiShrink and zstd on the host; set `PISHRINK` if the PiShrink script is not on PATH. The source disk is read only.

See [PROCESS-FLOW.txt](PROCESS-FLOW.txt) for the simplified sequence and [the WSL flow](../wsl/PROCESS-FLOW.txt) for host-side automation.

Prepare the robot using [the candidate backend scripts](../pib-backend/README.md) before removing its card.

The Linux capture uses the checked PiShrink adapter shared with the WSL pipeline. Install Python 3 and the PiShrink prerequisites, plus loop/mount tools. The adapter handles PiShrink’s already-minimal ext4 branch by zeroing its free blocks. The boot FAT is zeroed separately on the captured copy. Only the supported PiShrink version is accepted.
