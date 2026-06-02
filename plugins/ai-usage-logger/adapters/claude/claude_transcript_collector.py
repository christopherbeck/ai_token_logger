#!/usr/bin/env python3
"""
Claude Code Stop-hook collector.

Level 1 - Purpose
    Read a Claude Code transcript referenced by a Stop hook, extract the latest
    assistant usage block, and forward one normalized event through the shared
    AI usage logger.

Level 2 - Operational Flow
    1. Load preferences from AI_USAGE_LOGGER_CONFIG, config/preferences.json, or
       config/preferences.example.json.
    2. Read Claude Code Stop-hook JSON from --hook-input or stdin.
    3. Resolve transcript_path and parse the local JSONL transcript.
    4. Find the latest assistant message with a usage object and the preceding
       user message text.
    5. Build the stable logger payload and send it through bin/ai_usage_logger.
    6. Store the event id in the Claude collector state file to avoid reposting
       the same transcript entry on hook retries.

Level 3 - Implementation Notes
    - Claude cache creation/read counts are combined into the normalized
      cached_input_tokens field, while the original split is preserved under
      raw.claude_code.
    - The collector is fail-open when called by claude_stop_hook.sh; direct CLI
      runs return non-zero for missing transcripts or malformed usage data.
    - The shared logger performs final normalization, privacy filtering, host
      metadata capture, HTTP delivery, and spooling.
"""

from __future__ import annotations

import argparse
import datetime as dt
import json
import os
import subprocess
import sys
from pathlib import Path
from typing import Any
from urllib.parse import urlparse


SCRIPT_DIR = Path(__file__).resolve().parent
PLUGIN_DIR = SCRIPT_DIR.parent.parent
BIN_DIR = PLUGIN_DIR / "bin"
DEFAULT_CONFIG = PLUGIN_DIR / "config" / "preferences.json"
FALLBACK_CONFIG = PLUGIN_DIR / "config" / "preferences.example.json"


def expand_plugin_path(value: str) -> Path:
    expanded = Path(os.path.expandvars(os.path.expanduser(value)))
    if expanded.is_absolute():
        return expanded
    return PLUGIN_DIR / expanded


def load_config(path: Path) -> dict[str, Any]:
    if not path.exists():
        path = FALLBACK_CONFIG
    with path.open("r", encoding="utf-8") as handle:
        return json.load(handle)


def load_state(path: Path) -> dict[str, Any]:
    if not path.exists():
        return {"logged_event_ids": []}
    with path.open("r", encoding="utf-8") as handle:
        return json.load(handle)


