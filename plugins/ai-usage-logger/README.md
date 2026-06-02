# AI Usage Logger

AI Usage Logger captures one normalized JSON event for each AI interaction and posts it to a configurable REST endpoint. The endpoint is currently mocked as `http://localhost:8080/ai-usage-logger/v1/events`, but it is intended to point at an Oracle-backed REST service when that service is ready.

## What Gets Captured

- Project name, project path, local/remote Git repo names, Git branch, and Git commit.
- User id, display name, and email from Git identity for cross-machine/team attribution.
- User question or prompt, plus optional response preview.
- AI provider, model, and model version.
- Input, output, cached input, reasoning, and total token counts.
- Interaction id, session id, start/end timestamps, duration, status, and errors.
- Host metadata such as machine name, OS, shell, and user.
- Logger name and version.
- Raw source event for later troubleshooting.

## Configuration

The shared logger scripts use the same JSON preferences shape. Copy `config/preferences.example.json` to `config/preferences.json`, then update the endpoint and project settings for the machine where the logger runs.

For macOS or Linux:

```bash
cp plugins/ai-usage-logger/config/preferences.example.json plugins/ai-usage-logger/config/preferences.json
```

For Windows PowerShell:

```powershell
Copy-Item .\plugins\ai-usage-logger\config\preferences.example.json .\plugins\ai-usage-logger\config\preferences.json
```

The scripts also accept a config override. Use this when the preferences file lives outside the plugin directory or when each machine needs its own config.

```bash
export AI_USAGE_LOGGER_CONFIG=/path/to/preferences.json
```

```powershell
$env:AI_USAGE_LOGGER_CONFIG = "C:\Users\you\.ai-usage-logger\preferences.json"
```

The most important preferences are:

- `enabled`: turns logging on or off.
- `endpoint`: REST endpoint that receives usage events. Change this from the mock localhost URL to the real Oracle REST endpoint before production use.
- `httpMethod`: HTTP method for delivery, normally `POST`.
- `timeoutSeconds`: request timeout for the REST call.
- `projectName`: default project name when the input event does not provide one.
- `source`: fallback source system name. Provider adapters set this explicitly, for example `codex-local-experimental` or `claude-code`.
- `environment`: environment label, such as `local`, `dev`, or `prod`.
- `apiKey`: optional bearer token. If set, the scripts add an `Authorization: Bearer ...` header unless that header is already configured.
- `headers`: extra HTTP headers to send with the request. The logger sets `User-Agent` automatically from the `VERSION` file.
- `failOpen`: when true, AI interactions continue even if logging fails.
- `spoolDirectory`: local fallback directory for failed posts. Relative paths are resolved under the plugin directory.
- `codexLocalCollector`: Codex-specific collector settings.
- `claudeTranscriptCollector`: Claude Code-specific transcript collector settings.
- `capture.includePromptText`: controls whether prompt text is stored.
- `capture.includeResponseText`: controls whether a response preview is stored.
- `capture.includeGitMetadata`: controls whether the scripts try to add Git identity, repo names, branch, and commit.
- `capture.includeHostMetadata`: controls whether hostname, OS, shell, and OS user are stored.

Actor attribution comes from Git instead of preferences:

- `display_name`: `git config --get user.name`
- `email`: `git config --get user.email`
- `user_id`: the local-part of `user.email`, before `@`

Windows uses the same preferences, but these values are the ones most likely to need changes:

```json
{
  "endpoint": "https://oracle.example.com/ords/ai_usage_logger/v1/events",
  "projectName": "Your Project",
  "apiKey": "",
  "spoolDirectory": ".\\spool",
  "capture": {
    "includePromptText": true,
    "includeResponseText": false,
    "includeGitMetadata": true,
    "includeHostMetadata": true
  }
}
```

For an absolute Windows spool path, escape backslashes because the preferences file is JSON:

```json
{
  "spoolDirectory": "C:\\Users\\you\\AppData\\Local\\ai-usage-logger\\spool"
}
```

## Hook Contract

The AI host should invoke `bin/ai_usage_logger.sh` after every interaction and pass a JSON object on stdin. Token usage is normally only available after the model response, so the post-interaction hook is the reliable capture point.

The old `scripts/ai_usage_logger.sh` and `scripts/ai_usage_logger.ps1` paths remain as compatibility wrappers.

The normalized REST payload, plus Codex and Claude Code token differences, are documented in `docs/payload-reference.md`.

Minimum useful input:

```json
{
  "project_name": "oci_log_transport",
  "question": "How should I add logging?",
  "provider": "openai",
  "model": "gpt-5",
  "duration_ms": 4210,
  "usage": {
    "input_tokens": 1200,
    "output_tokens": 700,
    "total_tokens": 1900
  }
}
```

