#!/bin/bash
# Dispatch a Codex task and prepare per-task state for the completion callback.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
RESULT_ROOT="${CODEX_HOOKS_RESULT_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/codex-hooks}"
RUNNER="${CODEX_HOOKS_RUNNER:-$SCRIPT_DIR/codex_run.py}"
NOTIFIER="${CODEX_HOOKS_NOTIFIER:-$SCRIPT_DIR/../hooks/notify-agi.sh}"
TASKS_DIR="$RESULT_ROOT/tasks"
LATEST_TASK_FILE="$RESULT_ROOT/latest-task"
LATEST_PROGRESS_JSON="$RESULT_ROOT/latest-progress.json"
LATEST_PROGRESS_MD="$RESULT_ROOT/latest-progress.md"

PROMPT=""
TASK_NAME=""
TASK_ID=""
NOTIFY_CHANNEL="${OPENCLAW_NOTIFY_CHANNEL:-}"
NOTIFY_TARGET="${OPENCLAW_NOTIFY_TARGET:-}"
NOTIFY_REPLY_TO="${OPENCLAW_NOTIFY_REPLY_TO:-}"
NOTIFY_THREAD_ID="${OPENCLAW_NOTIFY_THREAD_ID:-}"
CALLBACK_SESSION=""
WORKDIR="$(pwd)"
MODEL=""
SANDBOX=""
ASK_FOR_APPROVAL=""
PROFILE=""
CODEX_BIN=""
SEARCH=0
EPHEMERAL=0
SKIP_GIT_REPO_CHECK=0
DANGEROUS=0
ADD_DIRS=()
EXTRA_ARGS=()

usage() {
    cat <<'EOF'
Usage:
  dispatch-codex.sh [options] -p "task prompt" [-- extra codex exec args]

Options:
  -p, --prompt TEXT          Task prompt (required)
  -n, --name NAME            Task name (default: task-<timestamp>)
  -i, --id ID                Stable task id (default: generated)
      --notify-channel C     Notification channel, e.g. telegram or feishu
      --notify-target T      Notification target/chat id
      --reply-to ID          Reply-to message id for the completion message
      --thread-id ID         Thread id when the target channel supports it
  -s, --session KEY          Upstream callback session key
  -w, --workdir DIR          Working directory for Codex
      --model MODEL          Override Codex model for this task
      --sandbox MODE         Codex sandbox mode
      --ask-for-approval M   Codex approval policy
      --profile NAME         Codex profile name
      --add-dir DIR          Additional writable directory (repeatable)
      --search               Enable web search
      --ephemeral            Run without persisting Codex session files
      --skip-git-repo-check  Allow running outside a git repo
      --dangerous            Alias of --dangerously-bypass-approvals-and-sandbox
      --codex-bin PATH       Codex binary path
  -h, --help                 Show this help
EOF
}

slugify() {
    printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | sed -E 's/[^a-z0-9._-]+/-/g; s/^-+//; s/-+$//; s/-+/-/g'
}

timestamp_utc() {
    date -u +"%Y-%m-%dT%H:%M:%SZ"
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        -p|--prompt) PROMPT="$2"; shift 2 ;;
        -n|--name) TASK_NAME="$2"; shift 2 ;;
        -i|--id) TASK_ID="$2"; shift 2 ;;
        --notify-channel) NOTIFY_CHANNEL="$2"; shift 2 ;;
        --notify-target) NOTIFY_TARGET="$2"; shift 2 ;;
        --reply-to) NOTIFY_REPLY_TO="$2"; shift 2 ;;
        --thread-id) NOTIFY_THREAD_ID="$2"; shift 2 ;;
        -s|--session) CALLBACK_SESSION="$2"; shift 2 ;;
        -w|--workdir) WORKDIR="$2"; shift 2 ;;
        --model) MODEL="$2"; shift 2 ;;
        --sandbox) SANDBOX="$2"; shift 2 ;;
        --ask-for-approval) ASK_FOR_APPROVAL="$2"; shift 2 ;;
        --profile) PROFILE="$2"; shift 2 ;;
        --add-dir) ADD_DIRS+=("$2"); shift 2 ;;
        --search) SEARCH=1; shift ;;
        --ephemeral) EPHEMERAL=1; shift ;;
        --skip-git-repo-check) SKIP_GIT_REPO_CHECK=1; shift ;;
        --dangerous|--dangerously-bypass-approvals-and-sandbox) DANGEROUS=1; shift ;;
        --codex-bin) CODEX_BIN="$2"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        --) shift; EXTRA_ARGS+=("$@"); break ;;
        *) echo "Unknown option: $1" >&2; usage >&2; exit 1 ;;
    esac
done

if [[ -z "$PROMPT" ]]; then
    echo "Error: --prompt is required" >&2
    usage >&2
    exit 1
fi

if [[ -z "$TASK_NAME" ]]; then
    TASK_NAME="task-$(date +%Y%m%d-%H%M%S)"
fi

if [[ -z "$TASK_ID" ]]; then
    TASK_ID="$(slugify "$TASK_NAME")-$(date +%Y%m%d-%H%M%S)-$$"
