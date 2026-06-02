<#
Level 1 - Purpose
  Normalize one AI usage payload from stdin and deliver it to the configured
  REST endpoint. This PowerShell entrypoint is the Windows-capable sender and
  is kept functionally aligned with bin/ai_usage_logger.sh.

Level 2 - Operational Flow
  1. Resolve config from -ConfigPath, AI_USAGE_LOGGER_CONFIG,
     config/preferences.json, or config/preferences.example.json.
  2. Parse stdin JSON while preserving date strings, normalize accepted field
     aliases into the shared event schema, and collect optional metadata.
  3. Send the normalized JSON with Invoke-RestMethod; if delivery fails,
     optionally spool the event locally and honor failOpen.

Level 3 - Implementation Notes
  - Date strings are preserved during JSON parsing so PowerShell does not
    convert UTC payload fields into local DateTime values.
  - Helper functions mirror the Bash/Python implementation: first non-empty
    value selection, integer coercion to zero, optional Git metadata, and
    optional host metadata.
  - Relative spool paths are anchored at the plugin directory for consistent
    behavior from hooks, tests, and direct command-line runs.
#>

param(
    # Input parameter:
    #   Optional preferences path. Defaults to AI_USAGE_LOGGER_CONFIG and then
    #   falls back to config/preferences.json or config/preferences.example.json.
    [string]$ConfigPath = $env:AI_USAGE_LOGGER_CONFIG,

    # Input switch:
    #   Print the logger version from the plugin VERSION file and exit.
    [switch]$Version
)

$ErrorActionPreference = "Stop"

# Global paths:
#   ScriptDir is the directory containing this script.
#   PluginDir is the plugin root, one level above bin/.
$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$PluginDir = Split-Path -Parent $ScriptDir
$VersionFile = Join-Path $PluginDir "VERSION"
$LoggerVersion = if (Test-Path -LiteralPath $VersionFile) {
    (Get-Content -Raw -Path $VersionFile).Trim()
} else {
    "0.0.0"
}

if ($Version) {
    "ai-usage-logger $LoggerVersion"
    exit 0
}

# Prefer the user's real preferences, but fall back to the example file so local
# smoke tests can still exercise payload normalization without setup.
# if/else: blank ConfigPath means use the plugin's normal preferences path.
if ([string]::IsNullOrWhiteSpace($ConfigPath)) {
    $ConfigPath = Join-Path $PluginDir "config/preferences.json"
}
# if: missing real preferences falls back to the example file.
if (-not (Test-Path -LiteralPath $ConfigPath)) {
    $ConfigPath = Join-Path $PluginDir "config/preferences.example.json"
}

function Get-FirstValue {
    <#
    Procedure
      Return the first non-empty candidate.
    Inputs
      Values: candidate values in priority order.
      Default: fallback value when every candidate is null or empty.
    Output
      The selected value, preserving its original type.
    #>
    param(
        [object[]]$Values,
        [object]$Default = ""
    )

    # Loop through aliases/default sources in priority order. Empty strings and
    # nulls are skipped so they do not mask useful fallback values.
    foreach ($value in $Values) {
        if ($null -ne $value -and "$value" -ne "") {
            return $value
        }
    }

    return $Default
}

function ConvertTo-IntOrZero {
    <#
    Procedure
      Coerce token and duration values to integers.
    Inputs
      Value: any numeric-ish value from config or payload.
    Output
      Integer value, or 0 when conversion fails.
    #>
    param([object]$Value)

    # try/catch is the if/else for valid vs invalid numeric input.
    try {
        return [int]$Value
    } catch {
        return 0
    }
}

function Get-ConfigBool {
    <#
    Procedure
      Read a boolean preference with a default when the preference is absent.
    Inputs
      Value: nullable config value.
      Default: value to use when Value is null.
    Output
      Boolean.
    #>
    param(
        [object]$Value,
        [bool]$Default
    )

    # if/else: only null means "not configured"; false is a valid configured value.
    if ($null -eq $Value) {
        return $Default
    }

    return [bool]$Value
}

