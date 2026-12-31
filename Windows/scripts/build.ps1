# Builds Windows Netfix into build\windows\Netfix\: the command line (netfix.exe plus Swift's runtime DLLs, so it runs
# on PCs without Swift), the app (NetfixApp.exe, one file with .NET inside it), and build\windows\Netfix-Windows.zip.
# Run it ON Windows 10/11 with Swift 6 or later and the .NET 8 SDK:
#   winget install --id Swift.Toolchain
#   winget install --id Microsoft.DotNet.SDK.8
# then, in a new PowerShell window from the repository folder:
#   .\Windows\scripts\build.ps1            # build
#   .\Windows\scripts\build.ps1 -Test      # run the tests first
#   .\Windows\scripts\build.ps1 -NoApp     # the command line only
# This Mac can't build it; the "Windows" GitHub workflow builds and tests it on every push.
param([switch]$Test, [switch]$NoApp)
$ErrorActionPreference = 'Stop'
Set-Location (Join-Path $PSScriptRoot '..\..')

if ($Test) {
  swift test --filter 'NetfixWindowsTests|NetfixCLITests'
  if ($LASTEXITCODE -ne 0) { throw 'Tests failed.' }
}

swift build -c release --product netfix-windows
if ($LASTEXITCODE -ne 0) { throw 'Build failed.' }
$bin = (swift build -c release --product netfix-windows --show-bin-path).Trim()

$out = 'build\windows\Netfix'
if (Test-Path $out) { Remove-Item $out -Recurse -Force }
New-Item -ItemType Directory -Force $out | Out-Null
Copy-Item (Join-Path $bin 'netfix-windows.exe') (Join-Path $out 'netfix.exe')

# Swift's runtime (swiftCore.dll, Foundation.dll, …): the newest one installed.
$roots = @("$env:LOCALAPPDATA\Programs\Swift\Runtimes", "$env:ProgramFiles\Swift\Runtimes", "$env:SystemDrive\Library\Swift\Runtimes")
$runtime = Get-ChildItem $roots -Directory -ErrorAction SilentlyContinue | Sort-Object { [version]($_.Name -replace '[^0-9.]', '') } -Descending | Select-Object -First 1
$dlls = if ($runtime) { Join-Path $runtime.FullName 'usr\bin' } else { $null }
if (-not $dlls -or -not (Test-Path $dlls)) {
  # Older installers: the runtime folder is on the PATH.
  $dlls = ($env:Path -split ';' | Where-Object { $_ -and (Test-Path (Join-Path $_ 'swiftCore.dll')) } | Select-Object -First 1)
}
if (-not $dlls) { throw "Couldn't find Swift's runtime DLLs (swiftCore.dll). Is Swift installed?" }
Copy-Item (Join-Path $dlls '*.dll') $out
Copy-Item 'Windows\scripts\install.ps1', 'Windows\scripts\uninstall.ps1' $out

# The app: Windows/NetfixApp (WPF, .NET 8), self-contained so PCs don't need .NET installed.
if (-not $NoApp) {
  if (-not (Get-Command dotnet -ErrorAction SilentlyContinue)) { throw 'The app needs the .NET 8 SDK: winget install --id Microsoft.DotNet.SDK.8 (or build with -NoApp).' }
  $publish = 'build\windows\app-publish'
  if (Test-Path $publish) { Remove-Item $publish -Recurse -Force }
  dotnet publish 'Windows\NetfixApp\NetfixApp.csproj' -c Release -r win-x64 --self-contained true -p:PublishSingleFile=true `
    -p:IncludeNativeLibrariesForSelfExtract=true -p:EnableCompressionInSingleFile=true -o $publish
  if ($LASTEXITCODE -ne 0) { throw 'Building the app failed.' }
  Copy-Item (Join-Path $publish 'NetfixApp.exe') $out
}

$zip = 'build\windows\Netfix-Windows.zip'
if (Test-Path $zip) { Remove-Item $zip }
Compress-Archive -Path "$out\*" -DestinationPath $zip
Write-Host "Built $out (netfix.exe$(if (-not $NoApp) { ', NetfixApp.exe' })) and $zip"
Write-Host "Try it:      $out\NetfixApp.exe   or   $out\netfix.exe check"
Write-Host "Install it:  right-click Start, Terminal (Admin), then: $out\install.ps1"
