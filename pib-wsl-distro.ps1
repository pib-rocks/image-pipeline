function Get-PibInstalledWslDistros {
    param([Parameter(Mandatory)][string]$WslPath)
    $lines = @(& $WslPath --list --quiet 2>&1)
    if ($LASTEXITCODE -ne 0) { throw "WSL could not list installed distributions. $($lines -join ' ')" }
    @($lines | ForEach-Object { ([string]$_ -replace "`0", '').Trim() } | Where-Object { $_ })
}

function Convert-PibWindowsPathToWsl {
    param([Parameter(Mandatory)][string]$WindowsPath)
    $fullPath = [System.IO.Path]::GetFullPath($WindowsPath)
    if ($fullPath -notmatch '^(?<drive>[A-Za-z]):\\(?<relative>.*)$') {
        throw "Path '$WindowsPath' is not on a drive mounted in WSL."
    }
    $relative = $Matches['relative'].Replace([string][char]92, '/')
    if ($relative) { return "/mnt/$($Matches['drive'].ToLowerInvariant())/$relative" }
    return "/mnt/$($Matches['drive'].ToLowerInvariant())"
}

function Select-PibWslDistro {
    param(
        [Parameter(Mandatory)][string[]]$Installed,
        [string]$Requested,
        [Parameter(Mandatory)][string]$WslPath,
        [string]$RepositoryPath,
        [switch]$RequireSeekableZstd
    )
    if ($Requested) {
        if ($Installed -notcontains $Requested) { throw "WSL distribution '$Requested' is not installed. Installed: $($Installed -join ', ')" }
        return $Requested
    }
    if ($Installed.Count -eq 1) { return $Installed[0] }
    $prepared = @()
    if ($RepositoryPath) {
        $repoWsl = Convert-PibWindowsPathToWsl $RepositoryPath
        $probe = 'repo="$1/wsl"; test -f "$repo/build-pib-image.sh" && test -f "$repo/cleanup-pib.sh" && test -f "$repo/find-pi-boot-disks.py" && test -f "$1/common/cleanup-target.sh" && test -f "$1/common/cleanup-netplan.sh" && test -f "$1/common/reset-device-identity.sh" && test -f "$repo/cleanup-pib-compact.sh" || exit 1; for tool in lsblk parted e2fsck resize2fs python3 file sha256sum losetup udevadm mount umount mountpoint findmnt zstd; do command -v "$tool" >/dev/null 2>&1 || exit 1; done; command -v pishrink.sh >/dev/null 2>&1'
        if ($RequireSeekableZstd) { $probe += ' && command -v t2sz >/dev/null 2>&1' }
        foreach ($candidate in $Installed) {
            $null = @(& $WslPath -d $candidate -u root -- bash -lc $probe -- $repoWsl 2>&1)
            if ($LASTEXITCODE -eq 0) { $prepared += $candidate }
        }
    }
    if ($prepared.Count -eq 1) { return $prepared[0] }
    $choices = if ($prepared.Count -gt 1) { $prepared } else { $Installed }
    if ($prepared.Count -eq 0 -and $RepositoryPath) {
        Write-Host 'No WSL distribution passed the pipeline readiness check; choose one to continue or inspect its setup.' -ForegroundColor Yellow
    }
    Write-Host 'Choose the WSL distribution for the PIB image workspace:'
    for ($index = 0; $index -lt $choices.Count; $index++) { Write-Host ("  {0}. {1}" -f ($index + 1), $choices[$index]) }
    $answer = Read-Host 'Distribution number'
    $number = 0
    if (-not [int]::TryParse($answer, [ref]$number) -or $number -lt 1 -or $number -gt $choices.Count) { throw 'Invalid WSL distribution selection.' }
    $choices[$number - 1]
}
