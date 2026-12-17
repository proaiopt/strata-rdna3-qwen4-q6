#!/usr/bin/env bash
# strata-qwen4-xtx: installeert de toolchain in de LXC (git, compiler, cmake, ninja, python, diagnose-tools).
. "$(dirname "$(readlink -f "$0")")/xq4-lib.sh"
need_root
export DEBIAN_FRONTEND=noninteractive
command -v apt-get >/dev/null || die "deze scripts verwachten Ubuntu/Debian (apt-get)"
PKGS=(git build-essential cmake ninja-build pkg-config
      python3 python3-venv python3-pip python3-dev
      curl wget ca-certificates gnupg jq rsync
      pciutils kmod procps psmisc lsof numactl util-linux iproute2 tmux less)
# locale: zonder deze blijven perl/apt waarschuwen
if ! locale -a 2>/dev/null | grep -qi '^en_US.utf8$'; then
  apt-get install -y -qq locales >/dev/null 2>&1 && sed -i 's/^# *en_US.UTF-8 UTF-8/en_US.UTF-8 UTF-8/' /etc/locale.gen \
    && locale-gen en_US.UTF-8 >/dev/null && update-locale LANG=en_US.UTF-8 >/dev/null 2>&1
fi
export LC_ALL=C.UTF-8
say "apt: pakketlijsten verversen"
apt-get update -qq || die "apt-get update mislukte"
say "toolchain installeren"
apt-get install -y -qq --no-install-recommends "${PKGS[@]}" >/dev/null || die "apt-get install mislukte"
python3 -c 'import sys, venv, ensurepip; sys.exit(0 if sys.version_info >= (3, 10) else 1)' || die "python3 >= 3.10 met venv en ensurepip is nodig"
ok "git $(git --version | awk '{print $3}'), gcc $(gcc -dumpversion), cmake $(cmake --version | head -1 | awk '{print $3}'), ninja $(ninja --version), python $(python3 -V | awk '{print $2}')"
