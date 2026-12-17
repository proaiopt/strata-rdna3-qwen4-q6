#!/usr/bin/env bash
# strata-qwen4-xtx: draai dit op de PROXMOX-HOST, eenmalig per container:  bash set-memlock.sh CTID
# Zonder bestand (zelfde werking, voor CT 103), plakken als root op de host:
#   grep -q '^lxc.prlimit.memlock' /etc/pve/lxc/103.conf || sed -i '1i lxc.prlimit.memlock: unlimited' /etc/pve/lxc/103.conf
# Zet alleen de regel 'lxc.prlimit.memlock: unlimited' bovenaan de LXC-config (boven elke [sectie]). Kan terwijl de
# container uit staat; de regel werkt vanaf de volgende start. Geen stop/start, geen snapshot. Installeert niets op de host.
CT=${1:-}
die() { echo "FOUT: $*" >&2; exit 1; }
[[ "$CT" =~ ^[0-9]+$ ]] || die "gebruik: bash set-memlock.sh CTID"
CONF=/etc/pve/lxc/$CT.conf
[ -f "$CONF" ] || die "geen $CONF (draait dit op de Proxmox-host?)"
if grep -q '^lxc.prlimit.memlock:' "$CONF"; then echo "staat er al: $(grep '^lxc.prlimit.memlock:' "$CONF")"
else sed -i '1i lxc.prlimit.memlock: unlimited' "$CONF" && echo "memlock-regel toegevoegd bovenaan $CONF"; fi