Run manually on macOS or Linux:

```bash
printf '%s\n' '{"project_name":"oci_log_transport","question":"Test event","model":"mock-model","duration_ms":250,"usage":{"input_tokens":10,"output_tokens":20}}' \
  | plugins/ai-usage-logger/bin/ai_usage_logger.sh
```

Print the Bash logger version:

```bash
plugins/ai-usage-logger/bin/ai_usage_logger.sh --version
```

Run manually on Windows PowerShell:

```powershell
'{"project_name":"oci_log_transport","question":"Test event","model":"mock-model","duration_ms":250,"usage":{"input_tokens":10,"output_tokens":20}}' |
  .\plugins\ai-usage-logger\bin\ai_usage_logger.ps1
```

Print the PowerShell logger version:

```powershell
.\plugins\ai-usage-logger\bin\ai_usage_logger.ps1 -Version
```

## Mock Endpoint

Start the mock receiver:

```bash
plugins/ai-usage-logger/scripts/mock_endpoint.sh
```

In another shell, send a test event with the logger script. Received JSON is printed and stored under `plugins/ai-usage-logger/mock-received/` unless `AI_USAGE_LOGGER_MOCK_OUT_DIR` is set.

## Directory Layout

- `bin/`: shared REST sender entrypoints.
- `adapters/codex/`: Codex Stop hook wrapper and local SQLite collector.
- `adapters/claude/`: Claude Code Stop hook wrapper and transcript collector.
- `config/`: preferences examples.
- `schemas/`: normalized event schema and provider hook-input schemas.
- `db/`: Oracle endpoint/table scripts.
- `scripts/`: compatibility wrappers and local utilities.

## Experimental Codex Local Collector

`adapters/codex/codex_local_collector.py` is an experimental bridge for local Codex usage. It reads Codex's local SQLite thread state, detects increases in `tokens_used`, and sends a delta event through `bin/ai_usage_logger.sh`.

This is intentionally separate from the stable logger script because Codex's local database is internal application state, not a public hook API. It may change between Codex versions.

What this collector can capture today:

- Codex thread id and title.
- Project path from the Codex thread `cwd`.
- Provider, model, Git branch, and Git commit when present.
- Cumulative thread token count and token delta since the last collector run.
- Branch-specific token deltas keyed by Codex thread id, project path, and Git branch.
- First user message or title when `capture.includePromptText` is enabled.

Current limitations:

- It is thread-level, not a guaranteed per-question/per-answer event.
- It does not have input/output token breakdowns, only `tokens_used` deltas.
- Branch attribution uses the Git branch recorded in Codex's local thread state.
- It relies on `~/.codex/state_5.sqlite`, which is an internal local Codex file.
- It should be treated as a prototype until Codex exposes an official post-interaction hook or event stream.

Preview what would be sent without calling the REST endpoint:

```bash
plugins/ai-usage-logger/adapters/codex/codex_local_collector.py --once --dry-run
```

If you see `unable to open database file`, make sure the command is running as the same OS user that runs Codex and that `~/.codex/state_5.sqlite` exists. The collector first tries a read-only SQLite connection, then falls back to a temporary snapshot copy of the database and its `-wal`/`-shm` sidecar files.

To enable real sends, copy `preferences.example.json` to `preferences.json`, set:

```json
{
  "codexLocalCollector": {
    "enabled": true
  }
}
```

Then run one pass:

```bash
plugins/ai-usage-logger/adapters/codex/codex_local_collector.py --once
```

Or poll continuously during a Codex session:

```bash
plugins/ai-usage-logger/adapters/codex/codex_local_collector.py
```

## Codex Stop Hook

This repository includes a repo-local Codex Stop hook at `.codex/hooks.json`. When Codex finishes a turn in this repo, the hook runs:

```bash
plugins/ai-usage-logger/adapters/codex/codex_stop_hook.sh
```

The Bash call flow is:

```text
Codex Stop event
  -> .codex/hooks.json
  -> adapters/codex/codex_stop_hook.sh
  -> adapters/codex/codex_local_collector.py
  -> bin/ai_usage_logger.sh
  -> configured HTTP endpoint or local spool
```

If the Stop hook is configured for the PowerShell adapter instead, the flow is:

```text
Codex Stop event
  -> PowerShell hook config
  -> adapters/codex/codex_stop_hook.ps1
  -> adapters/codex/codex_local_collector.py
  -> bin/ai_usage_logger.ps1
  -> configured HTTP endpoint or local spool
```

The PowerShell hook wrapper sets `AI_USAGE_LOGGER_SCRIPT` to
`bin/ai_usage_logger.ps1` before running the shared Codex local collector, so the
collector sends through the PowerShell logger instead of the Bash logger.

