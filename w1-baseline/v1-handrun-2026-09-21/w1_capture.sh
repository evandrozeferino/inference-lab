#!/usr/bin/env bash
# W1 capture helper. Runs INSIDE the RunPod pod, via the web terminal.
# Usage:
#   bash w1_capture.sh inventory     # block 2, pin the metric names for this version
#   bash w1_capture.sh delta         # block 3, one generation, show the counters move
#   bash w1_capture.sh watch         # block 4, live surface while a bench run is in flight
#   bash w1_capture.sh final         # block 5, capture everything into /workspace/w1
#
# No arguments needed beyond the verb. Edit the three variables below only if you
# changed the pod config.

set -uo pipefail

BASE="http://localhost:8000"
KEY="${VLLM_KEY:?export VLLM_KEY first, see run sheet block 1}"
MODEL="Qwen/Qwen2.5-7B-Instruct"
OUT="/workspace/w1"

metrics() { curl -s "$BASE/metrics" | grep -E "^vllm" | grep -v "_created"; }

case "${1:-}" in

inventory)
  echo "=== vLLM version and GPU ==="
  python3 -c "import vllm; print('vllm', vllm.__version__)" 2>/dev/null || echo "vllm version unavailable"
  nvidia-smi --query-gpu=name,memory.total,driver_version --format=csv,noheader

  echo
  echo "=== Metric inventory, this version, idle ==="
  metrics | sed 's/{.*}//' | awk '{print $1}' | sort -u

  echo
  echo "=== The ten that matter ==="
  for m in kv_cache_usage_perc num_requests_running num_requests_waiting \
           num_preemptions_total prefix_cache_hits_total prefix_cache_queries_total \
           prompt_tokens_total generation_tokens_total \
           time_to_first_token_seconds inter_token_latency_seconds; do
    printf "%-38s " "$m"
    if metrics | grep -q "vllm:$m"; then echo PRESENT; else echo "MISSING  <- find the nearest name above"; fi
  done

  echo
  echo "Idle values. Zero here is correct, not a fault."
  metrics | grep -E "vllm:(kv_cache_usage_perc|num_requests_running|num_requests_waiting)"
  ;;

delta)
  before_p=$(metrics | grep "^vllm:prompt_tokens_total"     | awk '{print $2}' | head -1)
  before_g=$(metrics | grep "^vllm:generation_tokens_total" | awk '{print $2}' | head -1)

  echo "=== Firing one generation ==="
  curl -s "$BASE/v1/chat/completions" \
    -H "Authorization: Bearer $KEY" \
    -H "Content-Type: application/json" \
    -d "{\"model\":\"$MODEL\",\"messages\":[{\"role\":\"user\",\"content\":\"Explain the KV cache in three sentences.\"}],\"max_tokens\":150}" \
    | python3 -m json.tool

  sleep 1
  after_p=$(metrics | grep "^vllm:prompt_tokens_total"     | awk '{print $2}' | head -1)
  after_g=$(metrics | grep "^vllm:generation_tokens_total" | awk '{print $2}' | head -1)

  echo
  python3 - "$before_p" "$after_p" "$before_g" "$after_g" <<'PY'
import sys
bp, ap, bg, ag = (float(x) for x in sys.argv[1:5])
dp, dg = ap - bp, ag - bg
print(f"prompt tokens      {bp:.0f} -> {ap:.0f}   delta {dp:.0f}")
print(f"generation tokens  {bg:.0f} -> {ag:.0f}   delta {dg:.0f}")
if dp > 0:
    print(f"output-to-input ratio {dg/dp:.1f} to 1")
    print("High ratio means this request was decode-heavy.")
    print("Run B in block 4 inverts it on purpose.")
PY
  ;;

watch)
  # peak tracker: keeps the maximum of each gauge, Ctrl-C prints the peaks.
  # Start before each run so every run gets its own peaks.
  python3 - "$BASE" <<'EOF'
import re, sys, time, urllib.request
base = sys.argv[1]
names = ["kv_cache_usage_perc", "num_requests_running", "num_requests_waiting"]
peak = {n: 0.0 for n in names}
try:
    while True:
        txt = urllib.request.urlopen(base + "/metrics").read().decode()
        for n in names:
            for v in re.findall(rf"^vllm:{n}\{{[^}}]*\}} ([0-9.eE+-]+)$", txt, re.M):
                peak[n] = max(peak[n], float(v))
        print("\r" + "  ".join(f"{n}={peak[n]:.4g}" for n in names), end="", flush=True)
        time.sleep(0.5)
except KeyboardInterrupt:
    print("\nPEAKS:", peak)
EOF
  ;;

final)
  mkdir -p "$OUT" && cd "$OUT"
  metrics > metrics-final.txt
  { python3 -c "import vllm; print('vllm', vllm.__version__)" 2>/dev/null
    nvidia-smi --query-gpu=name,memory.total,driver_version --format=csv,noheader
    date -u +"captured %Y-%m-%dT%H:%M:%SZ"
  } > env.txt
  sed 's/{.*}//' metrics-final.txt | awk '{print $1}' | sort -u > metric-inventory.txt
  for d in /vllm-workspace/benchmarks /workspace .; do
    cp "$d"/w1_*.json "$OUT"/ 2>/dev/null || true
  done

  echo "=== Captured into $OUT ==="
  ls -la
  echo
  for f in env.txt metric-inventory.txt w1_*.json; do
    [ -f "$f" ] || continue
    echo "===== $f ====="; cat "$f"; echo
  done
  echo "Select-copy the above, or from your Mac over full SSH (TCP 22):"
  echo "  scp -P <port> root@<pod-ip>:$OUT/* <vault 20_Lab folder>"
  echo
  echo "Then Stop Pod, then Terminate (trash icon, appears once stopped), and"
  echo "confirm the Storage tab is empty. A stopped pod bills its disk at double rate."
  ;;

*)
  echo "Usage: bash w1_capture.sh {inventory|delta|watch|final}"
  exit 1
  ;;
esac
