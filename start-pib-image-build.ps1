<#
.SYNOPSIS
Builds a sanitized Raspberry Pi image from a physical SD card or saved raw image.

.DESCRIPTION
Selects a WSL distribution and USB storage device, detects PIB images by checking
their Raspberry Pi boot files and hardware-variant marker read-only, captures the
selected card, then sanitizes, shrinks, compresses, and creates Raspberry Pi
Imager manifests. A saved source image skips USB selection. The pipeline defaults
to offline sanitation. Use the common -Verbose switch to show detailed launcher,
pipeline, and sanitation messages; stage progress and errors remain visible by default.

.PARAMETER BusId
USB bus ID of the card reader. When omitted, the launcher prefers a unique
already-shared mass-storage device, then scans it for Raspberry Pi boot media.

.PARAMETER Distro
WSL distribution to use. A unique suitable distribution is selected automatically.

.PARAMETER Device
Preselect a whole Linux disk path such as /dev/sde. The launcher still attaches
a USB reader but skips FAT-based disk discovery.

.PARAMETER SourceImage
Existing full-card raw image path in Windows or WSL form. Skips USB selection.

.PARAMETER VerifySource
Compare a saved source image with its adjacent capture report.

.PARAMETER VerifyArchive
Read back and validate the completed compressed image; shows progress when
the installed zstd supports it.

.PARAMETER SeekableZstd
Create seekable Zstandard output; requires t2sz in the selected WSL distribution.

.PARAMETER CompactTemplate
Use compact sanitation, removing Docker/containerd data and selected caches.
The default preserves them for offline startup.

.PARAMETER TemplateOffline
Compatibility switch for the default offline sanitation mode.

.PARAMETER Comment
Set the one-line image comment without prompting.

.PARAMETER SkipComment
Skip the optional image comment prompt.

.PARAMETER WorkspaceDirectory
Linux filesystem workspace root for source captures, work files, and build reports. Defaults to the mounted external workspace, or /var/lib/pib-image-work when none is mounted.

.PARAMETER WorkspaceVhdxPath
Windows path to the ext4 workspace VHDX attached when required.

.PARAMETER CompressedOutputDirectory
Directory for compressed images and Imager manifests, in Windows or WSL path form. Defaults to %USERPROFILE%\Downloads\PIB-images.

.PARAMETER Help
Displays the full launcher help and exits without starting WSL or the pipeline.

.EXAMPLE
.\start-pib-image-build.ps1
Starts the interactive physical-card workflow.

.EXAMPLE
.\start-pib-image-build.ps1 -Distro Ubuntu -SeekableZstd -SkipComment
Builds from a selected card with seekable output and no comment prompt.

.EXAMPLE
.\start-pib-image-build.ps1 -SourceImage 'D:\PIB-ImageBuild\captures\source.img' -Comment 'Workshop image'
Reprocesses a saved image and sets its manifest comment.

.EXAMPLE
Get-Help .\start-pib-image-build.ps1 -Full
Shows the detailed PowerShell help.
#>
[CmdletBinding()]
param(
    [switch]$Help,
    [string]$BusId,
    [string]$Distro,
    [string]$WorkspaceDirectory,
    [string]$WorkspaceVhdxPath = 'D:\PIB-ImageBuild\pib-workspace.vhdx',
    [string]$CompressedOutputDirectory,
    [string]$Device,
    [string]$SourceImage,
    [switch]$VerifySource,
    [switch]$VerifyArchive,
    [switch]$TemplateOffline,
    [switch]$CompactTemplate,
    [switch]$SeekableZstd,
    [string]$Comment,
    [switch]$SkipComment
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'pib-workspace.ps1')
. (Join-Path $PSScriptRoot 'pib-wsl-distro.ps1')
if ($Help) {
    Get-Help -Name $PSCommandPath -Full
    exit 0
}
Write-Host '[pib-image] Stage started: preparing WSL, workspace, and image source.'

function Stop-WithMessage {
    param([Parameter(Mandatory)][string]$Message)
    Write-Host "`nERROR: $Message" -ForegroundColor Red
    throw $Message
}

