#!/usr/bin/env bash
#
# Level 1 - Purpose
#   Normalize one AI usage payload from stdin and deliver it to the configured
#   REST endpoint. This Bash entrypoint is the macOS/Linux sender used by hooks
#   and manual smoke tests.
#
# Level 2 - Operational Flow
#   1. Resolve config from AI_USAGE_LOGGER_CONFIG, config/preferences.json, or
#      config/preferences.example.json.
#   2. Copy stdin to a temp file and let embedded Python normalize the event,
#      runtime settings, and HTTP headers.
#   3. Send the normalized JSON with curl; if delivery fails, optionally spool
#      the event locally and honor failOpen.
#
# Level 3 - Implementation Notes
#   - Python owns JSON parsing/escaping so shell quoting does not corrupt user
#     prompts, responses, headers, or raw payload fields.
#   - Runtime settings are written separately from the event body because they
#     control transport behavior rather than describing the interaction.
#   - Relative spool paths are anchored at the plugin directory for consistent
#     behavior from hooks, tests, and direct command-line runs.
set -u

# Global paths:
#   SCRIPT_DIR is the directory containing this script.
#   PLUGIN_DIR is the plugin root, one level above bin/.
#   CONFIG_PATH is the effective preferences file. It can be overridden by
#   AI_USAGE_LOGGER_CONFIG.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PLUGIN_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
VERSION_FILE="${PLUGIN_DIR}/VERSION"
LOGGER_VERSION="$(tr -d '[:space:]' < "${VERSION_FILE}" 2>/dev/null || printf '0.0.0')"
DEFAULT_CONFIG="${PLUGIN_DIR}/config/preferences.json"
CONFIG_PATH="${AI_USAGE_LOGGER_CONFIG:-${DEFAULT_CONFIG}}"

if [[ "${1:-}" == "--version" ]]; then
  printf 'ai-usage-logger %s\n' "${LOGGER_VERSION}"
  exit 0
fi

# Prefer the user's real preferences, but fall back to the example file so local
# smoke tests can still exercise payload normalization without setup.
# Input: CONFIG_PATH, possibly set by the user.
# Output: CONFIG_PATH points to an existing JSON preferences file.
if [[ ! -f "${CONFIG_PATH}" ]]; then
  CONFIG_PATH="${PLUGIN_DIR}/config/preferences.example.json"
fi

# Keep the Bash side focused on process orchestration. Python writes normalized
# JSON and curl inputs to temp files so values do not need to be re-escaped.
# Local temp files:
#   payload_file: raw stdin from the hook or caller.
#   event_file: normalized usage event JSON ready for delivery/spooling.
#   runtime_file: delivery settings extracted from preferences.
#   headers_file: one HTTP header per line for curl.
#   response_file: stderr/stdout captured from curl on delivery failure.
payload_file="$(mktemp "${TMPDIR:-/tmp}/ai-usage-input.XXXXXX.json")"
event_file="$(mktemp "${TMPDIR:-/tmp}/ai-usage-event.XXXXXX.json")"
runtime_file="$(mktemp "${TMPDIR:-/tmp}/ai-usage-runtime.XXXXXX.json")"
headers_file="$(mktemp "${TMPDIR:-/tmp}/ai-usage-headers.XXXXXX.txt")"
response_file="$(mktemp "${TMPDIR:-/tmp}/ai-usage-response.XXXXXX.txt")"

# Procedure: cleanup
# Inputs: global temp file variables.
# Outputs: removes temporary files; no stdout.
cleanup() {
  rm -f "${payload_file}" "${event_file}" "${runtime_file}" "${headers_file}" "${response_file}"
}
trap cleanup EXIT

# stdin is the only payload input accepted by the logger.
cat > "${payload_file}"

# Guard condition: JSON normalization is implemented in Python. Without python3
# the script cannot safely parse or escape arbitrary payload content.
if ! command -v python3 >/dev/null 2>&1; then
  echo "ai_usage_logger: python3 is required for JSON normalization" >&2
  exit 1
fi

