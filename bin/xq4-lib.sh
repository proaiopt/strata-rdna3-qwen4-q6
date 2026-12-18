#!/usr/bin/env bash
# strata-qwen4-xtx: gedeelde functies. Wordt ge-"source"d door de andere xq4-* scripts.
set -o pipefail

XQ4_SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
XQ4_NAME=strata-qwen4-xtx; CMD_PREFIX=xq4; STRATA_DIR_DEFAULT=/opt/ai/strata-qwen4; CONFLICTS=
FORK_URL_DEFAULT=https://github.com/nicejunjie/Strata-rdna3.git; FORK_REF_DEFAULT=main
# shellcheck disable=SC1091
[ -f "$XQ4_SELF_DIR/variant.env" ] && . "$XQ4_SELF_DIR/variant.env"
XQ4_CONF="${XQ4_CONF:-/etc/$XQ4_NAME/xq4.conf}"

# --- standaardwaarden (overschreven door xq4.conf) ---
STRATA_DIR=$STRATA_DIR_DEFAULT
DATA_DIR=/opt/ai/Strata-data
XQ4_DIR="$XQ4_SELF_DIR"
SERVICE_USER=strata
FORK_URL=$FORK_URL_DEFAULT
FORK_REF=$FORK_REF_DEFAULT
MODEL_REPO=unsloth/Qwen4-35B-A3B-GGUF
MODEL_QUANT=UD-Q6_K_XL
ENGRAM_QUANT=BF16
DRAFT_REPO=RadixArk/Qwen4-35B-A3B-Dflash2
DRAFT_REVISION=e2d573467f835d61d460885e34eb2b0fdd52f187
CONTEXT=491520
VRAM_RESERVE_MIB=512
VISION=yes
VISION_THREADS=auto
VISION_MAX_TOKENS=300
HOST=0.0.0.0
PORT=8080
API_KEY=
MEMORY_LIMIT_MIB=auto
UPDATE_SMOKE_TIMEOUT=1800
GFX=gfx1100

# shellcheck disable=SC1090
[ -f "$XQ4_CONF" ] && . "$XQ4_CONF"
[ -z "$API_KEY" ] && [ -r "/etc/$XQ4_NAME/api-key" ] && API_KEY="$(cat "/etc/$XQ4_NAME/api-key")"

MODEL_DIR=$DATA_DIR/qwen4-35b-a3b
SERVICE=$XQ4_NAME.service
RUNTIME_ENV=/etc/$XQ4_NAME/runtime.env
LOG_DIR=/var/log/$XQ4_NAME
STATE_DIR=/var/lib/$XQ4_NAME
RUN_CONFIG=$STRATA_DIR/strata-qwen4.json

c_b=$'\e[1m'; c_g=$'\e[32m'; c_y=$'\e[33m'; c_r=$'\e[31m'; c_0=$'\e[0m'
[ -t 1 ] || { c_b=; c_g=; c_y=; c_r=; c_0=; }
say()  { printf '%s\n' "${c_b}==>${c_0} $*"; }
ok()   { printf '%s\n' "  ${c_g}ok${c_0}  $*"; }
warn() { printf '%s\n' "  ${c_y}!!${c_0}  $*" >&2; }
die()  { printf '%s\n' "  ${c_r}FOUT${c_0} $*" >&2; exit 1; }

need_root() {
  [ "$(id -u)" -eq 0 ] || die "draai dit als root"
  # deze scripts horen in de container: op de Proxmox-host zouden ze er een gebruiker, mappen en pakketten bij zetten
  if [ -d /etc/pve ] && command -v pveversion >/dev/null 2>&1; then
    die "dit is de Proxmox-host: draai dit in de container"
  fi
}

as_user() {   # een commando als SERVICE_USER
  if [ "$(id -un)" = "$SERVICE_USER" ]; then "$@"; else runuser -u "$SERVICE_USER" -- "$@"; fi
}

git_s() { as_user git -C "$STRATA_DIR" "$@"; }   # git altijd als SERVICE_USER: geen root-bestanden in de clone

# de omgeving voor alles wat als SERVICE_USER draait (python in de .venv, downloads, bouwen)
user_env() {
  local home; home=$(getent passwd "$SERVICE_USER" | cut -d: -f6)
  printf '%s\n' "LANG=C.UTF-8" "PYTHONUNBUFFERED=1" "HOME=$home" \
    "PATH=$STRATA_DIR/.venv/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" \
    "ROCM_PATH=/var/empty/xq4-no-system-rocm" \
    "HF_HOME=$DATA_DIR/hf-cache" "HF_HUB_DISABLE_TELEMETRY=1" "PYTHONDONTWRITEBYTECODE=1"
  local v   # een proxy of eigen CA van de omgeving (als die er is) mee doorgeven
  for v in HTTPS_PROXY HTTP_PROXY NO_PROXY https_proxy http_proxy no_proxy SSL_CERT_FILE REQUESTS_CA_BUNDLE PIP_CERT CURL_CA_BUNDLE GIT_SSL_CAINFO; do
    [ -n "${!v:-}" ] && printf '%s=%s\n' "$v" "${!v}"
  done
}

