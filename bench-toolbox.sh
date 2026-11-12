#!/bin/bash
# Interleaved A/B/C of strix-halo-llamacpp toolbox builds, each run as shipped
# (its own vulkan/llama-server -> _run wrapper, bundled RADV) with the production
# flags from llama-test.service minus the fork-only --cache-disk-* ones.
# Prompt shape identical to bench-dpm.sh: 1500x code line + nonce => ~18k tok.
# Per arm per round: restart server, 1 warm-up (discarded), REPS measured.
# Arm order rotates each round so no arm always runs first/hot.
set -u
OUT="$1"; ROUNDS="${2:-3}"; REPS="${3:-2}"
PORT=8091
D=/sys/class/drm/card1/device
declare -A BIN=(
  [tb458]=/opt/llama/strix-toolbox/vulkan/llama-server
  [tb0781]=/opt/llama/strix-toolbox-0.7.8.1/vulkan/llama-server
  [tb080]=/opt/llama/strix-toolbox-0.8.0/vulkan/llama-server
)
ARMS=(tb458 tb0781 tb080)

{
  echo "# run: $(date -Is)"
  echo "# cmdline: $(cat /proc/cmdline)"
  echo "# iommu_groups: $(ls /sys/kernel/iommu_groups/ 2>/dev/null | wc -l)"
  echo "# dpm: $(cat $D/power_dpm_force_performance_level)  governor: $(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor)  platform_profile: $(cat /sys/firmware/acpi/platform_profile)"
  echo "# bios: $(cat /sys/class/dmi/id/bios_version 2>/dev/null)"
  for a in "${ARMS[@]}"; do echo "# $a: $(${BIN[$a]} --version 2>&1 | grep '^version')"; done
  echo -e "arm\tround\trep\tprompt_n\tpp_tps\ttg_tps\tdraft_accept_pct"
} >> "$OUT"

start() {
  # Evict the GGUF from page cache before every load (no root needed) so each arm starts
  # from the same free-memory state, and log it. Added on a fragmentation hypothesis that
  # turned out WRONG on 2026-11-11: clean loads gave the same numbers, the falling series
  # was build order (see TOOLBOX-MM-XL.md). Kept as a cheap control.
  dd if=/models/Qwen3.6-35B-A3B-Q8_0.gguf iflag=nocache count=0 status=none
  echo "# load $1 round $r: free order-10 blocks before load = $(awk '/Normal/{print $NF}' /proc/buddyinfo)" >> "$OUT"
  "${BIN[$1]}" --host 127.0.0.1 --port $PORT \
    -m /models/Qwen3.6-35B-A3B-Q8_0.gguf -a bench \
    -ngl 999 --fit off --no-mmap --cache-ram 0 \
    --cache-type-k q8_0 --cache-type-v q8_0 \
    -c 262144 -b 8192 -ub 1024 -np 1 -fa 1 -kvu \
    --spec-type draft-mtp --spec-draft-n-max 2 \
    --spec-draft-type-k q8_0 --spec-draft-type-v q8_0 \
    --jinja --reasoning-budget 2048 \
    --temp 1.0 --top-p 0.95 --top-k 20 --min-p 0.0 \
    -dev Vulkan0 > "/tmp/bench-$1.log" 2>&1 &
  SRV=$!
  for i in $(seq 1 300); do
    curl -sf "http://127.0.0.1:$PORT/health" >/dev/null && return 0
    kill -0 $SRV 2>/dev/null || { echo "server $1 died" >&2; tail -20 "/tmp/bench-$1.log" >&2; return 1; }
    sleep 1
  done
  return 1
}

stop() { kill $SRV 2>/dev/null; wait $SRV 2>/dev/null; sleep 5; }

req() {
  NONCE=$(head -c 8 /dev/urandom | od -An -tx1 | tr -d ' \n')
  python3 - "$NONCE" > /tmp/btb.json <<'PY'
import json,sys
head=f"// session {sys.argv[1]}\n"
body="void f(int x){ return x+1; }\n"*1500
print(json.dumps({"messages":[{"role":"user","content":head+body+"\n\nSummarize the code above in three sentences."}],
                  "max_tokens":300,"stream":False,"temperature":0.7,
                  "chat_template_kwargs":{"enable_thinking":False}}))
PY
  curl -s -m 1800 "http://127.0.0.1:$PORT/v1/chat/completions" \
       -H "Content-Type: application/json" --data @/tmp/btb.json
}

trap 'stop' EXIT
for r in $(seq 1 "$ROUNDS"); do
  n=${#ARMS[@]}; off=$(( (r-1) % n ))
  for k in $(seq 0 $((n-1))); do
    a=${ARMS[$(( (k+off) % n ))]}
    start "$a" || { echo -e "$a\t$r\tFAILED" >> "$OUT"; stop; continue; }
    req > /dev/null   # warm-up, discarded
    for p in $(seq 1 "$REPS"); do
      req | A=$a R=$r P=$p python3 -c "
import json,sys,os
d=json.load(sys.stdin); t=d.get('timings',{})
dn,da=t.get('draft_n') or 0,t.get('draft_n_accepted') or 0
print('%s\t%s\t%s\t%s\t%.2f\t%.3f\t%.1f'%(os.environ['A'],os.environ['R'],os.environ['P'],
  t.get('prompt_n'),t.get('prompt_per_second') or 0,t.get('predicted_per_second') or 0,
  (100.0*da/dn) if dn else float('nan')))" >> "$OUT"
      tail -1 "$OUT"
    done
    stop
  done
done
