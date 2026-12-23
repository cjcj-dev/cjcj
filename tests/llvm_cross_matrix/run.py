#!/usr/bin/env python3
"""Gate #1: Single-host 5-target LLVM codegen & object metadata contract matrix.

Generates post-opt Cangjie bitcode (classes, arrays, invoke/EH, recursion stack
checks, loop safepoint, FFI call, -g debug info, Cangjie_PACKAGE_ID) once on
Linux x86-64, then lowers it with llc at -O0 and -O2 to both .s and .o across
all 5 shipped native targets and validates ABI/section invariants via llvm-objdump
and the object files' own section headers.
"""
import argparse
import os
import re
import struct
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


def parse_objdump_sections(objdump_out):
    sections = []
    for line in objdump_out.splitlines():
        m = re.match(r"^\s*\d+\s+(\S+)\s+([0-9a-fA-F]+)\s+[0-9a-fA-F]+(?:\s+(.*))?$", line)
        if m:
            sections.append({"name": m.group(1), "size": int(m.group(2), 16), "type": (m.group(3) or "").strip()})
    return sections


def coff_section_characteristics(data):
    """Return (name, Characteristics) for every COFF section; names may repeat."""
    _machine, num_sec, _ts, symtab_off, num_syms, opt_hdr_size, _chars = struct.unpack_from("<HHIIIHH", data, 0)
    strtab_off = symtab_off + num_syms * 18
    sec_off = 20 + opt_hdr_size
    out = []
    for i in range(num_sec):
        off = sec_off + i * 40
        raw_name = data[off : off + 8].split(b"\x00", 1)[0].decode("ascii", errors="replace")
        if raw_name.startswith("/") and raw_name[1:].isdigit() and symtab_off:
            s_off = strtab_off + int(raw_name[1:])
            raw_name = data[s_off : data.index(b"\x00", s_off)].decode("ascii", errors="replace")
        out.append((raw_name, struct.unpack_from("<I", data, off + 36)[0]))
    return out


def elf_section_flags(data):
    """Return (name, sh_flags) for every ELF64 little-endian section; names may repeat."""
    shoff = struct.unpack_from("<Q", data, 0x28)[0]
    shentsize, shnum, shstrndx = struct.unpack_from("<HHH", data, 0x3A)
    headers = [struct.unpack_from("<IIQQQ", data, shoff + i * shentsize) for i in range(shnum)]
    names_off = headers[shstrndx][4]
    out = []
    for name, _type, flags, _addr, _offset in headers:
        off = names_off + name
        out.append((data[off : data.index(b"\x00", off)].decode("ascii", errors="replace"), flags))
    return out


def macho_section_segments(data):
    """Return (section, segment) for every section of a 64-bit little-endian Mach-O object."""
    LC_SEGMENT_64 = 0x19
    out = []
    off = 32
    for _ in range(struct.unpack_from("<I", data, 16)[0]):
        cmd, cmdsize = struct.unpack_from("<II", data, off)
        if cmd == LC_SEGMENT_64:
            for i in range(struct.unpack_from("<I", data, off + 64)[0]):
                names = struct.unpack_from("<16s16s", data, off + 72 + i * 80)
                out.append(tuple(n.rstrip(b"\x00").decode("ascii", errors="replace") for n in names))
        off += cmdsize
    return out


def verify_funcmap_read_only(obj_path, target, opt):
    """Check every function-map section, since ELF and COFF may emit one per function."""
    data = obj_path.read_bytes()
    if "apple-darwin" in target:
        name = "__cjfuncmap3"
        found = [segment for sec, segment in macho_section_segments(data) if sec == name]
        bad = [segment for segment in found if segment != "__DATA_CONST"]
        rule = "be in segment __DATA_CONST"
    elif "mingw32" in target:
        IMAGE_SCN_MEM_READ, IMAGE_SCN_MEM_WRITE = 0x40000000, 0x80000000
        name = ".cjfuncmap3$m"
        found = [chars for sec, chars in coff_section_characteristics(data) if sec == name]
        bad = [hex(c) for c in found if c & (IMAGE_SCN_MEM_READ | IMAGE_SCN_MEM_WRITE) != IMAGE_SCN_MEM_READ]
        rule = "carry IMAGE_SCN_MEM_READ and not IMAGE_SCN_MEM_WRITE"
    else:
        SHF_WRITE, SHF_ALLOC = 0x1, 0x2
        name = "cjmeta_funcmap3"
        found = [flags for sec, flags in elf_section_flags(data) if sec == name]
        bad = [hex(f) for f in found if f & (SHF_WRITE | SHF_ALLOC) != SHF_ALLOC]
        rule = "carry SHF_ALLOC and not SHF_WRITE"
    if not found:
        raise RuntimeError(f"{target} {opt}: no {name} section header found")
    if bad:
        raise RuntimeError(f"{target} {opt}: {len(bad)}/{len(found)} {name} section(s) must {rule} (got {bad})")


def verify_target(llvm_bin, target, opt, bc_path, out_dir, env):
    llc = llvm_bin / "llc"
    objdump = llvm_bin / "llvm-objdump"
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

    sec_out = run_checked([objdump, "-h", obj_path], env=env)
    sections = parse_objdump_sections(sec_out)
    by_name = {}
    for sec in sections:
        by_name[sec["name"]] = by_name.get(sec["name"], 0) + sec["size"]

    if "apple-darwin" in target:
        for req in ("__cjstackmap", "__cjfuncmap3", "__cjinit_func"):
            if by_name.get(req, 0) == 0:
                raise RuntimeError(f"{target} {opt}: missing or empty Mach-O section {req} (got {sorted(by_name)})")
    elif "mingw32" in target:
        for req in (".cjsm$m", ".cjfuncmap3$m", ".cjinit_function"):
            if by_name.get(req, 0) == 0:
                raise RuntimeError(f"{target} {opt}: missing or empty COFF section {req} (got {sorted(by_name)})")
    else:
        for req in ("cjmeta_stackmap", "cjmeta_funcmap3"):
            if by_name.get(req, 0) == 0:
                raise RuntimeError(f"{target} {opt}: missing or empty ELF section {req} (got {sorted(by_name)})")

    verify_funcmap_read_only(obj_path, target, opt)

    print(f"PASS {target:26s} {opt} (asm+obj, sections verified)", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("sdk", type=Path, help="Linux x64 SDK root")
    parser.add_argument("out", type=Path, help="Output directory")
    parser.add_argument("--cjc", type=Path, default=None, help="Override cjc executable")
    parser.add_argument("--llvm-bin", type=Path, default=None, help="Override LLVM bin dir (llc/llvm-dis/llvm-as/llvm-objdump)")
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
