#!/usr/bin/env bash
# flash-with-tools.sh start|stop|status: Qwen3.8-Flash-Next on :9799 with the
# code tools still answering on :9741 (operator, 2026-11-09).
#
# Flash needs about 100 GiB, so the sovereign daemon has to stop (see
# svrn-docs/RUNNING_FLASH.md). That would take /mcp from every session on the
# machine, so `svrn code mcp`, which holds no model, takes :9741 in its place,
# over the daemon's own indexes and stores. Only one of the two can bind the
# port, which keeps those stores to one writer. It serves the code tools and
# refuses solve by name; the daemon's corpus tools (corpus_store, corpus_search,
# atlas_*, extract, wikipedia_fetch) are absent until `stop` restores it.
#
# The host binary is a build of its own, so it never replaces the daemon's:
#   toolbox run -c sovereign-vulkan cargo build -j 8 \
#     --target-dir target/standin -p sovereign-cli-dev
#
# `start` stops a service other sessions use. Check that nothing relies on the
# daemon's models first. FLASH_MIN_GIB (default 100) is the memory bar checked
# after the daemon stops; below it the daemon is restored and nothing starts.
set -u
REPO="$(cd "$(dirname "$0")/.." && pwd)"
HOST="$REPO/target/standin/debug/sovereign-cli-dev"
ROOT="$HOME/.svrnmesh"
WORK="$ROOT/flash-standin"
LOGS="$ROOT/logs"
MIN_GIB="${FLASH_MIN_GIB:-100}"
MODEL="$REPO/sovereign/models/Qwen3.8-Flash-Next/Qwen3.8-Flash-Next-UD-Q4_K_XL-00001-of-00004.gguf"
WHY="this host is the daemon's stand-in while Flash holds the machine, so no model is here to run it; scripts/flash-with-tools.sh stop brings the daemon back"

code_of() { curl -s -m 5 -o /dev/null -w '%{http_code}' "$1"; }

port_free() { ! ss -ltn | grep -q ":$1\b"; }

wait_free() {
  for _ in $(seq 1 60); do port_free "$1" && return 0; sleep 1; done
  return 1
}

restore_daemon() {
  systemctl --user start sovereign.service
  echo "daemon restart requested; /mcp: $(code_of http://127.0.0.1:9741/mcp)"
}

start() {
  [ -x "$HOST" ] || { echo "no host binary at $HOST: see the build line in this script"; exit 2; }
  [ -f "$MODEL" ] || { echo "no model at $MODEL"; exit 2; }
  port_free 9799 || { echo ":9799 is already serving"; exit 1; }
  mkdir -p "$WORK/.sovereign" "$LOGS"

  systemctl --user stop sovereign.service
  wait_free 9741 || { echo ":9741 still bound after stopping the daemon"; restore_daemon; exit 1; }

  avail=$(( $(awk '/MemAvailable/ {print $2}' /proc/meminfo) / 1048576 ))
  if [ "$avail" -lt "$MIN_GIB" ]; then
    echo "only $avail GiB available with the daemon stopped, under the $MIN_GIB GiB bar; not starting Flash"
    restore_daemon
    exit 1
  fi
  echo "$avail GiB available with the daemon stopped"

  setsid nohup nice -n 5 "$HOST" code mcp --port 9741 --data-dir "$ROOT/indexes" --stores-dir "$ROOT" \
    --sovereign-dir "$WORK/.sovereign" --refuse solve,solve_status,solve_cancel --refuse-why "$WHY" \
    > "$LOGS/flash-standin.log" 2>&1 < /dev/null &
  for _ in $(seq 1 60); do [ "$(code_of http://127.0.0.1:9741/mcp/stats)" = 200 ] && break; sleep 1; done
  if [ "$(code_of http://127.0.0.1:9741/mcp/stats)" != 200 ]; then
    echo "the stand-in did not come up; see $LOGS/flash-standin.log"
    pkill -f '[s]overeign-cli-dev code mcp --port 9741'
    wait_free 9741
    restore_daemon
    exit 1
  fi
  echo "stand-in answering on :9741"

  setsid nohup toolbox run -c sovereign-vulkan "$REPO/target/debug/llama-server" \
    --model "$MODEL" --host 127.0.0.1 --port 9799 \
    --load-mode mmap --ctx-size 65536 --parallel 2 \
    --kv-unified --cache-ram 0 --n-gpu-layers 99 --slots \
    > "$LOGS/flash.log" 2>&1 < /dev/null &
  for _ in $(seq 1 600); do
    code=$(code_of http://127.0.0.1:9799/health)
    [ "$code" = 200 ] && { echo "Flash ready on :9799"; return 0; }
    sleep 2
  done
  echo "Flash not ready after 20 minutes (last health $code); see $LOGS/flash.log. Run stop to restore the daemon."
  exit 1
}

stop() {
  pkill -f '[l]lama-server.*--port 9799'
  wait_free 9799 || echo ":9799 still bound"
  pkill -f '[s]overeign-cli-dev code mcp --port 9741'
  wait_free 9741 || { echo ":9741 still bound; daemon not restarted"; exit 1; }
  systemctl --user start sovereign.service
  for _ in $(seq 1 90); do [ "$(code_of http://127.0.0.1:9741/mcp)" = 200 ] && break; sleep 2; done
  echo "/mcp: $(code_of http://127.0.0.1:9741/mcp) (expect 200)  flash health: $(code_of http://127.0.0.1:9799/health) (expect 000)"
}

status() {
  echo "daemon: $(systemctl --user is-active sovereign.service)  /mcp: $(code_of http://127.0.0.1:9741/mcp)  flash health: $(code_of http://127.0.0.1:9799/health)"
  pgrep -af '[s]overeign-cli-dev code mcp' | cut -c1-120
}

case "${1:-}" in
  start) start ;;
  stop) stop ;;
  status) status ;;
  *) echo "usage: $0 start|stop|status"; exit 2 ;;
esac
