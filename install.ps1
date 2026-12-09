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

$Target = "$AppName-windows-$Arch"
$Url = "$BaseUrl/$Target.zip"

# 2. Download and Extract
New-Item -ItemType Directory -Force -Path $InstallDir | Out-Null
$TmpZip = "$env:TEMP\$Target.zip"

Write-Host "Downloading Norsa (windows-$Arch)..."
Invoke-WebRequest -Uri $Url -OutFile $TmpZip
Expand-Archive -Path $TmpZip -DestinationPath $InstallDir -Force
Remove-Item $TmpZip -Force

# 3. Add to User PATH (No Admin required)
$UserPath = [Environment]::GetEnvironmentVariable("Path", "User")
if ($UserPath -notlike "*$InstallDir*") {
    [Environment]::SetEnvironmentVariable("Path", "$InstallDir;$UserPath", "User")
    $env:Path = "$InstallDir;$env:Path"
    Write-Host "Added $InstallDir to User PATH."
}

Write-Host "Norsa ($AppName) installed successfully! Restart your terminal to run '$AppName'." -ForegroundColor Green