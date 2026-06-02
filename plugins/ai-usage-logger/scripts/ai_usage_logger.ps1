param(
    [string]$ConfigPath = $env:AI_USAGE_LOGGER_CONFIG,
    [switch]$Version
)

$ErrorActionPreference = "Stop"

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$PluginDir = Split-Path -Parent $ScriptDir
$Target = Join-Path (Join-Path $PluginDir "bin") "ai_usage_logger.ps1"

if ($Version) {
    & $Target -ConfigPath $ConfigPath -Version
} else {
    & $Target -ConfigPath $ConfigPath
}
exit $LASTEXITCODE
