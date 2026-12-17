#!/usr/bin/env python3
"""strata-qwen4-xtx: ROCm (AMD's wheels in .venv), llama.cpp/rocWMMA bronnen en de Qwen4-engine voor gfx1100.

Draait met de python van de .venv van de fork-clone, als SERVICE_USER:
    <strata>/.venv/bin/python bin/xq4-engine.py <strata-dir>

Gebruikt setup.py van de fork als bibliotheek (dezelfde ROCm-keuze, dezelfde bronnen, dezelfde cmake-aanroep als
`./setup.sh --build`), want setup.py kent het Qwen4-model (-DSTRATA_GEOMETRY=q4_lite) niet. De CMake-opties zijn die uit
de README van de fork ("Reproduce it", plus de "Manual build"); het resultaat is <strata>/build-qwen4/strata en een stempel
build-qwen4/xq4-build.json met de ROCm-bibliotheekmappen (lib_dirs) voor het run-config.
"""
import importlib.util
import json
import os
import re
import subprocess
import sys
from pathlib import Path


def main():
    if len(sys.argv) != 2:
        sys.exit("gebruik: xq4-engine.py <strata-dir>")
    root = Path(sys.argv[1]).resolve()
    if not (root / "setup.py").is_file():
        sys.exit(f"geen setup.py in {root}")
    if Path(sys.prefix).resolve() != (root / ".venv").resolve():
        sys.exit(f"draai dit met {root}/.venv/bin/python (nu: {sys.executable})")
    os.chdir(root)
    sys.path.insert(0, str(root))                      # zoals `python setup.py`: de map van setup.py staat vooraan
    spec = importlib.util.spec_from_file_location("strata_setup", root / "setup.py")
    S = importlib.util.module_from_spec(spec)
    sys.modules["strata_setup"] = S
    spec.loader.exec_module(S)

    archs = ["gfx1100"]
    bdir = root / "build-qwen4"
    stamp = bdir / "xq4-build.json"
    head = subprocess.run(["git", "-C", str(root), "rev-parse", "HEAD"], capture_output=True, text=True, check=True).stdout.strip()
    floor = S.cpu_floor(S.cpu_info()[1])               # "" op een AVX2-CPU: de normale engine
    if floor == "unsupported":
        sys.exit("deze CPU heeft geen AVX2 (of een oudere ondergrens): geen engine beschikbaar")
    src = S.source_hash(S.ENGINE_SOURCES)
    meta = json.loads(stamp.read_text(encoding="utf-8")) if stamp.exists() else {}

    # ROCm eerst (installeert de wheels in .venv als ze er nog niet zijn), dan de bronnen
    rocm, dirs = S.rocm_root(archs)
    for sp in sorted({Path(p) for p in sys.path if p.endswith("site-packages")}):   # de fork-config van de maintainer noemt ook _rocm_sdk_core/lib
        core = sp / "_rocm_sdk_core" / "lib"
        if core.is_dir() and str(core) not in dirs:
            dirs.append(str(core))
    llama = S.get_llama_cpp()
    rocwmma = S.get_rocwmma()
    exe = bdir / S.EXE
    if meta.get("src") == src and meta.get("lib_dirs") == dirs and meta.get("isa_floor", "") == floor and exe.is_file():
        print(f"engine al gebouwd voor deze bron ({exe})")
        return 0

    libs = [str(Path(d).parent) for d in dirs[1:]]
    bitcode = next((p for p in (rocm / "lib" / "llvm" / "amdgcn" / "bitcode", rocm / "amdgcn" / "bitcode") if p.is_dir()),
                   rocm / "amdgcn" / "bitcode")
    os.environ.update({"HIP_PLATFORM": "amd", "HIP_COMPILER": "clang", "HIP_RUNTIME": "rocclr", "ROCM_PATH": str(rocm),
                       "HIP_PATH": str(rocm)})
    os.environ["LD_LIBRARY_PATH"] = os.pathsep.join(dirs + [os.environ.get("LD_LIBRARY_PATH", "")]).rstrip(os.pathsep)
    os.environ["PATH"] = os.pathsep.join([str(rocm / "bin"), str(rocm / "llvm" / "bin"), os.environ.get("PATH", "")])

    S.say(f"  De Qwen4-engine compileren ({archs[0]}; 10-30 minuten, eenmalig) ...")
    defs = ["-DSTRATA_GEOMETRY=q4_lite", "-DSTRATA_ENABLE_HIP=ON", "-DSTRATA_ENABLE_CUDA=OFF", "-DSTRATA_BUILD_TESTS=OFF",
            "-DSTRATA_PREFILL_MMQ=ON", "-DSTRATA_MMQ_KQUANTS=ON", "-DSTRATA_NATIVE_EXPERTS=ON", "-DSTRATA_Q6K_EXPERTS=ON",
            "-DCMAKE_HIP_ARCHITECTURES=" + ";".join(archs),
            f"-DCMAKE_HIP_COMPILER={rocm / 'llvm' / 'bin' / 'clang++'}", f"-DCMAKE_HIP_COMPILER_ROCM_ROOT={rocm}",
            "-DCMAKE_PREFIX_PATH=" + ";".join([str(rocm), *libs]),
            f"-DCMAKE_HIP_FLAGS=--rocm-path={rocm} --rocm-device-lib-path={bitcode}",
            f"-DSTRATA_GGML_DIR={llama}", f"-DSTRATA_ROCWMMA_INCLUDE_DIR={rocwmma / 'library' / 'include'}",
            *S.isa_floor_defs(floor, bdir, meta)]
    S.cmake_build(root, bdir, "strata", defs, None, "")
    if not exe.is_file():
        sys.exit(f"de build is klaar maar {exe} bestaat niet")
    # de binary moet de q4_lite-vorm hebben: een build met de verkeerde geometrie zou later vaag falen
    cache = (bdir / "CMakeCache.txt").read_text(encoding="utf-8", errors="ignore")
    if not re.search(r"^STRATA_GEOMETRY:[A-Z]+=q4_lite\s*$", cache, re.M):
        sys.exit("CMakeCache.txt zegt niet STRATA_GEOMETRY=q4_lite: " + str(bdir / "CMakeCache.txt"))
    stamp.write_text(json.dumps({"exe": str(exe), "lib_dirs": dirs, "rocm": str(rocm), "src": src, "fork_commit": head,
                                 "isa_floor": floor, "archs": archs, "geometry": "q4_lite"}, indent=1), encoding="utf-8")
    S.ok(f"engine gebouwd: {exe}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
