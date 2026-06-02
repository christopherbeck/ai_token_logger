$ErrorActionPreference = "Continue"

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$PluginDir = Split-Path -Parent $ScriptDir
$Target = Join-Path (Join-Path (Join-Path $PluginDir "adapters") "codex") "codex_stop_hook.ps1"

& $Target
exit $LASTEXITCODE