function Invoke-GitMetadata {
    <#
    Procedure
      Execute a Git metadata command when Git capture is enabled.
    Inputs
      Arguments: git subcommand arguments, for example rev-parse HEAD.
    Output
      Trimmed stdout from git, or an empty string on disable/failure.
    Globals
      $script:IncludeGitMetadata controls whether any git command runs.
    #>
    param(
        [string[]]$Arguments,
        [string]$WorkingDirectory = ""
    )

    # Guard condition: Git metadata may be disabled for privacy or speed.
    if (-not $script:IncludeGitMetadata) {
        return ""
    }

    try {
        if (-not [string]::IsNullOrWhiteSpace($WorkingDirectory) -and (Test-Path -LiteralPath $WorkingDirectory)) {
            $output = & git -C $WorkingDirectory @Arguments 2>$null
        } else {
            $output = & git @Arguments 2>$null
        }
        # if: non-zero Git exit means no metadata should be logged.
        if ($LASTEXITCODE -ne 0) {
            return ""
        }
        return (($output -join "`n").Trim())
    } catch {
        return ""
    }
}

function Get-EmailLocalPart {
    <#
    Procedure
      Derive a stable user id from a Git email address.
    Inputs
      Value: email address from git config user.email.
    Output
      Portion before @, or an empty string when no email is available.
    #>
    param([string]$Value)

    if ([string]::IsNullOrWhiteSpace($Value)) {
        return ""
    }

    return ($Value -split "@", 2)[0]
}

function Get-RepoNameFromReference {
    <#
    Procedure
      Extract a repository name from a local path or remote URL.
    Inputs
      Value: Git top-level path or remote.origin.url.
    Output
      Final path segment, with a trailing .git suffix removed.
    #>
    param([string]$Value)

    if ([string]::IsNullOrWhiteSpace($Value)) {
        return ""
    }

    $candidate = $Value.Trim().TrimEnd("/", "\")
    try {
        $uri = [System.Uri]$candidate
        if ($uri.IsAbsoluteUri -and -not [string]::IsNullOrWhiteSpace($uri.AbsolutePath)) {
            $candidate = $uri.AbsolutePath.TrimEnd("/", "\")
        }
    } catch {
        # Non-URI values include local paths and scp-like Git remotes.
    }

    $name = ($candidate -split '[/\\:]')[-1]
    if ($name.EndsWith(".git")) {
        $name = $name.Substring(0, $name.Length - 4)
    }
    return $name
}

function ConvertFrom-JsonPreservingDates {
    <#
    Procedure
      Parse JSON while preserving ISO date strings when PowerShell supports it.
    Inputs
      Json: raw JSON text.
    Output
      PowerShell object graph.
    #>
    param([string]$Json)

    # try/catch: PowerShell 7 supports -DateKind; Windows PowerShell 5.1 does not.
    try {
        return $Json | ConvertFrom-Json -DateKind String
    } catch [System.Management.Automation.ParameterBindingException] {
        return $Json | ConvertFrom-Json
    }
}

function Get-OsName {
    <#
    Procedure
      Return an OS name compatible with the Bash/Python logger's platform.system.
    Inputs
      None.
    Output
      Windows, Darwin, Linux, or a runtime fallback string.
    #>
    # if/else chain: handle Windows PowerShell 5.1 first, then PowerShell 7
    # cross-platform globals, then runtime fallbacks.
    if ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT) {
        return "Windows"
    }
    if (Get-Variable -Name IsWindows -Scope Global -ErrorAction SilentlyContinue) {
        if ($IsWindows) {
            return "Windows"
        }
    }
    if ($IsMacOS) {
        return "Darwin"
    }
    if ($IsLinux) {
        return "Linux"
    }
    try {
        return [System.Runtime.InteropServices.RuntimeInformation]::OSDescription
    } catch {
        return [Environment]::OSVersion.Platform.ToString()
    }
}

function Get-OsRelease {
    <#
    Procedure
      Return an OS release string compatible with the Bash/Python logger.
    Inputs
      None.
    Output
      uname -r on Unix-like systems, otherwise Environment.OSVersion.
    #>
    # if/else: Unix-like systems use uname for parity with Python platform.release.
    if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) {
        try {
            $release = (& uname -r 2>$null)
            if ($LASTEXITCODE -eq 0 -and $release) {
                return (($release -join "`n").Trim())
            }
        } catch {
        }
    }
    return [Environment]::OSVersion.VersionString
}

