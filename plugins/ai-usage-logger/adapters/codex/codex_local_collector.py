#!/usr/bin/env python3
"""
Experimental Codex-local collector.

This reads Codex's local SQLite state, detects increases in thread-level
tokens_used, and forwards a normalized event to the configured usage logger.
Codex's local schema is internal, so keep this isolated from the stable sender.
"""

from __future__ import annotations

import argparse
import datetime as dt
import json
import os
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from typing import Any
from urllib.parse import urlparse


SCRIPT_DIR = Path(__file__).resolve().parent
PLUGIN_DIR = SCRIPT_DIR.parent.parent
BIN_DIR = PLUGIN_DIR / "bin"
DEFAULT_CONFIG = PLUGIN_DIR / "config" / "preferences.json"
FALLBACK_CONFIG = PLUGIN_DIR / "config" / "preferences.example.json"


# Resolve user, environment, and plugin-relative paths into concrete paths.
def expand_plugin_path(value: str) -> Path:
    expanded = Path(os.path.expandvars(os.path.expanduser(value)))
    if expanded.is_absolute():
        return expanded
    return PLUGIN_DIR / expanded


# Load collector preferences, using the example config when no real config exists.
def load_config(path: Path) -> dict[str, Any]:
    if not path.exists():
        path = FALLBACK_CONFIG
    with path.open("r", encoding="utf-8") as handle:
        return json.load(handle)


# Load the last observed token counters from disk.
def load_state(path: Path) -> dict[str, Any]:
    if not path.exists():
        return {"threads": {}}
    with path.open("r", encoding="utf-8") as handle:
        return json.load(handle)


