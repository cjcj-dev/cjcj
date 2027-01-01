#!/usr/bin/env python3
"""sc_bcgate.py — self-compile bcgate: compile a COMPILER PACKAGE with the candidate (selfhost) and the
baseline (reference C++) cjc, compare emitted bitcode function-by-function. A FAR broader faithfulness
signal than the 113 single-file difftest corpus (packages exercise generics/casts/closures/imports/...).

Usage: python3 tests/gates/sc_bcgate.py <pkg> [<pkg2> ...] [--self PATH] [--timeout N] [--jobs K] [--no-cache]
  default --self = ./target/release/bin/cjc ; baseline = $CANGJIE_HOME/bin/cjc
Set SC_BCGATE_CACHE_DIR to override the workspace cache under target/.
Reuses bcgate.py's IR normalization (function-by-function, module-layout independent).
"""
import os, sys, subprocess, hashlib, tempfile, pathlib, importlib.util, json, re, shutil
from concurrent.futures import ThreadPoolExecutor

ROOT = pathlib.Path(__file__).resolve().parents[2]
CACHE_DIR = pathlib.Path(os.environ.get("SC_BCGATE_CACHE_DIR", ROOT / "target" / "sc_bcgate-cache"))

# reuse bcgate.py's normalization + function extraction
spec = importlib.util.spec_from_file_location("bcgate", str(ROOT / "tests" / "gates" / "bcgate.py"))
bg = importlib.util.module_from_spec(spec); spec.loader.exec_module(bg)
CANGJIE_HOME = bg.CANGJIE_HOME

def env():
    e = dict(os.environ)
    e["LD_LIBRARY_PATH"] = f"{CANGJIE_HOME}/third_party/llvm/lib:{CANGJIE_HOME}/runtime/lib/linux_x86_64_cjnative:{CANGJIE_HOME}/tools/lib:" + e.get("LD_LIBRARY_PATH", "")
    e["cjHeapSize"] = os.environ.get("cjHeapSize", "24GB"); e["CANGJIE_HOME"] = CANGJIE_HOME
    return e

def emit_pkg_funcs(compiler, pkg, workdir, e, timeout):
    d = workdir / hashlib.md5(compiler.encode()).hexdigest()[:8]
    d.mkdir(parents=True, exist_ok=True)
    cmd = [compiler, "--package", f"packages/{pkg}/src", "--module-name", "cjcj",
           "--import-path", "target/release", "--output-type=staticlib", "--save-temps", str(d),
           "-o", str(d / f"lib{pkg}.a")]
    return bg.compile_funcs(cmd, ROOT, d, e, timeout)

def hash_files(paths, relative_to):
    digest = hashlib.sha256()
    for path in sorted(paths):
        digest.update(str(path.relative_to(relative_to)).encode())
        digest.update(b"\0")
        with path.open("rb") as src:
            for chunk in iter(lambda: src.read(1024 * 1024), b""):
                digest.update(chunk)
    return digest.hexdigest()

def reference_cache_context(base_cc, e):
    version = subprocess.run(
        [base_cc, "--version"], env=e, capture_output=True, check=True
    ).stdout
    # Cached functions are normalized; a change to the normalizer invalidates the cache.
    norm_src = b""
    for f in ("cmpir.py", "bcgate.py"):
        try:
            norm_src += (pathlib.Path(__file__).resolve().parent / f).read_bytes()
        except OSError:
            pass
    return {
        "cangjie_home": str(pathlib.Path(CANGJIE_HOME).resolve()),
        "compiler_version_sha256": hashlib.sha256(version).hexdigest(),
        "normalizer_sha256": hashlib.sha256(norm_src).hexdigest(),
    }

def reference_cache_path(pkg, cache_context):
    source_root = ROOT / "packages" / pkg / "src"
    source_hash = hash_files((p for p in source_root.rglob("*") if p.is_file()), source_root)
    manifest = (ROOT / "packages" / pkg / "cjpm.toml").read_text(encoding="utf-8")
    dependency_section = manifest.partition("[dependencies]")[2].partition("\n[")[0]
    dependencies = re.findall(r'^\s*"([^"]+)"\s*=', dependency_section, re.MULTILINE)
    cjo_paths = []
    for name in dependencies:
        organization, package = name.split("::", 1)
        dependency_dir = ROOT / "target/release" / f"{package}@{organization}"
        cjo_paths.extend(dependency_dir.glob("*.cjo"))
    import_hash = hash_files(cjo_paths, ROOT / "target/release")
    key_data = dict(
        cache_context, package=pkg, source_hash=source_hash, import_cjo_hash=import_hash
    )
    key = hashlib.sha256(json.dumps(key_data, sort_keys=True).encode()).hexdigest()
    return CACHE_DIR / f"{key}.json"

