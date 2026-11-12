#!/bin/bash
# Sample llama-server CPU/thread activity and GPU busy% during a prefill.
#   cpu-sample.sh NAME BIN [extra flags...]
# Prints: server start time, then 5 samples ~20 s into an 18k prefill of
# process CPU%, top threads, gpu_busy%, power.
set -u
NAME="$1"; BIN="$2"; shift 2
PORT=8091; D=/sys/class/drm/card1/device; H=$(echo $D/hwmon/hwmon*)
dd if=/models/Qwen3.6-35B-A3B-Q8_0.gguf iflag=nocache count=0 status=none
"$BIN" --host 127.0.0.1 --port $PORT -m /models/Qwen3.6-35B-A3B-Q8_0.gguf -a bench \
  -ngl 999 --fit off --no-mmap --cache-ram 0 --cache-type-k q8_0 --cache-type-v q8_0 \
  -c 262144 -b 8192 -ub 1024 -np 1 -fa 1 -kvu \
  --spec-type draft-mtp --spec-draft-n-max 2 --spec-draft-type-k q8_0 --spec-draft-type-v q8_0 \
  --jinja -dev Vulkan0 "$@" > "/tmp/cpu-$NAME.log" 2>&1 &
SRV=$!
trap 'kill $SRV 2>/dev/null; wait $SRV 2>/dev/null' EXIT
for i in $(seq 1 300); do curl -sf http://127.0.0.1:$PORT/health >/dev/null && break; sleep 1; done
python3 - > /tmp/cs.json <<'PY'
import json,os
body="void f(int x){ return x+1; }\n"*1500
print(json.dumps({"messages":[{"role":"user","content":f"// {os.urandom(8).hex()}\n"+body+"\nSummarize."}],
  "max_tokens":32,"stream":False,"chat_template_kwargs":{"enable_thinking":False}}))
PY
curl -s -m 900 http://127.0.0.1:$PORT/v1/chat/completions -H 'Content-Type: application/json' --data @/tmp/cs.json > /tmp/cs-$NAME.out &
CR=$!
sleep 20
for s in 1 2 3 4 5; do
  echo "--- $NAME sample $s: gpu_busy=$(cat $D/gpu_busy_percent)% W=$(( $(cat $H/power1_average)/1000000 ))"
  top -b -H -n 1 -d 1 -p $SRV | awk 'NR>7 && $9+0>1 {printf "  %-16s %5s%%\n", $12, $9}' | head -6
  sleep 3
done
wait $CR
python3 -c "import json;t=json.load(open('/tmp/cs-$NAME.out'))['timings'];print('$NAME pp=%.1f'%t['prompt_per_second'])"
