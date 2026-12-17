#!/usr/bin/env bash
# strata-qwen4-xtx: meet de draaiende server (prompt- en decode-snelheid, verse prompts zonder cache).
#   xq4-bench.sh [--sizes 4k,16k,48k] [--runs 3]
# Alleen het actieve profiel (de standaardconfig). Resultaten: /var/lib/strata-qwen4-xtx/bench/<datum>/.
. "$(dirname "$(readlink -f "$0")")/xq4-lib.sh"
need_root
big=$((CONTEXT / 1024 * 3 / 4)); SIZES=4k,16k,${big}k; RUNS=3
[ "$big" -gt 16 ] || SIZES=4k,$((big > 4 ? big : 4))k
while [ $# -gt 0 ]; do
  case "$1" in --sizes) SIZES="$2"; shift ;; --runs) RUNS="$2"; shift ;; *) die "onbekende optie $1" ;; esac; shift
done
systemctl is-active -q "$SERVICE" || die "$SERVICE draait niet (systemctl start $SERVICE)"
dir="$STATE_DIR/bench/$(date +%Y%m%d-%H%M%S)"; install -d "$dir"
{ echo "datum: $(date -Is)"; echo "fork: $(git_s log -1 --format='%h %s')"
  echo "engine: $(jq -c . "$STRATA_DIR/build-qwen4/xq4-build.json" 2>/dev/null)"
  echo "model: $MODEL_REPO $MODEL_QUANT, context $CONTEXT"; grep -m1 'model name' /proc/cpuinfo
  echo "RAM: $(awk '/MemTotal/{print int($2/1048576)" GiB"}' /proc/meminfo)"; } > "$dir/machine.txt"
STRATA_API_KEY="$API_KEY" python3 "$XQ4_DIR/bin/xq4-bench.py" --url "http://127.0.0.1:$PORT" --label qwen4 \
  --out "$dir/results.jsonl" --sizes "$SIZES" --runs "$RUNS" | tee "$dir/summary.txt"
ok "resultaten: $dir"
