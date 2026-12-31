# Removes Windows Netfix (C:\Program Files\Netfix, its PATH entry and the app's Start menu shortcut). Saved reports in %USERPROFILE%\Netfix are
# kept: they move to Documents\Netfix Reports, like on macOS. Run as administrator:
#   powershell -ExecutionPolicy Bypass -File "C:\Program Files\Netfix\uninstall.ps1"
$ErrorActionPreference = 'Stop'
$admin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $admin) { throw 'Run this as administrator: right-click Start, Terminal (Admin).' }

$target = Join-Path $env:ProgramFiles 'Netfix'
Get-Process NetfixApp -ErrorAction SilentlyContinue | Stop-Process -Force
Remove-Item (Join-Path $env:ProgramData 'Microsoft\Windows\Start Menu\Programs\Netfix.lnk') -ErrorAction SilentlyContinue
$path = [Environment]::GetEnvironmentVariable('Path', 'Machine')
[Environment]::SetEnvironmentVariable('Path', (($path -split ';' | Where-Object { $_ -and $_ -ne $target }) -join ';'), 'Machine')

$reports = Join-Path $env:USERPROFILE 'Netfix'
if (Test-Path $reports) {
  $keep = Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'Netfix Reports'
  New-Item -ItemType Directory -Force $keep | Out-Null
  foreach ($kind in 'txt', 'json') {
    $from = Join-Path $reports $kind
    if (Test-Path $from) {
      New-Item -ItemType Directory -Force (Join-Path $keep $kind) | Out-Null
      Move-Item (Join-Path $from '*') (Join-Path $keep $kind) -Force -ErrorAction SilentlyContinue
    }
  }
  Remove-Item $reports -Recurse -Force -ErrorAction SilentlyContinue
  Write-Host "Saved reports moved to $keep"
}

# This script may be running from the folder it removes, so the folder goes after it exits.
Start-Process -WindowStyle Hidden cmd.exe -ArgumentList '/c', "timeout /t 2 >nul & rmdir /s /q `"$target`""
Write-Host 'Netfix removed.'