The Stop hook wrapper calls:

```bash
plugins/ai-usage-logger/adapters/codex/codex_local_collector.py --once --force
```

`--force` is used because the presence of `.codex/hooks.json` is the repo-level opt-in. The wrapper is intentionally quiet. Codex Stop hooks must emit valid JSON on stdout, so collector output is written to:

```bash
plugins/ai-usage-logger/logs/codex-stop-hook.log
```

The hook is fail-open: if logging fails, it returns `continue: true` so the Codex session is not blocked.

More file-by-file detail for the Codex Bash path is documented in `adapters/codex/README.md`.

## Claude Code Stop Hook

Claude Code exposes a Stop hook with a `transcript_path`. The Claude adapter uses a command hook, reads that local JSONL transcript, extracts the latest assistant message usage block, and sends one normalized event through `bin/ai_usage_logger.sh`.

This is intentionally implemented as a command hook instead of a pure HTTP hook because token usage enrichment requires reading the local transcript file. A remote REST endpoint cannot read the local `transcript_path`.

What this collector can capture today:

- Claude Code session id and transcript path.
- Project path from the Stop hook `cwd`.
- Git branch, commit, local repo name, and remote repo name when Git metadata is enabled.
- Model name from the assistant transcript message.
- `input_tokens`, `output_tokens`, `cache_creation_input_tokens`, and `cache_read_input_tokens`.
- Last user prompt text when `capture.includePromptText` is enabled.
- Optional assistant response preview when `capture.includeResponseText` is enabled.
- Original Claude usage metadata under `raw.claude_code`.

Current limitations:

- It depends on Claude Code's local transcript JSONL format.
- It logs the latest assistant message with a usage object in the transcript.
- `duration_ms` is currently `0` because the transcript message does not provide a reliable request start/end pair.
- `reasoning_tokens` is currently `0` unless Claude Code exposes a compatible usage field later.
- Duplicate protection is based on generated Claude event ids stored in `state/claude-transcript-collector-state.json`.

To enable the collector in preferences:

```json
{
  "claudeTranscriptCollector": {
    "enabled": true,
    "stateFile": "./state/claude-transcript-collector-state.json",
    "dryRun": false
  }
}
```

Install the Claude hook by adapting `adapters/claude/settings.example.json` into your Claude Code settings. Replace `$PLUGIN_ROOT` with the absolute plugin path unless your install process expands it.

Example command target:

```bash
/absolute/path/to/plugins/ai-usage-logger/adapters/claude/claude_stop_hook.sh
```

Preview a Claude transcript without calling the REST endpoint:

```bash
printf '%s\n' '{"session_id":"test","cwd":"'"$(pwd)"'","transcript_path":"/path/to/transcript.jsonl"}' \
  | plugins/ai-usage-logger/adapters/claude/claude_transcript_collector.py --dry-run
```

Then run through the Stop hook wrapper:

```bash
printf '%s\n' '{"session_id":"test","cwd":"'"$(pwd)"'","transcript_path":"/path/to/transcript.jsonl"}' \
  | plugins/ai-usage-logger/adapters/claude/claude_stop_hook.sh
```

The hook is fail-open: if logging fails, it exits successfully so the Claude Code session is not blocked. Collector output is written to:

```bash
plugins/ai-usage-logger/logs/claude-stop-hook.log
```

More Claude-specific details are documented in `adapters/claude/README.md`.

## Windows 11 Path

Windows integrations should call `bin\ai_usage_logger.ps1` with the same stdin JSON contract as the Bash script. The script uses PowerShell's built-in JSON and REST tooling and the same `config\preferences.json` file shape.

PowerShell 7+ is preferred:

```powershell
Get-Content .\usage-event.json -Raw | pwsh.exe -File .\plugins\ai-usage-logger\bin\ai_usage_logger.ps1
```

Windows PowerShell 5.1 can also run the script:

```powershell
Get-Content .\usage-event.json -Raw | powershell.exe -ExecutionPolicy Bypass -File .\plugins\ai-usage-logger\bin\ai_usage_logger.ps1
```

If the config file is not at `plugins\ai-usage-logger\config\preferences.json`, pass `-ConfigPath` or set `AI_USAGE_LOGGER_CONFIG` before invoking the script:

```powershell
Get-Content .\usage-event.json -Raw |
  pwsh.exe -File .\plugins\ai-usage-logger\bin\ai_usage_logger.ps1 -ConfigPath C:\Users\you\.ai-usage-logger\preferences.json
```

## Oracle Endpoint Shape

The eventual Oracle-backed REST endpoint only needs to accept the event schema in `schemas/usage-event.schema.json`. A simple ORDS handler can store the whole payload as JSON first, then project frequently queried fields into relational columns later.
