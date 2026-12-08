#!/bin/bash
# Starts the nightly Lorcana workflows on GitHub via workflow_dispatch.
#
# Why: GitHub's `schedule:` (cron) trigger was creating our runs 8–18h late
# (run created_at lagged the cron time; the self-hosted runner itself picked
# jobs up within seconds). Dispatching from this Mac makes runs start on time.
#
# Run nightly by launchd (com.lorcana.dispatch.plist). Install/uninstall steps
# are in ops/launchd/README.md. The installed copy lives in ~/.local/bin because
# launchd jobs can't read ~/Documents without extra macOS privacy permissions.
#
# Token: GH_DISPATCH_TOKEN in ~/.Renviron — fine-grained PAT, this repo only,
# permission "Actions: Read and write".
#
# Usage:
#   lorcana-dispatch.sh           dispatch tonight's workflows
#   lorcana-dispatch.sh --check   verify the token can see the workflows (starts nothing)

set -u
REPO="leoohyama/lorcana"
REF="main"
API="https://api.github.com/repos/$REPO/actions/workflows"

log() { echo "$(date -u '+%Y-%m-%d %H:%M:%SZ') $*"; }

TOKEN=$(grep -E '^GH_DISPATCH_TOKEN=' "$HOME/.Renviron" 2>/dev/null | head -1 | cut -d= -f2- | tr -d "\"' \r")
if [ -z "$TOKEN" ]; then
  log "ERROR: GH_DISPATCH_TOKEN not found in ~/.Renviron — nothing dispatched"
  exit 1
fi

# Same order the old crons fired in; weekly training only on Sunday (UTC).
workflows=(pull_prices.yml ebay_download.yml)
[ "$(date -u +%u)" = 7 ] && workflows+=(weekly_training.yml)
workflows+=(update_metrics.yml)

call() {  # call METHOD URL [BODY] -> prints HTTP status code
  curl -sS -o /dev/null -w '%{http_code}' -X "$1" "$2" \
    --retry 5 --retry-delay 30 --retry-all-errors \
    -H "Authorization: Bearer $TOKEN" \
    -H "Accept: application/vnd.github+json" \
    -H "X-GitHub-Api-Version: 2022-11-28" \
    ${3:+-d "$3"}
}

failed=0
for wf in "${workflows[@]}"; do
  if [ "${1:-}" = "--check" ]; then
    code=$(call GET "$API/$wf"); want=200; verb="check"
  else
    code=$(call POST "$API/$wf/dispatches" "{\"ref\":\"$REF\"}"); want=204; verb="dispatch"
  fi
  if [ "$code" = "$want" ]; then
    log "ok     $verb $wf"
  else
    log "FAILED $verb $wf (HTTP $code)"; failed=1
  fi
  [ "${1:-}" = "--check" ] || sleep 5   # keep queue order on the single runner
done
exit $failed
