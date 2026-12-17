#!/usr/bin/env bash
# strata-qwen4-xtx: haalt alle nieuwe commits binnen (van de fork en van deze overlay) en bouwt opnieuw waar dat nodig is.
#   xq4-update              alles binnenhalen, bouwen waar nodig, service herstarten, meten
#   xq4-update --check      alleen tonen wat er nieuw is (verandert niets)
#   xq4-update --back       terug naar de fork-commit van vóór de laatste update
#   xq4-update --no-bench   zonder meting achteraf
#   xq4-update --force      doorgaan ook als de voorcontrole een probleem meldt (niet aanbevolen)
# Volgt de branch main van de fork (UPDATE_REF=<branch of commit> in xq4.conf wijzigt dat).
# Het bouwen duurt 20-50 minuten als de engine opnieuw moet; het draait los van je SSH-sessie (log: /var/log/xq4-update.log).
here=$(dirname "$(readlink -f "$0")")
. "$here/xq4-lib.sh"
need_root

MODE=update; BENCH=1; INNER=0; FORCE=0
for a in "$@"; do case "$a" in
  --check) MODE=check ;; --back) MODE=back ;; --no-bench) BENCH=0 ;; --inner) INNER=1 ;; --force) FORCE=1 ;;
  *) die "onbekende optie $a (kan: --check, --back, --no-bench, --force)" ;; esac; done
LOG=/var/log/xq4-update.log
UPDATE_REF="${UPDATE_REF:-main}"
PREV_FILE="$STATE_DIR/previous-fork-commit"

set_conf() {   # set_conf SLEUTEL WAARDE: zet of voegt toe in xq4.conf
  [ -f "$XQ4_CONF" ] || die "$XQ4_CONF bestaat niet: is dit al geïnstalleerd?"
  if grep -q "^$1=" "$XQ4_CONF"; then sed -i "s|^$1=.*|$1=$2|" "$XQ4_CONF"; else printf '%s=%s\n' "$1" "$2" >> "$XQ4_CONF"; fi
}

# ---- binnenste deel: draait los van de SSH-sessie (systemd-run) en schrijft in het log ----
if [ $INNER -eq 1 ]; then
  echo "=== update start $(date -Is)"
  if bash "${XQ4_BOOTSTRAP:-$here/xq4-bootstrap.sh}"; then
    [ $BENCH -eq 1 ] && { bash "${XQ4_BENCH:-$here/xq4-bench.sh}" || warn "de meting mislukte (de update zelf is gelukt)"; }
    ok "UPDATE KLAAR: $(git_s log -1 --format='%h %cs %s')"
  else
    echo "  FOUT UPDATE MISLUKT: opnieuw proberen = xq4-update; terug naar de vorige versie = xq4-update --back" >&2
    exit 1
  fi
  exit 0
fi

[ -d "$STRATA_DIR/.git" ] || die "nog niet geïnstalleerd ($STRATA_DIR ontbreekt): draai eerst het installatiecommando"

# ---- 1. deze overlay zelf bijwerken (en opnieuw starten als dit script veranderde) ----
if [ "$MODE" = update ] && [ -d "$XQ4_DIR/.git" ] && [ -z "$XQ4_REEXEC" ]; then
  sum_before=$(sha256sum "$here/xq4-update.sh" | cut -d' ' -f1)
  git -C "$XQ4_DIR" pull -q --ff-only </dev/null || die "git pull van de overlay mislukte (lokale wijzigingen in $XQ4_DIR?)"
  sum_after=$(sha256sum "$here/xq4-update.sh" | cut -d' ' -f1)
  if [ "$sum_before" != "$sum_after" ]; then XQ4_REEXEC=1 exec bash "$here/xq4-update.sh" "$@"; fi
fi

# ---- 2. wat is er nieuw? ----
git_s fetch -q --tags origin || die "fetch van de fork mislukte (netwerk?)"
cur=$(git_s rev-parse HEAD)
if [ "$MODE" = back ]; then
  [ -s "$PREV_FILE" ] || die "geen vorige versie bekend ($PREV_FILE ontbreekt): er is nog niet geüpdatet"
  target=$(cat "$PREV_FILE")
  git_s rev-parse -q --verify "$target^{commit}" >/dev/null || die "vorige commit $target niet gevonden in de clone"
  target_ref=$target
