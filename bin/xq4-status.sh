#!/usr/bin/env bash
# strata-qwen4-xtx: kort overzicht - versie, service, live snelheid.
. "$(dirname "$(readlink -f "$0")")/xq4-lib.sh"
echo "fork          : $(git_s log -1 --format='%h %cs %s' 2>/dev/null)"
echo "run-config    : $RUN_CONFIG (context $(jq -r '._xq4.context // "-"' "$RUN_CONFIG" 2>/dev/null))"
echo "engine        : $(jq -c '{fork_commit,archs,geometry,rocm}' "$STRATA_DIR/build-qwen4/xq4-build.json" 2>/dev/null)"
echo "beelden       : $(jq -r 'if .vision then "aan (" + (.vision.threads|tostring) + " threads, max " + (.vision.max_tokens|tostring) + " beeldtokens)" else "uit" end' "$RUN_CONFIG" 2>/dev/null)"
echo "service       : $(systemctl is-active "$SERVICE") ($(systemctl is-enabled "$SERVICE" 2>/dev/null))"
st=$(curl -fsS -m 5 -H "$(auth_header)" "http://127.0.0.1:$PORT/v1/status" 2>/dev/null) && \
  echo "laatste vraag : $(printf '%s' "$st" | jq -c '.last_timings | {prompt_n, cache_n, prompt_per_second, predicted_per_second}' 2>/dev/null)"