fi

# Ensure workdir exists before creating task
if [[ ! -d "$WORKDIR" ]]; then
    echo "Creating workdir: $WORKDIR"
    mkdir -p "$WORKDIR"
fi

# Ensure all add-dirs exist
if (( ${#ADD_DIRS[@]} > 0 )); then
    for add_dir in "${ADD_DIRS[@]}"; do
        if [[ ! -d "$add_dir" ]]; then
            echo "Creating add-dir: $add_dir"
            mkdir -p "$add_dir"
        fi
    done
fi

TASK_DIR="$TASKS_DIR/$TASK_ID"
META_FILE="$TASK_DIR/meta.json"
OUTPUT_FILE="$TASK_DIR/output.txt"
EVENTS_FILE="$TASK_DIR/events.jsonl"
RESULT_FILE="$TASK_DIR/result.json"
WAKE_FILE="$TASK_DIR/pending-wake.json"
STATE_FILE="$TASK_DIR/state.json"
LAST_MESSAGE_FILE="$TASK_DIR/last-message.txt"
THREAD_FILE="$TASK_DIR/thread-id.txt"
PROGRESS_JSON_FILE="$TASK_DIR/progress.json"
PROGRESS_MD_FILE="$TASK_DIR/progress.md"

mkdir -p "$TASK_DIR"
printf '%s\n' "$TASK_ID" > "$LATEST_TASK_FILE"

export CODEX_HOOKS_RESULT_DIR="$RESULT_ROOT"
export CODEX_HOOKS_TASK_ID="$TASK_ID"
export CODEX_HOOKS_TASK_DIR="$TASK_DIR"
export CODEX_HOOKS_TASK_META="$META_FILE"
export CODEX_HOOKS_TASK_OUTPUT="$OUTPUT_FILE"
export CODEX_HOOKS_TASK_EVENTS="$EVENTS_FILE"
export CODEX_HOOKS_TASK_RESULT="$RESULT_FILE"
export CODEX_HOOKS_TASK_WAKE="$WAKE_FILE"
export CODEX_HOOKS_TASK_STATE="$STATE_FILE"
export CODEX_HOOKS_TASK_LAST_MESSAGE="$LAST_MESSAGE_FILE"
export CODEX_HOOKS_TASK_THREAD="$THREAD_FILE"
export CODEX_HOOKS_TASK_PROGRESS_JSON="$PROGRESS_JSON_FILE"
export CODEX_HOOKS_TASK_PROGRESS_MD="$PROGRESS_MD_FILE"
export CODEX_HOOKS_NOTIFY_CHANNEL="$NOTIFY_CHANNEL"
export CODEX_HOOKS_NOTIFY_TARGET="$NOTIFY_TARGET"
export CODEX_HOOKS_NOTIFY_REPLY_TO="$NOTIFY_REPLY_TO"
export CODEX_HOOKS_NOTIFY_THREAD_ID="$NOTIFY_THREAD_ID"
export CODEX_HOOKS_CALLBACK_SESSION="$CALLBACK_SESSION"
export CODEX_HOOKS_TASK_NAME="$TASK_NAME"

jq -n \
    --arg task_id "$TASK_ID" \
    --arg task_name "$TASK_NAME" \
    --arg prompt "$PROMPT" \
    --arg workdir "$WORKDIR" \
    --arg notify_channel "$NOTIFY_CHANNEL" \
    --arg notify_target "$NOTIFY_TARGET" \
    --arg notify_reply_to "$NOTIFY_REPLY_TO" \
    --arg notify_thread_id "$NOTIFY_THREAD_ID" \
    --arg callback_session "$CALLBACK_SESSION" \
    --arg model "$MODEL" \
    --arg sandbox "$SANDBOX" \
    --arg ask_for_approval "$ASK_FOR_APPROVAL" \
    --arg profile "$PROFILE" \
    --arg started_at "$(timestamp_utc)" \
    --argjson search "$SEARCH" \
    --argjson ephemeral "$EPHEMERAL" \
    --argjson skip_git_repo_check "$SKIP_GIT_REPO_CHECK" \
    '{
      task_id: $task_id,
      task_name: $task_name,
      prompt: $prompt,
      workdir: $workdir,
      notify_channel: $notify_channel,
      notify_target: $notify_target,
      notify_reply_to: $notify_reply_to,
      notify_thread_id: $notify_thread_id,
      callback_session: $callback_session,
      model: $model,
      sandbox: $sandbox,
      ask_for_approval: $ask_for_approval,
      profile: $profile,
      search: ($search == 1),
      ephemeral: ($ephemeral == 1),
      skip_git_repo_check: ($skip_git_repo_check == 1),
      started_at: $started_at,
      status: "running"
    }' > "$META_FILE"

jq -n \
    --arg task_id "$TASK_ID" \
    --arg status "running" \
    --arg updated_at "$(timestamp_utc)" \
    '{task_id: $task_id, status: $status, updated_at: $updated_at}' > "$STATE_FILE"

: > "$OUTPUT_FILE"
: > "$EVENTS_FILE"
: > "$LAST_MESSAGE_FILE"
: > "$THREAD_FILE"
: > "$PROGRESS_MD_FILE"

cat > "$PROGRESS_JSON_FILE" <<EOF
{
  "task_id": "$TASK_ID",
  "task_name": "$TASK_NAME",
  "status": "running",
  "current": "",
  "summary": "Waiting for Codex progress update.",
  "todos": [],
  "last_message": "",
  "last_command": "",
  "last_command_state": "",
  "updated_at": "$(timestamp_utc)"
}
EOF

cp "$PROGRESS_JSON_FILE" "$LATEST_PROGRESS_JSON"
cp "$PROGRESS_MD_FILE" "$LATEST_PROGRESS_MD"

PROGRESS_PROTOCOL=$(cat <<'EOF'

Progress protocol:
- Before you run your first command, output a fenced block tagged `codex-progress`.
- Always include a TODO list with at least one item, even for very small tasks.
- Update the same block again whenever the TODO list changes, a step completes, or the current step changes.
- Keep it concise and factual so an external watcher can read it.

Use exactly this format:
```codex-progress
summary: <one short sentence>
current: <the step you are actively working on>
todo:
- [>] <current step>
- [ ] <pending step>
- [x] <completed step>
```

Rules:
- Use `[>]` for the in-progress item, `[ ]` for pending, `[x]` for completed.
- The TODO list must always be present.
- If the plan changes, rewrite the whole block with the new list.
EOF
)

PROMPT_WITH_PROGRESS="${PROMPT}${PROGRESS_PROTOCOL}"

CMD=(python3 "$RUNNER" --color never --output-last-message "$LAST_MESSAGE_FILE" --events-file "$EVENTS_FILE" --state-file "$STATE_FILE" --thread-file "$THREAD_FILE" --progress-json "$PROGRESS_JSON_FILE" --progress-md "$PROGRESS_MD_FILE" --latest-progress-json "$LATEST_PROGRESS_JSON" --latest-progress-md "$LATEST_PROGRESS_MD" -p "$PROMPT_WITH_PROGRESS" --cwd "$WORKDIR")

if [[ -n "$MODEL" ]]; then
    CMD+=(--model "$MODEL")
fi
if [[ -n "$SANDBOX" ]]; then
    CMD+=(--sandbox "$SANDBOX")
fi
if [[ -n "$ASK_FOR_APPROVAL" ]]; then
    CMD+=(--ask-for-approval "$ASK_FOR_APPROVAL")
fi
if [[ -n "$PROFILE" ]]; then
    CMD+=(--profile "$PROFILE")
fi
if [[ -n "$CODEX_BIN" ]]; then
    CMD+=(--codex-bin "$CODEX_BIN")
fi
if [[ "$SEARCH" -eq 1 ]]; then
    CMD+=(--search)
fi
if [[ "$EPHEMERAL" -eq 1 ]]; then
    CMD+=(--ephemeral)
fi
if [[ "$SKIP_GIT_REPO_CHECK" -eq 1 ]]; then
    CMD+=(--skip-git-repo-check)
fi
if [[ "$DANGEROUS" -eq 1 ]]; then
    CMD+=(--dangerously-bypass-approvals-and-sandbox)
fi
if (( ${#ADD_DIRS[@]} > 0 )); then
    for add_dir in "${ADD_DIRS[@]}"; do
        CMD+=(--add-dir "$add_dir")
    done
fi
if [[ ${#EXTRA_ARGS[@]} -gt 0 ]]; then
    CMD+=(-- "${EXTRA_ARGS[@]}")
fi

echo "Task ID: $TASK_ID"
echo "Task dir: $TASK_DIR"
echo "Workdir: $WORKDIR"
echo "Runner: $RUNNER"
if [[ -n "$NOTIFY_CHANNEL" && -n "$NOTIFY_TARGET" ]]; then
    echo "Notify: ${NOTIFY_CHANNEL}:${NOTIFY_TARGET}"
fi
echo "Starting Codex..."

set +e
"${CMD[@]}" 2>&1 | tee "$OUTPUT_FILE"
EXIT_CODE=${PIPESTATUS[0]}
set -e

STATUS="done"
if [[ "$EXIT_CODE" -ne 0 ]]; then
    STATUS="failed"
fi

jq --arg status "$STATUS" --arg completed_at "$(timestamp_utc)" --argjson exit_code "$EXIT_CODE" \
    '. + {status: $status, completed_at: $completed_at, exit_code: $exit_code}' \
    "$STATE_FILE" > "${STATE_FILE}.tmp"
mv "${STATE_FILE}.tmp" "$STATE_FILE"

jq --arg status "$STATUS" --arg completed_at "$(timestamp_utc)" \
    '. + {status: $status, completed_at: $completed_at}' \
    "$META_FILE" > "${META_FILE}.tmp"
mv "${META_FILE}.tmp" "$META_FILE"

if [[ -x "$NOTIFIER" ]]; then
    CODEX_HOOKS_TASK_STATUS="$STATUS" CODEX_HOOKS_TASK_EXIT_CODE="$EXIT_CODE" "$NOTIFIER" || true
fi

exit "$EXIT_CODE"