def save_state(path: Path, state: dict[str, Any]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp_path = path.with_suffix(path.suffix + ".tmp")
    tmp_path.write_text(json.dumps(state, indent=2, sort_keys=True), encoding="utf-8")
    tmp_path.replace(path)


def now_iso() -> str:
    return dt.datetime.now(dt.timezone.utc).isoformat()


def first(*values: Any, default: Any = "") -> Any:
    for value in values:
        if value not in (None, ""):
            return value
    return default


def int_or_zero(value: Any) -> int:
    try:
        return int(value)
    except (TypeError, ValueError):
        return 0


def read_json_file(path: Path) -> dict[str, Any]:
    try:
        text = path.read_text(encoding="utf-8").strip()
        return json.loads(text) if text else {}
    except Exception:
        return {}


def parse_jsonl(path: Path) -> list[dict[str, Any]]:
    entries: list[dict[str, Any]] = []
    with path.open("r", encoding="utf-8") as handle:
        for line in handle:
            line = line.strip()
            if not line:
                continue
            try:
                value = json.loads(line)
            except json.JSONDecodeError:
                continue
            if isinstance(value, dict):
                entries.append(value)
    return entries


def message_from_entry(entry: dict[str, Any]) -> dict[str, Any]:
    message = entry.get("message")
    if isinstance(message, dict):
        return message
    return entry


def role_from_entry(entry: dict[str, Any]) -> str:
    message = message_from_entry(entry)
    return str(first(message.get("role"), entry.get("role"), entry.get("type"), default=""))


def usage_from_entry(entry: dict[str, Any]) -> dict[str, Any]:
    message = message_from_entry(entry)
    usage = first(message.get("usage"), entry.get("usage"), default={})
    return usage if isinstance(usage, dict) else {}


def text_from_content(content: Any) -> str:
    if isinstance(content, str):
        return content
    if not isinstance(content, list):
        return ""

    parts: list[str] = []
    for item in content:
        if isinstance(item, str):
            parts.append(item)
        elif isinstance(item, dict):
            text = first(item.get("text"), item.get("content"), default="")
            if isinstance(text, str):
                parts.append(text)
    return "\n".join(part for part in parts if part)


def text_from_entry(entry: dict[str, Any]) -> str:
    message = message_from_entry(entry)
    return text_from_content(first(message.get("content"), entry.get("content"), default=""))


def timestamp_from_entry(entry: dict[str, Any]) -> str:
    return str(first(entry.get("timestamp"), entry.get("created_at"), entry.get("updated_at"), default=now_iso()))


def run_git(cwd: str | None, args: list[str]) -> str:
    if not cwd:
        return ""
    try:
        return subprocess.check_output(
            ["git", *args],
            cwd=cwd,
            stderr=subprocess.DEVNULL,
            text=True,
            timeout=1,
        ).strip()
    except Exception:
        return ""


def repo_name_from_reference(value: str) -> str:
    if not value:
        return ""
    candidate = value.strip().rstrip("/\\")
    parsed = urlparse(candidate)
    if parsed.scheme and parsed.path:
        candidate = parsed.path.rstrip("/\\")
    name = candidate.replace("\\", "/").rsplit("/", 1)[-1].rsplit(":", 1)[-1]
    if name.endswith(".git"):
        name = name[:-4]
    return name


def find_latest_assistant(entries: list[dict[str, Any]]) -> tuple[int, dict[str, Any]] | None:
    for index in range(len(entries) - 1, -1, -1):
        entry = entries[index]
        if role_from_entry(entry) == "assistant" and usage_from_entry(entry):
            return index, entry
    return None


def find_previous_user_text(entries: list[dict[str, Any]], before_index: int) -> str:
    for index in range(before_index - 1, -1, -1):
        entry = entries[index]
        if role_from_entry(entry) == "user":
            return text_from_entry(entry)
    return ""


def build_event_id(hook_input: dict[str, Any], assistant_index: int, assistant_entry: dict[str, Any]) -> str:
    session_id = first(hook_input.get("session_id"), assistant_entry.get("session_id"), assistant_entry.get("sessionId"), default="")
    entry_id = first(
        assistant_entry.get("uuid"),
        assistant_entry.get("id"),
        assistant_entry.get("requestId"),
        assistant_entry.get("request_id"),
        default=str(assistant_index),
    )
    return f"claude-code-{session_id or 'session'}-{entry_id}"


def build_logger_payload(
    hook_input: dict[str, Any],
    transcript_path: Path,
    assistant_index: int,
    assistant_entry: dict[str, Any],
    user_text: str,
    config: dict[str, Any],
) -> dict[str, Any]:
    message = message_from_entry(assistant_entry)
    usage = usage_from_entry(assistant_entry)
    cache_creation = int_or_zero(usage.get("cache_creation_input_tokens"))
    cache_read = int_or_zero(usage.get("cache_read_input_tokens"))
    input_tokens = int_or_zero(usage.get("input_tokens"))
    output_tokens = int_or_zero(usage.get("output_tokens"))
    total_tokens = input_tokens + output_tokens + cache_creation + cache_read
    cwd = str(first(hook_input.get("cwd"), assistant_entry.get("cwd"), default=""))
    ended_at = timestamp_from_entry(assistant_entry)

    capture = config.get("capture", {})
    if not capture.get("includePromptText", True):
        user_text = ""

    return {
        "event_id": build_event_id(hook_input, assistant_index, assistant_entry),
        "interaction_id": first(assistant_entry.get("requestId"), assistant_entry.get("request_id"), assistant_entry.get("uuid"), default=""),
        "session_id": first(hook_input.get("session_id"), assistant_entry.get("session_id"), assistant_entry.get("sessionId"), default=""),
        "user_id": first(config.get("userId"), os.environ.get("AI_USAGE_LOGGER_USER_ID"), os.environ.get("USER"), default=""),
        "user_display_name": config.get("userDisplayName", ""),
        "user_email": config.get("userEmail", ""),
        "source": "claude-code",
        "environment": config.get("environment", "local"),
        "project_name": Path(cwd).name if cwd else config.get("projectName", "unknown"),
        "project_path": cwd,
        "git_local_repo_name": repo_name_from_reference(run_git(cwd, ["rev-parse", "--show-toplevel"])),
        "git_remote_repo_name": repo_name_from_reference(run_git(cwd, ["config", "--get", "remote.origin.url"])),
        "git_branch": run_git(cwd, ["rev-parse", "--abbrev-ref", "HEAD"]),
        "git_commit": run_git(cwd, ["rev-parse", "HEAD"]),
        "provider": "anthropic",
        "model": first(message.get("model"), assistant_entry.get("model"), default="unknown"),
        "question": user_text,
        "answer": text_from_entry(assistant_entry),
        "started_at": ended_at,
        "ended_at": ended_at,
        "duration_ms": 0,
        "status": "completed",
        "usage": {
            "input_tokens": input_tokens,
            "output_tokens": output_tokens,
            "cached_input_tokens": cache_creation + cache_read,
            "total_tokens": total_tokens,
        },
        "claude_code": {
            "transcript_path": str(transcript_path),
            "assistant_index": assistant_index,
            "cache_creation_input_tokens": cache_creation,
            "cache_read_input_tokens": cache_read,
            "raw_usage": usage,
            "stop_hook_active": hook_input.get("stop_hook_active"),
        },
    }


def send_payload(payload: dict[str, Any], dry_run: bool) -> int:
    body = json.dumps(payload, separators=(",", ":"), ensure_ascii=False)
    if dry_run:
        print(json.dumps(payload, indent=2, ensure_ascii=False))
        return 0

    logger_script = Path(os.environ.get("AI_USAGE_LOGGER_SCRIPT", str(BIN_DIR / "ai_usage_logger.sh")))
    if not logger_script.is_absolute():
        logger_script = BIN_DIR / logger_script

    if logger_script.suffix.lower() == ".ps1":
        command = [
            os.environ.get("AI_USAGE_LOGGER_PWSH", "pwsh"),
            "-NoLogo",
            "-NoProfile",
            "-ExecutionPolicy",
            "Bypass",
            "-File",
            str(logger_script),
        ]
    else:
        command = [str(logger_script)]

    result = subprocess.run(
        command,
        input=body,
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        check=False,
    )
    if result.stdout:
        print(result.stdout, end="")
    if result.stderr:
        print(result.stderr, end="", file=sys.stderr)
    return result.returncode


def collect_once(config: dict[str, Any], collector_config: dict[str, Any], hook_input: dict[str, Any], dry_run: bool) -> int:
    transcript = first(
        hook_input.get("transcript_path"),
        os.environ.get("CLAUDE_CODE_TRANSCRIPT_PATH"),
        os.environ.get("AI_USAGE_LOGGER_CLAUDE_TRANSCRIPT_PATH"),
        default="",
    )
    if not transcript:
        print("claude_transcript_collector: transcript_path missing", file=sys.stderr)
        return 1

    transcript_path = Path(os.path.expandvars(os.path.expanduser(str(transcript))))
    if not transcript_path.exists():
        print(f"claude_transcript_collector: transcript not found: {transcript_path}", file=sys.stderr)
        return 1

    entries = parse_jsonl(transcript_path)
    latest = find_latest_assistant(entries)
    if latest is None:
        print(f"claude_transcript_collector: no assistant usage found in {transcript_path}", file=sys.stderr)
        return 1

    assistant_index, assistant_entry = latest
    payload = build_logger_payload(
        hook_input,
        transcript_path,
        assistant_index,
        assistant_entry,
        find_previous_user_text(entries, assistant_index),
        config,
    )

    state_path = expand_plugin_path(collector_config.get("stateFile", "./state/claude-transcript-collector-state.json"))
    state = load_state(state_path)
    logged_event_ids = list(state.get("logged_event_ids", []))
    if payload["event_id"] in logged_event_ids:
        print(f"claude_transcript_collector: event already logged: {payload['event_id']}")
        return 0

    return_code = send_payload(payload, dry_run)
    if return_code != 0:
        print(f"Logger exited with status {return_code} for Claude event {payload['event_id']}", file=sys.stderr)
        return return_code

    if not dry_run:
        logged_event_ids.append(payload["event_id"])
        state["logged_event_ids"] = logged_event_ids[-1000:]
        state["last_checked_at"] = now_iso()
        save_state(state_path, state)

    print(f"claude_transcript_collector: event {'previewed' if dry_run else 'sent'}: {payload['event_id']}")
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description="Collector for Claude Code Stop-hook usage.")
    parser.add_argument("--config", default=os.environ.get("AI_USAGE_LOGGER_CONFIG", str(DEFAULT_CONFIG)))
    parser.add_argument("--hook-input", default="", help="Path to saved Claude Stop-hook JSON. Defaults to stdin.")
    parser.add_argument("--dry-run", action="store_true", help="Print payload instead of sending it.")
    parser.add_argument("--force", action="store_true", help="Run even when claudeTranscriptCollector.enabled is false.")
    args = parser.parse_args()

    config = load_config(Path(args.config).expanduser())
    collector_config = config.get("claudeTranscriptCollector", {})
    dry_run = args.dry_run or bool(collector_config.get("dryRun", False))

    if not collector_config.get("enabled", False) and not dry_run and not args.force:
        print("claude_transcript_collector: disabled in preferences")
        return 0

    hook_input = read_json_file(Path(args.hook_input)) if args.hook_input else {}
    if not args.hook_input:
        try:
            raw_stdin = sys.stdin.read().strip()
            hook_input = json.loads(raw_stdin) if raw_stdin else {}
        except Exception:
            hook_input = {}

    return collect_once(config, collector_config, hook_input, dry_run)


if __name__ == "__main__":
    raise SystemExit(main())
