<#
Level 1 - Purpose
  Codex Stop hook wrapper for the PowerShell logger path. It runs the local
  Codex collector after a turn and emits the JSON response shape Codex expects.

Level 2 - Operational Flow
  1. Save Codex's hook payload from stdin to a temp file.
  2. Export selected session fields for the collector and logger.
  3. Set AI_USAGE_LOGGER_SCRIPT to ai_usage_logger.ps1 so the collector sends
     through the PowerShell logger.
  4. Run codex_local_collector.py once with --force, writing all collector
     output to logs/codex-stop-hook.log.
  5. Always print a fail-open Codex hook response on stdout.

Level 3 - Implementation Notes
  - stdout is reserved for the final Codex hook JSON object; collector output
    must go to the log file.
  - The wrapper tries python3 first and then python for Windows-friendly PATH
    behavior.
  - Temporary input is removed in the finally block to avoid leaving hook
    payloads behind.
#>

$ErrorActionPreference = "Continue"

# Global paths:
#   ScriptDir is this wrapper's directory.
#   PluginDir is the plugin root.
#   LogDir receives collector stdout/stderr because hook stdout must be JSON.
#   HookInputFile stores stdin temporarily for JSON parsing.
$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$PluginDir = Split-Path -Parent (Split-Path -Parent $ScriptDir)
$LogDir = Join-Path $PluginDir "logs"
$HookInputFile = Join-Path ([System.IO.Path]::GetTempPath()) "$([System.IO.Path]::GetRandomFileName()).ai-usage-codex-stop.json"

try {
    # Preserve Codex's hook payload so it can be parsed without depending on
    # PowerShell pipeline object conversion.
    # Input: Codex Stop hook JSON on stdin.
    # Output: byte-for-byte copy in HookInputFile for parsing below.
    [Console]::In.ReadToEnd() | Set-Content -Path $HookInputFile -Encoding UTF8
    New-Item -ItemType Directory -Force -Path $LogDir | Out-Null

    try {
        # Local variables:
        #   hookText is the raw saved stdin.
        #   hookInput is parsed JSON, or an empty object for blank input.
        $hookText = Get-Content -Raw -Path $HookInputFile
        $hookInput = if ([string]::IsNullOrWhiteSpace($hookText)) { [pscustomobject]@{} } else { $hookText | ConvertFrom-Json }

        # if blocks: export only fields provided by Codex. Missing fields should
        # not overwrite existing environment variables with blanks.
        if ($hookInput.session_id) {
            $env:AI_USAGE_LOGGER_SESSION_ID = "$($hookInput.session_id)"
        }
        if ($hookInput.turn_id) {
            $env:AI_USAGE_LOGGER_CODEX_TURN_ID = "$($hookInput.turn_id)"
        }
        if ($hookInput.transcript_path) {
            $env:AI_USAGE_LOGGER_CODEX_TRANSCRIPT_PATH = "$($hookInput.transcript_path)"
        }
    } catch {
        # Invalid or missing hook input is treated as an empty object so the hook
        # remains fail-open.
    }

    # Ask the Python collector to send events through the PowerShell logger.
    $env:AI_USAGE_LOGGER_SCRIPT = Join-Path (Join-Path $PluginDir "bin") "ai_usage_logger.ps1"

    # Local variables:
    #   logPath receives collector output.
    #   pythonCommand is the resolved Python executable command object.
    #   collectorStatus is the collector process exit code.
    $logPath = Join-Path $LogDir "codex-stop-hook.log"
    $pythonCommand = Get-Command python3 -ErrorAction SilentlyContinue
    # if/else: Windows often exposes python rather than python3.
    if (-not $pythonCommand) {
        $pythonCommand = Get-Command python -ErrorAction SilentlyContinue
    }

    # if/else: no Python means the collector cannot run, but the hook still
    # returns continue=true below.
    if (-not $pythonCommand) {
        "python3/python not found on PATH" | Add-Content -Path $logPath
        $collectorStatus = 1
    } else {
        # Output capture: collectorOutput may contain stdout and stderr; it must
        # be logged instead of written to hook stdout.
        $collectorOutput = & $pythonCommand.Source (Join-Path $ScriptDir "codex_local_collector.py") --once --force 2>&1
        $collectorStatus = $LASTEXITCODE
        # if: avoid adding blank log entries.
        if ($collectorOutput) {
            $collectorOutput | Add-Content -Path $logPath
        }
    }

    # if/else: Codex always receives continue=true, but failures include a
    # concise systemMessage for visibility.
    if ($collectorStatus -ne 0) {
        @{
            continue = $true
            suppressOutput = $true
            systemMessage = "AI usage logger collector failed with exit code $collectorStatus"
        } | ConvertTo-Json -Compress
    } else {
        @{
            continue = $true
            suppressOutput = $true
        } | ConvertTo-Json -Compress
    }
} catch {
    # Outer catch: any wrapper failure still returns valid fail-open hook JSON.
    @{
        continue = $true
        suppressOutput = $true
        systemMessage = "AI usage logger PowerShell hook failed"
    } | ConvertTo-Json -Compress
} finally {
    # finally is the cleanup procedure for the temp hook payload.
    Remove-Item -LiteralPath $HookInputFile -Force -ErrorAction SilentlyContinue
}

exit 0