function Invoke-UsbipdBind {
    param(
        [Parameter(Mandatory)][string]$UsbipdPath,
        [Parameter(Mandatory)][string]$SelectedBusId
    )
    Write-Host 'Binding this USB reader needs administrator rights. Approve the Windows prompt to continue.' -ForegroundColor Yellow
    $quotedUsbipdPath = $UsbipdPath.Replace("'", "''")
    $quotedBusId = $SelectedBusId.Replace("'", "''")
    $command = "& '$quotedUsbipdPath' bind --busid '$quotedBusId'; `$bindExitCode = `$LASTEXITCODE; if (`$bindExitCode -ne 0) { Write-Host ('USB bind exit code: ' + `$bindExitCode); Read-Host 'Press Enter after reviewing the error' }; exit `$bindExitCode"
    $encodedCommand = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
    $administratorPowerShell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $process = Start-Process -FilePath $administratorPowerShell -Verb RunAs `
        -ArgumentList @('-NoLogo', '-NoProfile', '-EncodedCommand', $encodedCommand) `
        -WindowStyle Normal -Wait -PassThru
    if ($process.ExitCode -ne 0) {
        Stop-WithMessage "usbipd bind failed with exit code $($process.ExitCode). Review usbipd's output above and verify that reader $SelectedBusId is still reported by usbipd list."
    }
}

function Select-UsbBusId {
    param(
        [Parameter(Mandatory)][string[]]$UsbipdLines,
        [string]$Requested
    )
    $rows = @($UsbipdLines | Where-Object { $_ -match '^\s*\d+-\d+(?:\.\d+)*\s+' })
    $readerRows = @($rows | Where-Object {
        $_ -match '(?i)mass[\s_-]?storage|storage device|card[\s-]?reader|sd[\s-]?reader|massenspeicher|kartenleser|speicherkartenleser'
    })
    if ($Requested) {
        if (-not ($readerRows | Where-Object { $_ -match ( '^\s*' + [regex]::Escape($Requested) + '\s+' ) })) {
            Stop-WithMessage "USB bus ID '$Requested' is not reported as a mass-storage device or card reader by usbipd."
        }
        return $Requested
    }
    if ($readerRows.Count -eq 0) {
        Stop-WithMessage 'usbipd did not report a USB mass-storage device or card reader. Connect the SD-card reader and try again.'
    }

    $sharedRows = @($readerRows | Where-Object {
        $_ -match '\s+(?:Shared|Attached)\s*$' -and $_ -notmatch '\bNot\s+shared\s*$'
    })
    if ($sharedRows.Count -eq 1) {
        $busId = [regex]::Match($sharedRows[0], '^\s*(\d+-\d+(?:\.\d+)*)').Groups[1].Value
        Write-Verbose "Using the only already-shared USB storage device: $busId; scanning it for a supported PIB image."
        return $busId
    }
    if ($sharedRows.Count -gt 1) {
        $readerRows = $sharedRows
    }
    if ($readerRows.Count -eq 1) {
        $busId = [regex]::Match($readerRows[0], '^\s*(\d+-\d+(?:\.\d+)*)').Groups[1].Value
        Write-Verbose "Automatically selected the only USB card-reader candidate: $busId"
        return $busId
    }
    Write-Host 'USB reader candidates (already shared devices are preferred; choose the SD-card reader bus ID):'
    $readerRows | ForEach-Object { Write-Host "  $_" }
    $answer = Read-Host 'SD-card reader bus ID, for example 2-3'
    if (-not ($readerRows | Where-Object { $_ -match ( '^\s*' + [regex]::Escape($answer) + '\s+' ) })) {
        Stop-WithMessage "Bus ID '$answer' is not among the reported mass-storage/card-reader candidates."
    }
    return $answer
}

function Get-WslOutput {
    param(
        [Parameter(Mandatory)][string]$WslPath,
        [Parameter(Mandatory)][string]$SelectedDistro,
        [Parameter(Mandatory)][string[]]$WslArguments
    )
    $lines = @(& $WslPath -d $SelectedDistro -- @WslArguments 2>&1)
    if ($LASTEXITCODE -ne 0) {
        Stop-WithMessage "WSL command failed: $($lines -join ' ')"
    }
    return ($lines -join "`n").Trim()
}

