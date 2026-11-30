function Test-IsAdministrator {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Invoke-WslWorkspaceVhdAttach {
    param(
        [Parameter(Mandatory)][string]$WslPath,
        [Parameter(Mandatory)][string]$VhdxPath
    )

    if (Test-IsAdministrator) {
        & $WslPath --mount --vhd $VhdxPath --bare
        if ($LASTEXITCODE -ne 0) {
            throw "Could not attach workspace VHDX '$VhdxPath' (exit code $LASTEXITCODE)."
        }
        return
    }

    $quotedWslPath = $WslPath.Replace("'", "''")
    $quotedVhdxPath = $VhdxPath.Replace("'", "''")
    $command = "& '$quotedWslPath' --mount --vhd '$quotedVhdxPath' --bare; `$attachExitCode = `$LASTEXITCODE; if (`$attachExitCode -ne 0) { Write-Host ('WSL attach exit code: ' + `$attachExitCode); Read-Host 'Press Enter after reviewing the error' }; exit `$attachExitCode"
    $encodedCommand = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
    $administratorPowerShell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    Write-Host 'Attaching the external workspace VHDX needs administrator rights. Approve the Windows prompt; the administrator window will remain open if attachment fails.' -ForegroundColor Yellow
    try {
        $process = Start-Process -FilePath $administratorPowerShell -Verb RunAs `
            -ArgumentList @('-NoLogo', '-NoProfile', '-EncodedCommand', $encodedCommand) `
            -WindowStyle Normal -Wait -PassThru
    }
    catch {
        throw "Could not open Administrator PowerShell to attach the workspace VHDX. Run 'wsl.exe --mount --vhd `"$VhdxPath`" --bare' in an Administrator PowerShell. $($_.Exception.Message)"
    }
    if ($process.ExitCode -ne 0) {
        throw "Workspace VHDX attach failed with exit code $($process.ExitCode)."
    }
}

function Get-PibStorageUuid {
    param(
        [Parameter(Mandatory)][string]$WslPath,
        [Parameter(Mandatory)][string]$SelectedDistro
    )

    $lines = @(& $WslPath -d $SelectedDistro -u root -- lsblk --noheadings --raw --output FSTYPE,LABEL,UUID 2>&1)
    if ($LASTEXITCODE -ne 0) {
        throw "Could not inspect WSL block devices for the external workspace. $($lines -join ' ')"
    }
    $workspaceUuids = @($lines | ForEach-Object {
        $columns = ([string]$_).Trim() -split '\s+'
        if ($columns.Count -ge 3 -and $columns[0] -eq 'ext4' -and $columns[1] -eq 'pib-storage' -and $columns[2] -match '^[0-9a-fA-F-]{36}$') {
            $columns[2]
        }
    } | Where-Object { $_ })
    if ($workspaceUuids.Count -gt 1) {
        throw 'More than one ext4 filesystem labelled pib-storage is visible in WSL; refusing to guess which one belongs to the workspace VHDX.'
    }
    if ($workspaceUuids.Count -eq 1) { return [string]$workspaceUuids[0] }
    return $null
}

function Ensure-PibStorageMounted {
    param(
        [Parameter(Mandatory)][string]$WslPath,
        [Parameter(Mandatory)][string]$SelectedDistro,
        [Parameter(Mandatory)][string]$VhdxPath,
        [Parameter(Mandatory)][string]$WorkspacePath
    )

    if ($WorkspacePath -notmatch '^/mnt/pib-storage(?:/|$)' -or $WorkspacePath -match '[\r\n]') {
        throw 'WorkspacePath must be /mnt/pib-storage or a path below it.'
    }

    $mountInfo = @(& $WslPath -d $SelectedDistro -u root -- findmnt --noheadings --output FSTYPE,LABEL,UUID,OPTIONS --mountpoint /mnt/pib-storage 2>&1)
    $mountExitCode = $LASTEXITCODE
    if ($mountExitCode -eq 0) {
        $mountedFields = (($mountInfo -join ' ').Trim() -split '\s+')
        if ($mountedFields.Count -lt 4 -or $mountedFields[0] -ne 'ext4' -or $mountedFields[1] -ne 'pib-storage') {
            throw "/mnt/pib-storage is mounted, but it is not the expected ext4 filesystem labelled pib-storage: $($mountInfo -join ' ')."
        }
        $workspaceUuid = [string]$mountedFields[2]
        $mountOptions = @($mountedFields[3] -split ',')
        if ($mountOptions -contains 'emergency_ro') {
            throw '/mnt/pib-storage ext4 filesystem is in emergency read-only mode (emergency_ro), usually after an I/O error. Refusing to continue; do not remount it read-write or attempt automatic repair.'
        }
        if ($mountOptions -notcontains 'rw') {
            throw '/mnt/pib-storage is mounted read-only; refusing to report the workspace as ready for normal use.'
        }
    }
    else {
        $workspaceUuid = Get-PibStorageUuid -WslPath $WslPath -SelectedDistro $SelectedDistro
        if (-not $workspaceUuid) {
            if (-not (Test-Path -LiteralPath $VhdxPath -PathType Leaf)) {
                throw "The workspace is not mounted and its VHDX was not found at '$VhdxPath'. Connect the external SSD or set -WorkspaceVhdxPath."
            }
            Write-Verbose 'The workspace VHDX is not attached to WSL. Attaching it now...'
            Invoke-WslWorkspaceVhdAttach -WslPath $WslPath -VhdxPath ([System.IO.Path]::GetFullPath($VhdxPath))
            $workspaceUuid = Get-PibStorageUuid -WslPath $WslPath -SelectedDistro $SelectedDistro
            if (-not $workspaceUuid) {
                throw "VHDX attach completed, but no ext4 filesystem labelled pib-storage appeared in '$SelectedDistro'. Inspect 'lsblk -f' before retrying."
            }
        }

        $mountInfo = @(& $WslPath -d $SelectedDistro -u root -- findmnt --noheadings --output FSTYPE,LABEL,UUID,OPTIONS --mountpoint /mnt/pib-storage 2>&1)
        $mountExitCode = $LASTEXITCODE
        if ($mountExitCode -eq 0) {
            $mountedFields = (($mountInfo -join ' ').Trim() -split '\s+')
            if ($mountedFields.Count -lt 4 -or $mountedFields[0] -ne 'ext4' -or $mountedFields[1] -ne 'pib-storage' -or $mountedFields[2] -ne $workspaceUuid) {
                throw "The filesystem already mounted at /mnt/pib-storage does not match workspace UUID $workspaceUuid."
            }
            $mountOptions = @($mountedFields[3] -split ',')
            if ($mountOptions -contains 'emergency_ro') {
                throw '/mnt/pib-storage ext4 filesystem is in emergency read-only mode (emergency_ro), usually after an I/O error. Refusing to continue; do not remount it read-write or attempt automatic repair.'
            }
            if ($mountOptions -notcontains 'rw') {
                throw '/mnt/pib-storage is mounted read-only; refusing to report the workspace as ready for normal use.'
            }
            Write-Verbose 'The workspace filesystem is already mounted at /mnt/pib-storage.'
        }
        else {
            $null = @(& $WslPath -d $SelectedDistro -u root -- mkdir -p /mnt/pib-storage 2>&1)
            if ($LASTEXITCODE -ne 0) {
                throw 'Could not create the /mnt/pib-storage mount point in WSL.'
            }
            $mountLines = @(& $WslPath -d $SelectedDistro -u root -- mount -U $workspaceUuid /mnt/pib-storage 2>&1)
            if ($LASTEXITCODE -ne 0) {
                throw "Could not mount the pib-storage filesystem by UUID $workspaceUuid. $($mountLines -join ' ')"
            }
        }
    }

    $workspaceCheck = @(& $WslPath -d $SelectedDistro -u root -- findmnt --noheadings --output FSTYPE,LABEL,UUID,OPTIONS --target $WorkspacePath 2>&1)
    if ($LASTEXITCODE -ne 0) {
        throw "Could not verify the requested workspace path '$WorkspacePath'. $($workspaceCheck -join ' ')"
    }
    $workspaceFields = (($workspaceCheck -join ' ').Trim() -split '\s+')
    if ($workspaceFields.Count -lt 4 -or $workspaceFields[0] -ne 'ext4' -or $workspaceFields[1] -ne 'pib-storage' -or $workspaceFields[2] -ne $workspaceUuid) {
        throw "Workspace path '$WorkspacePath' does not resolve to the mounted pib-storage ext4 filesystem."
    }
    $workspaceOptions = @($workspaceFields[3] -split ',')
    if ($workspaceOptions -contains 'emergency_ro') {
        throw "Workspace path '$WorkspacePath' is in ext4 emergency read-only mode (emergency_ro), usually after an I/O error. Refusing to continue; do not remount it read-write or attempt automatic repair."
    }
    if ($workspaceOptions -notcontains 'rw') {
        throw "Workspace path '$WorkspacePath' is mounted read-only."
    }
    $workspaceExists = @(& $WslPath -d $SelectedDistro -u root -- test -d $WorkspacePath 2>&1)
    if ($LASTEXITCODE -ne 0) {
        throw "Workspace directory '$WorkspacePath' does not exist."
    }
    Write-Verbose "Verified external workspace mount: UUID $workspaceUuid at /mnt/pib-storage (workspace: $WorkspacePath)."
    return $workspaceUuid
}