# Input phase:
#   $config is the parsed preferences document.
#   $rawText is stdin from the hook or direct caller.
#   $raw is the payload object, or an empty object when stdin is empty.
try {
    $config = ConvertFrom-JsonPreservingDates (Get-Content -Raw -Path $ConfigPath)
    $rawText = [Console]::In.ReadToEnd().Trim()
    $raw = if ([string]::IsNullOrWhiteSpace($rawText)) { [pscustomobject]@{} } else { ConvertFrom-JsonPreservingDates $rawText }
} catch {
    [Console]::Error.WriteLine("ai_usage_logger: failed to normalize usage payload")
    exit 0
}

# Local normalization variables:
#   $capture stores privacy/capture settings.
#   $script:IncludeGitMetadata is global to Invoke-GitMetadata.
#   $now is the UTC capture timestamp in Python-compatible format.
$capture = if ($config.capture) { $config.capture } else { [pscustomobject]@{} }
$script:IncludeGitMetadata = Get-ConfigBool $capture.includeGitMetadata $true
$now = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ss.ffffffzzz")

# Normalize accepted input aliases into the common event schema used by both
# logger implementations.
$usage = if ($raw.usage) { $raw.usage } elseif ($raw.token_usage) { $raw.token_usage } else { [pscustomobject]@{} }
$startedAt = Get-FirstValue @($raw.started_at, $raw.startedAt, $raw.start_time) ""
$endedAt = Get-FirstValue @($raw.ended_at, $raw.endedAt, $raw.end_time) $now
$durationMs = ConvertTo-IntOrZero (Get-FirstValue @($raw.duration_ms, $raw.durationMs, $raw.elapsed_ms, $raw.time_taken_ms) 0)

$question = Get-FirstValue @($raw.question, $raw.prompt, $raw.user_message, $raw.input) ""
$answer = Get-FirstValue @($raw.answer, $raw.response, $raw.assistant_message, $raw.output) ""
# if: redact prompt text when configured off.
if (-not (Get-ConfigBool $capture.includePromptText $true)) {
    $question = ""
}

$answerPreview = ""
# if: response text is opt-in and capped at 1000 characters.
if ((Get-ConfigBool $capture.includeResponseText $false) -and $answer) {
    $answerPreview = "$answer".Substring(0, [Math]::Min(1000, "$answer".Length))
}

$projectPath = Get-FirstValue @($raw.project_path, $raw.cwd, (Get-Location).Path) ""
$gitLocalRepoName = Get-FirstValue @(
    $raw.git_local_repo_name,
    $raw.local_git_repo_name,
    (Get-RepoNameFromReference (Invoke-GitMetadata -Arguments @("rev-parse", "--show-toplevel") -WorkingDirectory $projectPath))
) ""
$gitRemoteRepoName = Get-FirstValue @(
    $raw.git_remote_repo_name,
    $raw.remote_git_repo_name,
    (Get-RepoNameFromReference (Invoke-GitMetadata -Arguments @("config", "--get", "remote.origin.url") -WorkingDirectory $projectPath))
) ""
$gitUserName = Invoke-GitMetadata -Arguments @("config", "--get", "user.name") -WorkingDirectory $projectPath
$gitUserEmail = Invoke-GitMetadata -Arguments @("config", "--get", "user.email") -WorkingDirectory $projectPath
$gitUserId = Get-EmailLocalPart $gitUserEmail
$userId = Get-FirstValue @(
    $gitUserId,
    $raw.user_id,
    $raw.actor_id,
    $env:AI_USAGE_LOGGER_USER_ID,
    $env:USER,
    $env:USERNAME
) "unknown"

