$ErrorActionPreference = "Stop"

$AppName = "ns"
$InstallDir = "$env:USERPROFILE\.norsa\bin"
$BaseUrl = "https://sadikahasan6.codeberg.page/norsa/dist"

# Architecture
if (-not [Environment]::Is64BitOperatingSystem) {
    Write-Error "32-bit Windows is not supported."
    exit 1
}
$Arch = if ($env:PROCESSOR_ARCHITECTURE -eq "ARM64") { "arm64" } else { "x64" }
$Candidates = if ($Arch -eq "arm64") { @("arm64", "x64") } else { @("x64") }

New-Item -ItemType Directory -Force -Path $InstallDir | Out-Null
$TmpZip = Join-Path $env:TEMP "norsa-windows.zip"

# Rename a running ns.exe out of the way so extraction can replace it.
$ExistingExe = Join-Path $InstallDir "$AppName.exe"
$OldExe = Join-Path $InstallDir "$AppName.exe.old"
if (Test-Path $ExistingExe) {
    Remove-Item $OldExe -Force -ErrorAction SilentlyContinue
    try {
        Rename-Item $ExistingExe "$AppName.exe.old" -Force -ErrorAction Stop
    } catch {
        Write-Error "Could not rename the running $AppName.exe to $AppName.exe.old: $($_.Exception.Message)"
        exit 1
    }
}

# Download
$Archive = $null
foreach ($Name in $Candidates) {
    $Url = "$BaseUrl/$AppName-windows-$Name.zip"
    Write-Host "Downloading Norsa (windows-$Name)..."
    try {
        Invoke-WebRequest -Uri $Url -OutFile $TmpZip -ErrorAction Stop
        $Archive = $Url
        break
    } catch {
        Write-Host "  no windows-$Name archive at $Url"
    }
}
if (-not $Archive) {
    Write-Error "No Norsa archive found for windows-$Arch or windows-x64."
    exit 1
}

# Extract
Expand-Archive -Path $TmpZip -DestinationPath $InstallDir -Force
Remove-Item $TmpZip -Force
Remove-Item $OldExe -Force -ErrorAction SilentlyContinue

# PATH
$UserPath = [Environment]::GetEnvironmentVariable("Path", "User")
if ($UserPath -notlike "*$InstallDir*") {
    [Environment]::SetEnvironmentVariable("Path", "$InstallDir;$UserPath", "User")
    $env:Path = "$InstallDir;$env:Path"
    Write-Host "Added $InstallDir to User PATH."
}

Write-Host "Norsa ($AppName) installed successfully! Restart your terminal to run '$AppName'." -ForegroundColor Green