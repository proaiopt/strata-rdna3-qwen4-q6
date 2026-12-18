#!/usr/bin/env bash
# strata-qwen4-xtx: installatie in de LXC. Idempotent: opnieuw draaien maakt af wat nog ontbreekt.
#
#   1. toolchain (xq4-tools)           4. ROCm (AMD-wheels in .venv) + q4_lite-engine voor gfx1100 (xq4-engine.py)
#   2. gebruiker + mappen + controle   5. model: download, split, pack, profiel, DFlash2-drafter (xq4-model.py)
#   3. fork clonen op vaste commit     6. run-config, systemd-service, starten, rooktest
#      + tokenizer-vervanging + .venv
#
# Opties: --no-start (alles behalve starten), --skip-check
. "$(dirname "$(readlink -f "$0")")/xq4-lib.sh"
need_root
NO_START=0; SKIP_CHECK=0
for a in "$@"; do case "$a" in --no-start) NO_START=1 ;; --skip-check) SKIP_CHECK=1 ;; *) die "onbekende optie $a" ;; esac; done

install -d -m 0755 "/etc/$XQ4_NAME" "$LOG_DIR" "$STATE_DIR"
exec > >(tee -a "$LOG_DIR/bootstrap-$(date +%Y%m%d-%H%M%S).log") 2>&1
[ -f "$XQ4_CONF" ] || { cp "$XQ4_SELF_DIR/xq4.conf.example" "$XQ4_CONF"; warn "nieuw: $XQ4_CONF (standaardwaarden; pas aan en draai opnieuw als je wilt)"; }
chmod +x "$XQ4_DIR"/bin/*.sh "$XQ4_DIR"/bin/*.py "$XQ4_DIR"/host/*.sh 2>/dev/null
[ -d "$XQ4_DIR/.git" ] && git -C "$XQ4_DIR" config core.fileMode false   # anders blokkeert die chmod een latere git pull

say "1/6 toolchain"
"$XQ4_DIR/bin/xq4-tools.sh" || die "xq4-tools mislukte"

say "2/6 gebruiker $SERVICE_USER"
getent group render >/dev/null || groupadd -r render
getent group video  >/dev/null || groupadd -r video
id "$SERVICE_USER" >/dev/null 2>&1 || useradd -r -m -d "/home/$SERVICE_USER" -s /bin/bash "$SERVICE_USER"
usermod -aG render,video "$SERVICE_USER"
# de gid's van de doorgegeven devices (kunnen afwijken van de groepen van de container)
for d in /dev/kfd /dev/dri/renderD*; do
  [ -e "$d" ] || continue
  g=$(stat -c %g "$d"); gn=$(getent group "$g" | cut -d: -f1)
  [ -n "$gn" ] && usermod -aG "$gn" "$SERVICE_USER" || warn "$d heeft gid $g zonder groep in de container: zie host/proxmox-lxc.conf (gid=)"
done
mkdir -p "$(dirname "$STRATA_DIR")" "$DATA_DIR"
install -d -o "$SERVICE_USER" -g "$SERVICE_USER" "$MODEL_DIR"
chown "$SERVICE_USER:$SERVICE_USER" "$DATA_DIR"
ok "$(id "$SERVICE_USER")"
[ -z "$API_KEY" ] && [ "$HOST" != "127.0.0.1" ] && warn "geen API-sleutel: iedereen op het netwerk kan de server gebruiken (API_KEY= in $XQ4_CONF)"
[ $SKIP_CHECK -eq 1 ] || { say "controle"; "$XQ4_DIR/bin/xq4-check.sh" || die "los eerst de problemen hierboven op (of --skip-check)"; }

say "3/6 fork $FORK_URL @ $FORK_REF"
if [ -d "$STRATA_DIR" ] && [ ! -d "$STRATA_DIR/.git" ] && [ -n "$(ls -A "$STRATA_DIR" 2>/dev/null)" ]; then
  die "$STRATA_DIR bestaat en is geen git-clone: verplaats of verwijder die map (of zet STRATA_DIR= in $XQ4_CONF)"
fi
if [ ! -d "$STRATA_DIR/.git" ]; then
  install -d -o "$SERVICE_USER" -g "$SERVICE_USER" "$STRATA_DIR"
  as_user git clone -q "$FORK_URL" "$STRATA_DIR" || die "clone mislukte"
fi
git_s remote set-url origin "$FORK_URL"
git_s fetch -q --tags origin || die "fetch mislukte"
if git_s rev-parse -q --verify "origin/$FORK_REF^{commit}" >/dev/null; then ref="origin/$FORK_REF"; else ref="$FORK_REF"; fi
git_s rev-parse -q --verify "$ref^{commit}" >/dev/null || die "FORK_REF '$FORK_REF' bestaat niet in $FORK_URL"
git_s checkout -q -f --detach "$ref" || die "checkout van $ref mislukte"
# de vervanging van de tokenizer (upstream's versie met Qwen4-ondersteuning: de tokenizer van de fork kent ignore_merges niet)
as_user cp -a "$XQ4_DIR/files/." "$STRATA_DIR/" || die "overlay-bestanden kopiëren mislukte"
cmp -s "$XQ4_DIR/files/tools/strata_tokenizer.py" "$STRATA_DIR/tools/strata_tokenizer.py" || die "tokenizer-vervanging staat niet in $STRATA_DIR/tools"
ok "fork: $(git_s log -1 --format='%h %cs %s') + tokenizer-vervanging"
# patches op de fork-bron (patches/*.patch, op volgorde). De checkout hierboven zet de bron elke keer schoon, dus elke patch gaat er
# precies één keer op. Zit een patch al in de fork (omgekeerd toepasbaar), dan is hij overbodig. Past hij helemaal niet meer, dan stopt de
# installatie: zonder de fix zou de engine bij het parkeren van een gesprek kunnen crashen (XQ4_ALLOW_UNPATCHED=1 gaat er toch overheen).
for pf in "$XQ4_DIR"/patches/*.patch; do
  [ -f "$pf" ] || continue
  if git_s apply --check "$pf" 2>/dev/null; then
    git_s apply "$pf" || die "patch $(basename "$pf") toepassen mislukte"
    ok "patch toegepast: $(basename "$pf")"
  elif git_s apply --check -R "$pf" 2>/dev/null; then
    ok "patch zit al in de fork: $(basename "$pf")"
  elif [ "${XQ4_ALLOW_UNPATCHED:-0}" = 1 ]; then
    warn "patch $(basename "$pf") past niet op deze fork-versie: overgeslagen (XQ4_ALLOW_UNPATCHED=1)"
  else
    die "patch $(basename "$pf") past niet op deze fork-versie: de fix zou ontbreken. Terug naar de vorige versie: xq4-update --back"
  fi
done
if [ ! -x "$STRATA_DIR/.venv/bin/python" ] || ! "$STRATA_DIR/.venv/bin/python" -m pip --version >/dev/null 2>&1; then
  rm -rf "$STRATA_DIR/.venv"
  user_run python3 -m venv "$STRATA_DIR/.venv" || die "venv maken mislukte"
fi
user_run "$STRATA_DIR/.venv/bin/python" -m pip install -q --disable-pip-version-check -r "$STRATA_DIR/requirements.txt" || die "pip install -r requirements.txt mislukte"
ok "venv: $("$STRATA_DIR/.venv/bin/python" -V)"

STOPPED=()
for c in $CONFLICTS; do   # RAM/GPU vrijmaken: een andere Strata-installatie mag niet tegelijk draaien
  systemctl is-active -q "$c.service" 2>/dev/null && { systemctl stop "$c.service"; STOPPED+=("$c.service"); warn "$c.service gestopt (dezelfde GPU)"; }
done
trap 'rc=$?; if [ $rc -ne 0 ] && [ ${#STOPPED[@]} -gt 0 ]; then systemctl start "${STOPPED[@]}" && warn "${STOPPED[*]} weer gestart (installatie mislukt)"; fi' EXIT

say "4/6 ROCm + Qwen4-engine + beeldlezer (de eerste keer 20-50 minuten)"
user_run "$STRATA_DIR/.venv/bin/python" "$XQ4_DIR/bin/xq4-engine.py" "$STRATA_DIR" || die "engine bouwen mislukte (log hierboven; opnieuw draaien gaat verder)"
[ -x "$STRATA_DIR/build-qwen4/strata" ] || die "$STRATA_DIR/build-qwen4/strata ontbreekt"
ok "engine: $(jq -c '{fork_commit,archs,geometry,rocm}' "$STRATA_DIR/build-qwen4/xq4-build.json")"
if [ "$VISION" = yes ]; then
  if vision_build; then ok "beeldlezer: $STRATA_DIR/build-vision/bin/strata-vision (CPU, eigen Qwen-toren)"
  else warn "beeldlezer bouwen mislukte: de service start zonder beelden (VISION=no kan ook in $XQ4_CONF)"; fi
fi

say "5/6 model $MODEL_REPO $MODEL_QUANT + $ENGRAM_QUANT-engram (de eerste keer 1-2 uur: tot ~72 GB download + omzetten)"
user_run "$STRATA_DIR/.venv/bin/python" "$XQ4_DIR/bin/xq4-model.py" --strata-dir "$STRATA_DIR" --model-dir "$MODEL_DIR" \
  --tools-dir "$XQ4_DIR/vendor/strata-tools" --repo "$MODEL_REPO" --quant "$MODEL_QUANT" --engram-quant "$ENGRAM_QUANT" \
  --draft-repo "$DRAFT_REPO" --draft-revision "$DRAFT_REVISION" --vision "$VISION" || die "model voorbereiden mislukte (log hierboven; opnieuw draaien gaat verder)"

say "6/6 config en service"
apply_config
unit=/etc/systemd/system/$SERVICE
sed -e "s#^User=.*#User=$SERVICE_USER#; s#^Group=.*#Group=$SERVICE_USER#; s#^WorkingDirectory=.*#WorkingDirectory=$STRATA_DIR#" \
    -e "s#/etc/strata-qwen4-xtx/#/etc/$XQ4_NAME/#; s#^Description=.*#Description=Strata Qwen4-35B-A3B op RX 7900 XTX ($XQ4_NAME)#" \
    "$XQ4_DIR/systemd/strata-qwen4-xtx.service" > "$unit"
for c in $CONFLICTS; do sed -i "/^\[Unit\]/a Conflicts=$c.service" "$unit"; done
chmod 0644 "$unit"
systemctl daemon-reload
for c in $CONFLICTS; do   # een andere Strata-installatie op dezelfde GPU: niet meer automatisch starten (blijft geïnstalleerd)
  if systemctl is-enabled -q "$c.service" 2>/dev/null; then
    systemctl disable -q --now "$c.service"; warn "$c.service gestopt en uit autostart (terug: systemctl disable --now $SERVICE && systemctl enable --now $c.service)"
  fi
done
systemctl enable -q "$SERVICE"
cmds=()
for f in "$XQ4_DIR"/bin/xq4-*.sh; do
  n=$(basename "$f" .sh); [ "$n" = xq4-lib ] && continue
  ln -sf "$f" "/usr/local/bin/$CMD_PREFIX-${n#xq4-}"; cmds+=("$CMD_PREFIX-${n#xq4-}")
done
ok "commando's in /usr/local/bin: ${cmds[*]}"
if [ $NO_START -eq 1 ]; then ok "klaar (niet gestart): systemctl start $SERVICE"; exit 0; fi

systemctl restart "$SERVICE"
say "model laden (de eerste start duurt het langst; volg mee: journalctl -fu $SERVICE)"
if ! wait_loaded "$UPDATE_SMOKE_TIMEOUT"; then
  # de beeldlezer is nieuw in de Qwen4-engine van de fork: start de service met beelden niet, dan eenmalig zonder beelden
  if [ "$(jq -r '._xq4.vision' "$RUN_CONFIG" 2>/dev/null)" = true ]; then
    warn "de service laadde niet met beelden (journal: journalctl -u $SERVICE -n 100); nog één keer zonder beelden"
    journalctl -u "$SERVICE" -n 40 --no-pager 2>/dev/null | sed 's/^/      | /' >&2 || true
    systemctl stop "$SERVICE" 2>/dev/null || true
    VISION=no; apply_config
    systemctl restart "$SERVICE"
    wait_loaded "$UPDATE_SMOKE_TIMEOUT" || die "ook zonder beelden laadde het model niet: journalctl -u $SERVICE -n 200"
    warn "de service draait ZONDER beelden; de oorzaak staat in het journal hierboven. VISION=no staat nu alleen in het run-config, niet in $XQ4_CONF"
  else
    die "het model laadde niet binnen ${UPDATE_SMOKE_TIMEOUT}s: journalctl -u $SERVICE -n 200"
  fi
fi
smoke_test && ok "rooktest: antwoord bevat 'Paris'" || die "rooktest mislukte"
if [ "$(jq -r '._xq4.vision' "$RUN_CONFIG" 2>/dev/null)" = true ]; then
  if vision_test; then ok "beeldtest: vier kleuren goed gelezen"
  else warn "beeldtest mislukte (tekst werkt wel): beelden niet vertrouwen; uitzetten kan met VISION=no in $XQ4_CONF en $CMD_PREFIX-apply"; fi
fi
STOPPED=()   # gelukt: de andere installatie blijft uit
# het journal eerst in een variabele en dan met here-strings doorzoeken: 'cmd | grep -q' faalt onder pipefail (SIGPIPE) bij veel tekst
jr=$(journalctl -u "$SERVICE" --since "-30min" --no-pager 2>/dev/null || true)
if ! grep -qi 'DFlash2 drafter on' <<<"$jr"; then
  warn "'DFlash2 drafter on' niet gevonden in het journal: controleer of de drafter draait (zonder drafter is Qwen4 veel trager): journalctl -u $SERVICE | grep -i -e draft -e dflash"
else
  ok "DFlash2-drafter actief"
fi
if grep -q -e '--kv-grow is off' <<<"$jr"; then
  warn "--kv-grow staat uit (de engine meldt: $(grep -m1 -e '--kv-grow is off' <<<"$jr" | sed 's/^.*strata [a-z]*: //')): de hele context wordt dan bij het starten gereserveerd en minder experts passen in VRAM = trager"
fi
if grep -q 'WARNING: the expert cache holds' <<<"$jr"; then
  warn "niet alle 10.240 experts zitten in VRAM: $(grep -m1 'WARNING: the expert cache holds' <<<"$jr" | sed 's/^.*strata [a-z]*: //' | cut -c1-200)"
fi
# de eigen controle van de fork (alleen lezen: config, /proc, PCI-boom, startlog; raakt de GPU niet) - alleen ter info
mkdir -p "$STATE_DIR"; printf '%s\n' "$jr" > "$STATE_DIR/engine-start.log"
if [ -f "$STRATA_DIR/rdna3/doctor.py" ]; then
  say "controle door de fork (rdna3/doctor.py)"
  "$STRATA_DIR/.venv/bin/python" "$STRATA_DIR/rdna3/doctor.py" --config "$RUN_CONFIG" --log "$STATE_DIR/engine-start.log" 2>&1 | sed 's/^/  /' || true
fi
ip=$(hostname -I 2>/dev/null | awk '{print $1}')
echo
ok "Strata draait: http://${ip:-<lxc-ip>}:$PORT  (OpenAI: /v1, Anthropic: /v1/messages), Qwen4-35B-A3B, context $CONTEXT"
ok "meten kan altijd met: $CMD_PREFIX-bench"
git -C "$XQ4_DIR" rev-parse HEAD > "$STATE_DIR/deployed-overlay-commit" 2>/dev/null || true   # voor xq4-update: welke overlay-versie staat uitgerold
