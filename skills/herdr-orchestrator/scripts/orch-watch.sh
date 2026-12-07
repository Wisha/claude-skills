#!/usr/bin/env bash
set -euo pipefail

# Wait for workers without trusting Herdr's agent status alone. agy reports a pane waiting on a
# permission or trust dialog as "done" or "idle", so a plain `herdr agent wait` can sit for hours.
# This returns as soon as any of these holds, and prints one line saying which:
#   RESULT <name>     $ORCH_DIR/results/<name>.md appeared or changed after the watch began
#   DIALOG <name>     the pane's visible screen shows an approval, trust, run or question dialog
#   BLOCKED <name>    Herdr reports the agent blocked
#   QUOTA <name>      the screen shows a usage-quota or rate-limit message
#   GONE <name>       the agent is no longer listed (its pane closed)
#   WAITING           $ORCH_DIR/WAITING-ON-SHANE exists (a worker or child orchestrator needs the human)
#   IDLE <name>       idle or done, with no background shell or monitor running, for --idle-minutes
#                     (a worker that asked its question as plain text, not a dialog)
#   TIMEOUT           nothing happened before --timeout
# Patterns avoid status lines a working agent shows (agy prints "esc to cancel" while it runs).
# A dialog is never answered here: the orchestrator reads it and follows SKILL.md (Blocked workers).
usage='usage: orch-watch.sh <orch-dir> <name>... [--timeout <seconds>] [--interval <seconds>] [--idle-minutes <n>]'
orch_dir="" names=() timeout=1800 interval=20 idle_minutes=10
while (( $# )); do
  case "$1" in
    --timeout) timeout="${2:?}"; shift 2 ;;
    --interval) interval="${2:?}"; shift 2 ;;
    --idle-minutes) idle_minutes="${2:?}"; shift 2 ;;
    *) if [[ -z "$orch_dir" ]]; then orch_dir="$1"; else names+=("$1"); fi; shift ;;
  esac
done
[[ -n "$orch_dir" && ${#names[@]} -gt 0 ]] || { echo "$usage" >&2; exit 2; }

dialog_re='Allow access to this file|Do you want to proceed|Run this command\?|Do you trust the contents|Do you want to allow|Yes, allow|↑/↓ Navigate|Enter to select'
quota_re='quota reached|Resets in [0-9]|rate limit|Rate limit|usage limit'
deadline=$(( $(date +%s) + timeout ))
# A result file that already existed when the watch began is old news: counting it would return
# at once on every call and hide the other panes (it hid a blocked orchestrator for 8 hours).
start_marker="$(mktemp)"; idle_dir="$(mktemp -d)"; trap 'rm -rf "$start_marker" "$idle_dir"' EXIT
while :; do
  list="$(herdr agent list 2>/dev/null || echo '{}')"
  [[ -f "$orch_dir/WAITING-ON-SHANE" ]] && { echo "WAITING"; exit 0; }
  # Pass 1: anything waiting on a human, across every pane, before any result is considered.
  for n in "${names[@]}"; do
    status="$(jq -r --arg n "$n" '.result.agents[]? | select(.cwd | endswith("/" + $n)) | .agent_status' <<<"$list" | head -1)"
    [[ -z "$status" ]] && continue
    [[ "$status" == blocked ]] && { echo "BLOCKED $n"; exit 0; }
    screen="$(herdr agent read "$n" --source visible 2>/dev/null || true)"
    grep -q -E "$quota_re" <<<"$screen" && { echo "QUOTA $n"; exit 0; }
    grep -q -E "$dialog_re" <<<"$screen" && { echo "DIALOG $n"; exit 0; }
    # Quiet with nothing running in the background: Claude Code's footer names live shells and
    # monitors ("1 shell", "2 monitors"), and a working pane is not idle.
    if [[ "$status" == idle || "$status" == done ]] && ! grep -q -E '[0-9]+ (shell|monitor)s?( still running)?|Running|Thinking|esc to interrupt' <<<"$screen"; then
      [[ -f "$idle_dir/$n" ]] || date +%s > "$idle_dir/$n"
      (( $(date +%s) - $(cat "$idle_dir/$n") >= idle_minutes * 60 )) && { echo "IDLE $n"; exit 0; }
    else
      rm -f "$idle_dir/$n"
    fi
  done
  # Pass 2: new results and closed panes.
  for n in "${names[@]}"; do
    [[ "$orch_dir/results/$n.md" -nt "$start_marker" ]] && { echo "RESULT $n"; exit 0; }
    jq -e --arg n "$n" '.result.agents[]? | select(.cwd | endswith("/" + $n))' <<<"$list" >/dev/null || { echo "GONE $n"; exit 0; }
  done
  (( $(date +%s) >= deadline )) && { echo "TIMEOUT"; exit 0; }
  sleep "$interval"
done