user_run() {   # user_run <commando...>: als SERVICE_USER, met schone omgeving, vanuit de strata-map
  local envs=()
  mapfile -t envs < <(user_env)
  ( cd "$STRATA_DIR" && as_user env -i "${envs[@]}" "$@" )
}

auth_header() { [ -n "$API_KEY" ] && printf 'Authorization: Bearer %s' "$API_KEY" || printf 'X-None: 1'; }

wait_loaded() {   # wacht tot /health "loaded": true zegt (max $1 s)
  local t=${1:-600} i=0 body n
  while [ $i -lt "$t" ]; do
    body=$(curl -fsS -m 5 "http://127.0.0.1:$PORT/health" 2>/dev/null || true)
    case "$body" in *'"loaded": true'*|*'"loaded":true'*) return 0 ;; esac
    if ! systemctl is-active --quiet "$SERVICE"; then
      systemctl is-failed --quiet "$SERVICE" && return 2
    fi
    # Restart=on-failure: een crash tijdens het laden is "auto-restart", niet "failed" - ook dat telt als mislukt
    n=$(systemctl show -p NRestarts --value "$SERVICE" 2>/dev/null); [ "${n:-0}" -ge 1 ] 2>/dev/null && return 2
    sleep 5; i=$((i + 5))
  done
  return 1
}

smoke_test() {    # één korte greedy vraag; 0 als het antwoord "Paris" bevat
  local out
  out=$(curl -fsS -m 300 "http://127.0.0.1:$PORT/v1/chat/completions" -H "$(auth_header)" \
        -H 'Content-Type: application/json' \
        -d '{"messages":[{"role":"user","content":"What is the capital of France? Answer with one word."}],
             "max_tokens":64,"temperature":0,"reasoning_effort":"none"}' 2>&1) || { warn "smoke: $out"; return 1; }
  grep -qi 'paris' <<<"$out" && return 0
  warn "smoke: onverwacht antwoord: $(printf '%s' "$out" | head -c 400)"
  return 1
}

vision_build() {   # bouwt de beeldlezer (strata-vision, CPU) uit vendor/strata-vision: eigen Qwen-toren, geen llama.cpp, ~15 s
  local src="$XQ4_DIR/vendor/strata-vision/terminal/tools/vision" bd="$STRATA_DIR/build-vision"
  [ -f "$src/CMakeLists.txt" ] || die "vendor/strata-vision ontbreekt in $XQ4_DIR"
  rm -rf "$bd"
  user_run cmake -S "$src" -B "$bd" -G Ninja -DCMAKE_BUILD_TYPE=Release -DSTRATA_PORTABLE=OFF >/dev/null || return 1
  user_run cmake --build "$bd" --target strata-vision -j "$(nproc)" >/dev/null || return 1
  [ -x "$bd/bin/strata-vision" ]
}

vision_test() {   # beeldtest tegen de draaiende server; 0 = vier kleuren goed gelezen
  STRATA_PORT="$PORT" STRATA_API_KEY="$API_KEY" python3 "$XQ4_DIR/bin/xq4-vision-test.py"
}

apply_config() {   # schrijft het run-config + runtime.env voor systemd
  case "$VISION" in yes|no) ;; *) die "VISION moet yes of no zijn (nu: '$VISION', in $XQ4_CONF)" ;; esac
  user_run env XQ4_API_KEY="$API_KEY" python "$XQ4_DIR/bin/xq4-config.py" \
    --profile "$XQ4_DIR/profiles/qwen4-1gpu.json" --out "$RUN_CONFIG" \
    --strata-dir "$STRATA_DIR" --model-dir "$MODEL_DIR" --context "$CONTEXT" \
    --vram-reserve-mib "$VRAM_RESERVE_MIB" --memory-limit-mib "$MEMORY_LIMIT_MIB" \
    --vision "$VISION" --vision-threads "$VISION_THREADS" --vision-max-tokens "$VISION_MAX_TOKENS" \
    --host "$HOST" --port "$PORT" || die "xq4-config mislukte"
  install -d -m 0755 "/etc/$XQ4_NAME"
  cat > "$RUNTIME_ENV" <<EOR
# geschreven door $XQ4_NAME (apply_config) - niet met de hand aanpassen
STRATA_DIR=$STRATA_DIR
STRATA_CONFIG=$RUN_CONFIG
STRATA_HOST=$HOST
STRATA_PORT=$PORT
EOR
  chmod 0644 "$RUNTIME_ENV"
  ok "config: $RUN_CONFIG (context $CONTEXT)"
}
