# pack.ps1 - one-shot builder for YesirInstaller.exe.
#
# Order:
#   1) Build YesirAwake       -> the tray app itself
#   2) Build YesirUninstaller -> paired uninstaller
#   3) Set YESIR_PAYLOAD and YESIR_UNINSTALLER_PAYLOAD env vars
#   4) Build YesirInstaller with `installer` feature
#      build.rs copies both payloads into OUT_DIR before compile
#
# Output: target\release\YesirInstaller.exe
#
# Note: this script is intentionally ASCII-only. Windows PowerShell 5.1
# reads .ps1 files as ANSI when no BOM is present, and mixing non-ASCII
# characters in that mode can silently mis-tokenize surrounding code.

$ErrorActionPreference = 'Stop'
Set-Location $PSScriptRoot

Write-Host ""
Write-Host "==[1/4] Building YesirAwake ..." -ForegroundColor Cyan
cargo build --release --bin YesirAwake
if ($LASTEXITCODE -ne 0) { throw "YesirAwake build failed" }
$payload_app = Join-Path $PSScriptRoot 'target\release\YesirAwake.exe'
if (-not (Test-Path $payload_app)) { throw "Payload not found: $payload_app" }
$appKB = [Math]::Round((Get-Item $payload_app).Length / 1024, 1)
Write-Host "    YesirAwake.exe = $payload_app ($appKB KB)"

Write-Host ""
Write-Host "==[2/4] Building YesirUninstaller ..." -ForegroundColor Cyan
cargo build --release --bin YesirUninstaller
if ($LASTEXITCODE -ne 0) { throw "YesirUninstaller build failed" }
$payload_uninst = Join-Path $PSScriptRoot 'target\release\YesirUninstaller.exe'
if (-not (Test-Path $payload_uninst)) { throw "Uninstaller payload not found: $payload_uninst" }
$uninstKB = [Math]::Round((Get-Item $payload_uninst).Length / 1024, 1)
Write-Host "    YesirUninstaller.exe = $payload_uninst ($uninstKB KB)"

Write-Host ""
Write-Host "==[3/4] Setting payload env vars ..." -ForegroundColor Cyan
$env:YESIR_PAYLOAD = $payload_app
$env:YESIR_UNINSTALLER_PAYLOAD = $payload_uninst
Write-Host "    YESIR_PAYLOAD             = $env:YESIR_PAYLOAD"
Write-Host "    YESIR_UNINSTALLER_PAYLOAD = $env:YESIR_UNINSTALLER_PAYLOAD"

Write-Host ""
Write-Host "==[4/4] Building YesirInstaller ..." -ForegroundColor Cyan
cargo build --release --bin YesirInstaller --features installer
if ($LASTEXITCODE -ne 0) { throw "YesirInstaller build failed" }
$installer = Join-Path $PSScriptRoot 'target\release\YesirInstaller.exe'
$installerKB = [Math]::Round((Get-Item $installer).Length / 1024, 1)

Write-Host ""
Write-Host "Done." -ForegroundColor Green
Write-Host "  installer : $installer"
Write-Host "  size      : $installerKB KB (embeds both YesirAwake and YesirUninstaller)"
Write-Host ""
Write-Host "Ship this .exe. Double-clicking installs to %LOCALAPPDATA%\Programs\YesirAwake."
Write-Host "The installed app can then be uninstalled from Settings -> Apps."
Write-Host ""
