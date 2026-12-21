#!/usr/bin/env bash
# Daily usage review: writes yesterday's report (and the week's on Sundays)
# under $XDG_STATE_HOME/opencode-usage-review. Run by orch-usage-review.timer.
#
# Usage: daily-report.sh [DAY]          DAY is anything `date -d` accepts (default: yesterday)
# Environment: ORCH_USAGE  path of the orch-usage binary (default: orch-usage on PATH)
set -euo pipefail
umask 077

ORCH_USAGE="${ORCH_USAGE:-orch-usage}"
STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/opencode-usage-review"
DAY="${1:-yesterday}"

mkdir -p "$STATE_DIR/daily" "$STATE_DIR/weekly" "$STATE_DIR/logs"

DATE="$(date -d "$DAY" +%F)"
LOG="$STATE_DIR/logs/$DATE.log"

{
  echo "generating $DATE"
  "$ORCH_USAGE" review report --day "$DATE" --out "$STATE_DIR/daily/$DATE.md" >/dev/null
  ln -sfn "$STATE_DIR/daily/$DATE.md" "$STATE_DIR/latest.md"

  if [ "$(date -d "$DATE" +%u)" = "7" ]; then
    WEEK="$(date -d "$DATE" +%G-W%V)"
    echo "generating weekly $WEEK"
    # The ISO week named by $WEEK: Monday to Sunday, the week $DATE (a Sunday) ends.
    "$ORCH_USAGE" review report --week "$DATE" --out "$STATE_DIR/weekly/$WEEK.md" >/dev/null
    ln -sfn "$STATE_DIR/weekly/$WEEK.md" "$STATE_DIR/latest-week.md"
  fi

  if command -v notify-send >/dev/null 2>&1; then
    SUMMARY="$(sed -n '/^## At a glance/,/^$/p' "$STATE_DIR/latest.md" | sed '1d;$d' | tr '\n' ' ')"
    notify-send "AI usage review ready" "${SUMMARY:-Open $STATE_DIR/latest.md}"
  fi
} >"$LOG" 2>&1
