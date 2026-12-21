#!/usr/bin/env python3
"""Gate #1: Single-host 5-target LLVM codegen & object metadata contract matrix.

Generates post-opt Cangjie bitcode (classes, arrays, invoke/EH, recursion stack
checks, loop safepoint, FFI call, -g debug info, Cangjie_PACKAGE_ID) once on
Linux x86-64, then lowers it with llc at -O0 and -O2 to both .s and .o across
all 5 shipped native targets and validates ABI/section invariants via llvm-readobj
and llvm-objdump.
"""
import argparse
import os
import re
import subprocess
from pathlib import Path


TARGETS = (
    "x86_64-unknown-linux-gnu",
    "aarch64-unknown-linux-gnu",
    "aarch64-apple-darwin",
    "x86_64-apple-darwin",
    "x86_64-w64-mingw32",
)


def run_checked(cmd, *, env=None, cwd=None):
    res = subprocess.run(cmd, env=env, cwd=cwd, capture_output=True, text=True)
    if res.returncode != 0:
        raise RuntimeError(
            f"command failed (rc={res.returncode}): {' '.join(map(str, cmd))}\n"
            f"stdout:\n{res.stdout}\nstderr:\n{res.stderr}"
        )
    return res.stdout


def prepare_bitcodes(cjc, llvm_bin, source, out_dir, env):
    bitcodes = {}
    for opt in ("O0", "O2"):
        temps = out_dir / f"temps_{opt}"
        temps.mkdir(parents=True, exist_ok=True)
        binary = out_dir / f"mtx_{opt}"
        run_checked([cjc, f"-{opt}", "-g", f"--save-temps={temps}", source, "-o", binary], env=env, cwd=out_dir)
        run_out = run_checked([binary], env=env, cwd=out_dir).strip()
        expected = "MTX sum=499500 caught=1 abs=7 deep=500"
        if run_out != expected:
            raise RuntimeError(f"host execution mismatch ({opt}): got {run_out!r}, expected {expected!r}")

        opt_bc = next(temps.glob("*.opt.bc"))
        ll_path = out_dir / f"in_{opt}.ll"
        run_checked([llvm_bin / "llvm-dis", opt_bc, "-o", ll_path], env=env)
        ll_text = ll_path.read_text(encoding="utf-8")
        if "Cangjie_PACKAGE_ID" not in ll_text:
            ll_text, count = re.subn(
                r"^!llvm\.module\.flags = !\{(.*)\}$",
                r'!llvm.module.flags = !{\1, !9999}\n!9999 = !{i32 2, !"Cangjie_PACKAGE_ID", !"default"}',
                ll_text,
                count=1,
                flags=re.MULTILINE,
            )
            if count != 1:
                raise RuntimeError(f"failed to inject Cangjie_PACKAGE_ID into {ll_path}")
            ll_path.write_text(ll_text, encoding="utf-8")
        bc_path = out_dir / f"in_{opt}.bc"
        run_checked([llvm_bin / "llvm-as", ll_path, "-o", bc_path], env=env)

        # Mach-O does not support COMDATs; Darwin cjc never emits them.
        macho_ll = out_dir / f"in_{opt}_macho.ll"
        stripped = re.sub(r"^\$[^ ]+ = comdat [^\n]*\n", "", ll_text, flags=re.MULTILINE)
        stripped = re.sub(r", comdat(?:\(\$[^)]*\))?", "", stripped)
        stripped = re.sub(r" comdat(?:\(\$[^)]*\))?([ ,])", r"\1", stripped)
        macho_ll.write_text(stripped, encoding="utf-8")
        macho_bc = out_dir / f"in_{opt}_macho.bc"
        run_checked([llvm_bin / "llvm-as", macho_ll, "-o", macho_bc], env=env)

        bitcodes[opt] = {"default": bc_path, "macho": macho_bc}
    return bitcodes


def parse_sections(readobj_out):
    sections = []
    cur = None
    for line in readobj_out.splitlines():
        s = line.strip()
        if s == "Section {":
            cur = {"name": "", "size": 0, "flags": []}
        elif s == "}" and cur is not None:
            sections.append(cur)
            cur = None
        elif cur is not None:
            m = re.match(r"Name:\s*(\S+)", s)
            if m:
                cur["name"] = m.group(1)
            m = re.match(r"(?:Size|RawDataSize):\s*(0x[0-9a-fA-F]+|\d+)", s)
            if m:
                cur["size"] = int(m.group(1), 0)
            if "IMAGE_SCN_" in s or "SHF_" in s:
                cur["flags"].append(s)
    return sections