function Get-PiBootDiskCandidates {
    param(
        [Parameter(Mandatory)][string]$WslPath,
        [Parameter(Mandatory)][string]$SelectedDistro
    )
    $scanner = Convert-PibWindowsPathToWsl (Join-Path $PSScriptRoot 'wsl\find-pi-boot-disks.py')
    $lines = @(& $WslPath -d $SelectedDistro -u root -- python3 $scanner 2>&1)
    if ($LASTEXITCODE -ne 0) {
        Stop-WithMessage "Could not inspect attached cards for Raspberry Pi and PIB image markers: $($lines -join ' ')"
    }
    $json = ($lines -join "`n").Trim()
    if (-not $json) {
        Write-Host 'The WSL card scanner returned no candidate data.' -ForegroundColor Yellow
        return @()
    }
    try {
        $parsed = ConvertFrom-Json -InputObject $json
    }
    catch {
        Stop-WithMessage "The WSL card scan returned invalid candidate data: $json"
    }
    if ($null -eq $parsed) { return @() }
    foreach ($warning in @($parsed.warnings)) {
        if ($warning) { Write-Host "Image scan: $warning" -ForegroundColor Yellow }
    }
    return @($parsed.candidates)
}

function Format-CardSize {
    param(
        [Parameter(Mandatory)][long]$Bytes
    )
    $decimalGb = [math]::Round($Bytes / 1000000000.0, 0)
    $binaryGiB = ($Bytes / 1GB).ToString('F1', [Globalization.CultureInfo]::InvariantCulture)
    return "$Bytes bytes ($decimalGb GB, $binaryGiB GiB)"
}

