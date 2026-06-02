#!/usr/bin/env bash
#
# Level 1 - Purpose
#   Codex Stop hook wrapper for the Bash logger path. It runs the local Codex
#   collector after a turn and emits the JSON response shape Codex expects.
#
# Level 2 - Operational Flow
#   1. Save Codex's hook payload from stdin to a temp file.
#   2. Export selected session fields for the collector and logger.
#   3. Run codex_local_collector.py once with --force, writing all collector
#      output to logs/codex-stop-hook.log.
#   4. Always print a fail-open Codex hook response on stdout.
#
# Level 3 - Implementation Notes
#   - stdout is reserved for the final Codex hook JSON object; collector output
#     must go to the log file.
#   - The hook treats malformed or missing input as an empty object so normal
#     Codex operation is not blocked by logging issues.
#   - Temporary input is removed on exit to avoid leaving hook payloads behind.
set -u

# Global paths:
#   SCRIPT_DIR is this wrapper's directory.
#   PLUGIN_DIR is the plugin root.
#   LOG_DIR receives collector stdout/stderr because hook stdout must be JSON.
#   HOOK_INPUT_FILE stores stdin temporarily for JSON parsing.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PLUGIN_DIR="$(cd "${SCRIPT_DIR}/../.." && pwd)"
LOG_DIR="${PLUGIN_DIR}/logs"
HOOK_INPUT_FILE="$(mktemp "${TMPDIR:-/tmp}/ai-usage-codex-stop.XXXXXX.json")"

# Preserve Codex's hook payload so Python can parse it without fighting shell
# quoting, then remove the temp file when the wrapper exits.
# Procedure: cleanup
# Inputs: HOOK_INPUT_FILE.
# Outputs: removes the temporary hook payload file.
cleanup() {
  rm -f "${HOOK_INPUT_FILE}"
}
trap cleanup EXIT

# Input: Codex Stop hook JSON on stdin.
# Output: byte-for-byte copy in HOOK_INPUT_FILE for the Python parser below.
cat > "${HOOK_INPUT_FILE}"
mkdir -p "${LOG_DIR}"

# if: python3 is optional for environment export parsing. If it is missing, the
# collector still runs and the hook remains fail-open.
if command -v python3 >/dev/null 2>&1; then
  # Expose the Codex session fields expected by the local collector. Invalid or
  # missing hook input is treated as an empty object so the hook remains fail-open.
  eval "$(
    python3 - "${HOOK_INPUT_FILE}" <<'PY'
import json
import shlex
import sys
from pathlib import Path

try:
    data = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8") or "{}")
except Exception:
    data = {}

exports = {
    "AI_USAGE_LOGGER_SESSION_ID": data.get("session_id", ""),
    "AI_USAGE_LOGGER_CODEX_TURN_ID": data.get("turn_id", ""),
    "AI_USAGE_LOGGER_CODEX_TRANSCRIPT_PATH": data.get("transcript_path", ""),
}

# Loop over possible environment exports. Only non-empty values are printed
# so eval does not overwrite preexisting values with blanks.
for name, value in exports.items():
    if value:
        print(f"export {name}={shlex.quote(str(value))}")
PY
  )"
fi

# Collector stdout/stderr must not leak to this wrapper's stdout. Codex Stop
# hooks accept only the JSON object printed below.
# Output: collector_status captures the process result for the final if/else.
"${SCRIPT_DIR}/codex_local_collector.py" --once --force >> "${LOG_DIR}/codex-stop-hook.log" 2>&1
collector_status=$?

# if/else: Codex always receives continue=true, but failures include a concise
# systemMessage for visibility.
if [[ "${collector_status}" -ne 0 ]]; then
  printf '{"continue":true,"suppressOutput":true,"systemMessage":"AI usage logger collector failed with exit code %d"}\n' "${collector_status}"
else
  printf '{"continue":true,"suppressOutput":true}\n'
fi

exit 0