# Procedure: embedded Python normalizer
# Inputs:
#   argv[1] config_path: preferences JSON.
#   argv[2] payload_path: raw stdin JSON captured by Bash.
#   argv[3] event_path: output path for normalized event JSON.
#   argv[4] runtime_path: output path for delivery settings.
#   argv[5] headers_path: output path for curl headers.
#   argv[6] logger_version: version read from the plugin VERSION file.
# Outputs:
#   event_path, runtime_path, and headers_path are written on success.
#   Non-zero exit triggers fail-open behavior below.
if ! python3 - "${CONFIG_PATH}" "${payload_file}" "${event_file}" "${runtime_file}" "${headers_file}" "${LOGGER_VERSION}" <<'PY'
import datetime as dt
import json
import os
import platform
import socket
import subprocess
import sys
import uuid
from pathlib import Path
from urllib.parse import urlparse

config_path = Path(sys.argv[1])
payload_path = Path(sys.argv[2])
event_path = Path(sys.argv[3])
runtime_path = Path(sys.argv[4])
headers_path = Path(sys.argv[5])
logger_version = sys.argv[6]

# Local variables:
#   config: preferences document.
#   raw: caller/hook payload normalized from stdin, or {} for empty input.
with config_path.open("r", encoding="utf-8") as handle:
    config = json.load(handle)

raw_text = payload_path.read_text(encoding="utf-8").strip()
raw = json.loads(raw_text) if raw_text else {}
capture = config.get("capture", {})
now = dt.datetime.now(dt.timezone.utc)

def first(*values, default=""):
    """Return the first non-empty value.

    Inputs:
        values: candidate values in priority order.
        default: fallback when every candidate is None or empty.
    Output:
        The selected value, preserving its original type.
    """
    # Loop over aliases/default sources in priority order. Empty strings and
    # nulls are skipped so downstream fields do not get unusable values.
    for value in values:
        if value not in (None, ""):
            return value
    return default

def int_or_zero(value):
    """Convert numeric-ish input to int, returning 0 for invalid values."""
    try:
        return int(value)
    except (TypeError, ValueError):
        return 0

def run_git(args, cwd=None):
    """Return Git metadata for args, or an empty string when unavailable.

    Inputs:
        args: git subcommand arguments, for example ["rev-parse", "HEAD"].
    Output:
        stdout from git with surrounding whitespace removed, or "".
    """
    # Guard condition: privacy-sensitive Git metadata is optional and controlled
    # by preferences.
    if not capture.get("includeGitMetadata", True):
        return ""
    try:
        return subprocess.check_output(
            ["git", *args],
            cwd=cwd or os.getcwd(),
            stderr=subprocess.DEVNULL,
            text=True,
            timeout=1,
        ).strip()
    except Exception:
        return ""

def email_local_part(value):
    """Return the part before @ from an email address, or an empty string."""
    if not value:
        return ""
    return str(value).split("@", 1)[0]

def repo_name_from_reference(value):
    """Return the final repo path segment, without a trailing .git suffix."""
    if not value:
        return ""
    candidate = str(value).strip().rstrip("/\\")
    parsed = urlparse(candidate)
    if parsed.scheme and parsed.path:
        candidate = parsed.path.rstrip("/\\")
    name = candidate.replace("\\", "/").rsplit("/", 1)[-1].rsplit(":", 1)[-1]
    if name.endswith(".git"):
        name = name[:-4]
    return name

usage = raw.get("usage") or raw.get("token_usage") or {}
started_at = first(raw.get("started_at"), raw.get("startedAt"), raw.get("start_time"), default="")
ended_at = first(raw.get("ended_at"), raw.get("endedAt"), raw.get("end_time"), default=now.isoformat())
duration_ms = int_or_zero(first(raw.get("duration_ms"), raw.get("durationMs"), raw.get("elapsed_ms"), raw.get("time_taken_ms"), default=0))

# Local variables:
#   question/answer are source text aliases.
#   answer_preview is stored only when explicitly enabled.
question = first(raw.get("question"), raw.get("prompt"), raw.get("user_message"), raw.get("input"), default="")
answer = first(raw.get("answer"), raw.get("response"), raw.get("assistant_message"), raw.get("output"), default="")
# if: redact prompt text when configured off.
if not capture.get("includePromptText", True):
    question = ""
answer_preview = answer[:1000] if capture.get("includeResponseText", False) else ""

