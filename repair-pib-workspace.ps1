<#
.SYNOPSIS
Safely check and repair the ext4 filesystem in the external PIB workspace VHDX.

.DESCRIPTION
Temporarily disables only the matching /etc/fstab entry, shuts down WSL to
release all mount namespaces, attaches the configured VHDX bare, verifies the
filesystem is unmounted, runs e2fsck -f -p by filesystem UUID, restores fstab,
and remounts/verifies the workspace only when e2fsck reports clean or repaired.
#>
[CmdletBinding()]
param(
    [string]$Distro,
    [string]$WorkspaceVhdxPath = 'D:\PIB-ImageBuild\pib-workspace.vhdx',
    [string]$WorkspaceDirectory = '/mnt/pib-storage/pib-work'
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'pib-workspace.ps1')
. (Join-Path $PSScriptRoot 'pib-wsl-distro.ps1')

$prepared = $false
$filesystemUuid = $null
$checkExitCode = $null
$failure = $null

try {
    $wslCommand = Get-Command 'wsl.exe' -ErrorAction SilentlyContinue
    if (-not $wslCommand) { throw 'wsl.exe was not found. Install and enable WSL2 first.' }
    $wslPath = $wslCommand.Source
    if (-not (Test-Path -LiteralPath $WorkspaceVhdxPath -PathType Leaf)) {
        throw "Workspace VHDX was not found at '$WorkspaceVhdxPath'. Connect the external SSD or specify -WorkspaceVhdxPath."
    }
    $distros = @(Get-PibInstalledWslDistros -WslPath $wslPath)
    if ($distros.Count -eq 0) { throw 'No WSL distributions are installed.' }
    $Distro = Select-PibWslDistro -Installed $distros -Requested $Distro -WslPath $wslPath -RepositoryPath $PSScriptRoot
    $helper = Convert-PibWindowsPathToWsl (Join-Path $PSScriptRoot 'wsl/repair-pib-workspace.sh')

    Write-Host 'Recovery will stop every WSL distribution, temporarily edit /etc/fstab in the selected distro, and run ext4 filesystem repair on the external workspace VHDX.' -ForegroundColor Yellow
    if ((Read-Host "Type RECOVER to continue in '$Distro'") -cne 'RECOVER') { throw 'Recovery canceled before changing /etc/fstab.' }

    $visibleUuid = Get-PibStorageUuid -WslPath $wslPath -SelectedDistro $Distro
    if (-not $visibleUuid) {
        Write-Host 'Workspace VHDX is not attached to WSL; attaching it bare...' -ForegroundColor Yellow
        Invoke-WslWorkspaceVhdAttach -WslPath $wslPath -VhdxPath ([System.IO.Path]::GetFullPath($WorkspaceVhdxPath))
    }

    Write-Host "Preparing recovery in WSL distro '$Distro'. This backs up /etc/fstab and disables only the workspace UUID entry." -ForegroundColor Yellow
    $prepareOutput = @(& $wslPath -d $Distro -u root -- bash $helper prepare 2>&1)
    $prepareCode = $LASTEXITCODE
    if ($prepareCode -ne 0) { throw "Could not prepare safe recovery. $($prepareOutput -join ' ')" }
    $prepared = $true
    $uuidLines = @($prepareOutput | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ -match '^[0-9a-fA-F-]{36}$' })
    if ($uuidLines.Count -ne 1) { throw "Recovery preparation did not return exactly one filesystem UUID. Output: $($prepareOutput -join ' ')" }
    $filesystemUuid = $uuidLines[0]

    Write-Host 'Stopping all WSL distributions to release every mount namespace...' -ForegroundColor Yellow
    & $wslPath --shutdown
    if ($LASTEXITCODE -ne 0) { throw "wsl --shutdown failed with exit code $LASTEXITCODE." }

    Invoke-WslWorkspaceVhdAttach -WslPath $wslPath -VhdxPath ([System.IO.Path]::GetFullPath($WorkspaceVhdxPath))

    Write-Host "Checking filesystem UUID $filesystemUuid. The helper refuses to run while any namespace still has it mounted." -ForegroundColor Yellow
    $checkOutput = @(& $wslPath -d $Distro -u root -- bash $helper check $filesystemUuid 2>&1)
    $checkExitCode = $LASTEXITCODE
    $checkOutput | ForEach-Object { Write-Host ([string]$_) }
    if ($checkExitCode -notin @(0, 1)) {
        throw "e2fsck did not finish cleanly (exit code $checkExitCode). The filesystem was not remounted; review the output above."
    }
}
catch {
    $failure = $_.Exception.Message
}
finally {
    if ($prepared) {
        Write-Host 'Restoring the original /etc/fstab...' -ForegroundColor Yellow
        $restoreOutput = @(& $wslPath -d $Distro -u root -- bash $helper restore 2>&1)
        $restoreCode = $LASTEXITCODE
        $restoreOutput | ForEach-Object { Write-Host ([string]$_) }
        if ($restoreCode -ne 0) {
            $restoreError = "Could not safely restore /etc/fstab (exit code $restoreCode). Backup remains in the selected distro at /etc/fstab.pib-workspace-recovery.bak; do not start another recovery until it is inspected. $($restoreOutput -join ' ')"
            if ($failure) { $failure += " `n$restoreError" } else { $failure = $restoreError }
        }
    }
}

if ($failure) {
    Write-Host "`nWorkspace recovery stopped: $failure" -ForegroundColor Red
    exit 1
}

$mountOutput = @(& $wslPath -d $Distro -u root -- mount -U $filesystemUuid /mnt/pib-storage 2>&1)
$mountCode = $LASTEXITCODE
if ($mountCode -ne 0) {
    Write-Host "Filesystem check succeeded, but mounting failed. The filesystem was left unmounted. $($mountOutput -join ' ')" -ForegroundColor Red
    exit 1
}
$workspaceInfo = @(& $wslPath -d $Distro -u root -- findmnt --noheadings --output FSTYPE,LABEL,UUID,OPTIONS --target $WorkspaceDirectory 2>&1)
if ($LASTEXITCODE -ne 0) {
    Write-Host "Filesystem check succeeded, but the workspace path could not be verified: $($workspaceInfo -join ' ')" -ForegroundColor Red
    exit 1
}
$fields = (($workspaceInfo -join ' ').Trim() -split '\s+')
if ($fields.Count -lt 4 -or $fields[0] -ne 'ext4' -or $fields[1] -ne 'pib-storage' -or $fields[2] -ne $filesystemUuid -or @($fields[3] -split ',') -notcontains 'rw' -or @($fields[3] -split ',') -contains 'emergency_ro') {
    Write-Host "Filesystem check succeeded, but the workspace is not verified read-write on the expected filesystem: $($workspaceInfo -join ' ')" -ForegroundColor Red
    exit 1
}
$directoryCheck = @(& $wslPath -d $Distro -u root -- test -d $WorkspaceDirectory 2>&1)
if ($LASTEXITCODE -ne 0) {
    Write-Host "Filesystem check succeeded, but workspace directory '$WorkspaceDirectory' is missing." -ForegroundColor Red
    exit 1
}
Write-Host "Workspace filesystem checked and mounted read-write: UUID $filesystemUuid at $WorkspaceDirectory (WSL distro '$Distro')." -ForegroundColor Green
