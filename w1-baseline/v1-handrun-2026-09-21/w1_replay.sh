#!/usr/bin/env bash
# W1 replay, fully automated. Runs INSIDE the pod, on the W2 pod, which uses the
# same configuration as W1. Captures everything W1's hand-run missed.
#
#   export VLLM_KEY=<the key you set on this pod>
#   bash w1_replay.sh
#
# About 6 minutes. Writes one folder: /workspace/w1-replay-<UTC timestamp>/
# Nothing is typed by hand and nothing is copied by eye.

set -uo pipefail

BASE="${BASE:-http://localhost:8000}"
MODEL="${MODEL:-Qwen/Qwen2.5-7B-Instruct}"
KEY="${VLLM_KEY:?export VLLM_KEY first}"
OUT="/workspace/w1-replay-$(date -u +%Y%m%dT%H%M%SZ)"
PROMPTS="${PROMPTS:-200}"
CONC="${CONC:-30}"

mkdir -p "$OUT" || exit 1
cd "$OUT" || exit 1
exec > >(tee -a run.log) 2>&1

redact() { sed "s/$KEY/<redacted>/g"; }
snap()   { curl -s "$BASE/metrics" | grep -E "^vllm" | grep -v "_created" > "$1"; }
stamp()  { date -u +%s.%N; }
say()    { printf '\n=== %s ===\n' "$*"; }

say "0. Preflight"
served=$(curl -s "$BASE/v1/models" -H "Authorization: Bearer $KEY" \
         | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["data"][0]["id"])' 2>/dev/null)
if [ "$served" != "$MODEL" ]; then
  echo "ABORT: served model is '$served', expected '$MODEL'."
  echo "Fix the Start Command before replaying. Nothing was measured."
  exit 1
fi
echo "served model OK: $served"

{ python3 -c "import vllm; print('vllm', vllm.__version__)" 2>/dev/null || echo "vllm version unavailable"
  nvidia-smi --query-gpu=name,memory.total,driver_version --format=csv,noheader
  echo "replayed $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo "prompts=$PROMPTS concurrency=$CONC model=$MODEL"
} > env.txt
cat env.txt

say "1. Full metrics surface, idle"
snap metrics-00-idle.txt
sed 's/{.*}//' metrics-00-idle.txt | awk '{print $1}' | sort -u > metric-inventory.txt
echo "metric names: $(wc -l < metric-inventory.txt)"
grep '^vllm:cache_config_info' metrics-00-idle.txt > cache-config-info.txt \
  && echo "cache_config_info captured" || echo "cache_config_info ABSENT, note it"

for m in kv_cache_usage_perc num_requests_running num_requests_waiting \
         num_preemptions_total prefix_cache_hits_total prefix_cache_queries_total \
         prompt_tokens_total generation_tokens_total \
         time_to_first_token_seconds inter_token_latency_seconds; do
  printf "%-34s %s\n" "$m" "$(grep -q "vllm:$m" metrics-00-idle.txt && echo PRESENT || echo MISSING)"
done | tee ten-metric-check.txt

say "2. First generation"
snap metrics-01-before-firstgen.txt
curl -s "$BASE/v1/chat/completions" \
  -H "Authorization: Bearer $KEY" -H "Content-Type: application/json" \
  -d "{\"model\":\"$MODEL\",\"messages\":[{\"role\":\"user\",\"content\":\"Explain the KV cache in three sentences.\"}],\"max_tokens\":150}" \
  | python3 -m json.tool > first-generation-response.json
snap metrics-02-after-firstgen.txt
python3 - <<'EOF' | tee first-generation-deltas.txt
import re
def val(f, n):
    for l in open(f):
        m = re.match(rf"^vllm:{n}\{{[^}}]*\}} ([0-9.eE+-]+)$", l)
        if m: return float(m.group(1))
    return 0.0
for n in ("prompt_tokens_total", "generation_tokens_total"):
    b = val("metrics-01-before-firstgen.txt", n)
    a = val("metrics-02-after-firstgen.txt", n)
    print(f"{n}: {b:.0f} -> {a:.0f}  delta {a-b:.0f}")
EOF
python3 -c "import json; u=json.load(open('first-generation-response.json'))['usage']; print('usage:', u)" \
  | tee -a first-generation-deltas.txt

