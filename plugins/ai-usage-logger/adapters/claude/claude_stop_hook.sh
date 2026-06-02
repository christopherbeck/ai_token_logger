#!/usr/bin/env bash
#
# Level 1 - Purpose
#   Claude Code Stop hook wrapper for the Bash logger path. It saves Claude's
#   Stop hook payload, runs the transcript collector, and keeps Claude Code
#   unblocked if logging fails.
#
# Level 2 - Operational Flow
#   1. Save Claude Code's hook payload from stdin to a temp file.
#   2. Ensure the plugin log directory exists.
#   3. Run claude_transcript_collector.py with the saved hook input and --force,
#      writing all collector output to logs/claude-stop-hook.log.
#   4. Exit 0 so Claude Code continues even if logging fails.
#
# Level 3 - Implementation Notes
#   - stdout is intentionally quiet because Claude Code command hooks do not
#     require a Codex-style JSON response.
#   - The transcript collector needs python3 because it parses JSONL transcript
#     entries and builds the normalized logger payload.
#   - Temporary input is removed on exit to avoid leaving hook payloads behind.
set -u

# Global paths:
#   SCRIPT_DIR is this wrapper's directory.
#   PLUGIN_DIR is the plugin root.
#   LOG_DIR receives collector stdout/stderr.
#   HOOK_INPUT_FILE stores stdin temporarily for JSON parsing.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PLUGIN_DIR="$(cd "${SCRIPT_DIR}/../.." && pwd)"
LOG_DIR="${PLUGIN_DIR}/logs"
HOOK_INPUT_FILE="$(mktemp "${TMPDIR:-/tmp}/ai-usage-claude-stop.XXXXXX.json")"

# Procedure: cleanup
# Inputs: HOOK_INPUT_FILE.
# Outputs: removes the temporary hook payload file.
cleanup() {
  rm -f "${HOOK_INPUT_FILE}"
}
trap cleanup EXIT

# Input: Claude Code Stop hook JSON on stdin.
# Output: byte-for-byte copy in HOOK_INPUT_FILE for the collector.
cat > "${HOOK_INPUT_FILE}"
mkdir -p "${LOG_DIR}"

# Guard condition: no Python means the collector cannot run, but the hook still
# returns success so logging cannot block Claude Code.
if ! command -v python3 >/dev/null 2>&1; then
  printf 'python3 not found on PATH\n' >> "${LOG_DIR}/claude-stop-hook.log"
  exit 0
fi

# Collector output must not leak to stdout. Keep it in the adapter log file for
# troubleshooting while preserving fail-open hook behavior.
"${SCRIPT_DIR}/claude_transcript_collector.py" --hook-input "${HOOK_INPUT_FILE}" --force >> "${LOG_DIR}/claude-stop-hook.log" 2>&1
exit 0
