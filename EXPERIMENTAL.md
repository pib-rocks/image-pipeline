# Experimental features

## Compact image template

The compact template is experimental. Select it with `-CompactTemplate` in PowerShell or `--compact-template` in Bash. It removes Docker/containerd data, including Docker volumes and their contents, and selected regenerable caches. Recent output comparisons show compact images can be roughly half the size of offline images, but the actual reduction depends on the source card.

Compact images can need internet access and more time on first boot. When the source has the enabled `pib-deployment-recovery.service` and a valid `/home/pib/app/.update/deployments.json`, the service can recreate Compose projects using local images, pulling missing images, or falling back to a local build. Review that deployment file before distribution: it is retained for recovery and may contain resolved Compose configuration and credentials.

Verify recovery prerequisites and first boot on a separate card before distribution. For the exact cleanup scope and retained data, see [image sanitation](SANITATION.md); for build and first-boot procedures, see [operations](OPERATIONS.md#first-boot-verification). Background: [Jira PR-2326](https://pib-rocks.atlassian.net/browse/PR-2326) and [backend PR #792](https://github.com/pib-rocks/pib-backend/pull/792).
