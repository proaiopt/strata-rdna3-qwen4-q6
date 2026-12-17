#!/usr/bin/env bash
# strata-qwen4-xtx: alles achter elkaar, zonder tussenkomst (draait in de container; install.sh start dit).
#   1. installatie (xq4-bootstrap): fork, ROCm, Qwen4-engine, model, service, rooktest
#   2. meting van de standaardconfig (xq4-bench)
# Mislukt stap 1, dan is opnieuw draaien veilig: de bootstrap gaat verder waar hij stopte.
here=$(dirname "$(readlink -f "$0")")
. "$here/xq4-lib.sh"
need_root
chmod +x "$here"/*.sh "$here"/*.py "$here"/../host/*.sh 2>/dev/null   # via de GitHub-website geupload: geen uitvoerbit

say "AUTO 1/2: installatie"
bash "$here/xq4-bootstrap.sh" || die "installatie mislukte (zie hierboven; opnieuw starten gaat verder waar het stopte)"

say "AUTO 2/2: meting (± 10 min)"
bash "$here/xq4-bench.sh" || die "de meting mislukte"
ok "AUTO KLAAR."
