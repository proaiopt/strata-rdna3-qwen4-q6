#!/usr/bin/env python3
"""strata-qwen4-xtx: het model klaarmaken voor de Qwen4-engine (Qwen4-35B-A3B; quant en engram-precisie uit xq4.conf).

Draait met de python van de .venv van de fork-clone, als SERVICE_USER. Hervatbaar: elke stap heeft een eigen afrondmarkering
(<model-dir>/.xq4-done/<stap>); een onderbroken stap begint opnieuw, een klare stap wordt overgeslagen.

Stappen (de werkwijze uit upstream docs/QWEN4_35B.md, §2-3, en de README van de fork, "Reproduce it"):
  1 gguf      schijf 1 van de gekozen quant uit MODEL_REPO downloaden, plus de gekozen engram (map engram/ van dezelfde repo)
  2 split     qwen4_split_gguf.py: shard 1 -> qwen4-35b-a3b-trunk40.gguf (40 blokken, zonder MTP-blok)
  3 pack      iq_pack.py --compat-bf16 -> pack-trunk40/ (+ tokenizer/)
  4 profile   make_profile.py --no-base --n-layer 40 --n-expert 256 -> expert-profile.bin
  5 drafter   RadixArk DFlash2-checkpoint (vaste revisie, SHA-256 gecontroleerd) -> dflash2_pack.py -> *-q8_0.pack
  6 vocab     draft_vocab_full.bin = identiteitstabel van alle token-id's (int32)
  7 mmproj    mmproj-BF16.gguf (de beeldlezer, 0,9 GB) uit dezelfde repo, alleen met --vision yes
De PLE-tabel (per_layer_token_embd.weight, bij Unsloth "engram") is het gekozen bestand uit engram/ (BF16, Q8_0, Q5_1 of IQ4_NL): dat is
--ple-gguf. Schijf 2 van de quant (dezelfde tabel in de standaardprecisie van die quant) wordt niet gedownload en niet gebruikt.
Wisselt de quant ten opzichte van een eerdere run (model.json), dan worden trunk, pack en profiel opnieuw gemaakt; de drafter blijft.
Wisselt alleen de engram-precisie, dan wordt alleen de nieuwe engram gedownload (trunk en pack blijven) en worden de oude engram-bestanden verwijderd.
"""
import argparse
import hashlib
import json
import os
import re
import subprocess
import sys
import time
from pathlib import Path

# De DFlash2-revisie die upstream Strata vastpint (terminal/strata_control/drafting.py QWEN4_FILES): grootte + SHA-256.
PINNED_DRAFT_REVISION = "e2d573467f835d61d460885e34eb2b0fdd52f187"
PINNED_DRAFT_FILES = {
    "config.json": (2072, "62812584d0cb5a1824a8141d7996cd546a97df952fe785a8e6e0c07e96a0801f"),
    "model.safetensors": (790326352, "50dd263ecee4e8e8ec26c1a7c3d3b9630450305483c35cad2f4b60cb7ad3dc9d"),
}
N_VOCAB = 248320            # README van de fork: "the identity map of all 248,320 token ids (int32)"
GiB = 1 << 30


def log(msg):
    print(f"[xq4-model {time.strftime('%H:%M:%S')}] {msg}", flush=True)