else
  if git_s rev-parse -q --verify "origin/$UPDATE_REF^{commit}" >/dev/null; then target_ref=$UPDATE_REF; tspec="origin/$UPDATE_REF"
  elif git_s rev-parse -q --verify "$UPDATE_REF^{commit}" >/dev/null; then target_ref=$UPDATE_REF; tspec="$UPDATE_REF"
  else die "UPDATE_REF '$UPDATE_REF' bestaat niet in $FORK_URL"; fi
  target=$(git_s rev-parse "$tspec^{commit}")
fi
built=$(jq -r '.fork_commit // empty' "$STRATA_DIR/build-qwen4/xq4-build.json" 2>/dev/null)
ov_behind=0; OV_CHANGED=0
ov_head=$(git -C "$XQ4_DIR" rev-parse HEAD 2>/dev/null); ov_dep=$(cat "$STATE_DIR/deployed-overlay-commit" 2>/dev/null)
[ -n "$ov_head" ] && [ "$ov_head" != "$ov_dep" ] && OV_CHANGED=1
[ -d "$XQ4_DIR/.git" ] && { git -C "$XQ4_DIR" fetch -q origin </dev/null 2>/dev/null; ov_behind=$(git -C "$XQ4_DIR" rev-list --count HEAD..'@{u}' 2>/dev/null || echo 0); }

say "fork: nu ${cur:0:8}  ->  ${target:0:8}   (gebouwde engine: ${built:0:8})"
if [ "$cur" != "$target" ]; then
  n=$(git_s rev-list --count "$cur..$target" 2>/dev/null || echo "?")
  [ "$MODE" = back ] || echo "  $n nieuwe commits in de fork:"
  [ "$MODE" = back ] || git_s log --format='    %h %cs %s' "$cur..$target" 2>/dev/null | cut -c1-150 | head -25
  [ "${n:-0}" -gt 25 ] 2>/dev/null && echo "    ... en $((n - 25)) oudere"
fi
[ "$ov_behind" -gt 0 ] && echo "  overlay: $ov_behind nieuwe commits (worden bij de update opgehaald)"

