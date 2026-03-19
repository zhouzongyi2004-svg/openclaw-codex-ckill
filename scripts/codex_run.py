#!/usr/bin/env python3
"""Run Codex exec and persist structured task artifacts."""

from __future__ import annotations

import argparse
import datetime as dt
import json
import os
import re
import shutil
import subprocess
import sys
from pathlib import Path

DEFAULT_CODEX = os.environ.get("CODEX_BIN") or shutil.which("codex") or "codex"
PROGRESS_BLOCK_RE = re.compile(r"```codex-progress\s*\n(.*?)```", re.DOTALL)
TODO_LINE_RE = re.compile(r"^-\s*\[( |x|>)\]\s*(.+?)\s*$")


def utc_now() -> str:
    return dt.datetime.now(dt.timezone.utc).replace(microsecond=0).isoformat().replace("+00:00", "Z")


def build_cmd(args: argparse.Namespace) -> list[str]:
    if args.model:
        cmd = [args.codex_bin, "-m", args.model]
    else:
        cmd = [args.codex_bin]
    if args.sandbox:
        cmd += ["-s", args.sandbox]
    if args.ask_for_approval:
        cmd += ["-a", args.ask_for_approval]
    if args.profile:
        cmd += ["-p", args.profile]
    if args.search:
        cmd.append("--search")
    if args.dangerously_bypass_approvals_and_sandbox:
        cmd.append("--dangerously-bypass-approvals-and-sandbox")
    cmd += ["exec", "--json"]
    if args.skip_git_repo_check:
        cmd.append("--skip-git-repo-check")
    if args.output_last_message:
        cmd += ["-o", args.output_last_message]
    if args.cwd:
        cmd += ["-C", args.cwd]
    for add_dir in args.add_dir:
        cmd += ["--add-dir", add_dir]
    if args.color:
        cmd += ["--color", args.color]
    if args.ephemeral:
        cmd.append("--ephemeral")
    if args.extra:
        cmd += args.extra
    if args.prompt is not None:
        cmd.append(args.prompt)

    return cmd


def resolve_binary(name: str) -> str | None:
    if os.path.sep in name:
        return name if Path(name).exists() else None
    return shutil.which(name)


def parse_progress_block(text: str) -> dict[str, object] | None:
    match = PROGRESS_BLOCK_RE.search(text)
    if not match:
        return None

    lines = [line.rstrip() for line in match.group(1).splitlines()]
    summary = ""
    current = ""
    todos: list[dict[str, str]] = []
    in_todo = False

    for raw_line in lines:
        line = raw_line.strip()
        if not line:
            continue
        lower = line.lower()
        if lower.startswith("summary:"):
            summary = line.split(":", 1)[1].strip()
            in_todo = False
            continue
        if lower.startswith("current:"):
            current = line.split(":", 1)[1].strip()
            in_todo = False
            continue
        if lower == "todo:":
            in_todo = True
            continue
        if not in_todo:
            continue
        todo_match = TODO_LINE_RE.match(line)
        if not todo_match:
            continue
        marker, content = todo_match.groups()
        status = {
            " ": "pending",
            ">": "in_progress",
            "x": "completed",
        }[marker]
        todos.append({"text": content, "status": status})

    if not todos:
        return None

    return {
        "summary": summary,
        "current": current or next((todo["text"] for todo in todos if todo["status"] == "in_progress"), ""),
        "todos": todos,
    }


def render_progress_md(payload: dict[str, object]) -> str:
    todo_lines = []
    for todo in payload.get("todos", []):
        if not isinstance(todo, dict):
            continue
        status = todo.get("status")
        checkbox = {"completed": "[x]", "in_progress": "[>]"}.get(status, "[ ]")
        text = str(todo.get("text", "")).strip()
        if text:
            todo_lines.append(f"- {checkbox} {text}")
    if not todo_lines:
        todo_lines.append("- [ ] Waiting for first progress update")

    lines = [
        f"# {payload.get('task_name', 'Codex Task')} Progress",
        "",
        f"- Task ID: `{payload.get('task_id', '')}`",
        f"- Status: `{payload.get('status', '')}`",
        f"- Current: {payload.get('current', '') or 'n/a'}",
        f"- Summary: {payload.get('summary', '') or 'n/a'}",
        f"- Last command: {payload.get('last_command', '') or 'n/a'}",
        f"- Last command state: {payload.get('last_command_state', '') or 'n/a'}",
        f"- Updated at: `{payload.get('updated_at', '')}`",
        "",
        "## TODO",
        *todo_lines,
    ]
    last_message = str(payload.get("last_message", "")).strip()
    if last_message:
        lines += ["", "## Latest Agent Message", "", last_message]
    return "\n".join(lines) + "\n"