project_path = first(raw.get("project_path"), raw.get("cwd"), os.getcwd(), default="")
git_local_repo_name = first(
    raw.get("git_local_repo_name"),
    raw.get("local_git_repo_name"),
    repo_name_from_reference(run_git(["rev-parse", "--show-toplevel"], cwd=project_path)),
    default="",
)
git_remote_repo_name = first(
    raw.get("git_remote_repo_name"),
    raw.get("remote_git_repo_name"),
    repo_name_from_reference(run_git(["config", "--get", "remote.origin.url"], cwd=project_path)),
    default="",
)
git_user_name = run_git(["config", "--get", "user.name"], cwd=project_path)
git_user_email = run_git(["config", "--get", "user.email"], cwd=project_path)
git_user_id = email_local_part(git_user_email)
user_id = first(
    git_user_id,
    raw.get("user_id"),
    raw.get("actor_id"),
    os.environ.get("AI_USAGE_LOGGER_USER_ID"),
    os.environ.get("USER"),
    os.environ.get("USERNAME"),
    default="unknown",
)
# Output object: event is the stable schema sent to the REST endpoint or spool.
# Every nested object is built here so the shell layer can treat it as opaque JSON.
event = {
    "event_type": "ai.interaction.completed",
    "event_id": first(raw.get("event_id"), raw.get("id"), default=str(uuid.uuid4())),
    "captured_at": now.isoformat(),
    "source": first(raw.get("source"), os.environ.get("AI_USAGE_LOGGER_SOURCE"), config.get("source"), default="unknown"),
    "environment": first(raw.get("environment"), os.environ.get("AI_USAGE_LOGGER_ENVIRONMENT"), config.get("environment"), default="local"),
    "actor": {
        "user_id": user_id,
        "display_name": first(git_user_name, raw.get("user_display_name"), raw.get("display_name"), default=""),
        "email": first(git_user_email, raw.get("user_email"), raw.get("email"), default=""),
    },
    "project": {
        "name": first(raw.get("project_name"), os.environ.get("AI_USAGE_LOGGER_PROJECT"), config.get("projectName"), Path(project_path).name, default="unknown"),
        "path": project_path,
        "git_local_repo_name": git_local_repo_name,
        "git_remote_repo_name": git_remote_repo_name,
        "git_branch": first(raw.get("git_branch"), run_git(["rev-parse", "--abbrev-ref", "HEAD"], cwd=project_path), default=""),
        "git_commit": first(raw.get("git_commit"), run_git(["rev-parse", "HEAD"], cwd=project_path), default=""),
    },
    "interaction": {
        "id": first(raw.get("interaction_id"), raw.get("request_id"), default=str(uuid.uuid4())),
        "session_id": first(raw.get("session_id"), raw.get("conversation_id"), os.environ.get("AI_USAGE_LOGGER_SESSION_ID"), default=""),
        "started_at": started_at or ended_at,
        "ended_at": ended_at,
        "duration_ms": duration_ms,
        "question": question,
        "answer_preview": answer_preview,
        "status": first(raw.get("status"), default="completed"),
        "error": first(raw.get("error"), default=""),
    },
    "ai": {
        "provider": first(raw.get("provider"), raw.get("ai_provider"), default="unknown"),
        "model": first(raw.get("model"), raw.get("model_name"), default="unknown"),
        "model_version": first(raw.get("model_version"), default=""),
    },
    "usage": {
        "input_tokens": int_or_zero(first(usage.get("input_tokens"), usage.get("prompt_tokens"), raw.get("input_tokens"), raw.get("prompt_tokens"), default=0)),
        "output_tokens": int_or_zero(first(usage.get("output_tokens"), usage.get("completion_tokens"), raw.get("output_tokens"), raw.get("completion_tokens"), default=0)),
        "total_tokens": int_or_zero(first(usage.get("total_tokens"), raw.get("total_tokens"), default=0)),
        "cached_input_tokens": int_or_zero(first(usage.get("cached_input_tokens"), raw.get("cached_input_tokens"), default=0)),
        "reasoning_tokens": int_or_zero(first(usage.get("reasoning_tokens"), raw.get("reasoning_tokens"), default=0)),
    },
    "client": {
        "logger_name": "ai-usage-logger",
        "logger_version": logger_version,
    },
    "raw": raw,
}

# if: backfill total_tokens when providers only report input/output counts.
if event["usage"]["total_tokens"] == 0:
    event["usage"]["total_tokens"] = event["usage"]["input_tokens"] + event["usage"]["output_tokens"]

