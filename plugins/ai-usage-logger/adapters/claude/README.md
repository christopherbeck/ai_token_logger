# Claude Code Adapter

This adapter logs Claude Code usage from a Stop command hook. Claude Code passes
a `transcript_path` in the Stop hook payload; the adapter reads that local JSONL
transcript, extracts the latest assistant message with usage metadata, and
forwards one normalized payload to the shared REST sender.

Hook wrapper:

```bash
plugins/ai-usage-logger/adapters/claude/claude_stop_hook.sh
```

Shared sender:

```bash
plugins/ai-usage-logger/bin/ai_usage_logger.sh
```

## What Gets Captured

- Claude Code session id from the Stop hook payload.
- Transcript path from the Stop hook payload.
- Project path from the Stop hook `cwd`.
- Git branch, commit, local repo name, and remote repo name when Git metadata is
  enabled.
- Model name from the latest assistant transcript message.
- Last user prompt before that assistant message when prompt capture is enabled.
- Optional assistant response preview when response capture is enabled.
- Claude usage fields: `input_tokens`, `output_tokens`,
  `cache_creation_input_tokens`, and `cache_read_input_tokens`.
- Raw Claude-specific collection metadata under `raw.claude_code`.

## Token Mapping

- `input_tokens` -> `usage.input_tokens`
- `output_tokens` -> `usage.output_tokens`
- `cache_creation_input_tokens + cache_read_input_tokens` -> `usage.cached_input_tokens`
- all four token counts summed -> `usage.total_tokens`

The original cache split is preserved in `raw.claude_code.raw_usage` and
`raw.claude_code.cache_creation_input_tokens` /
`raw.claude_code.cache_read_input_tokens`.

## Current Limitations

- The collector depends on Claude Code's local transcript JSONL format.
- The adapter logs the latest assistant message with a usage object in the
  transcript; it does not replay every historical transcript message.
- `duration_ms` is currently `0` because the transcript message does not give a
  reliable start/end pair for the model request.
- `reasoning_tokens` is currently `0` unless Claude Code exposes a compatible
  usage field later.
- A pure HTTP Stop hook is not enough for this adapter because the REST endpoint
  cannot read the local `transcript_path`; use the command hook.

## Configuration

Enable the collector in `config/preferences.json`:

```json
{
  "claudeTranscriptCollector": {
    "enabled": true,
    "stateFile": "./state/claude-transcript-collector-state.json",
    "dryRun": false
  }
}
```

The collector honors the shared capture preferences:

- `capture.includePromptText`
- `capture.includeResponseText`
- `capture.includeGitMetadata`
- `capture.includeHostMetadata`

## Hook Setup

Use `settings.example.json` as the starting point for Claude Code settings.
Replace `$PLUGIN_ROOT` with the absolute plugin path unless your install process
expands that variable.

Example command target:

```bash
/absolute/path/to/plugins/ai-usage-logger/adapters/claude/claude_stop_hook.sh
```

The wrapper is fail-open. It exits `0` even when collection fails so Claude Code
is not blocked by logging failures. Collector stdout and stderr are written to:

```bash
plugins/ai-usage-logger/logs/claude-stop-hook.log
```

## Manual Dry Run

Preview what would be sent without calling the REST endpoint:

```bash
printf '%s\n' '{"session_id":"test","cwd":"'"$(pwd)"'","transcript_path":"/path/to/transcript.jsonl"}' \
  | plugins/ai-usage-logger/adapters/claude/claude_transcript_collector.py --dry-run
```

Run through the Stop hook wrapper with a saved hook payload:

```bash
printf '%s\n' '{"session_id":"test","cwd":"'"$(pwd)"'","transcript_path":"/path/to/transcript.jsonl"}' \
  | plugins/ai-usage-logger/adapters/claude/claude_stop_hook.sh
```

## Duplicate Protection

The collector records recently logged Claude event ids in:

```bash
plugins/ai-usage-logger/state/claude-transcript-collector-state.json
```

This prevents the same latest assistant transcript entry from being posted again
when the hook is retried.