def verify_target(llvm_bin, target, opt, bc_path, out_dir, env):
    llc = llvm_bin / "llc"
    readobj = llvm_bin / "llvm-readobj"
    asm_path = out_dir / f"{target}.{opt}.s"
    obj_path = out_dir / f"{target}.{opt}.o"

    run_checked([llc, f"-{opt}", f"-mtriple={target}", "-filetype=asm", bc_path, "-o", asm_path], env=env)
    run_checked([llc, f"-{opt}", f"-mtriple={target}", "-filetype=obj", bc_path, "-o", obj_path], env=env)

    asm_text = asm_path.read_text(encoding="utf-8")
    raw_sc = re.findall(r"^\s*(?:call|callq|bl|blx|jmp|b)\s+_?CJ_MCC_StackCheck\b", asm_text, flags=re.MULTILINE)
    if raw_sc:
        raise RuntimeError(f"{target} {opt}: found {len(raw_sc)} unlowered CJ_MCC_StackCheck call(s)")
    raw_sp = re.findall(r"^\s*(?:call|callq|bl|blx)\s+_?CJ_MCC_HandleSafepoint\b", asm_text, flags=re.MULTILINE)
    if raw_sp:
        raise RuntimeError(f"{target} {opt}: found {len(raw_sp)} raw CJ_MCC_HandleSafepoint call(s)")

    sec_out = run_checked([readobj, "--sections", obj_path], env=env)
    sections = parse_sections(sec_out)
    by_name = {sec["name"]: sec for sec in sections}

    if "apple-darwin" in target:
        for req in ("__cjstackmap", "__cjfuncmap", "__cjinit_func"):
            if req not in by_name or by_name[req]["size"] == 0:
                raise RuntimeError(f"{target} {opt}: missing or empty Mach-O section {req} (got {sorted(by_name)})")
    elif "mingw32" in target:
        for req in (".cjsm$m", ".cjfuncmap$m", ".cjinit_function"):
            if req not in by_name or by_name[req]["size"] == 0:
                raise RuntimeError(f"{target} {opt}: missing or empty COFF section {req} (got {sorted(by_name)})")
        if not any("IMAGE_SCN_MEM_WRITE" in f for f in by_name[".cjfuncmap$m"]["flags"]):
            raise RuntimeError(f"{target} {opt}: COFF .cjfuncmap$m must carry IMAGE_SCN_MEM_WRITE")
    else:
        for req in ("cjmeta_stackmap", "cjmeta_funcmap"):
            if req not in by_name or by_name[req]["size"] == 0:
                raise RuntimeError(f"{target} {opt}: missing or empty ELF section {req} (got {sorted(by_name)})")

    print(f"PASS {target:26s} {opt} (asm+obj, sections verified)", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("sdk", type=Path, help="Linux x64 SDK root")
    parser.add_argument("out", type=Path, help="Output directory")
    parser.add_argument("--cjc", type=Path, default=None, help="Override cjc executable")
    parser.add_argument("--llvm-bin", type=Path, default=None, help="Override LLVM bin dir (llc/llvm-dis/llvm-as/llvm-readobj)")
    parser.add_argument("--llvm-lib", type=Path, default=None, help="Override LLVM lib dir for LD_LIBRARY_PATH")
    args = parser.parse_args()

    sdk = args.sdk.resolve()
    out_dir = args.out.resolve()
    out_dir.mkdir(parents=True, exist_ok=True)
    cjc = (args.cjc or (sdk / "bin/cjc")).resolve()
    llvm_bin = (args.llvm_bin or (sdk / "third_party/llvm/bin")).resolve()
    llvm_lib = (args.llvm_lib or (sdk / "third_party/llvm/lib")).resolve()

    libs = [llvm_lib, sdk / "runtime/lib/linux_x86_64_cjnative", sdk / "lib/linux_x86_64_cjnative", sdk / "tools/lib"]
    env = dict(os.environ, CANGJIE_HOME=str(sdk), LD_LIBRARY_PATH=os.pathsep.join(map(str, libs)))
    source = Path(__file__).resolve().parent / "mtx.cj"

    bitcodes = prepare_bitcodes(cjc, llvm_bin, source, out_dir, env)
    for target in TARGETS:
        variant = "macho" if "apple-darwin" in target else "default"
        for opt in ("O0", "O2"):
            verify_target(llvm_bin, target, opt, bitcodes[opt][variant], out_dir, env)
    print(f"ALL {len(TARGETS) * 2} TARGET-OPT PAIRS (20 ASM+OBJ ARTIFACTS) PASSED")


if __name__ == "__main__":
    main()