# if: host metadata is optional because it may identify a machine or OS account.
if capture.get("includeHostMetadata", True):
    event["client"].update({
        "hostname": socket.gethostname(),
        "os": platform.system(),
        "os_release": platform.release(),
        "shell": os.environ.get("SHELL", ""),
        "user": os.environ.get("USER") or os.environ.get("USERNAME", ""),
    })

# Output object: runtime controls delivery, not event content.
runtime = {
    "enabled": bool(config.get("enabled", True)),
    "endpoint": config.get("endpoint", ""),
    "method": config.get("httpMethod", "POST"),
    "timeout": int(config.get("timeoutSeconds", 5)),
    "fail_open": bool(config.get("failOpen", True)),
    "api_key": config.get("apiKey", ""),
    "spool_directory": config.get("spoolDirectory", ""),
}

headers = dict(config.get("headers", {}))
headers["User-Agent"] = f"ai-usage-logger/{logger_version}"
# if: apiKey maps to Authorization unless the user already supplied it.
if runtime["api_key"]:
    headers.setdefault("Authorization", f"Bearer {runtime['api_key']}")

# Write compact output files for the shell delivery phase.
event_path.write_text(json.dumps(event, separators=(",", ":"), ensure_ascii=False), encoding="utf-8")
runtime_path.write_text(json.dumps(runtime, separators=(",", ":")), encoding="utf-8")
headers_path.write_text("\n".join(f"{key}: {value}" for key, value in headers.items()), encoding="utf-8")
PY
then
  # Normalization failures are fail-open by design because logging should not
  # block the AI host interaction.
  echo "ai_usage_logger: failed to normalize usage payload" >&2
  exit 0
fi

# Local runtime variables are extracted from the Python-generated runtime file so
# shell delivery logic never needs to parse the original preferences document.
enabled="$(python3 -c 'import json,sys; print(str(json.load(open(sys.argv[1]))["enabled"]).lower())' "${runtime_file}")"
# if: disabled logging exits quietly and successfully.
if [[ "${enabled}" != "true" ]]; then
  exit 0
fi

# Read the small runtime contract generated by Python. These are kept outside
# the event body because they control delivery, not the logged interaction.
endpoint="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["endpoint"])' "${runtime_file}")"
method="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["method"])' "${runtime_file}")"
timeout_seconds="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["timeout"])' "${runtime_file}")"
fail_open="$(python3 -c 'import json,sys; print(str(json.load(open(sys.argv[1]))["fail_open"]).lower())' "${runtime_file}")"
spool_directory="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["spool_directory"])' "${runtime_file}")"

# if/else: missing endpoint is either fail-open success or hard failure based on
# failOpen.
if [[ -z "${endpoint}" ]]; then
  echo "ai_usage_logger: endpoint is empty" >&2
  [[ "${fail_open}" == "true" ]] && exit 0
  exit 1
fi

curl_args=(-sS -X "${method}" --max-time "${timeout_seconds}" --data-binary "@${event_file}")
# Loop over generated headers and append non-empty lines to curl_args. Keeping
# headers in a file avoids shell splitting issues with values.
while IFS= read -r header; do
  [[ -n "${header}" ]] && curl_args+=(-H "${header}")
done < "${headers_file}"

# if: successful delivery exits immediately; failure falls through to optional
# spooling and failOpen handling.
if curl "${curl_args[@]}" "${endpoint}" > "${response_file}" 2>&1; then
  exit 0
fi

# If delivery fails, keep a copy of the normalized event for later replay or
# inspection. Relative spool paths are anchored at the plugin directory.
if [[ -n "${spool_directory}" ]]; then
  # case is the Bash if/else equivalent for absolute vs relative spool paths.
  case "${spool_directory}" in
    /*) spool_path="${spool_directory}" ;;
    *) spool_path="${PLUGIN_DIR}/${spool_directory}" ;;
  esac
  mkdir -p "${spool_path}"
  cp "${event_file}" "${spool_path}/$(date -u +%Y%m%dT%H%M%SZ)-$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["event_id"])' "${event_file}").json"
fi

cat "${response_file}" >&2
# if/else: failOpen controls whether failed delivery blocks the caller.
[[ "${fail_open}" == "true" ]] && exit 0
exit 1
