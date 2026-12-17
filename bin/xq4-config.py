#!/usr/bin/env python3
"""strata-qwen4-xtx: schrijft het run-config (strata-qwen4.json) uit profiles/qwen4-1gpu.json.

Het profiel is de 1-GPU-config van de fork (docs/qwen4/strata-qwen4-best-1gpu.json) met de paden ingevuld. Verschillen met het
bestand van de fork, alle drie omgevingsafhankelijk en niet snelheidsrelevant: de ROCm-bibliotheken komen als "lib_dirs" uit
de build (de fork schrijft een python3.13-pad), poort/host/sleutel, en --memory-limit-mib voor de gesprekscache in een LXC.
"""
import argparse
import json
import os
import sys
from pathlib import Path


def mem_limit(spec):
    if str(spec) == "0":
        return None
    if str(spec) == "auto":
        for line in open("/proc/meminfo", encoding="utf-8"):
            if line.startswith("MemTotal:"):
                return max(4096, int(line.split()[1]) // 1024 - 2048)
        return None
    return int(spec)


def fill(value, subst):
    if isinstance(value, str):
        for k, v in subst.items():
            value = value.replace(k, v)
        return value
    if isinstance(value, list):
        return [fill(v, subst) for v in value]
    if isinstance(value, dict):
        return {k: fill(v, subst) for k, v in value.items()}
    return value


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--profile", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--strata-dir", required=True)
    ap.add_argument("--model-dir", required=True)
    ap.add_argument("--context", required=True)
    ap.add_argument("--vram-reserve-mib", required=True)
    ap.add_argument("--memory-limit-mib", default="auto")
    ap.add_argument("--host", default="")
    ap.add_argument("--port", default="")
    ap.add_argument("--api-key", default=os.environ.get("XQ4_API_KEY", ""))
    ap.add_argument("--vision", default="yes", choices=("yes", "no"))
    ap.add_argument("--vision-threads", default="auto")
    ap.add_argument("--vision-max-tokens", default="300")
    a = ap.parse_args()

    strata, model = Path(a.strata_dir), Path(a.model_dir)
    info = json.loads((model / "model.json").read_text(encoding="utf-8"))   # geschreven door xq4-model.py
    build = json.loads((strata / "build-qwen4" / "xq4-build.json").read_text(encoding="utf-8"))   # geschreven door xq4-engine.py
    exe = Path(build["exe"])
    ctx = int(a.context)
    if ctx < 1024:
        sys.exit("CONTEXT moet minstens 1024 zijn")
    subst = {"@STRATA@": str(strata), "@MODEL@": str(model), "@PLE_GGUF@": info["ple_gguf"], "@CONTEXT@": str(ctx),
             "@VRAM_RESERVE_MIB@": str(int(a.vram_reserve_mib))}
    cfg = fill(json.loads(Path(a.profile).read_text(encoding="utf-8")), subst)

    # alles wat de engine nodig heeft moet er zijn: liever hier stoppen dan een start die midden in het laden faalt
    need = {"engine": exe, "pack index": model / "pack-trunk40" / "index.txt", "trunk GGUF": model / "qwen4-35b-a3b-trunk40.gguf",
            "PLE GGUF (engram)": Path(info["ple_gguf"]), "expert-profile": model / "expert-profile.bin",
            "tokenizer": model / "pack-trunk40" / "tokenizer" / "vocab.json",
            "chat template": model / "pack-trunk40" / "tokenizer" / "chat_template.jinja",
            "draft vocab": model / "dflash2-pack" / "draft_vocab_full.bin",
            "DFlash2 pack": model / "dflash2-pack" / "qwen4-35b-a3b-dflash2-q8_0.pack"}
    missing = [f"{what}: {p}" for what, p in need.items() if not Path(p).is_file()]
    if missing:
        sys.exit("ontbreekt:\n  " + "\n  ".join(missing))
    if Path(cfg["exe"]) != exe:
        sys.exit(f"exe in het profiel ({cfg['exe']}) is niet de gebouwde engine ({exe})")

    cfg["lib_dirs"] = [d for d in build["lib_dirs"] if d]
    if not cfg["lib_dirs"]:
        sys.exit("geen lib_dirs in build-qwen4/xq4-build.json")
    # beelden: de CPU-lezer (strata-vision, eigen Qwen-toren, geen llama.cpp) blijft in het RAM (~0,9 GB) en gebruikt geen VRAM,
    # zoals upstream docs/QWEN4_35B.md §10; de server zet zelf --vision bij de engine-argumenten
    vision_note = "uit (VISION=no)"
    vision_exe, mmproj = strata / "build-vision" / "bin" / "strata-vision", info.get("mmproj")
    if a.vision == "yes":
        if not mmproj or not Path(mmproj).is_file():
            vision_note = "uit: geen mmproj-bestand in " + str(model)
        elif not vision_exe.is_file():
            vision_note = f"uit: {vision_exe} ontbreekt"
        else:
            threads = int(a.vision_threads) if a.vision_threads != "auto" else min(16, len(os.sched_getaffinity(0)))
            if "--vision" not in cfg["args"]:
                cfg["args"].append("--vision")
            cfg["vision"] = {"exe": str(vision_exe), "mmproj": str(mmproj), "model": str(model / "qwen4-35b-a3b-trunk40.gguf"),
                             "gpu": False, "max_tokens": int(a.vision_max_tokens), "threads": max(1, threads)}
            vision_note = f"aan (CPU-lezer, {cfg['vision']['threads']} threads, max {cfg['vision']['max_tokens']} beeldtokens)"
    lim = mem_limit(a.memory_limit_mib)
    if lim and "vision" in cfg and str(a.memory_limit_mib) == "auto":
        lim = max(4096, lim - 1024)         # de lezer houdt ~0,9 GB RAM vast
    if lim:
        cfg["args"] += ["--memory-limit-mib", str(lim)]
    if a.host:
        cfg["host"] = a.host
    if a.api_key:
        cfg["api_key"] = a.api_key
    if a.port:
        cfg["port"] = int(a.port)
    cfg["_xq4"] = {"profile": "qwen4-1gpu", "context": ctx, "vision": "vision" in cfg}

    out = Path(a.out)
    tmp = out.with_name(out.name + ".tmp")
    tmp.write_text(json.dumps(cfg, indent=1) + "\n", encoding="utf-8")
    os.replace(tmp, out)
    print("  args " + " ".join(cfg["args"] + cfg.get("user_args", [])))
    print("  vision " + vision_note)
    return 0


if __name__ == "__main__":
    sys.exit(main())