say "3. Background sampler"
cat > sampler.py <<'EOF'
import re, sys, time, urllib.request
base, out = sys.argv[1], sys.argv[2]
names = ["kv_cache_usage_perc","num_requests_running","num_requests_waiting","num_preemptions_total"]
with open(out, "w", buffering=1) as f:
    f.write("t," + ",".join(names) + "\n")
    while True:
        try:
            txt = urllib.request.urlopen(base + "/metrics", timeout=2).read().decode()
        except Exception:
            time.sleep(0.5); continue
        row = []
        for n in names:
            vs = [float(v) for v in re.findall(rf"^vllm:{n}\{{[^}}]*\}} ([0-9.eE+-]+)$", txt, re.M)]
            row.append(max(vs) if vs else 0.0)
        f.write(f"{time.time():.3f}," + ",".join(f"{v:g}" for v in row) + "\n")
        time.sleep(0.5)
EOF
python3 sampler.py "$BASE" samples.csv &
SAMPLER=$!
trap 'kill $SAMPLER 2>/dev/null' EXIT
sleep 2
echo "sampler pid $SAMPLER"

run_shape() {                     # name, input_len, output_len
  local tag="$1" inlen="$2" outlen="$3"
  say "Run $tag: $inlen in / $outlen out"
  snap "metrics-before-$tag.txt"
  local t0 t1
  t0=$(stamp)
  vllm bench serve \
    --backend openai --endpoint /v1/completions --base-url "$BASE" \
    --header "Authorization=Bearer $KEY" --model "$MODEL" \
    --dataset-name random --random-range-ratio 0 --ignore-eos --temperature 0 \
    --num-prompts "$PROMPTS" --max-concurrency "$CONC" --request-rate inf \
    --percentile-metrics ttft,tpot,itl,e2el --metric-percentiles 50,95,99 \
    --save-result --result-dir "$OUT" --result-filename "w1_${tag}.json" \
    2>&1 | redact | tee "bench-$tag.log" | sed -n '/Serving Benchmark Result/,/^====/p'
  t1=$(stamp)
  snap "metrics-after-$tag.txt"
  echo "$tag,$t0,$t1" >> windows.csv
}

say "4. The three shapes"
echo "tag,start,end" > windows.csv
run_shape A_decode_heavy   128 1024
run_shape B_prefill_heavy 4096   64
run_shape C_balanced       512  512

say "5. Final surface and per-run peaks"
snap metrics-99-final.txt
kill $SAMPLER 2>/dev/null; trap - EXIT; sleep 1

python3 - <<'EOF' | tee peaks.txt
import csv
rows = list(csv.DictReader(open("samples.csv")))
wins = list(csv.DictReader(open("windows.csv")))
cols = ["kv_cache_usage_perc","num_requests_running","num_requests_waiting","num_preemptions_total"]
print(f"{'run':<18}" + "".join(f"{c:>26}" for c in cols))
for w in wins:
    s, e = float(w["start"]), float(w["end"])
    sel = [r for r in rows if s <= float(r["t"]) <= e]
    peaks = [max((float(r[c]) for r in sel), default=0.0) for c in cols]
    print(f"{w['tag']:<18}" + "".join(f"{p:>26g}" for p in peaks) + f"   (n={len(sel)})")
EOF

python3 - <<'EOF' | tee counters.txt
import re
def get(f, n):
    for l in open(f):
        m = re.match(rf"^vllm:{n}\{{[^}}]*\}} ([0-9.eE+-]+)$", l)
        if m: return float(m.group(1))
    return 0.0
f = "metrics-99-final.txt"
names = ["prompt_tokens_total","generation_tokens_total","prefix_cache_queries_total",
         "prefix_cache_hits_total","num_preemptions_total"]
v = {n: get(f, n) for n in names}
for n in names: print(f"{n}: {v[n]:,.0f}")
if v["prefix_cache_queries_total"]:
    print(f"prefix cache hit rate: {v['prefix_cache_hits_total']/v['prefix_cache_queries_total']*100:.1f}%")
EOF

say "6. Verify and package"
for f in w1_A_decode_heavy.json w1_B_prefill_heavy.json w1_C_balanced.json; do
  python3 -c "
import json; d=json.load(open('$f'))
print('$f', 'completed=%d' % d['completed'], 'failed=%d' % d['failed'],
      'out_tok_s=%.0f' % d['output_throughput'], 'mean_ttft=%.1f' % d['mean_ttft_ms'])
assert d['completed'] == $PROMPTS and d['failed'] == 0, 'RUN NOT CLEAN'
"
done
grep -rl "$KEY" . 2>/dev/null && echo "WARNING: key found in output, do not commit" || echo "secret scan: clean"
cd /workspace && tar czf "$(basename "$OUT").tgz" "$(basename "$OUT")"
say "Done"
echo "Folder:  $OUT"
echo "Archive: /workspace/$(basename "$OUT").tgz"
echo
echo "Copy it off, from your Mac:"
echo "  scp -P <port> root@<pod-ip>:/workspace/$(basename "$OUT").tgz ."
echo
echo "Then carry on with W2. Do not terminate the pod yet."
