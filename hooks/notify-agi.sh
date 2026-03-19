#!/bin/bash

set -euo pipefail

DEFAULT_CONFIG_FILE="${XDG_CONFIG_HOME:-$HOME/.config}/codex-hooks/config.env"

load_config() {
    local config_file="${CODEX_HOOKS_CONFIG:-$DEFAULT_CONFIG_FILE}"
    if [ -f "$config_file" ]; then
        # shellcheck disable=SC1090
        source "$config_file"
    fi
}

resolve_openclaw_bin() {
    if [ -n "${OPENCLAW_BIN:-}" ]; then
        printf '%s\n' "$OPENCLAW_BIN"
        return 0
    fi
    command -v openclaw 2>/dev/null || true
}

write_json_atomically() {
    local target="$1"
    local tmp="${target}.tmp"
    cat > "$tmp"
    mv "$tmp" "$target"
}

load_config

RESULT_DIR="${CODEX_HOOKS_RESULT_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/codex-hooks}"
TASK_DIR="${CODEX_HOOKS_TASK_DIR:-${RESULT_DIR}/tasks/unbound}"
TASK_ID="${CODEX_HOOKS_TASK_ID:-unknown}"
META_FILE="${CODEX_HOOKS_TASK_META:-${TASK_DIR}/meta.json}"
TASK_OUTPUT="${CODEX_HOOKS_TASK_OUTPUT:-${TASK_DIR}/output.txt}"
LAST_MESSAGE_FILE="${CODEX_HOOKS_TASK_LAST_MESSAGE:-${TASK_DIR}/last-message.txt}"
THREAD_FILE="${CODEX_HOOKS_TASK_THREAD:-${TASK_DIR}/thread-id.txt}"
LATEST_FILE="${RESULT_DIR}/latest.json"
WAKE_FILE="${RESULT_DIR}/pending-wake.json"
LOG_FILE="${RESULT_DIR}/hook.log"
OUTPUT_BYTES="${CODEX_HOOK_OUTPUT_BYTES:-4000}"
OPENCLAW_BIN="$(resolve_openclaw_bin)"

mkdir -p "$RESULT_DIR" "$TASK_DIR"

log() {
    echo "[$(date -Iseconds)] $*" >> "$LOG_FILE"
}

TASK_NAME="${CODEX_HOOKS_TASK_NAME:-unknown}"
NOTIFY_CHANNEL="${CODEX_HOOKS_NOTIFY_CHANNEL:-}"
NOTIFY_TARGET="${CODEX_HOOKS_NOTIFY_TARGET:-}"
NOTIFY_REPLY_TO="${CODEX_HOOKS_NOTIFY_REPLY_TO:-}"
NOTIFY_THREAD_ID="${CODEX_HOOKS_NOTIFY_THREAD_ID:-}"
CALLBACK_SESSION="${CODEX_HOOKS_CALLBACK_SESSION:-}"
STATUS="${CODEX_HOOKS_TASK_STATUS:-done}"
EXIT_CODE="${CODEX_HOOKS_TASK_EXIT_CODE:-0}"
WORKDIR=""
PROMPT=""
MODEL=""

if [ -f "$META_FILE" ]; then
    TASK_ID="$(jq -r '.task_id // "'"$TASK_ID"'"' "$META_FILE" 2>/dev/null || echo "$TASK_ID")"
    TASK_NAME="$(jq -r '.task_name // "'"$TASK_NAME"'"' "$META_FILE" 2>/dev/null || echo "$TASK_NAME")"
    WORKDIR="$(jq -r '.workdir // ""' "$META_FILE" 2>/dev/null || echo "")"
    PROMPT="$(jq -r '.prompt // ""' "$META_FILE" 2>/dev/null || echo "")"
    MODEL="$(jq -r '.model // ""' "$META_FILE" 2>/dev/null || echo "")"
    NOTIFY_CHANNEL="${NOTIFY_CHANNEL:-$(jq -r '.notify_channel // ""' "$META_FILE" 2>/dev/null || echo "")}"
    NOTIFY_TARGET="${NOTIFY_TARGET:-$(jq -r '.notify_target // ""' "$META_FILE" 2>/dev/null || echo "")}"
    NOTIFY_REPLY_TO="${NOTIFY_REPLY_TO:-$(jq -r '.notify_reply_to // ""' "$META_FILE" 2>/dev/null || echo "")}"
    NOTIFY_THREAD_ID="${NOTIFY_THREAD_ID:-$(jq -r '.notify_thread_id // ""' "$META_FILE" 2>/dev/null || echo "")}"
    CALLBACK_SESSION="${CALLBACK_SESSION:-$(jq -r '.callback_session // ""' "$META_FILE" 2>/dev/null || echo "")}"