# Persist token counters and collection metadata for the next run.
def save_state(path: Path, state: dict[str, Any]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp_path = path.with_suffix(path.suffix + ".tmp")
    tmp_path.write_text(json.dumps(state, indent=2, sort_keys=True), encoding="utf-8")
    # Atomic replace avoids leaving a partially written state file if the hook
    # or collector is interrupted between collection passes.
    tmp_path.replace(path)


# Convert Codex's epoch timestamps into UTC ISO-8601 strings.
def epoch_to_iso(value: int | None) -> str:
    if not value:
        return dt.datetime.now(dt.timezone.utc).isoformat()
    return dt.datetime.fromtimestamp(value, tz=dt.timezone.utc).isoformat()


# Return optional Git metadata for a project path without failing collection.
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


# Extract the repository name from a local path or a remote URL.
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


def email_local_part(value: str) -> str:
    if not value:
        return ""
    return value.split("@", 1)[0]


# Build the state map key used to track cumulative token counters.
def branch_state_key(row: sqlite3.Row) -> str:
    # Token counters are cumulative per Codex thread. Include project and branch
    # so reused thread IDs or branch changes do not collapse into one counter.
    project_path = row["cwd"] or ""
    git_branch = row["git_branch"] or ""
    return f"{row['id']}|{project_path}|{git_branch}"


# Open the Codex SQLite state database without taking a write lock.
def connect_readonly(db_path: Path) -> sqlite3.Connection:
    uri = f"{db_path.as_uri()}?mode=ro"
    connection = sqlite3.connect(uri, uri=True)
    connection.row_factory = sqlite3.Row
    return connection


# Copy the SQLite database and sidecars into a stable temporary snapshot.
def copy_sqlite_snapshot(db_path: Path, snapshot_dir: Path) -> Path:
    target = snapshot_dir / db_path.name
    shutil.copy2(db_path, target)
    # SQLite may have the newest pages in WAL sidecars, so copy them with the
    # database before opening the snapshot.
    for suffix in ("-wal", "-shm"):
        sidecar = Path(f"{db_path}{suffix}")
        if sidecar.exists():
            shutil.copy2(sidecar, snapshot_dir / sidecar.name)
    return target


# Execute a thread query and always close the connection afterwards.
def query_threads(connection: sqlite3.Connection, sql: str, params: list[Any]) -> list[sqlite3.Row]:
    try:
        return list(connection.execute(sql, params))
    finally:
        connection.close()


# Fetch recently updated Codex threads with cumulative token usage.
def fetch_threads(db_path: Path, lookback_hours: int, project_filter: str) -> list[sqlite3.Row]:
    cutoff = int(time.time()) - (lookback_hours * 3600)
    sql = """
        SELECT
            id,
            cwd,
            title,
            model_provider,
            model,
            tokens_used,
            created_at,
            updated_at,
            git_sha,
            git_branch,
            first_user_message
        FROM threads
        WHERE updated_at >= ?
          AND tokens_used > 0
    """
    params: list[Any] = [cutoff]
    if project_filter:
        sql += " AND cwd = ?"
        params.append(project_filter)
    sql += " ORDER BY updated_at ASC"

    try:
        return query_threads(connect_readonly(db_path), sql, params)
    except sqlite3.OperationalError as error:
        direct_error = error

    # Codex can hold the database in a mode that blocks direct read-only opens.
    # A short-lived snapshot gives SQLite a stable local copy to query.
    try:
        with tempfile.TemporaryDirectory(prefix="ai-usage-codex-sqlite-") as temp_dir:
            snapshot_path = copy_sqlite_snapshot(db_path, Path(temp_dir))
            connection = sqlite3.connect(str(snapshot_path))
            connection.row_factory = sqlite3.Row
            return query_threads(connection, sql, params)
    except Exception as snapshot_error:
        raise RuntimeError(
            "Unable to open Codex local state database. "
            f"Tried direct read-only open and temporary snapshot copy. "
            f"Database path: {db_path}. "
            f"Direct error: {direct_error}. "
            f"Snapshot error: {snapshot_error}."
        ) from snapshot_error


# Convert a Codex thread row and token delta into the stable logger payload shape.
def build_logger_payload(row: sqlite3.Row, token_delta: int, config: dict[str, Any]) -> dict[str, Any]:
    capture = config.get("capture", {})
    question = row["first_user_message"] or row["title"] or ""
    if not capture.get("includePromptText", True):
        question = ""
    git_user_name = run_git(row["cwd"], ["config", "--get", "user.name"])
    git_user_email = run_git(row["cwd"], ["config", "--get", "user.email"])

    return {
        "event_id": f"codex-local-{row['id']}-{row['tokens_used']}",
        "interaction_id": row["id"],
        "session_id": row["id"],
        "user_id": email_local_part(git_user_email) or os.environ.get("AI_USAGE_LOGGER_USER_ID", "") or os.environ.get("USER", ""),
        "user_display_name": git_user_name,
        "user_email": git_user_email,
        "source": "codex-local-experimental",
        "environment": config.get("environment", "local"),
        "project_name": Path(row["cwd"]).name if row["cwd"] else config.get("projectName", "unknown"),
        "project_path": row["cwd"],
        "git_local_repo_name": repo_name_from_reference(run_git(row["cwd"], ["rev-parse", "--show-toplevel"])),
        "git_remote_repo_name": repo_name_from_reference(run_git(row["cwd"], ["config", "--get", "remote.origin.url"])),
        "git_branch": row["git_branch"] or "",
        "git_commit": row["git_sha"] or "",
        "provider": row["model_provider"] or "unknown",
        "model": row["model"] or "unknown",
        "question": question,
        "started_at": epoch_to_iso(row["created_at"]),
        "ended_at": epoch_to_iso(row["updated_at"]),
        "duration_ms": max(0, int(row["updated_at"] or 0) - int(row["created_at"] or 0)) * 1000,
        "status": "completed",
        "usage": {
            "input_tokens": 0,
            "output_tokens": 0,
            "total_tokens": token_delta,
        },
        "codex_local": {
            "experimental": True,
            "thread_id": row["id"],
            "thread_title": row["title"] or "",
            "state_key_scope": "thread_project_branch",
            "tokens_used_cumulative": row["tokens_used"],
            "tokens_used_delta": token_delta,
            "token_breakdown_available": False,
        },
    }


# Send one normalized payload through the configured logger script.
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


# Run one collection pass: read Codex state, emit deltas, and update local state.
def collect_once(config: dict[str, Any], collector_config: dict[str, Any], dry_run: bool) -> int:
    db_path = expand_plugin_path(collector_config.get("codexStateDb", "~/.codex/state_5.sqlite"))
    state_path = expand_plugin_path(collector_config.get("stateFile", "./state/codex-local-collector-state.json"))
    lookback_hours = int(collector_config.get("lookbackHours", 24))
    project_filter = os.path.expanduser(os.path.expandvars(collector_config.get("projectPathFilter", "")))

    if not db_path.exists():
        print(f"Codex state database not found: {db_path}", file=sys.stderr)
        return 1

    state = load_state(state_path)
    branch_state = state.setdefault("thread_project_branch", {})
    legacy_thread_state = state.pop("threads", {})
    if legacy_thread_state:
        state["legacy_threads_migrated_at"] = dt.datetime.now(dt.timezone.utc).isoformat()
    events_sent = 0

    try:
        rows = fetch_threads(db_path, lookback_hours, project_filter)
    except RuntimeError as error:
        print(f"codex_local_collector: {error}", file=sys.stderr)
        return 1

    for row in rows:
        state_key = branch_state_key(row)
        previous = branch_state.get(state_key, {})
        previous_tokens = int(previous.get("tokens_used", 0))
        current_tokens = int(row["tokens_used"] or 0)
        token_delta = current_tokens - previous_tokens

        # Persist the latest cumulative counter even when no event is sent, so
        # the next pass only reports newly observed token usage.
        branch_state[state_key] = {
            "thread_id": row["id"],
            "tokens_used": current_tokens,
            "updated_at": row["updated_at"],
            "cwd": row["cwd"],
            "git_branch": row["git_branch"] or "",
            "title": row["title"],
        }

        if token_delta <= 0:
            continue

        payload = build_logger_payload(row, token_delta, config)
        return_code = send_payload(payload, dry_run)
        if return_code != 0:
            print(f"Logger exited with status {return_code} for thread {row['id']}", file=sys.stderr)
            return return_code
        events_sent += 1

    state["last_checked_at"] = dt.datetime.now(dt.timezone.utc).isoformat()
    if not dry_run:
        save_state(state_path, state)
    print(f"codex_local_collector: {events_sent} event(s) {'previewed' if dry_run else 'sent'}")
    return 0


# Parse CLI flags and run either one pass or a polling loop.
def main() -> int:
    parser = argparse.ArgumentParser(description="Experimental collector for local Codex thread usage.")
    parser.add_argument("--config", default=os.environ.get("AI_USAGE_LOGGER_CONFIG", str(DEFAULT_CONFIG)))
    parser.add_argument("--once", action="store_true", help="Run one collection pass and exit.")
    parser.add_argument("--dry-run", action="store_true", help="Print payloads instead of sending them.")
    parser.add_argument("--force", action="store_true", help="Run even when codexLocalCollector.enabled is false.")
    args = parser.parse_args()

    config = load_config(Path(args.config).expanduser())
    collector_config = config.get("codexLocalCollector", {})
    dry_run = args.dry_run or bool(collector_config.get("dryRun", False))

    if not collector_config.get("enabled", False) and not args.dry_run and not args.force:
        print("codex_local_collector: disabled in preferences")
        return 0

    while True:
        return_code = collect_once(config, collector_config, dry_run)
        if args.once:
            return return_code
        time.sleep(int(collector_config.get("pollSeconds", 15)))


if __name__ == "__main__":
    raise SystemExit(main())