def emit_reference_funcs(base_cc, pkg, workdir, e, timeout, cache_context):
    if cache_context is None:
        return emit_pkg_funcs(base_cc, pkg, workdir, e, timeout)
    try:
        cache_path = reference_cache_path(pkg, cache_context)
        with cache_path.open(encoding="utf-8") as src:
            cached = json.load(src)
            if isinstance(cached, dict) and cached and all(isinstance(v, str) and v for v in cached.values()):
                return cached, None
    except FileNotFoundError:
        pass
    except (OSError, subprocess.SubprocessError, json.JSONDecodeError):
        return emit_pkg_funcs(base_cc, pkg, workdir, e, timeout)
    funcs, error = emit_pkg_funcs(base_cc, pkg, workdir, e, timeout)
    if funcs is not None:
        CACHE_DIR.mkdir(parents=True, exist_ok=True)
        temporary = cache_path.with_suffix(f".{os.getpid()}.tmp")
        with temporary.open("w", encoding="utf-8") as dst:
            json.dump(funcs, dst, sort_keys=True, separators=(",", ":"))
        os.replace(temporary, cache_path)
    return funcs, error

def compile_pkg(base_cc, self_cc, pkg, workdir, e, timeout, cache_context):
    with ThreadPoolExecutor(max_workers=2) as pool:
        ref = pool.submit(emit_reference_funcs, base_cc, pkg, workdir / f"ref_{pkg}", e, timeout, cache_context)
        selfhost = pool.submit(emit_pkg_funcs, self_cc, pkg, workdir / f"self_{pkg}", e, timeout)
        return ref.result(), selfhost.result()

def main():
    args = sys.argv[1:]
    self_cc = str(ROOT / "target/release/bin/cjc")
    base_cc = f"{CANGJIE_HOME}/bin/cjc"; timeout = 600; jobs = 1; use_cache = True; pkgs = []
    i = 0
    while i < len(args):
        if args[i] == "--self": self_cc = args[i+1]; i += 2
        elif args[i] == "--timeout": timeout = int(args[i+1]); i += 2
        elif args[i] == "--jobs": jobs = int(args[i+1]); i += 2
        elif args[i] == "--no-cache": use_cache = False; i += 1
        else: pkgs.append(args[i]); i += 1
    if not pkgs:
        print("usage: sc_bcgate.py <pkg> [...]"); return 2
    if jobs < 1:
        print("--jobs must be at least 1", file=sys.stderr); return 2
    e = env(); wd = pathlib.Path(tempfile.mkdtemp(prefix="sc_bcgate_"))
    try:
        return _run(base_cc, self_cc, pkgs, wd, e, timeout, jobs, use_cache)
    finally:
        if os.environ.get("SC_BCGATE_KEEP_TMP") == "1":
            print(f"[sc_bcgate] kept temp dir: {wd}", file=sys.stderr)
        else:
            shutil.rmtree(wd, ignore_errors=True)


def _run(base_cc, self_cc, pkgs, wd, e, timeout, jobs, use_cache):
    cache_context = reference_cache_context(base_cc, e) if use_cache else None
    tot_id = tot_diff = tot_shared = 0
    failed = False
    with ThreadPoolExecutor(max_workers=jobs) as pool:
        results = list(pool.map(
            lambda pkg: compile_pkg(base_cc, self_cc, pkg, wd, e, timeout, cache_context), pkgs
        ))
    for pkg, ((rf, rerr), (sf, serr)) in zip(pkgs, results):
        if not rf or not sf:
            print(f"{pkg}: ERROR ref={rerr} self={serr}")
            failed = True
            continue
        shared = set(rf) & set(sf)
        ident = sum(1 for f in shared if rf[f] == sf[f])
        diff = len(shared) - ident
        only_ref = len(set(rf) - set(sf)); only_self = len(set(sf) - set(rf))
        tot_id += ident; tot_diff += diff; tot_shared += len(shared)
        pct = 100.0*ident/len(shared) if shared else 0
        print(f"{pkg}: shared={len(shared)} byte-identical={ident} ({pct:.1f}%) differing={diff} | only-ref={only_ref} only-self={only_self}")
        if diff or only_ref or only_self:
            failed = True
        difflist = [f for f in shared if rf[f] != sf[f]][:8]
        if difflist: print("   differing funcs:", ", ".join(d[:40] for d in difflist))
    if len(pkgs) > 1:
        pct = 100.0*tot_id/tot_shared if tot_shared else 0
        print(f"TOTAL: shared={tot_shared} byte-identical={tot_id} ({pct:.1f}%) differing={tot_diff}")
    return int(failed)

if __name__ == "__main__":
    sys.exit(main())