fi

THREAD_ID=""
if [ -f "$THREAD_FILE" ]; then
    THREAD_ID="$(cat "$THREAD_FILE" 2>/dev/null || true)"
fi

OUTPUT=""
if [ -f "$LAST_MESSAGE_FILE" ] && [ -s "$LAST_MESSAGE_FILE" ]; then
    OUTPUT="$(tail -c "$OUTPUT_BYTES" "$LAST_MESSAGE_FILE")"
elif [ -f "$TASK_OUTPUT" ] && [ -s "$TASK_OUTPUT" ]; then
    OUTPUT="$(tail -c "$OUTPUT_BYTES" "$TASK_OUTPUT")"
elif [ -n "$WORKDIR" ] && [ -d "$WORKDIR" ]; then
    OUTPUT="Working dir: ${WORKDIR}"
fi

log "notify task_id=${TASK_ID} status=${STATUS} thread=${THREAD_ID}"

RESULT_JSON="$(jq -n \
    --arg task_id "$TASK_ID" \
    --arg task_name "$TASK_NAME" \
    --arg timestamp "$(date -Iseconds)" \
    --arg status "$STATUS" \
    --argjson exit_code "$EXIT_CODE" \
    --arg thread_id "$THREAD_ID" \
    --arg workdir "$WORKDIR" \
    --arg model "$MODEL" \
    --arg prompt "$PROMPT" \
    --arg output "$OUTPUT" \
    --arg notify_channel "$NOTIFY_CHANNEL" \
    --arg notify_target "$NOTIFY_TARGET" \
    --arg notify_reply_to "$NOTIFY_REPLY_TO" \
    --arg notify_thread_id "$NOTIFY_THREAD_ID" \
    --arg callback_session "$CALLBACK_SESSION" \
    '{
      task_id: $task_id,
      task_name: $task_name,
      timestamp: $timestamp,
      status: $status,
      exit_code: $exit_code,
      thread_id: $thread_id,
      workdir: $workdir,
      model: $model,
      prompt: $prompt,
      output: $output,
      notify_channel: $notify_channel,
      notify_target: $notify_target,
      notify_reply_to: $notify_reply_to,
      notify_thread_id: $notify_thread_id,
      callback_session: $callback_session
    }')"

printf '%s\n' "$RESULT_JSON" | write_json_atomically "${TASK_DIR}/result.json"
printf '%s\n' "$RESULT_JSON" | write_json_atomically "$LATEST_FILE"

WAKE_JSON="$(jq -n \
    --arg task_id "$TASK_ID" \
    --arg task_name "$TASK_NAME" \
    --arg status "$STATUS" \
    --arg notify_channel "$NOTIFY_CHANNEL" \
    --arg notify_target "$NOTIFY_TARGET" \
    --arg callback_session "$CALLBACK_SESSION" \
    --arg timestamp "$(date -Iseconds)" \
    --arg summary "$(printf '%s' "$OUTPUT" | head -c 500 | tr '\n' ' ')" \
    '{
      task_id: $task_id,
      task_name: $task_name,
      status: $status,
      notify_channel: $notify_channel,
      notify_target: $notify_target,
      callback_session: $callback_session,
      timestamp: $timestamp,
      summary: $summary,
      processed: false
    }')"

printf '%s\n' "$WAKE_JSON" | write_json_atomically "${TASK_DIR}/pending-wake.json"
printf '%s\n' "$WAKE_JSON" | write_json_atomically "$WAKE_FILE"

if [ -n "$NOTIFY_CHANNEL" ] && [ -n "$NOTIFY_TARGET" ] && [ -n "$OPENCLAW_BIN" ] && [ -x "$OPENCLAW_BIN" ]; then
    SUMMARY="$(printf '%s' "$OUTPUT" | tail -c 1000 | tr '\n' ' ')"
    MSG="Codex 任务${STATUS}
任务: ${TASK_NAME}

${SUMMARY:0:800}"

    CMD=(
        "$OPENCLAW_BIN" message send
        --channel "$NOTIFY_CHANNEL"
        --target "$NOTIFY_TARGET"
        --message "$MSG"
    )
    if [ -n "$NOTIFY_REPLY_TO" ]; then
        CMD+=(--reply-to "$NOTIFY_REPLY_TO")
    fi
    if [ -n "$NOTIFY_THREAD_ID" ]; then
        CMD+=(--thread-id "$NOTIFY_THREAD_ID")
    fi

    "${CMD[@]}" >> "$LOG_FILE" 2>&1 || log "completion notification failed channel=${NOTIFY_CHANNEL} target=${NOTIFY_TARGET}"
fi

exit 0
