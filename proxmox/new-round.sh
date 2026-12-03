#!/bin/bash
# Start a round on the whole wall. Run on the node where the dashboard runs.
#   ./new-round.sh                     Last Bot Standing (same as START ROUND, the default)
#   ./new-round.sh --lbs               same (alias)
#   ./new-round.sh --endless           dead bots reboot, the wall never ends
#   ./new-round.sh --pressure 3 --sudden 7   LBS: minutes until extra damage / sudden death (defaults 3 and 7)
#   ./new-round.sh --status            show the current round
#   ./new-round.sh --wait              LBS only: wait and print the winner when the round is over
PORT=$(python3 "$(dirname "$0")/dw.py" get DASHBOARD_PORT 2>/dev/null); PORT=${PORT:-8080}
MODE=lbs; PA=3; SA=7; WAIT=0
while [ $# -gt 0 ]; do
  case "$1" in
    --lbs|--last-bot-standing) MODE=lbs ;;
    --endless) MODE=endless ;;
    --pressure) PA="$2"; shift ;;
    --sudden) SA="$2"; shift ;;
    --wait) WAIT=1 ;;
    --status) curl -s "http://localhost:$PORT/api/round"; echo; exit 0 ;;
    -h|--help) sed -n 2,9p "$0"; exit 0 ;;
    *) echo "unknown option $1 (try --help)"; exit 1 ;;
  esac
  shift
done
pa=$(python3 -c "print(int(float('$PA')*60))") sa=$(python3 -c "print(int(float('$SA')*60))") || exit 1
URL="http://localhost:$PORT/api/round/start?mode=$MODE"
[ "$MODE" = lbs ] && URL="$URL&pa=$pa&sa=$sa"
OUT=$(curl -s -X POST "$URL"); echo "$OUT"
echo "$OUT" | grep -q '"ok": true' || exit 1
if [ "$MODE" = lbs ] && [ "$WAIT" = 1 ]; then
  while sleep 5; do
    R=$(curl -s "http://localhost:$PORT/api/round")
    python3 -c "import json,sys;r=json.loads(sys.argv[1]);print('%3d:%02d  %d left' % (r['elapsed']//60, r['elapsed']%60, r['alive']), flush=True);sys.exit(0 if r['state']=='over' else 1)" "$R" && break
  done
  python3 -c "import json,sys;r=json.loads(sys.argv[1]);print('WINNER: CT %s after %d:%02d%s' % (r['winner'], r['elapsed']//60, r['elapsed']%60, ' (tie broken)' if r['tie'] else ''))" "$R"
fi
