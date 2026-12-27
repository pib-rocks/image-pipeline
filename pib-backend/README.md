# Prepare a running robot for capture

This directory holds candidates for future inclusion in pib-backend.

Run this route on a dedicated template robot from its local console. Keep the repository outside paths removed by sanitation. `pib-backend/cleanup-pib.sh` is a standalone live cleanup. It also runs APT autoremove and clean, journal maintenance and systemd-tmpfiles cleanup.

Preview cleanup with `sudo bash pib-backend/cleanup-pib.sh` and apply it with `sudo bash pib-backend/cleanup-pib.sh --apply`. Cleanup leaves the robot running. For the complete preparation route, use `sudo bash pib-backend/prepare-pib-template.sh --apply`. The orchestrator cleans, waits 10 seconds and shuts down only on success. Capture the card without booting it again.

The shared sanitation removes known credentials, saved Netplan Wi-Fi settings, histories, logs, Hermes personal state, swap and device identity. It resets the hostname and installs the SSH host-key generation hook. Docker/containerd data, installed software, models and caches are retained, as in the pipeline's default mode. Retained application data can contain secrets and requires review before distribution.

The live route leaves active temporary files to the system's tmpfiles policy. Active shells can write history on exit. Clear the active shell history before starting. Wi-Fi and SSH credentials are removed, so remote access can be lost. The script removes known NoCloud seed files and firstrun.sh from the mounted /boot/firmware partition. It does not create, shrink or compress an image; those steps remain in the capture pipeline. Dry runs never shut down the system.

## Operating system changes

The cleanup targets the current Raspberry Pi OS Trixie layout, including Netplan and systemd. The live script warns when the codename differs. After an OS or base-image upgrade, review the cleanup paths and run the isolated cleanup tests before preparing a template. The WSL builder checks the image codename during validation.
