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
