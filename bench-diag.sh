#!/bin/bash
# One-load diagnostic arm for bench-toolbox.sh findings: 1 warm-up (discarded) + REPS measured.
#   bench-diag.sh OUT NAME BIN REPS [ENV=VAL ...] -- [extra llama-server flags]
# Flags not given as extras default to the bench-toolbox.sh production set, with
# LOADFLAG (default --no-mmap) overridable so --load-mode can be tested.
set -u
OUT="$1"; NAME="$2"; BIN="$3"; REPS="$4"; shift 4
ENVS=(); while [ $# -gt 0 ] && [ "$1" != "--" ]; do ENVS+=("$1"); shift; done
[ "${1:-}" = "--" ] && shift
EXTRA=("$@")
PORT=8091
LOADFLAG="${LOADFLAG:---no-mmap}"
UB="${UB:-1024}"

dd if=/models/Qwen3.6-35B-A3B-Q8_0.gguf iflag=nocache count=0 status=none
echo "# $(date -Is) $NAME bin=$BIN env=[${ENVS[*]}] load=$LOADFLAG ub=$UB extra=[${EXTRA[*]}]" >> "$OUT"
env "${ENVS[@]}" "$BIN" --host 127.0.0.1 --port $PORT \
  -m /models/Qwen3.6-35B-A3B-Q8_0.gguf -a bench \
  -ngl 999 --fit off $LOADFLAG --cache-ram 0 \
  --cache-type-k q8_0 --cache-type-v q8_0 \
  -c 262144 -b 8192 -ub $UB -np 1 -fa 1 -kvu \
  --spec-type draft-mtp --spec-draft-n-max 2 \
  --spec-draft-type-k q8_0 --spec-draft-type-v q8_0 \
  --jinja --reasoning-budget 2048 \
  --temp 1.0 --top-p 0.95 --top-k 20 --min-p 0.0 \
  -dev Vulkan0 "${EXTRA[@]}" > "/tmp/diag-$NAME.log" 2>&1 &
SRV=$!
trap 'kill $SRV 2>/dev/null; wait $SRV 2>/dev/null' EXIT
for i in $(seq 1 300); do
  curl -sf "http://127.0.0.1:$PORT/health" >/dev/null && break
  kill -0 $SRV 2>/dev/null || { echo -e "$NAME\tDIED"; tail -20 "/tmp/diag-$NAME.log"; exit 1; }
  sleep 1
done
D=/sys/class/drm/card1/device
echo "# $NAME loaded: gtt=$(( $(cat $D/mem_info_gtt_used)/1048576 ))MiB vram=$(( $(cat $D/mem_info_vram_used)/1048576 ))MiB rss=$(( $(awk '/VmRSS/{print $2}' /proc/$SRV/status 2>/dev/null || echo 0)/1024 ))MiB" >> "$OUT"

req() {
  NONCE=$(head -c 8 /dev/urandom | od -An -tx1 | tr -d ' \n')
  python3 - "$NONCE" > /tmp/bdiag.json <<'PY'
import json,sys
head=f"// session {sys.argv[1]}\n"
body="void f(int x){ return x+1; }\n"*1500
print(json.dumps({"messages":[{"role":"user","content":head+body+"\n\nSummarize the code above in three sentences."}],
                  "max_tokens":300,"stream":False,"temperature":0.7,
                  "chat_template_kwargs":{"enable_thinking":False}}))
PY
  curl -s -m 1800 "http://127.0.0.1:$PORT/v1/chat/completions" \
       -H "Content-Type: application/json" --data @/tmp/bdiag.json
}
req > /dev/null
for p in $(seq 1 "$REPS"); do
  req | N=$NAME P=$p python3 -c "
import json,sys,os
d=json.load(sys.stdin); t=d.get('timings',{})
dn,da=t.get('draft_n') or 0,t.get('draft_n_accepted') or 0
print('%s\t%s\t%s\t%.2f\t%.3f\t%.1f'%(os.environ['N'],os.environ['P'],t.get('prompt_n'),
  t.get('prompt_per_second') or 0,t.get('predicted_per_second') or 0,(100.0*da/dn) if dn else float('nan')))" | tee -a "$OUT"
done
