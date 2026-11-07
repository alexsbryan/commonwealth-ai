#!/usr/bin/env bash
# One guarded Flash-Next load through the shipped llama-server, optionally a
# fill. Usage: run.sh <n_ctx> <fill_tokens|0> [extra llama-server args...]
#
# Flags mirror what the daemon's router spawns for a primary (--cache-ram 0
# --kv-unified --n-gpu-layers 99), plus --parallel 1: the question is the
# largest single conversation. The brake signals the process GROUP (note
# 401428eb: a guard that signals the parent leaves the working set alive).
#
# Run from inside the toolbox wrapper; logs land on disk beside this file
# because /tmp is tmpfs here and would compete with the load.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
R="$(cd "$HERE/../../.." && pwd)"
CTX=${1:?n_ctx}; FILL=${2:?fill_tokens}; shift 2
FLOOR_MIB=${FLOOR_MIB:-4096}
PORT=${PORT:-9799}
MODEL="$R/sovereign/models/Qwen3.8-Flash-Next/Qwen3.8-Flash-Next-UD-Q4_K_XL-00001-of-00004.gguf"
TAG="c${CTX}-f${FILL}-$(date +%H%M%S)"
LOG="$HERE/$TAG.server.log"; MEM="$HERE/$TAG.mem.tsv"; OUT="$HERE/$TAG.result.json"
GTT=/sys/class/drm/card1/device/mem_info_gtt_used

setsid "$R/target/debug/llama-server" --model "$MODEL" --host 127.0.0.1 --port "$PORT" \
  --ctx-size "$CTX" --parallel 1 --cache-ram 0 --kv-unified --n-gpu-layers 99 --slots \
  "$@" >"$LOG" 2>&1 </dev/null &
SP=$!
echo "tag=$TAG server pid=$SP floor=${FLOOR_MIB}MiB args: $*"

printf 't\tavail_mib\tgtt_mib\tanon_mib\tfile_mib\n' >"$MEM"
(
  S=$SECONDS
  while kill -0 "$SP" 2>/dev/null; do
    A=$(awk '/MemAvailable/{print int($2/1024)}' /proc/meminfo)
    G=$(($(cat $GTT)/1048576))
    AN=$(awk '/^RssAnon/{print int($2/1024)}' /proc/$SP/status 2>/dev/null)
    FL=$(awk '/^RssFile/{print int($2/1024)}' /proc/$SP/status 2>/dev/null)
    printf '%s\t%s\t%s\t%s\t%s\n' "$((SECONDS-S))" "$A" "$G" "${AN:-0}" "${FL:-0}" >>"$MEM"
    if [ "$A" -lt "$FLOOR_MIB" ]; then
      echo "BRAKE: avail ${A}MiB < ${FLOOR_MIB}MiB, gtt ${G}MiB, anon ${AN}MiB" | tee -a "$LOG"
      touch "$HERE/$TAG.braked"
      kill -KILL -- "-$SP" 2>/dev/null
      break
    fi
    sleep 1
  done
) &
GUARD=$!

STATUS=load-failed
for _ in $(seq 1 2700); do
  kill -0 "$SP" 2>/dev/null || break
  if curl -s -m 2 "http://127.0.0.1:$PORT/health" | grep -q '"ok"'; then STATUS=loaded; break; fi
  sleep 1
done
echo "load status=$STATUS after ${SECONDS}s"

if [ "$STATUS" = loaded ]; then
  python3 -I "$HERE/fill.py" "$PORT" "$FILL" "$OUT" "$R" || STATUS=fill-failed
fi

kill -TERM -- "-$SP" 2>/dev/null
sleep 3; kill -KILL -- "-$SP" 2>/dev/null
wait "$GUARD" 2>/dev/null
rm -f "$HERE/.last"; echo "$TAG" >"$HERE/.last"

echo "=== $TAG status=$STATUS braked=$([ -e "$HERE/$TAG.braked" ] && echo yes || echo no)"
grep -aE 'n_ctx_seq|n_ctx_slot|n_ctx +=|n_ctx_train +=|cannot be used with preferred|KV buffer size|RS buffer size|compute buffer size|model buffer size|failed|ErrorOut|error:' "$LOG" | cut -c1-150 | sort -u | head -40
awk -F'\t' 'NR>1{if(!a||$2<a)a=$2; if($3>g)g=$3; if($4>n)n=$4; if($5>f)f=$5} END{printf "peak: min_avail=%.1f GiB gtt=%.1f GiB anon=%.1f GiB file=%.1f GiB\n",a/1024,g/1024,n/1024,f/1024}' "$MEM"
[ -f "$OUT" ] && cat "$OUT"
echo
[ "$STATUS" != load-failed ] && [ "$STATUS" != fill-failed ]
