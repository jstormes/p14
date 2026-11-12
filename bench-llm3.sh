#!/bin/bash
# Run a build on p14 with llm3's exact production launcher flags
# (Ryzen-9-7940HS/assets/llama-launch, variant tb0781-sys-spill as of 2026-11-11).
#   bench-llm3.sh OUT NAME BIN LIBDIR [REPS]
# LIBDIR goes on LD_LIBRARY_PATH (the build's bin/), the Vulkan loader uses SYSTEM Mesa
# unless VK_ICD_FILENAMES is already set by the caller, and RADV_PERFTEST is empty.
# Only deltas from llm3: model path, port, and 127.0.0.1 instead of 0.0.0.0.
set -u
OUT="$1"; NAME="$2"; BIN="$3"; LIBDIR="$4"; REPS="${5:-2}"
PORT=8091
D=/sys/class/drm/card1/device

dd if=/models/Qwen3.6-35B-A3B-Q8_0.gguf iflag=nocache count=0 status=none
echo "# $(date -Is) $NAME bin=$BIN lib=$LIBDIR icd=${VK_ICD_FILENAMES:-<system>} dpm=$(cat $D/power_dpm_force_performance_level)" >> "$OUT"
LD_LIBRARY_PATH="$LIBDIR" RADV_PERFTEST= "$BIN" \
  --host 127.0.0.1 --port $PORT \
  -m /models/Qwen3.6-35B-A3B-Q8_0.gguf \
  --mmproj /models/mmproj-BF16.gguf \
  --alias bench \
  -ngl 999 --fit off --no-mmap \
  --cache-ram 8192 --cache-reuse 256 \
  --cache-type-k q8_0 --cache-type-v q8_0 \
  -c 262144 -b 8192 -ub 2048 -np 2 -fa 1 -kvu \
  --spec-type draft-mtp --spec-draft-n-max 2 --spec-draft-type-k q8_0 --spec-draft-type-v q8_0 \
  --image-min-tokens 1024 \
  --jinja --reasoning-budget 2048 \
  --temp 1.0 --top-p 0.95 --top-k 20 --min-p 0.0 --presence-penalty 1.5 \
  -dev Vulkan0 > "/tmp/llm3-$NAME.log" 2>&1 &
SRV=$!
trap 'kill $SRV 2>/dev/null; wait $SRV 2>/dev/null' EXIT
for i in $(seq 1 300); do
  curl -sf "http://127.0.0.1:$PORT/health" >/dev/null && break
  kill -0 $SRV 2>/dev/null || { echo -e "$NAME\tDIED" | tee -a "$OUT"; tail -20 "/tmp/llm3-$NAME.log"; exit 1; }
  sleep 1
done
echo "# $NAME loaded: gtt=$(( $(cat $D/mem_info_gtt_used)/1048576 ))MiB vram=$(( $(cat $D/mem_info_vram_used)/1048576 ))MiB" >> "$OUT"

req() {
  NONCE=$(head -c 8 /dev/urandom | od -An -tx1 | tr -d ' \n')
  python3 - "$NONCE" > /tmp/bllm3.json <<'PY'
import json,sys
head=f"// session {sys.argv[1]}\n"
body="void f(int x){ return x+1; }\n"*1500
print(json.dumps({"messages":[{"role":"user","content":head+body+"\n\nSummarize the code above in three sentences."}],
                  "max_tokens":300,"stream":False,"temperature":0.7,
                  "chat_template_kwargs":{"enable_thinking":False}}))
PY
  curl -s -m 1800 "http://127.0.0.1:$PORT/v1/chat/completions" \
       -H "Content-Type: application/json" --data @/tmp/bllm3.json
}
req > /dev/null   # warm-up, discarded
for p in $(seq 1 "$REPS"); do
  req | N=$NAME P=$p python3 -c "
import json,sys,os
d=json.load(sys.stdin); t=d.get('timings',{})
dn,da=t.get('draft_n') or 0,t.get('draft_n_accepted') or 0
print('%s\t%s\t%s\t%.2f\t%.3f\t%.1f'%(os.environ['N'],os.environ['P'],t.get('prompt_n'),
  t.get('prompt_per_second') or 0,t.get('predicted_per_second') or 0,(100.0*da/dn) if dn else float('nan')))" | tee -a "$OUT"
done