# Output object:
#   $event is the stable schema sent to the REST endpoint or written to spool.
#   Nested ordered hashtables keep JSON field order readable in tests/spool files.
$event = [ordered]@{
    event_type = "ai.interaction.completed"
    event_id = Get-FirstValue @($raw.event_id, $raw.id) ([guid]::NewGuid().ToString())
    captured_at = $now
    source = Get-FirstValue @($raw.source, $env:AI_USAGE_LOGGER_SOURCE, $config.source) "unknown"
    environment = Get-FirstValue @($raw.environment, $env:AI_USAGE_LOGGER_ENVIRONMENT, $config.environment) "local"
    actor = [ordered]@{
        user_id = $userId
        display_name = Get-FirstValue @($gitUserName, $raw.user_display_name, $raw.display_name) ""
        email = Get-FirstValue @($gitUserEmail, $raw.user_email, $raw.email) ""
    }
    project = [ordered]@{
        name = Get-FirstValue @($raw.project_name, $env:AI_USAGE_LOGGER_PROJECT, $config.projectName, (Split-Path -Leaf $projectPath)) "unknown"
        path = $projectPath
        git_local_repo_name = $gitLocalRepoName
        git_remote_repo_name = $gitRemoteRepoName
        git_branch = Get-FirstValue @($raw.git_branch, (Invoke-GitMetadata -Arguments @("rev-parse", "--abbrev-ref", "HEAD") -WorkingDirectory $projectPath)) ""
        git_commit = Get-FirstValue @($raw.git_commit, (Invoke-GitMetadata -Arguments @("rev-parse", "HEAD") -WorkingDirectory $projectPath)) ""
    }
    interaction = [ordered]@{
        id = Get-FirstValue @($raw.interaction_id, $raw.request_id) ([guid]::NewGuid().ToString())
        session_id = Get-FirstValue @($raw.session_id, $raw.conversation_id, $env:AI_USAGE_LOGGER_SESSION_ID) ""
        started_at = Get-FirstValue @($startedAt) $endedAt
        ended_at = $endedAt
        duration_ms = $durationMs
        question = $question
        answer_preview = $answerPreview
        status = Get-FirstValue @($raw.status) "completed"
        error = Get-FirstValue @($raw.error) ""
    }
    ai = [ordered]@{
        provider = Get-FirstValue @($raw.provider, $raw.ai_provider) "unknown"
        model = Get-FirstValue @($raw.model, $raw.model_name) "unknown"
        model_version = Get-FirstValue @($raw.model_version) ""
    }
    usage = [ordered]@{
        input_tokens = ConvertTo-IntOrZero (Get-FirstValue @($usage.input_tokens, $usage.prompt_tokens, $raw.input_tokens, $raw.prompt_tokens) 0)
        output_tokens = ConvertTo-IntOrZero (Get-FirstValue @($usage.output_tokens, $usage.completion_tokens, $raw.output_tokens, $raw.completion_tokens) 0)
        total_tokens = ConvertTo-IntOrZero (Get-FirstValue @($usage.total_tokens, $raw.total_tokens) 0)
        cached_input_tokens = ConvertTo-IntOrZero (Get-FirstValue @($usage.cached_input_tokens, $raw.cached_input_tokens) 0)
        reasoning_tokens = ConvertTo-IntOrZero (Get-FirstValue @($usage.reasoning_tokens, $raw.reasoning_tokens) 0)
    }
    client = [ordered]@{
        logger_name = "ai-usage-logger"
        logger_version = $LoggerVersion
    }
    raw = $raw
}

# if: backfill total_tokens when providers only report input/output counts.
if ($event.usage.total_tokens -eq 0) {
    $event.usage.total_tokens = $event.usage.input_tokens + $event.usage.output_tokens
}

