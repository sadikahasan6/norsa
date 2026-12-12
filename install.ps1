$ErrorActionPreference = "Stop"

$AppName = "ns"
$FolderName = "norsa"
$BaseUrl = "https://sadikahasan6.codeberg.page/norsa/dist"
$InstallDir = "$env:USERPROFILE\.$FolderName\bin"

# 1. Detect Architecture
$Arch = if ([Environment]::Is64BitOperatingSystem) {
    if ($env:PROCESSOR_ARCHITECTURE -eq "ARM64") { "arm64" } else { "x64" }
} else {
    Write-Error "32-bit Windows is not supported."
    exit 1
}

# 2. Pick an archive. A native arm64 build is used when one is published;
#    Windows on ARM runs the x64 build under emulation, so that is the fallback
#    and ARM64 users are never left without a file.
$Candidates = if ($Arch -eq "arm64") { @("arm64", "x64") } else { @("x64") }

New-Item -ItemType Directory -Force -Path $InstallDir | Out-Null
$TmpZip = "$env:TEMP\norsa-windows.zip"

# Windows locks a running executable, so `ns.exe` cannot be overwritten while
# `ns upgrade` is running. Rename the old binary out of the way first; the
# rename is allowed even for a running file, and the new one is extracted in
# its place. The leftover .old file is removed best-effort below.
$ExistingExe = Join-Path $InstallDir "$AppName.exe"
$OldExe = Join-Path $InstallDir "$AppName.exe.old"
if (Test-Path $ExistingExe) {
    Remove-Item $OldExe -Force -ErrorAction SilentlyContinue
    try {
        Rename-Item $ExistingExe "$AppName.exe.old" -Force -ErrorAction Stop
    }
    catch {
        Write-Error "Could not rename the running ns.exe to ns.exe.old: $($_.Exception.Message)"
        exit 1
    }
}

$Archive = $null
foreach ($Name in $Candidates) {
    $Url = "$BaseUrl/$AppName-windows-$Name.zip"
    Write-Host "Downloading Norsa (windows-$Name)..."
    try {
        Invoke-WebRequest -Uri $Url -OutFile $TmpZip -ErrorAction Stop
        $Archive = $Url
        break
    }
    catch {
        Write-Host "  no windows-$Name archive at $Url"
    }
}

if (-not $Archive) {
    Write-Error "No Norsa archive found for windows-$Arch or windows-x64."
    exit 1
}

# 3. Extract
Expand-Archive -Path $TmpZip -DestinationPath $InstallDir -Force
Remove-Item $TmpZip -Force

# Drop the renamed old binary now that the new one is in place. This may fail
# while the previous process is still running; the next install cleans it up.
Remove-Item $OldExe -Force -ErrorAction SilentlyContinue

# 4. Add to User PATH (No Admin required)
$UserPath = [Environment]::GetEnvironmentVariable("Path", "User")
if ($UserPath -notlike "*$InstallDir*") {
    [Environment]::SetEnvironmentVariable("Path", "$InstallDir;$UserPath", "User")
    $env:Path = "$InstallDir;$env:Path"
    Write-Host "Added $InstallDir to User PATH."
}

Write-Host "Norsa ($AppName) installed successfully! Restart your terminal to run '$AppName'." -ForegroundColor Green