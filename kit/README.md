# kit

Shared scripts for the study-plan labs, from W1 v2 on. Copy all of them to
`/workspace/kit/` on the pod.

| File | Runs where | Does |
|---|---|---|
| `lab_watch.py` | pod, terminal 2 | Polls `/metrics` every 0.5 s. Prints timestamped gauges and rates, and the runner's events in line. Saves `watch.csv`. |
| `lab_lib.sh` | pod, sourced | Timestamped events (`NEXT`, `SETTLE`, `START`, `END`), the benchmark wrapper, counter snapshots, key redaction, checks. |
| `w1_run.sh` | pod, terminal 1 | W1 v2 verbs: `preflight firstgen baseline rate cachedemo final all`. |
| `w2_run.sh` | pod, terminal 1 | W2 v2 verbs: `preflight`, `sweep B`, `sweep A`, `rate`, `final`, `all`, `lever`. |
| `lab_report.py` | Mac | Tables and charts from a captured week folder. `w1 <folder>` or `w2 <folder> [--extra lever/w2]`. |

Everything lands in `/workspace/lab/` on the pod: `events.tsv`, `watch.csv`, and one
folder per week. `final` tars each week to `/workspace/lab/<week>.tgz`.

Settings, as environment variables: `VLLM_KEY` (required), `SETTLE` idle seconds
before each run (W1 10, W2 5), `REPEATS` (3), `LAB_DIR` (`/workspace/lab`), `BASE`,
`MODEL`, `EXPECT_VLLM` (`0.29.0`), `EXPECT_GPU` (`H100`; warns if the pod's GPU differs),
`WK` (W1 only: the week folder, `w1`, or `w1_a100` for the A100 arm).

GPU: H100 SXM 80GB from 10 Nov 2026 for W1 to W4 and W8; reassess after W4.
`lab_report.py --rate` defaults to 3.99 (H100 SXM, Secure). `lab_report.py w1 w1 --vs w1_a100`
writes `w1_gpu_compare.md`, the same baseline on both GPUs.

`runpod_stock_log.csv` is the hourly RunPod stock log (9 to 12 Nov 2026), written by a
scheduled task.

Tested end to end on 30 Sep 2026 against a mock server imitating vLLM 0.29's metrics,
including a failed run and resume. Not yet run against vLLM itself.

For W3 onwards: write `wN_run.sh` on the same pattern (source `lab_lib.sh`, call
`bench` per run) and add a `report_wN` to `lab_report.py`.
