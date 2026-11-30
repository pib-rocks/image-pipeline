<#
.SYNOPSIS
Attach and mount the external PIB workspace without starting an image build.

.PARAMETER Distro
WSL distribution to use. A unique prepared distribution is selected automatically.

.PARAMETER WorkspaceVhdxPath
Windows path to the workspace VHDX (default: D:\PIB-ImageBuild\pib-workspace.vhdx).

.PARAMETER WorkspaceDirectory
Workspace directory inside the mounted ext4 filesystem.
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

try {
    $wslCommand = Get-Command 'wsl.exe' -ErrorAction SilentlyContinue
    if (-not $wslCommand) {
        throw 'wsl.exe was not found. Install and enable WSL2 first.'
    }
    $wslPath = $wslCommand.Source
    $distros = @(Get-PibInstalledWslDistros -WslPath $wslPath)
    if ($distros.Count -eq 0) { throw 'No WSL distributions are installed.' }
    $Distro = Select-PibWslDistro -Installed $distros -Requested $Distro -WslPath $wslPath -RepositoryPath $PSScriptRoot

    $workspaceUuid = Ensure-PibStorageMounted -WslPath $wslPath -SelectedDistro $Distro `
        -VhdxPath $WorkspaceVhdxPath -WorkspacePath $WorkspaceDirectory
    Write-Host "Workspace mounted read-write: $WorkspaceDirectory (UUID $workspaceUuid; WSL distro '$Distro')." -ForegroundColor Green
}
catch {
    Write-Host "`nWorkspace mount stopped: $($_.Exception.Message)" -ForegroundColor Red
    exit 1
}