def die(msg):
    print(f"FOUT: {msg}", file=sys.stderr, flush=True)
    sys.exit(1)


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(8 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def run(cmd, **kw):
    log("$ " + " ".join(str(c) for c in cmd))
    r = subprocess.run([str(c) for c in cmd], **kw)
    if r.returncode != 0:
        die(f"mislukt (exit {r.returncode}): {' '.join(str(c) for c in cmd)}")


def download(hf, model, repo, filename, **kw):
    """hf_hub_download met een regel per minuut in het log (de voortgangsbalk is uit: in een logbestand is die onleesbaar)."""
    import threading
    stop = threading.Event()

    def beat():
        while not stop.wait(60):
            cur = sum(p.stat().st_size for p in model.rglob("*.incomplete") if p.is_file())
            log(f"  download bezig: {cur / GiB:.1f} GiB binnen in het gedeeltelijke bestand")
    t = threading.Thread(target=beat, daemon=True)
    t.start()
    try:
        return hf.hf_hub_download(repo, filename, local_dir=str(model), **kw)
    finally:
        stop.set()


ENGRAM_CHOICES = ("BF16", "Q8_0", "Q5_1", "IQ4_NL")   # de bestanden in engram/ van unsloth/Qwen4-35B-A3B-GGUF
ENGRAM_QUANT = "BF16"


def pick_engram(files, quant=ENGRAM_QUANT):
    """Het ene engram-bestand van de gevraagde precisie in engram/ van de repo (bv. engram/Qwen4-35B-A3B-engram-Q8_0.gguf_file)."""
    c = [f for f in files if f.startswith("engram/") and quant in Path(f).name and not f.endswith((".md", ".py"))]
    if len(c) != 1:
        die(f"verwacht precies een {quant}-bestand in engram/, gevonden: {c or 'geen'}")
    return c[0]


def hub():
    try:
        import huggingface_hub  # noqa: F401
    except ImportError:
        log("huggingface_hub installeren in de .venv")
        run([sys.executable, "-m", "pip", "install", "--quiet", "--disable-pip-version-check", "huggingface_hub"])
    import huggingface_hub
    return huggingface_hub


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--strata-dir", required=True)
    ap.add_argument("--model-dir", required=True)
    ap.add_argument("--tools-dir", required=True, help="vendor/strata-tools van deze overlay")
    ap.add_argument("--repo", required=True)
    ap.add_argument("--quant", required=True)
    ap.add_argument("--engram-quant", default=ENGRAM_QUANT, choices=ENGRAM_CHOICES)
    ap.add_argument("--draft-repo", required=True)
    ap.add_argument("--draft-revision", required=True)
    ap.add_argument("--vision", default="yes", choices=("yes", "no"))
    a = ap.parse_args()

    strata, model, tools = Path(a.strata_dir).resolve(), Path(a.model_dir).resolve(), Path(a.tools_dir).resolve()
    py = sys.executable
    if Path(sys.prefix).resolve() != (strata / ".venv").resolve():
        die(f"draai dit met {strata}/.venv/bin/python (nu: {py})")
    for t in ("qwen4_split_gguf.py", "iq_pack.py", "make_profile.py", "strata_tokenizer.py"):
        if not (tools / t).is_file():
            die(f"{tools / t} ontbreekt")
    df2_pack_tool = strata / "tools" / "dflash2_pack.py"
    if not df2_pack_tool.is_file():
        die(f"{df2_pack_tool} ontbreekt in de fork-clone")
    model.mkdir(parents=True, exist_ok=True)
    done = model / ".xq4-done"
    done.mkdir(exist_ok=True)
    os.chdir(model)
    os.environ["PYTHONDONTWRITEBYTECODE"] = "1"
    os.environ["HF_HUB_DISABLE_PROGRESS_BARS"] = "1"
    trunk = model / "qwen4-35b-a3b-trunk40.gguf"
    pack = model / "pack-trunk40"
    profile = model / "expert-profile.bin"
    df2 = model / "dflash2-pack"
    df2_pack = df2 / "qwen4-35b-a3b-dflash2-q8_0.pack"
    vocab_bin = df2 / "draft_vocab_full.bin"

    # ---------------------------------------------------------------- 1 gguf
    hf = hub()
    api = hf.HfApi()
    files = api.list_repo_files(a.repo)
    shard_re = re.compile(r"-(\d{5})-of-(\d{5})\.gguf$")
    cand = []
    for f in files:
        name = Path(f).name
        m = shard_re.search(name)
        if m and a.quant in name and "mmproj" not in name.lower() and not name.lower().startswith("mtp"):
            cand.append((int(m.group(1)), int(m.group(2)), f))
    cand.sort()
    if not cand:
        die(f"geen GGUF-schijven met '{a.quant}' in {a.repo} (bestanden: {', '.join(files[:20])} ...)")
    total = {c[1] for c in cand}
    if len(total) != 1 or [c[0] for c in cand] != list(range(1, cand[0][1] + 1)):
        die(f"onvolledige of dubbele schijven voor {a.quant}: {[c[2] for c in cand]}")
    shards = [c[2] for c in cand]
    engram_f = pick_engram(files, a.engram_quant)
    infos = {i.path: i for i in api.get_paths_info(a.repo, [shards[0], engram_f])}
    sizes = {f: infos[f].size for f in (shards[0], engram_f)}
    log(f"schijf 1: {shards[0]} ({sizes[shards[0]] / GiB:.1f} GiB); engram: {engram_f} ({sizes[engram_f] / GiB:.1f} GiB)")
    if len(shards) > 1:
        log(f"schijf 2 ({shards[1]}) wordt overgeslagen: de PLE-tabel komt uit de {a.engram_quant}-engram")
    todo = [f for f in (shards[0], engram_f) if not (model / f).is_file() or (model / f).stat().st_size != sizes[f]]
    if todo:
        need = sum(sizes[f] for f in todo)
        free = os.statvfs(model).f_bavail * os.statvfs(model).f_frsize
        # download + trunk-GGUF (~ schijf 1) + pack + marge
        want = need + (sizes[shards[0]] if not trunk.exists() else 0) + 20 * GiB
        if free < want:
            die(f"te weinig schijfruimte in {model}: {free / GiB:.0f} GiB vrij, ~{want / GiB:.0f} GiB nodig")
        for f in todo:
            dst = model / f
            log(f"downloaden: {f}")
            download(hf, model, a.repo, f)
            if not dst.is_file() or dst.stat().st_size != sizes[f]:
                die(f"{dst}: grootte {dst.stat().st_size if dst.is_file() else 'geen'} != {sizes[f]}")
    (done / "gguf").write_text("ok\n")
    shard1 = model / shards[0]
    ple = model / engram_f
    for f in (shards[0], engram_f):
        if (model / f).stat().st_size != sizes[f]:
            die(f"{model / f} heeft niet de verwachte grootte {sizes[f]}")
        with open(model / f, "rb") as fh:
            if fh.read(4) != b"GGUF":
                (model / f).unlink(missing_ok=True)
                die(f"{f} is geen GGUF-bestand; verwijderd, draai opnieuw")

    # de engram moet de PLE-tabel bevatten (de engine heeft die als --ple-gguf nodig)
    sys.path.insert(0, str(tools))
    from _paths import gguf_lib
    gguf = gguf_lib()
    try:
        names = {t.name for t in gguf.GGUFReader(str(ple)).tensors}
    except Exception as e:                           # noqa: BLE001 - de lezer is hier alleen een controle
        die(f"{ple.name} lezen mislukte: {e}")
    if "per_layer_token_embd.weight" not in names:
        die(f"{ple.name} bevat per_layer_token_embd.weight niet: de engine heeft die als --ple-gguf nodig")
    log(f"PLE-tabel: {ple.name} ({a.engram_quant}-engram)")

    # een andere quant dan de vorige run: trunk, pack en profiel horen bij de oude quant (de afrondmarkeringen kennen de quant niet)
    prev = model / "model.json"
    if prev.is_file():
        try:
            old_q = json.loads(prev.read_text(encoding="utf-8")).get("quant")
        except Exception:                                # noqa: BLE001 - een kapot model.json is hier alleen een aanwijzing
            old_q = None
        if old_q and old_q != a.quant:
            import shutil
            log(f"quant gewijzigd ({old_q} -> {a.quant}): trunk, pack en profiel worden opnieuw gemaakt")
            trunk.unlink(missing_ok=True)
            shutil.rmtree(pack, ignore_errors=True)
            profile.unlink(missing_ok=True)
            for m in ("split", "pack", "profile"):
                (done / m).unlink(missing_ok=True)

    # ---------------------------------------------------------------- 2 split
    if not (done / "split").exists() or not trunk.is_file():
        trunk.unlink(missing_ok=True)
        run([py, tools / "qwen4_split_gguf.py", "--gguf", shard1, "--out", trunk])
        if not trunk.is_file() or trunk.stat().st_size < 10 * GiB:
            die(f"{trunk} is niet gemaakt of te klein")
        (done / "split").write_text("ok\n")
    else:
        log("split: klaar")

    # ---------------------------------------------------------------- 3 pack
    need_pack = [pack / "index.txt", pack / "native_experts.txt", pack / "tokenizer" / "vocab.json",
                 pack / "tokenizer" / "chat_template.jinja"]
    if not (done / "pack").exists() or not all(p.is_file() for p in need_pack):
        run([py, tools / "iq_pack.py", "--gguf", trunk, "--out", pack, "--compat-bf16"])
        miss = [str(p) for p in need_pack if not p.is_file()]
        if miss:
            die("de pack mist: " + ", ".join(miss))
        (done / "pack").write_text("ok\n")
    else:
        log("pack: klaar")

    # ---------------------------------------------------------------- 4 profile
    if not (done / "profile").exists() or not profile.is_file():
        run([py, tools / "make_profile.py", "--no-base", "--n-layer", "40", "--n-expert", "256", "--out", profile])
        if profile.stat().st_size < 1024:
            die(f"{profile} is te klein")
        (done / "profile").write_text("ok\n")
    else:
        log("profile: klaar")

    # ---------------------------------------------------------------- 5 drafter
    df2.mkdir(exist_ok=True)
    src = df2 / "src"
    src.mkdir(exist_ok=True)
    if not (done / "drafter").exists() or not df2_pack.is_file():
        pinned = a.draft_revision == PINNED_DRAFT_REVISION
        for name in ("config.json", "model.safetensors"):
            dst = src / name
            if not dst.is_file():
                log(f"downloaden: {a.draft_repo}@{a.draft_revision[:8]} {name}")
                download(hf, src, a.draft_repo, name, revision=a.draft_revision)
            if pinned:
                size, want = PINNED_DRAFT_FILES[name]
                if dst.stat().st_size != size or sha256(dst) != want:
                    dst.unlink(missing_ok=True)
                    die(f"{name}: grootte/SHA-256 komt niet overeen met de vastgepinde revisie; verwijderd, draai opnieuw")
                log(f"{name}: SHA-256 klopt")
            else:
                log(f"{name}: andere revisie dan upstream vastpint: niet gecontroleerd")
        cfg = json.loads((src / "config.json").read_text(encoding="utf-8"))
        vs = cfg.get("vocab_size")
        if vs != N_VOCAB:
            die(f"vocab_size in de drafter-config is {vs}, verwacht {N_VOCAB}")
        tmp = df2 / "qwen4-35b-a3b-dflash2-q8_0.pack.tmp"
        tmp.unlink(missing_ok=True)
        run([py, df2_pack_tool, src / "model.safetensors", src / "config.json", tmp])
        if not tmp.is_file() or tmp.stat().st_size < (100 << 20):
            die(f"de drafter-pack is niet gemaakt of te klein ({tmp})")
        os.replace(tmp, df2_pack)
        (done / "drafter").write_text("ok\n")
    else:
        log("drafter: klaar")

    # ---------------------------------------------------------------- 6 vocab
    if not vocab_bin.is_file() or vocab_bin.stat().st_size != N_VOCAB * 4:
        import numpy as np
        tmp = df2 / "draft_vocab_full.bin.tmp"
        np.arange(N_VOCAB, dtype="<i4").tofile(tmp)
        os.replace(tmp, vocab_bin)
        log(f"{vocab_bin.name}: {N_VOCAB} id's (int32)")

    # ---------------------------------------------------------------- 7 mmproj (beelden)
    mmproj = None
    if a.vision == "yes":
        # upstream docs/QWEN4_35B.md §10: Qwen4-35B-A3B levert mmproj-BF16.gguf (0,9 GB, qwen3vl_merger); alleen dat bestand wordt gebruikt
        cands = [f for f in files if Path(f).name.lower() == "mmproj-bf16.gguf"]
        if not cands:
            log("WAARSCHUWING: geen mmproj-BF16.gguf in " + a.repo + " (mmproj-bestanden: "
                + (", ".join(f for f in files if "mmproj" in f.lower()) or "geen") + "): beelden blijven uit")
        else:
            f = cands[0]
            size = {i.path: i for i in api.get_paths_info(a.repo, [f])}[f].size
            dst = model / f
            if not dst.is_file() or dst.stat().st_size != size:
                log(f"downloaden: {f} ({size / GiB:.2f} GiB)")
                download(hf, model, a.repo, f)
            if not dst.is_file() or dst.stat().st_size != size:
                die(f"{dst}: grootte {dst.stat().st_size if dst.is_file() else 'geen'} != {size}")
            with open(dst, "rb") as fh:
                if fh.read(4) != b"GGUF":
                    dst.unlink(missing_ok=True)
                    die(f"{f} is geen GGUF-bestand; verwijderd, draai opnieuw")
            mmproj = dst
            log(f"mmproj: {dst.name} ({size / GiB:.2f} GiB)")
    else:
        log("mmproj: overgeslagen (VISION=no)")

    (model / "model.json").write_text(json.dumps({"ple_gguf": str(ple), "trunk_gguf": str(trunk), "pack": str(pack),
                                                   "shards": [str(shard1)], "engram": str(ple), "engram_quant": a.engram_quant, "repo": a.repo, "quant": a.quant,
                                                   "draft_repo": a.draft_repo, "draft_revision": a.draft_revision,
                                                   "mmproj": str(mmproj) if mmproj else None}, indent=1) + "\n",
                                      encoding="utf-8")
    # een andere engram-precisie dan eerder (bv. Q8_0 -> BF16): de oude bestanden worden niet meer gebruikt en nemen schijfruimte in
    edir = model / "engram"
    if edir.is_dir():
        for f in sorted(edir.iterdir()):
            if f.is_file() and a.engram_quant not in f.name and any(q in f.name for q in ENGRAM_CHOICES):
                log(f"oude engram verwijderd: {f.name} ({f.stat().st_size / GiB:.1f} GiB)")
                f.unlink()
    log("model klaar")
    return 0


if __name__ == "__main__":
    sys.exit(main())