# ---- 2b. voorcontrole (alleen lezen): past de nieuwe fork-versie nog bij deze overlay? Dan breekt er na het bouwen niets ----
# 1) elke patch in patches/ moet erop passen (of al in de fork zitten); 2) de CMake-opties van xq4-engine.py en de opties van het
# profiel moeten in de nieuwe broncode nog bestaan (een hernoemde optie wordt anders stil genegeerd of laat de engine niet starten).
preflight() {   # preflight <commit>: 0 = alles past; anders een lijst van wat niet past
  local t=$1 bad=0 idx pf o f
  idx=$(as_user mktemp -u /tmp/xq4-idx.XXXXXX)
  if as_user env GIT_INDEX_FILE="$idx" git -C "$STRATA_DIR" read-tree "$t" 2>/dev/null; then
    for pf in "$XQ4_DIR"/patches/*.patch; do
      [ -f "$pf" ] || continue
      if as_user env GIT_INDEX_FILE="$idx" git -C "$STRATA_DIR" apply --cached --check "$pf" 2>/dev/null; then ok "patch past: $(basename "$pf")"
      elif as_user env GIT_INDEX_FILE="$idx" git -C "$STRATA_DIR" apply --cached --check -R "$pf" 2>/dev/null; then ok "patch zit al in de fork: $(basename "$pf")"
      else warn "PATCH PAST NIET op ${t:0:8}: $(basename "$pf") (de fork heeft die plek veranderd: de fix zou verdwijnen)"; bad=1; fi
    done
  else warn "kon de bronnen van ${t:0:8} niet lezen"; bad=1; fi
  as_user rm -f "$idx"
  for o in $(grep -oE '\-DSTRATA_[A-Z0-9_]+' "$here/xq4-engine.py" | sort -u | sed 's/^-D//'); do
    as_user git -C "$STRATA_DIR" grep -qF -e "$o" "$t" -- CMakeLists.txt cmake 2>/dev/null || { warn "bouwoptie $o bestaat niet meer in ${t:0:8}"; bad=1; }
  done
  for f in $(jq -r '(.args[]?, .user_args[]?) | select(startswith("--"))' "$XQ4_DIR/profiles/qwen4-1gpu.json" | sort -u); do
    as_user git -C "$STRATA_DIR" grep -qF -e "\"$f\"" "$t" -- src 2>/dev/null || { warn "engine-optie $f bestaat niet meer in ${t:0:8}"; bad=1; }
  done
  [ $bad -eq 0 ] && ok "voorcontrole: patches, bouwopties en engine-opties passen op ${t:0:8}"
  return $bad
}
PF_OK=0
if [ "$MODE" != back ] && [ "$cur" != "$target" ]; then
  say "voorcontrole van de nieuwe fork-versie (verandert niets)"
  preflight "$target" && PF_OK=1
  if [ $PF_OK -eq 0 ] && [ "$MODE" = update ] && [ $FORCE -eq 0 ]; then
    die "de nieuwe fork-versie past niet bij deze overlay (zie hierboven). Er is niets veranderd. Wacht op een overlay-update, of forceer met: xq4-update --force"
  fi
fi

need_build=0
[ "$cur" != "$target" ] && need_build=1
if [ -z "$built" ] || [ "${built:0:8}" != "${target:0:8}" ]; then need_build=1; fi
if [ "$MODE" = check ]; then
  if [ $need_build -eq 0 ] && [ "$ov_behind" -eq 0 ] && [ "$OV_CHANGED" -eq 0 ]; then ok "alles is up-to-date"; elif [ $need_build -eq 1 ]; then echo "  -> xq4-update haalt dit binnen en bouwt de engine opnieuw"; else echo "  -> xq4-update haalt de overlay-wijzigingen binnen"; fi
  exit 0
fi
[ "$OV_CHANGED" -eq 1 ] && echo "  overlay: nieuwe versie nog niet uitgerold (service en config worden opnieuw uitgerold)"
if [ "$MODE" = update ] && [ $need_build -eq 0 ] && [ "$ov_behind" -eq 0 ] && [ "$OV_CHANGED" -eq 0 ]; then ok "alles is al up-to-date"; exit 0; fi

# ---- 3. vastleggen en uitvoeren ----
install -d -m 0755 "$STATE_DIR"
[ "$cur" != "$target" ] && echo "$cur" > "$PREV_FILE"
if [ "$MODE" = back ]; then set_conf FORK_REF "$target"; else set_conf FORK_REF "$target_ref"; fi
ok "FORK_REF in $XQ4_CONF: $(grep '^FORK_REF=' "$XQ4_CONF")"

args=(--inner); [ $BENCH -eq 1 ] || args+=(--no-bench)
if ! command -v systemd-run >/dev/null 2>&1; then bash "$here/xq4-update.sh" "${args[@]}"; exit $?; fi
systemctl stop xq4-update 2>/dev/null; systemctl reset-failed xq4-update 2>/dev/null
install -d "$(dirname "$LOG")"; start=$(stat -c %s "$LOG" 2>/dev/null || echo 0)
systemd-run --unit=xq4-update --collect -p StandardOutput=append:"$LOG" -p StandardError=append:"$LOG" \
  /bin/bash "$here/xq4-update.sh" "${args[@]}" </dev/null >/dev/null || die "starten mislukte"
echo "update gestart (los van deze sessie). Log volgen; Ctrl+C stopt alleen het meekijken. Klaar = 'UPDATE KLAAR'."
pid=""; for _ in 1 2 3 4 5 6 7 8 9 10; do pid=$(systemctl show -p MainPID --value xq4-update 2>/dev/null); [ -n "$pid" ] && [ "$pid" != 0 ] && break; sleep 0.5; done
if [ -n "$pid" ] && [ "$pid" != 0 ]; then tail -c +$((start + 1)) -f --pid="$pid" "$LOG"; else tail -c +$((start + 1)) "$LOG"; fi
tail -c +$((start + 1)) "$LOG" | grep -q "UPDATE KLAAR" || die "de update is niet geslaagd: zie $LOG (terug: xq4-update --back)"
