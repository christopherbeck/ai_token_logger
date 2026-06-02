# Codex Adapter

This adapter logs Codex usage from a Stop hook by running the local collector:

```bash
plugins/ai-usage-logger/adapters/codex/codex_stop_hook.sh
```

The collector reads Codex's local SQLite state database, detects increases in
thread-level `tokens_used`, and forwards a normalized payload to:

```bash
plugins/ai-usage-logger/bin/ai_usage_logger.sh
```

The current Codex path is experimental because it depends on internal local
state. It reports token deltas but does not provide input/output/cache token
breakdowns.

## Bash Workflow

The macOS/Linux Codex adapter path is:

```text
Codex Stop event
  -> .codex/hooks.json
  -> adapters/codex/codex_stop_hook.sh
  -> adapters/codex/codex_local_collector.py
  -> bin/ai_usage_logger.sh
  -> configured HTTP endpoint or local spool
```

File responsibilities:

- `.codex/hooks.json`: repo-local Codex Stop hook configuration. When a Codex
  turn ends, it runs `plugins/ai-usage-logger/adapters/codex/codex_stop_hook.sh`.
- `hooks.json` and `hooks.example.json`: plugin/template hook configurations
  that point to the same adapter script, using `$PLUGIN_ROOT` for installs that
  expand the plugin root.
- `adapters/codex/codex_stop_hook.sh`: Bash Stop hook wrapper. It reads the
  Codex hook JSON from stdin, exports selected session fields, runs the local
  collector with `--once --force`, writes collector output to
  `logs/codex-stop-hook.log`, and returns the JSON response Codex expects. It is
  fail-open and returns `continue: true` even when logging fails.
- `adapters/codex/codex_local_collector.py`: Codex-specific collector. It reads
  Codex's local SQLite state database, compares cumulative `tokens_used` values
  against `state/codex-local-collector-state.json`, builds one payload for each
  positive token delta, and forwards that payload to the shared logger.
- `bin/ai_usage_logger.sh`: shared Bash sender. It normalizes the collector
  payload, loads preferences, posts the event to the configured REST endpoint
  with `curl`, and optionally writes failed sends to the configured spool
  directory. Actor attribution is resolved from Git identity: `user.name`,
  `user.email`, and the email local-part for `user_id`.
- `config/preferences.json` or `config/preferences.example.json`: runtime
  settings for the collector and sender, including the endpoint, fail-open
  behavior, spool directory, Codex database path, collector state path, and
  capture/privacy options.
- `scripts/codex_stop_hook.sh`, `scripts/ai_usage_logger.sh`, and
  `scripts/codex_local_collector.py`: compatibility wrappers that delegate to
  the canonical adapter or `bin/` paths.

## PowerShell Workflow

If the Codex Stop hook is configured to run the PowerShell adapter instead, the
path is:

```text
Codex Stop event
  -> PowerShell hook config
  -> adapters/codex/codex_stop_hook.ps1
  -> adapters/codex/codex_local_collector.py
  -> bin/ai_usage_logger.ps1
  -> configured HTTP endpoint or local spool
```

The PowerShell hook config is the same Stop hook shape as the Bash config, but
the command target is:

```powershell
pwsh -NoLogo -NoProfile -ExecutionPolicy Bypass -File "$PLUGIN_ROOT/adapters/codex/codex_stop_hook.ps1"
```

File responsibilities that differ from the Bash path:

- `hooks.json.ps1`: plugin/template hook configuration for invoking the Codex
  PowerShell Stop hook.
- `adapters/codex/codex_stop_hook.ps1`: PowerShell Stop hook wrapper. It reads
  the Codex hook JSON from stdin, exports selected session fields, sets
  `AI_USAGE_LOGGER_SCRIPT` to `bin/ai_usage_logger.ps1`, resolves `python3` or
  `python`, runs the same local collector with `--once --force`, writes
  collector output to `logs/codex-stop-hook.log`, and returns the JSON response
  Codex expects. It is also fail-open.
- `adapters/codex/codex_local_collector.py`: shared by both Codex paths. When
  `AI_USAGE_LOGGER_SCRIPT` is set by the PowerShell wrapper, the collector sends
  each payload through the PowerShell sender.
- `bin/ai_usage_logger.ps1`: shared PowerShell sender. It normalizes the
  collector payload, loads preferences, posts the event with
  `Invoke-RestMethod`, and optionally writes failed sends to the configured
  spool directory. Actor attribution uses the same Git identity rules as the
  Bash sender.
- `scripts/codex_stop_hook.ps1` and `scripts/ai_usage_logger.ps1`:
  compatibility wrappers that delegate to the canonical adapter or `bin/`
  paths.