def write_text(path: Path | None, content: str) -> None:
    if not path:
        return
    path.write_text(content, encoding="utf-8")


def write_progress(
    payload: dict[str, object],
    progress_json_path: Path | None,
    progress_md_path: Path | None,
    latest_progress_json_path: Path | None,
    latest_progress_md_path: Path | None,
) -> None:
    progress_json = json.dumps(payload, ensure_ascii=False, indent=2) + "\n"
    progress_md = render_progress_md(payload)
    for path in [progress_json_path, latest_progress_json_path]:
        write_text(path, progress_json)
    for path in [progress_md_path, latest_progress_md_path]:
        write_text(path, progress_md)


def finalize_todos(payload: dict[str, object]) -> None:
    todos = payload.get("todos")
    if not isinstance(todos, list):
        return
    changed = False
    for todo in todos:
        if not isinstance(todo, dict):
            continue
        if todo.get("status") == "in_progress":
            todo["status"] = "completed"
            changed = True
    if changed and not payload.get("current"):
        payload["current"] = "Completed"


def main() -> int:
    ap = argparse.ArgumentParser(description="Run Codex exec and capture JSONL events.")
    ap.add_argument("-p", "--prompt", help="Prompt text.")
    ap.add_argument("--model")
    ap.add_argument("--sandbox", choices=["read-only", "workspace-write", "danger-full-access"])
    ap.add_argument("--ask-for-approval", choices=["untrusted", "on-failure", "on-request", "never"])
    ap.add_argument("--profile")
    ap.add_argument("--cwd")
    ap.add_argument("--add-dir", action="append", default=[])
    ap.add_argument("--color", choices=["always", "never", "auto"], default="never")
    ap.add_argument("--search", action="store_true")
    ap.add_argument("--ephemeral", action="store_true")
    ap.add_argument("--skip-git-repo-check", action="store_true")
    ap.add_argument("--dangerously-bypass-approvals-and-sandbox", action="store_true")
    ap.add_argument("--codex-bin", default=DEFAULT_CODEX)
    ap.add_argument("--output-last-message")
    ap.add_argument("--events-file")
    ap.add_argument("--state-file")
    ap.add_argument("--thread-file")
    ap.add_argument("--progress-json")
    ap.add_argument("--progress-md")
    ap.add_argument("--latest-progress-json")
    ap.add_argument("--latest-progress-md")
    ap.add_argument("extra", nargs=argparse.REMAINDER, help="Extra args after --")
    args = ap.parse_args()

    extra = args.extra
    if extra and extra[0] == "--":
        extra = extra[1:]
    args.extra = extra

    codex_path = resolve_binary(args.codex_bin)
    if not codex_path:
        print(f"codex binary not found: {args.codex_bin}", file=sys.stderr)
        print("Tip: set CODEX_BIN or pass --codex-bin", file=sys.stderr)
        return 2
    args.codex_bin = codex_path

    events_path = Path(args.events_file) if args.events_file else None
    state_path = Path(args.state_file) if args.state_file else None
    thread_path = Path(args.thread_file) if args.thread_file else None
    output_last_message = args.output_last_message
    progress_json_path = Path(args.progress_json) if args.progress_json else None
    progress_md_path = Path(args.progress_md) if args.progress_md else None
    latest_progress_json_path = Path(args.latest_progress_json) if args.latest_progress_json else None
    latest_progress_md_path = Path(args.latest_progress_md) if args.latest_progress_md else None

    for path in [
        events_path,
        state_path,
        thread_path,
        Path(output_last_message) if output_last_message else None,
        progress_json_path,
        progress_md_path,
        latest_progress_json_path,
        latest_progress_md_path,
    ]:
        if path:
            path.parent.mkdir(parents=True, exist_ok=True)

    cmd = build_cmd(args)
    proc = subprocess.Popen(
        cmd,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        bufsize=1,
    )

    thread_id = ""
    last_agent_message = ""
    progress_payload: dict[str, object] = {
        "task_id": os.environ.get("CODEX_HOOKS_TASK_ID", ""),
        "task_name": os.environ.get("CODEX_HOOKS_TASK_NAME", ""),
        "status": "running",
        "current": "",
        "summary": "Waiting for Codex progress update.",
        "todos": [],
        "last_message": "",
        "last_command": "",
        "last_command_state": "",
        "updated_at": utc_now(),
    }
    write_progress(
        progress_payload,
        progress_json_path,
        progress_md_path,
        latest_progress_json_path,
        latest_progress_md_path,
    )

    with (events_path.open("w", encoding="utf-8") if events_path else open(os.devnull, "w", encoding="utf-8")) as events_fp:
        assert proc.stdout is not None
        for raw_line in proc.stdout:
            sys.stdout.write(raw_line)
            sys.stdout.flush()
            events_fp.write(raw_line)
            events_fp.flush()

            line = raw_line.strip()
            if not line.startswith("{"):
                continue
            try:
                event = json.loads(line)
            except json.JSONDecodeError:
                continue

            if event.get("type") == "thread.started":
                thread_id = event.get("thread_id", "") or thread_id
            elif event.get("type") == "item.completed":
                item = event.get("item") or {}
                if item.get("type") == "agent_message":
                    last_agent_message = item.get("text", "") or last_agent_message
                    progress_payload["last_message"] = last_agent_message
                    progress = parse_progress_block(last_agent_message)
                    if progress:
                        progress_payload["summary"] = progress["summary"] or progress_payload.get("summary", "")
                        progress_payload["current"] = progress["current"] or progress_payload.get("current", "")
                        progress_payload["todos"] = progress["todos"]
                    progress_payload["updated_at"] = utc_now()
                    write_progress(
                        progress_payload,
                        progress_json_path,
                        progress_md_path,
                        latest_progress_json_path,
                        latest_progress_md_path,
                    )
                elif item.get("type") == "command_execution":
                    progress_payload["last_command"] = item.get("command", "") or progress_payload.get("last_command", "")
                    progress_payload["last_command_state"] = item.get("status", "") or progress_payload.get("last_command_state", "")
                    progress_payload["updated_at"] = utc_now()
                    write_progress(
                        progress_payload,
                        progress_json_path,
                        progress_md_path,
                        latest_progress_json_path,
                        latest_progress_md_path,
                    )
            elif event.get("type") == "item.started":
                item = event.get("item") or {}
                if item.get("type") == "command_execution":
                    progress_payload["last_command"] = item.get("command", "") or progress_payload.get("last_command", "")
                    progress_payload["last_command_state"] = item.get("status", "") or progress_payload.get("last_command_state", "")
                    progress_payload["updated_at"] = utc_now()
                    write_progress(
                        progress_payload,
                        progress_json_path,
                        progress_md_path,
                        latest_progress_json_path,
                        latest_progress_md_path,
                    )

    exit_code = proc.wait()

    if thread_path:
        thread_path.write_text(thread_id, encoding="utf-8")

    if output_last_message and last_agent_message and not Path(output_last_message).read_text(encoding="utf-8", errors="ignore").strip():
        Path(output_last_message).write_text(last_agent_message, encoding="utf-8")

    if state_path:
        previous_state: dict[str, object] = {}
        if state_path.exists():
            try:
                previous_state = json.loads(state_path.read_text(encoding="utf-8"))
            except json.JSONDecodeError:
                previous_state = {}
        payload = {
            **previous_state,
            "status": "done" if exit_code == 0 else "failed",
            "exit_code": exit_code,
            "thread_id": thread_id,
            "last_message_file": output_last_message or "",
        }
        state_path.write_text(json.dumps(payload, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")

    progress_payload["status"] = "done" if exit_code == 0 else "failed"
    finalize_todos(progress_payload)
    progress_payload["updated_at"] = utc_now()
    write_progress(
        progress_payload,
        progress_json_path,
        progress_md_path,
        latest_progress_json_path,
        latest_progress_md_path,
    )

    return exit_code


if __name__ == "__main__":
    raise SystemExit(main())
