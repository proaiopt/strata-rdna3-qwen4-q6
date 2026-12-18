#!/usr/bin/env bash
# strata-qwen4-xtx: controleer of de LXC klaar is voor Qwen4-35B-A3B op een RX 7900 XTX. Verandert niets.
. "$(dirname "$(readlink -f "$0")")/xq4-lib.sh"
fails=0
bad() { warn "$*"; fails=$((fails + 1)); }

say "container"
ok "virtualisatie: $(systemd-detect-virt -c 2>/dev/null || echo onbekend); kernel $(uname -r) (= de Proxmox-host: amdgpu/KFD komen van daar)"
. /etc/os-release; ok "OS: $PRETTY_NAME, $(nproc) CPU's"
grep -q avx2 /proc/cpuinfo && ok "CPU: AVX2$(grep -q avx512f /proc/cpuinfo && echo ' + AVX-512')" || bad "CPU zonder AVX2"

say "GPU-toegang"
if [ -e /dev/kfd ]; then
  ls -l /dev/kfd | awk '{print "  ok  /dev/kfd " $1 " " $3 ":" $4}'
else bad "/dev/kfd ontbreekt: geef het door in de LXC-config (host/proxmox-lxc.conf)"; fi
rn=$(ls /dev/dri/renderD* 2>/dev/null | head -1)
[ -n "$rn" ] && ls -l /dev/dri/ | sed 's/^/      /' || bad "/dev/dri/renderD* ontbreekt"
if id "$SERVICE_USER" >/dev/null 2>&1; then
  for d in /dev/kfd $rn; do
    [ -e "$d" ] || continue
    if runuser -u "$SERVICE_USER" -- test -r "$d" -a -w "$d" 2>/dev/null; then ok "$SERVICE_USER kan $d openen"
    else bad "$SERVICE_USER kan $d niet openen: gid van het device ($(stat -c %g "$d")) moet render/video in de container zijn"; fi
  done
fi
n=0
for node in /sys/class/kfd/kfd/topology/nodes/*; do
  [ -f "$node/properties" ] || continue
  gid=$(awk '/gfx_target_version/{print $2}' "$node/properties"); [ "${gid:-0}" = 0 ] && continue
  n=$((n + 1))
  ok "KFD node $(basename "$node"): gfx_target_version $gid ($([ "$gid" = 110000 ] && echo 'gfx1100 = RX 7900 XT/XTX/GRE' || echo 'andere kaart'))"
  [ "$gid" = 110000 ] || bad "dit is geen gfx1100: deze installatie is alleen voor de RX 7900 XT/XTX"
done
[ "$n" -ge 1 ] || bad "geen GPU in /sys/class/kfd (amdgpu niet geladen op de host, of /dev/kfd niet doorgegeven)"
[ "$n" -le 1 ] || warn "$n GPU's zichtbaar: de config gebruikt er één (GPU 0)"
for card in /sys/class/drm/card*/device; do
  [ -f "$card/vendor" ] && [ "$(cat "$card/vendor")" = 0x1002 ] || continue
  vr=$(cat "$card/mem_info_vram_total" 2>/dev/null)
  ok "$(basename "$(readlink -f "$card")"): VRAM $((${vr:-0} >> 20)) MiB; PCIe $(cat "$card/current_link_speed" 2>/dev/null) x$(cat "$card/current_link_width" 2>/dev/null)"
done

say "geheugen"
mt=$(awk '/MemTotal/{print int($2/1048576)}' /proc/meminfo)
ok "MemTotal ${mt} GiB"
# RAM-behoefte: de engram wordt met --ple-io ram vergrendeld (SSD blijft ongebruikt). Daarbovenop komt wat het proces nodig heeft:
# gemeten op een 7900 XTX met UD-Q6_K_XL en de Q8_0-engram (20,1 GiB vergrendeld): service-piek 34,9 GiB na een meting tot 333K context,
# dus ~15 GiB zonder engram (proces, beeldlezer, K/V, RAM-deel van de experts, bestandscache). Daar komt ~8 GiB bij voor de gesprekscache
# (tot 8 GiB, niet gemeten). Minimum = engram + 24; aanbevolen = minimum + 8 lucht voor kernel en paginacache.
case "$ENGRAM_QUANT" in BF16) eg=39;; Q8_0) eg=21;; Q5_1) eg=15;; IQ4_NL) eg=11;; *) eg=39;; esac
extra=24
need_ram=$((eg + extra)); good_ram=$((need_ram + 8))
if [ "$mt" -lt "$need_ram" ]; then
  bad "minder dan $need_ram GiB RAM in de container (nu $mt): de $ENGRAM_QUANT-engram (~$eg GiB) wordt met --ple-io ram in RAM vergrendeld, zodat de SSD nooit belast wordt; daarbovenop komen proces + beeldlezer, de K/V (boven ~64K context), de gesprekscache (tot 8 GiB) en het RAM-complement van de experts die niet in het VRAM passen. Geef de LXC meer RAM (aanbevolen: $good_ram GiB of meer)"
