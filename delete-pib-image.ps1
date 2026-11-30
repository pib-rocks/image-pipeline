<#
.SYNOPSIS
Interactively remove an image set and reclaim its workspace files.

.DESCRIPTION
Uses the same WSL distribution selection as the build launcher. Defaults to
the mounted external workspace, or the local WSL workspace if it is not mounted.
If both the Windows Downloads catalog and workspace-local catalog exist, asks
which catalog to clean.

.PARAMETER CatalogPath
Catalog path in Windows or absolute WSL form. If omitted, discovers the default
catalogs in Downloads and the selected workspace.

.PARAMETER WorkspaceDirectory
Linux workspace root. Defaults to /mnt/pib-storage/pib-work when mounted,
otherwise /var/lib/pib-image-work.

.PARAMETER Distro
WSL distribution. A unique prepared distribution is selected automatically.
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0)][string]$CatalogPath,
    [Parameter(Position = 1)][string]$WorkspaceDirectory,
    [Parameter(Position = 2)][string]$Distro
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'pib-wsl-distro.ps1')

try {
    $wslCommand = Get-Command 'wsl.exe' -ErrorAction SilentlyContinue
    if (-not $wslCommand) { throw 'wsl.exe was not found. Install and enable WSL2 first.' }
    $wslPath = $wslCommand.Source
    $distros = @(Get-PibInstalledWslDistros -WslPath $wslPath)
    if ($distros.Count -eq 0) { throw 'No WSL distributions are installed.' }
    $Distro = Select-PibWslDistro -Installed $distros -Requested $Distro -WslPath $wslPath -RepositoryPath $PSScriptRoot

    if (-not $WorkspaceDirectory) {
        $null = @(& $wslPath -d $Distro -u root -- mountpoint -q /mnt/pib-storage 2>&1)
        $mountResult = $LASTEXITCODE
        if ($mountResult -eq 0) { $WorkspaceDirectory = '/mnt/pib-storage/pib-work' }
        elseif ($mountResult -eq 32) { $WorkspaceDirectory = '/var/lib/pib-image-work' }
        else { throw "Could not determine whether /mnt/pib-storage is mounted (exit code $mountResult)." }
    }
    if ($WorkspaceDirectory -notmatch '^/' -or $WorkspaceDirectory -match '[\r\n]') {
        throw 'WorkspaceDirectory must be an absolute WSL path.'
    }

    $repoLinux = Convert-PibWindowsPathToWsl $PSScriptRoot
    $scriptLinux = "$repoLinux/wsl/delete-pib-image.py"
    if ($CatalogPath) {
        if ($CatalogPath.StartsWith('/')) { $catalogLinux = $CatalogPath }
        else { $catalogLinux = Convert-PibWindowsPathToWsl $CatalogPath }
    }
    else {
        $profile = [Environment]::GetFolderPath([Environment+SpecialFolder]::UserProfile)
        if (-not $profile) { $profile = $env:USERPROFILE }
        if (-not $profile) { throw 'Could not determine the current Windows user profile.' }
        $windowsCatalog = Convert-PibWindowsPathToWsl (Join-Path $profile 'Downloads\PIB-images\pib-images.rpi-imager-manifest')
        $workspaceCatalog = "$($WorkspaceDirectory.TrimEnd('/'))/prepared/pib-images.rpi-imager-manifest"
        $windowsExists = $false
        $workspaceExists = $false
        $null = @(& $wslPath -d $Distro -u root -- test -f $windowsCatalog 2>&1)
        if ($LASTEXITCODE -eq 0) { $windowsExists = $true }
        $null = @(& $wslPath -d $Distro -u root -- test -f $workspaceCatalog 2>&1)
        if ($LASTEXITCODE -eq 0) { $workspaceExists = $true }
        if ($windowsExists -and $workspaceExists) {
            Write-Host 'Catalogs found:'
            Write-Host "  1. Windows Downloads: $windowsCatalog"
            Write-Host "  2. Workspace:         $workspaceCatalog"
            $choice = Read-Host 'Catalog number'
            if ($choice -eq '1') { $catalogLinux = $windowsCatalog }
            elseif ($choice -eq '2') { $catalogLinux = $workspaceCatalog }
            else { throw 'Invalid catalog selection.' }
        }
        elseif ($workspaceExists) { $catalogLinux = $workspaceCatalog }
        elseif (-not $windowsExists) {
            throw "No catalog was found at '$windowsCatalog' or '$workspaceCatalog'. Pass a catalog path as the first argument."
        }
        else { $catalogLinux = $windowsCatalog }
    }

    Write-Host "Cleaning workspace '$WorkspaceDirectory' in WSL '$Distro' using catalog '$catalogLinux'."
    & $wslPath -d $Distro -u root -- python3 $scriptLinux $catalogLinux $WorkspaceDirectory
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
}
catch {
    Write-Host "`nImage cleanup stopped: $($_.Exception.Message)" -ForegroundColor Red
    exit 1
}
