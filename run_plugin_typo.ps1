# Launches a checkout's typo on scratch settings, away from your real
# settings.toml, state.json and plugins folder. User plugins go in
# %TEMP%\typo-plugin-test\plugins\<name>\
#
#   .\run_plugin_typo.ps1                        open this repo as the project
#   .\run_plugin_typo.ps1 -Build                 build the checkout first
#   .\run_plugin_typo.ps1 C:\some\folder         open another project
#   .\run_plugin_typo.ps1 -Worktree <checkout>   run another checkout's typo
#
# The checkout is this script's folder unless -Worktree or TYPO_PLUGIN_WORKTREE
# names another (a git worktree with plugin work in progress)

param(
	[string]$Project = $PSScriptRoot,
	[string]$Worktree = $(if ($env:TYPO_PLUGIN_WORKTREE) { $env:TYPO_PLUGIN_WORKTREE } else { $PSScriptRoot }),
	[switch]$Build
)

$scratch = Join-Path $env:TEMP "typo-plugin-test"
$settings = Join-Path $scratch "settings.toml"

# Scratch settings: local terminals, so nothing opens in your herdr core
New-Item -ItemType Directory -Force (Join-Path $scratch "plugins") | Out-Null
if (-not (Test-Path $settings)) {
	Set-Content $settings "[terminal]`nbackend = `"local`"`n"
}

if ($Build) {
	Push-Location $Worktree
	python build.py
	$ok = $LASTEXITCODE -eq 0
	Pop-Location
	if (-not $ok) { Write-Error "Build failed"; exit 1 }
}

# The child inherits these; put this shell's values back afterwards
$oldSettings = $env:TYPO_SETTINGS
$oldIpc = $env:TYPO_IPC
$env:TYPO_SETTINGS = $settings
$env:TYPO_IPC = $null

try {
	$exe = Join-Path $Worktree "build\typo.exe"
	$proc = Start-Process $exe -ArgumentList "--new", "`"$Project`"" -PassThru
	Write-Host "Started typo (PID $($proc.Id)) with settings at $settings"
} finally {
	$env:TYPO_SETTINGS = $oldSettings
	$env:TYPO_IPC = $oldIpc
}