function Select-PiBootDisk {
    param([Parameter(Mandatory)][object[]]$Candidates)
    if ($Candidates.Count -eq 1) {
        $disk = $Candidates[0]
        Write-Host ("Automatically selected the only supported PIB image candidate: {0} ({1}; variant={2}; model={3}; serial={4}; FAT markers={5})." -f `
            $disk.path, (Format-CardSize ([long]$disk.size)), $disk.variant, $disk.model, $disk.serial, ($disk.markers -join ', '))
        return [string]$disk.path
    }

    Write-Host "`nSupported PIB image candidates:"
    for ($index = 0; $index -lt $Candidates.Count; $index++) {
        $disk = $Candidates[$index]
        Write-Host ("  {0}. {1}  {2}  variant={3}  model={4}  serial={5}  FAT markers={6}" -f `
            ($index + 1), $disk.path, (Format-CardSize ([long]$disk.size)), $disk.variant, $disk.model, $disk.serial, ($disk.markers -join ', '))
    }
    $answer = Read-Host 'PIB image disk number'
    $number = 0
    if (-not [int]::TryParse($answer, [ref]$number) -or $number -lt 1 -or $number -gt $Candidates.Count) {
        Stop-WithMessage 'Invalid PIB image disk selection.'
    }
    return [string]$Candidates[$number - 1].path
}

try {
    if ($VerifySource -and -not $SourceImage) {
        Stop-WithMessage '-VerifySource requires -SourceImage.'
    }
    if ($TemplateOffline -and $CompactTemplate) {
        Stop-WithMessage 'Choose either -TemplateOffline or -CompactTemplate, not both.'
    }
    $commentSpecified = $PSBoundParameters.ContainsKey('Comment')
    if ($commentSpecified -and $SkipComment) {
        Stop-WithMessage 'Choose either -Comment or -SkipComment, not both.'
    }
    if ($commentSpecified -and ([string]::IsNullOrWhiteSpace($Comment) -or $Comment -match "[\r\n]")) {
        Stop-WithMessage '-Comment must contain one non-empty line; use -SkipComment to suppress the prompt.'
    }
    if ($SourceImage -and ($Device -or $BusId)) {
        Stop-WithMessage 'Use -SourceImage by itself; -Device and -BusId apply only to a physical card.'
    }
    $wslCommand = Get-Command 'wsl.exe' -ErrorAction SilentlyContinue
    if (-not $wslCommand) { Stop-WithMessage 'wsl.exe was not found. Install and enable WSL2 first.' }
    $wslPath = $wslCommand.Source
    if (-not $SourceImage) {
        $usbipdCommand = Get-Command 'usbipd.exe' -ErrorAction SilentlyContinue
        if ($usbipdCommand) {
            $usbipdPath = $usbipdCommand.Source
        }
        else {
            $defaultUsbipdPath = Join-Path $env:ProgramFiles 'usbipd-win\usbipd.exe'
            if (-not (Test-Path -LiteralPath $defaultUsbipdPath -PathType Leaf)) {
                Stop-WithMessage 'usbipd.exe was not found. Install usbipd-win first.'
            }
            $usbipdPath = $defaultUsbipdPath
        }
    }

    Write-Verbose 'Checking installed WSL distributions...'
    $distros = Get-PibInstalledWslDistros -WslPath $wslPath
    if ($distros.Count -eq 0) { Stop-WithMessage 'No WSL distribution is installed.' }
    $selectedDistro = Select-PibWslDistro -Installed $distros -Requested $Distro `
        -WslPath $wslPath -RepositoryPath $PSScriptRoot -RequireSeekableZstd:$SeekableZstd
    Write-Verbose "Using WSL distribution '$selectedDistro'."
    $externalWorkspaceRequested = $WorkspaceDirectory -match '^/mnt/pib-storage(?:/|$)'
    if ($externalWorkspaceRequested -and -not (Test-Path -LiteralPath $WorkspaceVhdxPath -PathType Leaf)) {
        Stop-WithMessage "The requested workspace is on /mnt/pib-storage, but its VHDX was not found at '$WorkspaceVhdxPath'. Connect the external SSD or set -WorkspaceVhdxPath."
    }
    if ($SeekableZstd) {
        $null = Get-WslOutput -WslPath $wslPath -SelectedDistro $selectedDistro -WslArguments @(
            'bash', '-lc', 'command -v t2sz >/dev/null'
        )
    }

    $attachedByScript = $false
    $selectedBusId = $null
    $wslKeepAliveProcess = $null
    $keepAliveOutputPath = $null
    $keepAliveErrorPath = $null
    try {
    if (-not $SourceImage) {
    Write-Verbose 'Checking connected USB devices...'
    $usbipdLines = @(
        & $usbipdPath list 2>&1 |
            ForEach-Object { [string]$_ } |
            Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
    )
    $usbipdListExitCode = $LASTEXITCODE
    $busRows = @($usbipdLines | Where-Object { $_ -match '^\s*\d+-\d+(?:\.\d+)*\s+' })
    if ($busRows.Count -eq 0) {
        Stop-WithMessage "usbipd list returned no readable device rows (exit code $usbipdListExitCode). Run from a working usbipd-win installation and retry."
    }
    if ($usbipdListExitCode -ne 0) {
        Write-Host "usbipd list returned device rows with exit code $usbipdListExitCode; continuing with the reported device state." -ForegroundColor Yellow
    }

    $selectedBusId = Select-UsbBusId -UsbipdLines $usbipdLines -Requested $BusId
    $busRow = $usbipdLines | Where-Object { $_ -match ( '^\s*' + [regex]::Escape($selectedBusId) + '\s+' ) } | Select-Object -First 1
    $alreadyAttached = $busRow -match '\bAttached\b'
    $alreadyShared = $alreadyAttached -or (
        ($busRow -match '\bShared\b') -and ($busRow -notmatch '\bNot\s+shared\b')
    )

    if (-not $alreadyShared) {
        Write-Verbose "Sharing USB reader $selectedBusId with WSL..."
        if (Test-IsAdministrator) {
            & $usbipdPath bind --busid $selectedBusId
            if ($LASTEXITCODE -ne 0) { Stop-WithMessage "usbipd could not bind reader $selectedBusId (exit code $LASTEXITCODE). Review usbipd's output above." }
        }
        else {
            Invoke-UsbipdBind -UsbipdPath $usbipdPath -SelectedBusId $selectedBusId
        }
    }

    Write-Verbose "Starting WSL distribution '$selectedDistro' before attaching the reader..."
    $keepAliveOutputPath = Join-Path ([System.IO.Path]::GetTempPath()) ("pib-image-wsl-keepalive-{0}.stdout" -f [guid]::NewGuid().ToString('N'))
    $keepAliveErrorPath = Join-Path ([System.IO.Path]::GetTempPath()) ("pib-image-wsl-keepalive-{0}.stderr" -f [guid]::NewGuid().ToString('N'))
    $keepAliveDistroArgument = $selectedDistro
    if ($selectedDistro -match '\s') { $keepAliveDistroArgument = "`"$selectedDistro`"" }
    $keepAliveArguments = "-d $keepAliveDistroArgument --exec sleep infinity"
    try {
        $wslKeepAliveProcess = Start-Process -FilePath $wslPath -ArgumentList $keepAliveArguments `
            -WindowStyle Hidden -PassThru -RedirectStandardOutput $keepAliveOutputPath -RedirectStandardError $keepAliveErrorPath
    }
    catch {
        Stop-WithMessage "Could not launch WSL distribution '$selectedDistro' before USB attachment. $($_.Exception.Message)"
    }
    if ($null -eq $wslKeepAliveProcess) {
        Stop-WithMessage "Could not obtain a process handle for the temporary WSL session in '$selectedDistro'."
    }

    $runningDeadline = [DateTime]::UtcNow.AddSeconds(15)
    $runningDistroFound = $false
    $runningCheckOutput = @()
    do {
        $wslKeepAliveProcess.Refresh()
        if ($wslKeepAliveProcess.HasExited) {
            $keepAliveExitCode = 'unknown'
            try { $keepAliveExitCode = [string]$wslKeepAliveProcess.ExitCode } catch { }
            $startupMessages = @()
            foreach ($logPath in @($keepAliveOutputPath, $keepAliveErrorPath)) {
                if ($logPath -and (Test-Path -LiteralPath $logPath)) {
                    $logText = [System.IO.File]::ReadAllText($logPath)
                    if (-not [string]::IsNullOrWhiteSpace($logText)) { $startupMessages += $logText.Trim() }
                }
            }
            $startupOutput = $startupMessages -join ' '
            Stop-WithMessage "WSL distribution '$selectedDistro' exited while starting its temporary keep-alive process (exit code $keepAliveExitCode). $startupOutput"
        }
        $runningCheckOutput = @(& $wslPath --list --running --quiet 2>&1)
        $runningCheckExitCode = $LASTEXITCODE
        $runningDistros = @($runningCheckOutput | ForEach-Object { ([string]$_ -replace "`0", '').Trim() } | Where-Object { $_ })
        if ($runningCheckExitCode -eq 0 -and $runningDistros -contains $selectedDistro) {
            $runningDistroFound = $true
            break
        }
        Start-Sleep -Milliseconds 250
    } while ([DateTime]::UtcNow -lt $runningDeadline)
    if (-not $runningDistroFound) {
        $runningDetail = $runningCheckOutput -join ' '
        Stop-WithMessage "WSL distribution '$selectedDistro' did not report as running before USB attachment. $runningDetail"
    }
    Write-Verbose "WSL distribution '$selectedDistro' is running."

    if (-not $alreadyAttached) {
        Write-Verbose "Attaching USB reader $selectedBusId to WSL..."
        & $usbipdPath attach --wsl --busid $selectedBusId
        if ($LASTEXITCODE -ne 0) { Stop-WithMessage "usbipd could not attach reader $selectedBusId to WSL (exit code $LASTEXITCODE). Review usbipd's output above and confirm the reader is shared." }
        $attachedByScript = $true
    }
    }

        $preflight = Get-WslOutput -WslPath $wslPath -SelectedDistro $selectedDistro -WslArguments @(
            'bash', '-lc', 'command -v lsblk >/dev/null'
        )
        $linuxScript = Convert-PibWindowsPathToWsl (Join-Path $PSScriptRoot 'wsl\build-pib-image.sh')
        $pipelineArguments = @('bash', $linuxScript, '--imager-distro', $selectedDistro)
        if ($VerbosePreference -eq 'Continue') { $pipelineArguments += '--verbose' }
        if ($VerifyArchive) { $pipelineArguments += '--verify-archive' }
        if ($TemplateOffline) { $pipelineArguments += '--template-offline' }
        if ($CompactTemplate) { $pipelineArguments += '--compact-template' }
        if ($SeekableZstd) { $pipelineArguments += '--seekable-zstd' }
        if ($SkipComment) { $pipelineArguments += '--skip-comment' }
        elseif ($commentSpecified) { $pipelineArguments += @('--comment', $Comment) }
        if (-not $WorkspaceDirectory) {
            $mountCheckOutput = @(& $wslPath -d $selectedDistro -u root -- mountpoint -q /mnt/pib-storage 2>&1)
            $mountCheckExitCode = $LASTEXITCODE
            if ($mountCheckExitCode -eq 0) {
                $WorkspaceDirectory = '/mnt/pib-storage/pib-work'
                Write-Verbose "Using external workspace: $WorkspaceDirectory"
            }
            elseif ($mountCheckExitCode -eq 32 -and $mountCheckOutput.Count -eq 0) {
                $WorkspaceDirectory = '/var/lib/pib-image-work'
                Write-Host "/mnt/pib-storage is not mounted; using local WSL workspace $WorkspaceDirectory." -ForegroundColor Yellow
            }
            else {
                Stop-WithMessage "Could not determine whether /mnt/pib-storage is mounted (mountpoint exit code $mountCheckExitCode). $($mountCheckOutput -join ' ')"
            }
        }
        if ($WorkspaceDirectory -notmatch '^/' -or $WorkspaceDirectory -match "[\r\n]") {
            Stop-WithMessage 'WorkspaceDirectory must be an absolute WSL path, for example /mnt/pib-storage/pib-work.'
        }
        if ($WorkspaceDirectory -match '^/mnt/pib-storage(?:/|$)') {
            $null = Ensure-PibStorageMounted -WslPath $wslPath -SelectedDistro $selectedDistro `
                -VhdxPath $WorkspaceVhdxPath -WorkspacePath $WorkspaceDirectory
        }
        $pipelineArguments += @('--workspace-dir', $WorkspaceDirectory)
        $resolvedOutput = "$($WorkspaceDirectory.TrimEnd('/'))/prepared"

        if (-not $CompressedOutputDirectory) {
            $profileDirectory = [System.Environment]::GetFolderPath([System.Environment+SpecialFolder]::UserProfile)
            if (-not $profileDirectory) { $profileDirectory = $env:USERPROFILE }
            if (-not $profileDirectory) { Stop-WithMessage 'Could not determine the current Windows user profile for the default Downloads output.' }
            $CompressedOutputDirectory = Join-Path (Join-Path $profileDirectory 'Downloads') 'PIB-images'
            Write-Verbose "Compressed image destination not specified; using the default Windows folder '$CompressedOutputDirectory'."
        }

        if ($CompressedOutputDirectory -match "[\r\n]") {
            Stop-WithMessage 'CompressedOutputDirectory cannot contain a line break.'
        }
        if ($CompressedOutputDirectory.StartsWith('/')) {
            $linuxCompressedOutput = $CompressedOutputDirectory
            $resolvedCompressedOutput = $CompressedOutputDirectory
        }
        else {
            $windowsCompressedOutput = [System.IO.Path]::GetFullPath($CompressedOutputDirectory)
            $null = [System.IO.Directory]::CreateDirectory($windowsCompressedOutput)
            $linuxCompressedOutput = Convert-PibWindowsPathToWsl $windowsCompressedOutput
            $resolvedCompressedOutput = $windowsCompressedOutput
        }
        $pipelineArguments += @('--compressed-output-dir', $linuxCompressedOutput)

        if (-not $Device -and -not $SourceImage) {
            Start-Sleep -Seconds 2
            $bootCandidates = @(Get-PiBootDiskCandidates -WslPath $wslPath -SelectedDistro $selectedDistro)

            while ($bootCandidates.Count -eq 0) {
                Write-Host 'No supported PIB image candidate was found. The card needs Raspberry Pi boot files and an ext4 root with /etc/pib_hardware_variant set to pib4edu, pib4advanced, pib5edu, pib5advanced, or pib5museum. Insert a configured PIB card, then press Enter to rescan (Ctrl+C to cancel).' -ForegroundColor Yellow
                $null = Read-Host
                $bootCandidates = @(Get-PiBootDiskCandidates -WslPath $wslPath -SelectedDistro $selectedDistro)
            }
            $Device = Select-PiBootDisk -Candidates $bootCandidates
        }
        if ($SourceImage) {
            if ($SourceImage.StartsWith('/')) {
                if ($SourceImage -match "[\r\n]") {
                    Stop-WithMessage 'A WSL source-image path cannot contain a line break.'
                }
                $sourceCheck = @(& $wslPath -d $selectedDistro -u root -- test -f $SourceImage 2>&1)
                if ($LASTEXITCODE -ne 0) {
                    Stop-WithMessage "WSL source image file was not found or is not readable: '$SourceImage'. $($sourceCheck -join ' ')"
                }
                $resolvedSourceImage = $SourceImage
                $linuxSourceImage = $SourceImage
            }
            else {
                if (-not (Test-Path -LiteralPath $SourceImage -PathType Leaf)) {
                    Stop-WithMessage "Source image file was not found: '$SourceImage'."
                }
                $resolvedSourceImage = (Resolve-Path -LiteralPath $SourceImage).Path
                $linuxSourceImage = Convert-PibWindowsPathToWsl $resolvedSourceImage
            }
            $pipelineArguments += @('--source-image', $linuxSourceImage)
            if ($VerifySource) { $pipelineArguments += '--verify-source' }
        }
        else {
            if ($Device -notmatch '^/dev/[A-Za-z0-9._-]+$') {
                Stop-WithMessage "Invalid Linux whole-disk path: '$Device'."
            }
            $pipelineArguments += @('--device', $Device)
        }

        Write-Verbose "Launching the Linux image pipeline in '$selectedDistro'."
        if ($SourceImage) {
            Write-Verbose "The Linux pipeline will read the saved image '$resolvedSourceImage' without modifying it."
        }
        else {
            Write-Verbose 'The Linux pipeline will read the selected card after preflight checks.'
        }
        & $wslPath -d $selectedDistro -u root -- @pipelineArguments
        if ($LASTEXITCODE -ne 0) { Stop-WithMessage "WSL image pipeline exited with code $LASTEXITCODE. Review its [pib-image] ERROR and failed-stage diagnostics above; the Linux cleanup summary states which files were preserved. If those diagnostics are absent, check the WSL output immediately above this message." }
        $windowsOutput = "\\wsl.localhost\$selectedDistro" + ($resolvedOutput -replace '/', '\')
        $summary = "`nImage pipeline finished successfully. WSL prepared output: $resolvedOutput`nWindows Explorer path: $windowsOutput"
        $summary += "`nCompressed image and Imager manifest directory: $resolvedCompressedOutput"
        Write-Host $summary -ForegroundColor Green
    }
    finally {
        if ($attachedByScript) {
            Write-Verbose "Detaching USB reader $selectedBusId from WSL..."
            & $usbipdPath detach --busid $selectedBusId
            if ($LASTEXITCODE -ne 0) {
                Write-Host "WARNING: usbipd detach for reader $selectedBusId failed with exit code $LASTEXITCODE. Review usbipd output above; check 'usbipd list' and detach this reader manually if it remains attached." -ForegroundColor Yellow
            }
        }
        if ($wslKeepAliveProcess) {
            try {
                $wslKeepAliveProcess.Refresh()
                if (-not $wslKeepAliveProcess.HasExited) {
                    Stop-Process -Id $wslKeepAliveProcess.Id -Force -ErrorAction Stop
                    $wslKeepAliveProcess.WaitForExit(5000) | Out-Null
                    $wslKeepAliveProcess.Refresh()
                    if (-not $wslKeepAliveProcess.HasExited) {
                        Write-Host "WARNING: temporary WSL keep-alive process $($wslKeepAliveProcess.Id) is still running." -ForegroundColor Yellow
                    }
                }
            }
            catch {
                Write-Host "WARNING: could not stop temporary WSL keep-alive process $($wslKeepAliveProcess.Id). $($_.Exception.Message)" -ForegroundColor Yellow
            }
        }
        foreach ($keepAliveLogPath in @($keepAliveOutputPath, $keepAliveErrorPath)) {
            if ($keepAliveLogPath -and (Test-Path -LiteralPath $keepAliveLogPath)) {
                Remove-Item -LiteralPath $keepAliveLogPath -Force -ErrorAction SilentlyContinue
            }
        }
    }
}
catch {
    $errorLine = $_.InvocationInfo.ScriptLineNumber
    $errorLocation = if ($errorLine) { " (start-pib-image-build.ps1:$errorLine)" } else { '' }
    Write-Host "`nImage build launcher stopped$errorLocation`: $($_.Exception.Message)" -ForegroundColor Red
    exit 1
}