elif [ "$mt" -lt "$good_ram" ]; then
  warn "$mt GiB RAM haalt het minimum ($need_ram GiB) maar niet de aanbeveling ($good_ram GiB): bij lange contexten en een volle gesprekscache is er weinig lucht"
fi
ml1=$(awk '/Max locked memory/{print $5}' /proc/1/limits 2>/dev/null)
if [ "$ml1" = unlimited ]; then ok "memlock (container-init): unlimited"
else bad "memlock van de container = ${ml1:-?}: zet op de Proxmox-host 'lxc.prlimit.memlock: unlimited' in /etc/pve/lxc/<CTID>.conf en herstart de container"; fi
ca=$(cat /proc/sys/vm/compact_unevictable_allowed 2>/dev/null)
if [ "$ca" = 0 ]; then ok "vm.compact_unevictable_allowed=0 (hostinstelling): het vergrendelde expert-gebied wordt niet verplaatst"
elif [ -n "$ca" ]; then warn "vm.compact_unevictable_allowed=$ca (hostinstelling): de kernel mag het vergrendelde expert-gebied verplaatsen en elke verplaatsing stopt de GPU-queues 0,4-1,4 s; zet op de Proxmox-host: echo 'vm.compact_unevictable_allowed = 0' > /etc/sysctl.d/60-strata-compaction.conf && sysctl --system"; fi
sw=$(awk '/SwapTotal/{print int($2/1048576)}' /proc/meminfo); [ "$sw" -eq 0 ] && ok "geen swap" || warn "swap ${sw} GiB: zet swap: 0 voor de LXC"

say "opslag"
mkdir -p "$DATA_DIR" "$(dirname "$STRATA_DIR")" 2>/dev/null
fs=$(findmnt -no FSTYPE,SOURCE -T "$DATA_DIR" 2>/dev/null); ok "$DATA_DIR op: $fs"
df -h "$DATA_DIR" | tail -1 | awk '{print "  ok  vrij: " $4 " van " $2}'
avail=$(df -Pk "$DATA_DIR" | awk 'NR==2{print int($4/1048576)}')
# fris: ROCm + build + OS ~25 GB, schijf 1 van de quant en de trunk-kopie daarvan (2 x), de engram, marge. Met model.json (al geïnstalleerd) alleen marge.
case "$MODEL_QUANT" in *Q6_K_XL*) sh1=31;; *) sh1=36;; esac
case "$ENGRAM_QUANT" in BF16) egd=41;; Q8_0) egd=22;; Q5_1) egd=16;; IQ4_NL) egd=12;; *) egd=41;; esac
if [ -f "$MODEL_DIR/model.json" ]; then need=20; else need=$((25 + 2 * sh1 + egd + 10)); fi
[ "${avail:-0}" -ge $need ] || bad "minder dan ~$need GB vrij op $DATA_DIR (nu ${avail:-?} GB): vergroot de rootfs van de container"

say "software"
for t in git gcc cmake ninja python3 curl jq; do
  command -v $t >/dev/null && ok "$t $($t --version 2>&1 | head -1 | grep -oE '[0-9]+\.[0-9]+(\.[0-9]+)?' | head -1)" || bad "$t ontbreekt (xq4-tools.sh)"
done
echo
[ $fails -eq 0 ] && ok "geen blokkerende problemen" || { warn "$fails blokkerend(e) probleem/problemen"; exit 1; }
