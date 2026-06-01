# AI Usage Logger

AI Usage Logger captures one normalized JSON event for each AI interaction and posts it to a configurable REST endpoint. The endpoint is currently mocked as `http://localhost:8080/ai-usage-logger/v1/events`, but it is intended to point at an Oracle-backed REST service when that service is ready.

## What Gets Captured

- Project name, project path, Git branch, and Git commit.
- User id, optional display name, and optional email for cross-machine/team attribution.
- User question or prompt, plus optional response preview.
- AI provider, model, and model version.
- Input, output, cached input, reasoning, and total token counts.
- Interaction id, session id, start/end timestamps, duration, status, and errors.
- Host metadata such as machine name, OS, shell, and user.
- Raw source event for later troubleshooting.

## Configuration

Both logger scripts use the same JSON preferences shape. Copy `config/preferences.example.json` to `config/preferences.json`, then update the endpoint and user/project settings for the machine where the logger runs.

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
- `userId`: stable person identifier, such as company username, employee id, or email. If blank, the scripts fall back to environment user values.
- `userDisplayName` and `userEmail`: optional attribution fields.
- `projectName`: default project name when the input event does not provide one.
- `source`: source system name, such as `codex`.
- `environment`: environment label, such as `local`, `dev`, or `prod`.
- `apiKey`: optional bearer token. If set, the scripts add an `Authorization: Bearer ...` header unless that header is already configured.
- `headers`: extra HTTP headers to send with the request.
- `failOpen`: when true, AI interactions continue even if logging fails.
- `spoolDirectory`: local fallback directory for failed posts. Relative paths are resolved under the plugin directory.
- `capture.includePromptText`: controls whether prompt text is stored.
- `capture.includeResponseText`: controls whether a response preview is stored.
- `capture.includeGitMetadata`: controls whether the scripts try to add current Git branch and commit.
- `capture.includeHostMetadata`: controls whether hostname, OS, shell, and OS user are stored.

Windows uses the same preferences, but these values are the ones most likely to need changes:

```json
{
  "endpoint": "https://oracle.example.com/ords/ai_usage_logger/v1/events",
  "userId": "your.company.id",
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

The AI host should invoke `scripts/ai_usage_logger.sh` after every interaction and pass a JSON object on stdin. Token usage is normally only available after the model response, so the post-interaction hook is the reliable capture point.

Minimum useful input:

```json
{
  "user_id": "clbeck",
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
  | plugins/ai-usage-logger/scripts/ai_usage_logger.sh
```

Run manually on Windows PowerShell:

```powershell
'{"project_name":"oci_log_transport","question":"Test event","model":"mock-model","duration_ms":250,"usage":{"input_tokens":10,"output_tokens":20}}' |
  .\plugins\ai-usage-logger\scripts\ai_usage_logger.ps1
```

## Mock Endpoint

Start the mock receiver:

```bash
plugins/ai-usage-logger/scripts/mock_endpoint.sh
```

In another shell, send a test event with the logger script. Received JSON is printed and stored under `plugins/ai-usage-logger/mock-received/` unless `AI_USAGE_LOGGER_MOCK_OUT_DIR` is set.

## Experimental Codex Local Collector

`scripts/codex_local_collector.py` is an experimental bridge for local Codex usage. It reads Codex's local SQLite thread state, detects increases in `tokens_used`, and sends a delta event through `scripts/ai_usage_logger.sh`.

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
plugins/ai-usage-logger/scripts/codex_local_collector.py --once --dry-run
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
plugins/ai-usage-logger/scripts/codex_local_collector.py --once
```

Or poll continuously during a Codex session:

```bash
plugins/ai-usage-logger/scripts/codex_local_collector.py
```

## Codex Stop Hook

This repository includes a repo-local Codex Stop hook at `.codex/hooks.json`. When Codex finishes a turn in this repo, the hook runs:

```bash
plugins/ai-usage-logger/scripts/codex_stop_hook.sh
```

The Stop hook wrapper calls:

```bash
plugins/ai-usage-logger/scripts/codex_local_collector.py --once --force
```

`--force` is used because the presence of `.codex/hooks.json` is the repo-level opt-in. The wrapper is intentionally quiet. Codex Stop hooks must emit valid JSON on stdout, so collector output is written to:

```bash
plugins/ai-usage-logger/logs/codex-stop-hook.log
```

The hook is fail-open: if logging fails, it returns `continue: true` so the Codex session is not blocked.

## Windows 11 Path

Windows integrations should call `scripts\ai_usage_logger.ps1` with the same stdin JSON contract as the Bash script. The script uses PowerShell's built-in JSON and REST tooling and the same `config\preferences.json` file shape.

PowerShell 7+ is preferred:

```powershell
Get-Content .\usage-event.json -Raw | pwsh.exe -File .\plugins\ai-usage-logger\scripts\ai_usage_logger.ps1
```

Windows PowerShell 5.1 can also run the script:

```powershell
Get-Content .\usage-event.json -Raw | powershell.exe -ExecutionPolicy Bypass -File .\plugins\ai-usage-logger\scripts\ai_usage_logger.ps1
```

If the config file is not at `plugins\ai-usage-logger\config\preferences.json`, pass `-ConfigPath` or set `AI_USAGE_LOGGER_CONFIG` before invoking the script:

```powershell
Get-Content .\usage-event.json -Raw |
  pwsh.exe -File .\plugins\ai-usage-logger\scripts\ai_usage_logger.ps1 -ConfigPath C:\Users\you\.ai-usage-logger\preferences.json
```

## Oracle Endpoint Shape

The eventual Oracle-backed REST endpoint only needs to accept the event schema in `schemas/usage-event.schema.json`. A simple ORDS handler can store the whole payload as JSON first, then project frequently queried fields into relational columns later.