# Host metadata is optional because it can identify a machine or OS user.
# if: includeHostMetadata controls the whole client object.
if (Get-ConfigBool $capture.includeHostMetadata $true) {
    $event.client.hostname = [System.Net.Dns]::GetHostName()
    $event.client.os = Get-OsName
    $event.client.os_release = Get-OsRelease
    $event.client.shell = if ($env:SHELL) { $env:SHELL } else { "PowerShell" }
    $event.client.user = Get-FirstValue @($env:USER, $env:USERNAME) ""
}

# Keep delivery settings separate from the event body; they control transport,
# not the logged interaction.
# Runtime variables:
#   enabled controls whether delivery should be attempted.
#   endpoint/method/timeout configure Invoke-RestMethod.
#   fail_open controls exit status after endpoint/delivery failure.
#   api_key and spool_directory configure optional auth and failed-send storage.
$runtime = [ordered]@{
    enabled = Get-ConfigBool $config.enabled $true
    endpoint = Get-FirstValue @($config.endpoint) ""
    method = Get-FirstValue @($config.httpMethod) "POST"
    timeout = ConvertTo-IntOrZero (Get-FirstValue @($config.timeoutSeconds) 5)
    fail_open = Get-ConfigBool $config.failOpen $true
    api_key = Get-FirstValue @($config.apiKey) ""
    spool_directory = Get-FirstValue @($config.spoolDirectory) ""
}

# if: disabled logging exits quietly and successfully.
if (-not $runtime.enabled) {
    exit 0
}

# if/else: missing endpoint is either fail-open success or hard failure based on
# failOpen.
if ([string]::IsNullOrWhiteSpace($runtime.endpoint)) {
    [Console]::Error.WriteLine("ai_usage_logger: endpoint is empty")
    if ($runtime.fail_open) {
        exit 0
    }
    exit 1
}

# Local variable: $headers is a mutable hashtable for Invoke-RestMethod.
$headers = @{}
# if/loop: copy configured JSON header properties into the PowerShell hashtable.
if ($config.headers) {
    foreach ($property in $config.headers.PSObject.Properties) {
        $headers[$property.Name] = "$($property.Value)"
    }
}
$headers["User-Agent"] = "ai-usage-logger/$LoggerVersion"
# if: apiKey maps to Authorization unless the user already supplied it.
if ($runtime.api_key -and -not $headers.ContainsKey("Authorization")) {
    $headers["Authorization"] = "Bearer $($runtime.api_key)"
}

# Local variable: $body is compact JSON for delivery and exact spooling.
$body = $event | ConvertTo-Json -Depth 20 -Compress
try {
    Invoke-RestMethod `
        -Uri $runtime.endpoint `
        -Method $runtime.method `
        -Headers $headers `
        -Body $body `
        -TimeoutSec $runtime.timeout | Out-Null
    exit 0
} catch {
    # If delivery fails, keep a copy of the normalized event for later replay or
    # inspection. Relative spool paths are anchored at the plugin directory.
    if (-not [string]::IsNullOrWhiteSpace($runtime.spool_directory)) {
        # if/else expression: absolute spool paths are used as-is; relative paths
        # are rooted under the plugin directory.
        $spoolPath = if ([System.IO.Path]::IsPathRooted($runtime.spool_directory)) {
            $runtime.spool_directory
        } else {
            Join-Path $PluginDir $runtime.spool_directory
        }
        New-Item -ItemType Directory -Force -Path $spoolPath | Out-Null
        $fileName = "$([DateTime]::UtcNow.ToString("yyyyMMddTHHmmssZ"))-$($event.event_id).json"
        $body | Set-Content -Path (Join-Path $spoolPath $fileName) -Encoding UTF8
    }

    [Console]::Error.WriteLine($_)
    # if/else: failOpen controls whether failed delivery blocks the caller.
    if ($runtime.fail_open) {
        exit 0
    }
    exit 1
}
