[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Device,
    [Parameter(Mandatory)][string]$PartialImage,
    [Parameter(Mandatory)][long]$ExpectedBytes,
    [Parameter(Mandatory)][string]$ExpectedSerial,
    [string]$Distro
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'pib-wsl-distro.ps1')

function Stop-WithMessage {
    param([Parameter(Mandatory)][string]$Message)
    Write-Host "`nERROR: $Message" -ForegroundColor Red
    exit 1
}

if ($Device -notmatch '^/dev/[A-Za-z0-9._-]+$') {
    Stop-WithMessage 'Device must be a WSL whole-disk path such as /dev/sdf.'
}
if ($PartialImage -notmatch '^/mnt/pib-storage/.+\.img\.part$') {
    Stop-WithMessage 'PartialImage must point to an .img.part file under /mnt/pib-storage.'
}
if ($ExpectedBytes -le 0) { Stop-WithMessage 'ExpectedBytes must be positive.' }
if ($ExpectedSerial -notmatch '^[A-Za-z0-9._-]+$') {
    Stop-WithMessage 'ExpectedSerial contains unsupported characters.'
}

$wslCommand = Get-Command 'wsl.exe' -ErrorAction SilentlyContinue
if (-not $wslCommand) { Stop-WithMessage 'wsl.exe was not found.' }
$distros = @(Get-PibInstalledWslDistros -WslPath $wslCommand.Source)
if ($distros.Count -eq 0) { Stop-WithMessage 'No WSL distributions are installed.' }
try {
    $Distro = Select-PibWslDistro -Installed $distros -Requested $Distro -WslPath $wslCommand.Source -RepositoryPath $PSScriptRoot
}
catch { Stop-WithMessage $_.Exception.Message }

$repoPath = [System.IO.Path]::GetFullPath($PSScriptRoot)
if ($repoPath -notmatch '^(?<drive>[A-Za-z]):\\(?<relative>.*)$') {
    Stop-WithMessage "Repository path '$repoPath' is not on a Windows drive mounted in WSL."
}
$linuxRepo = "/mnt/$($Matches['drive'].ToLowerInvariant())/$($Matches['relative'].Replace([string][char]92, '/'))"
$linuxHelper = "$linuxRepo/wsl/resume-pib-image-capture.sh"
$wslArguments = @(
    '-d', $Distro,
    '-u', 'root',
    '--', 'bash',
    $linuxHelper,
    $Device,
    $PartialImage,
    [string]$ExpectedBytes,
    $ExpectedSerial
)

Write-Host "Resuming capture in WSL '$Distro'. The script keeps WSL active until capture and full-file hashing finish."
Write-Host "Source device: $Device; saved partial: $PartialImage"
& $wslCommand.Source @wslArguments
$exitCode = $LASTEXITCODE
if ($exitCode -ne 0) {
    Stop-WithMessage "Capture resume stopped with exit code $exitCode. The .part file is retained; compare its final 4 MiB before retrying."
}
Write-Host 'Capture resume completed and the helper wrote the final image and capture report.' -ForegroundColor Green
