#!/bin/bash
# Interleaved A/B/C of llama.cpp builds on Qwen4-35B-A3B-Uncensored Q8_0, using lemond's live flags
# (q8_0 KV, -b 8192 -ub 2048, FA on, GGML_VK_MM_XL=0, MTP draft n-max 2).
#   part 1: llama-bench pp2048 + tg128 at depths 0/8K/32K (no draft)
#   part 2: llama-server with the MTP draft, greedy, fixed prompts -> decode t/s + draft acceptance
# Usage: bench-qwen4.sh OUT.tsv [ROUNDS] [REPS]   (lemond must be stopped: two Q8 copies don't fit)
set -u
OUT="$1"; ROUNDS="${2:-2}"; REPS="${3:-2}"
DIR=/models/Qwen4-35B-A3B-Uncensored-Q8_0
MODEL=$DIR/Qwen4-35B-A3B-Uncensored-Q8_0.gguf
DRAFT=$DIR/mtp-Qwen4-35B-A3B-Uncensored-Q8_0.gguf
declare -A BIN=(
  [e86f02b]=$HOME/code/llama.cpp-qwen4/build/bin   # llama-server here is byte-identical to /opt/llama/upstream-e86f02b
  [master]=$(ls -d $HOME/code/llama.cpp-up-*/build/bin | head -1)
  [halobox]=$(dirname "$(find $HOME/code/halobox-v1.2.0 -name llama-server | head -1)")
)
ARMS=(e86f02b master halobox)
export GGML_VK_MM_XL=0
PORT=8091
D=/sys/class/drm/card1/device

{
  echo "# run: $(date -Is)  model: $MODEL"
  echo "# dpm: $(cat $D/power_dpm_force_performance_level)  platform_profile: $(cat /sys/firmware/acpi/platform_profile)  mesa: $(dpkg-query -W -f='${Version}' mesa-vulkan-drivers)"
  for a in "${ARMS[@]}"; do echo "# $a: ${BIN[$a]}"; done
  echo -e "arm\tround\ttest\tdepth\tavg_tps\tstddev_tps"
} >> "$OUT"

PROMPTS=(
  "Write a Python function that parses an ISO-8601 duration string like P3DT4H5M into total seconds, with type hints, a docstring and doctests. Code only."
  "Implement a thread-safe LRU cache class in TypeScript with get, set, delete and a max size. Code only."
  "Explain in three paragraphs why the sky is blue, for a curious twelve-year-old."
)

server_round() {  # arm round
  local a=$1 r=$2 log="${OUT%.tsv}-$1-r$2-server.log"
  "${BIN[$a]}/llama-server" -m "$MODEL" --model-draft "$DRAFT" --port $PORT --ctx-size 32768 --jinja \
    -ngl 999 --load-mode none -ctk q8_0 -ctv q8_0 -b 8192 -ub 2048 -fa 1 -kvu \
    --spec-type draft-mtp --spec-draft-n-max 2 --spec-draft-type-k q8_0 --spec-draft-type-v q8_0 \
    --parallel 1 > "$log" 2>&1 &
  local pid=$!
  for _ in $(seq 300); do curl -sf localhost:$PORT/health >/dev/null && break; sleep 1; done
  local i=0
  for p in "${PROMPTS[@]}"; do
    i=$((i+1))
    jq -n --arg p "$p" '{messages:[{role:"user",content:$p}],max_tokens:512,temperature:0,seed:1,reasoning_effort:"off",cache_prompt:false}' |
      curl -s localhost:$PORT/v1/chat/completions -H 'Content-Type: application/json' -d @- |
      A=$a R=$r I=$i python3 -c '
import json,sys,os
t=json.load(sys.stdin).get("timings",{})
acc=t.get("draft_n_accepted",0)/max(t.get("draft_n",0),1)
print("%s\t%s\tmtp_p%s\t%d\t%.2f\t%.3f" % (os.environ["A"],os.environ["R"],os.environ["I"],t.get("predicted_n",0),t.get("predicted_per_second",0),acc))
' >> "$OUT" || echo -e "$a\t$r\tmtp_p$i\tFAILED" >> "$OUT"
  done
  kill $pid; wait $pid 2>/dev/null
}

for r in $(seq 1 "$ROUNDS"); do
  n=${#ARMS[@]}; off=$(( (r-1) % n ))
  for k in $(seq 0 $((n-1))); do
    a=${ARMS[$(( (k+off) % n ))]}
    "${BIN[$a]}/llama-bench" -m "$MODEL" -ngl 999 -lm none -fa 1 -ctk q8_0 -ctv q8_0 \
      -b 8192 -ub 2048 -p 2048 -n 128 -d 0,8192,32768 -r "$REPS" -dev Vulkan0 -o jsonl \
      2> "${OUT%.tsv}-$a-r$r.log" |
    A=$a R=$r python3 -c '
import json,sys,os
for l in sys.stdin:
    l=l.strip()
    if not l.startswith("{"): continue
    d=json.loads(l)
    t="pp%d" % d["n_prompt"] if d["n_prompt"] else "tg%d" % d["n_gen"]
    print("%s\t%s\t%s\t%d\t%.2f\t%.2f" % (os.environ["A"], os.environ["R"], t, d["n_depth"], d["avg_ts"], d["stddev_ts"]))
' >> "$OUT" || echo -e "$a\t$r\tFAILED" >> "$OUT"
    server_round "$a" "$r"
  done
done
# mtp rows: arm round test n_predicted decode_tps draft_acceptance
