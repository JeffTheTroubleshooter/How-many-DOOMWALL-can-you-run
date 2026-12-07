#!/bin/bash
# Try the whole DOOM WALL on ONE ordinary Linux computer - no Proxmox needed.
#   tests/test-local.sh        -> 12 games
#   tests/test-local.sh 6      -> 6 games
#   tests/test-local.sh stop   -> stop everything
# Then open http://localhost:8080 in a browser.
cd "$(dirname "$0")/.." || exit 1
DIR=$PWD; RUN=$DIR/.local-test; mkdir -p "$RUN"
stop() {
  if [ -f "$RUN/pids" ]; then
    while read -r p; do kill "$p" 2>/dev/null; done < "$RUN/pids"
    rm -f "$RUN/pids"; echo "Stopped the local test."
  else echo "Nothing running."; fi
}
if [ "$1" = "stop" ]; then stop; exit 0; fi
stop >/dev/null
N=${1:-12}
[ -x container/bin/doomwall ] || ./container/build.sh
WAD=${WAD:-$DIR/wads/freedoom1.wad}
[ -f "$WAD" ] || ./wads/get-freedoom.sh
NODES=(pve1 pve2 pve3 pve4)
echo '{"title":"DOOM WALL","port":8666,"nodes":[' > "$RUN/containers.json"
for i in 0 1 2 3; do
  echo "{\"name\":\"${NODES[$i]}\"}$([ $i -lt 3 ] && echo ,)" >> "$RUN/containers.json"
done
echo '],"containers":[' >> "$RUN/containers.json"
for ((i=0; i<N; i++)); do
  id=$((101+i)); port=$((18700+i)); node=${NODES[$((i % 4))]}
  mkdir -p "$RUN/ct$id"
  (cd "$RUN/ct$id" && HOME=$RUN/ct$id exec "$DIR/container/bin/doomwall" --id $id --port $port --iwad "$WAD" > log.txt 2>&1) &
  echo $! >> "$RUN/pids"
  echo "{\"id\":$id,\"ip\":\"127.0.0.1\",\"port\":$port,\"node\":\"$node\"}$([ $i -lt $((N-1)) ] && echo ,)" >> "$RUN/containers.json"
done
echo ']}' >> "$RUN/containers.json"
python3 dashboard/server.py --port ${PORT:-8080} --list "$RUN/containers.json" $DASH_ARGS > "$RUN/dashboard.log" 2>&1 &
echo $! >> "$RUN/pids"
sleep 1
echo "Started $N DOOM games and the dashboard."
echo "Open:  http://localhost:${PORT:-8080}"
echo "Stop:  tests/test-local.sh stop"
