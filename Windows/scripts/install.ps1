# Installs Windows Netfix in C:\Program Files\Netfix: the app (NetfixApp.exe, "Netfix" in the Start menu) and the
# command line (netfix.exe). The folder goes on the system PATH, so `netfix check` works in any new terminal and over SSH
# (Windows' built-in OpenSSH Server). Run it as administrator
# from the folder build.ps1 made (or the unzipped Netfix-Windows.zip):
#   powershell -ExecutionPolicy Bypass -File .\install.ps1
$ErrorActionPreference = 'Stop'
$admin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $admin) { throw 'Run this as administrator: right-click Start, Terminal (Admin).' }

$source = $PSScriptRoot
if (-not (Test-Path (Join-Path $source 'netfix.exe'))) { $source = Join-Path $PSScriptRoot '..\..\build\windows\Netfix' }
if (-not (Test-Path (Join-Path $source 'netfix.exe'))) { throw 'netfix.exe not found. Build it first: .\Windows\scripts\build.ps1' }

$target = Join-Path $env:ProgramFiles 'Netfix'
New-Item -ItemType Directory -Force $target | Out-Null
Get-Process NetfixApp -ErrorAction SilentlyContinue | Stop-Process -Force   # an open app would lock its file
Copy-Item (Join-Path $source '*') $target -Force

$path = [Environment]::GetEnvironmentVariable('Path', 'Machine')
if (($path -split ';') -notcontains $target) {
  [Environment]::SetEnvironmentVariable('Path', ($path.TrimEnd(';') + ';' + $target), 'Machine')
}
# "Netfix" in every user's Start menu, for the app.
$app = Join-Path $target 'NetfixApp.exe'
if (Test-Path $app) {
  $shortcut = (New-Object -ComObject WScript.Shell).CreateShortcut((Join-Path $env:ProgramData 'Microsoft\Windows\Start Menu\Programs\Netfix.lnk'))
  $shortcut.TargetPath = $app
  $shortcut.WorkingDirectory = $target
  $shortcut.Description = 'Finds out why the internet or this PC isn''t working properly, and fixes it.'
  $shortcut.Save()
  Write-Host 'Installed the Netfix app: open Start and type Netfix.'
}
Write-Host "Installed $target\netfix.exe. Open a new terminal and run: netfix check"
Write-Host "Over SSH: ssh user@pc `"$target\netfix.exe`" check"
