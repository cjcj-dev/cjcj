"""Run with a built Linux SDK activated via envsetup.sh."""

import os
import platform
import re
import subprocess
import tempfile
import unittest
from pathlib import Path


@unittest.skipUnless(platform.system() == "Linux", "ELF SDK tests")
class NativeProfiles(unittest.TestCase):
    def setUp(self):
        sdk = Path(os.environ["CANGJIE_HOME"])
        self.cjc = sdk / "bin/cjc"
        self.dis = sdk / "third_party/llvm/bin/llvm-dis"
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        (self.root / "hello.cj").write_text('main() { println("ok") }\n')
        (self.root / "sample.prof").write_text("_CN7default6<main>Hv:1000:200\n 0: 900\n 1: 100\n")

    def run_tool(self, *args):
        return subprocess.check_output(args, cwd=self.root, text=True)

    def test_vector_cost_model_and_instruction_selection(self):
        # Freestanding code needs no cross SDK. Never execute a foreign ISA.
        (self.root / "vec.cj").write_text("""
public func reduce(p: CPointer<UInt32>, n: Int64, factor: UInt32): UInt32 {
    var sum = 0u32
    var i = 0
    while (i < n) {
        let x = unsafe { p.read(i) }
        sum += (x * factor) ^ (x >> 5)
        i++
    }
    sum
}
""")
        for arch, cpu, instruction in [
            ("x86_64", "-march=x86-64-v3", r"vpmulld\s+%ymm"),
            ("aarch64", "-mcpu=neoverse-n1", r"mul\s+v\d+\.4s"),
        ]:
            with self.subTest(arch=arch):
                out = self.root / arch
                out.mkdir()
                self.run_tool(self.cjc, "vec.cj", "-O2", "--int-overflow=wrapping", "--freestanding",
                              f"--target={arch}-unknown-linux-gnu", cpu, "--output-type=staticlib",
                              "--save-temps=" + str(out), "-o", out / "libvec.a")
                self.assertRegex((out / "vec.s").read_text(), instruction)

    def test_sample_counts_and_relocations(self):
        cpu = "x86-64-v3" if platform.machine() == "x86_64" else "neoverse-n1"
        features = "-avx512f" if platform.machine() == "x86_64" else "+neon"
        for mode, flag in [("base", "--bolt-relocs"), ("thin", "-q"), ("full", "--emit-relocs")]:
            with self.subTest(mode=mode):
                out = self.root / mode
                out.mkdir()
                lto = [] if mode == "base" else ["--lto=" + mode, "--link-option=--save-temps"]
                self.run_tool(self.cjc, "hello.cj", "-O2", "--dy-std", "--save-temps=" + str(out),
                              "--target-cpu=" + cpu, "--target-features=" + features,
                              "--fprofile-sample-use=sample.prof", flag, *lto, "-o", out / "app")
                sections = self.run_tool("readelf", "-SW", out / "app")
                for section in [".symtab", ".rela.text", "cjmeta_stackmap", "cjmeta_funcmap3"]:
                    self.assertIn(" " + section + " ", sections)
                # Inspect the optimizer output, including the final linker partition.
                bc = out / "hello.opt.bc" if not lto else next(out.glob("*precodegen.bc"))
                ir = self.run_tool(self.dis, bc, "-o", "-")
                main = next(line for line in ir.splitlines()
                            if line.startswith("define ") and "_CN7default6<main>Hv" in line)
                group = re.search(r"#(\d+)", main)[1]
                attrs = next(line for line in ir.splitlines() if line.startswith(f"attributes #{group} ="))
                self.assertIn(f'"target-cpu"="{cpu}"', attrs)
                self.assertIn(f'"target-features"="{features}"', attrs)
                count = re.search(r"!prof !(\d+)", main)[1]
                self.assertRegex(ir, rf'!{count} = !\{{!"function_entry_count", i64 [1-9]\d*\}}')

    def test_host_and_default(self):
        for flags in [[], ["-mcpu=native"], ["-march=generic"]]:
            self.run_tool(self.cjc, "hello.cj", "-O2", "--dy-std", *flags, "-o", "app")
            self.assertEqual(self.run_tool("./app"), "ok\n")
            self.assertNotIn(".rela.text", self.run_tool("readelf", "-SW", "app"))

    def test_incompatible_options(self):
        other = "aarch64" if platform.machine() == "x86_64" else "x86_64"
        for flags, diagnostic in [
            (["--target=" + other + "-unknown-linux-gnu", "--target-cpu=native"], "match the host"),
            (["--emit-relocs", "-s"], "--strip-all"),
            (["-q", "--output-type=staticlib"], "ELF executable"),
            (["--fprofile-sample-use=sample.prof", "--pgo-gen"], "instrumentation PGO"),
            (["--fprofile-sample-use=missing.prof"], "missing.prof"),
            (["--basic-block-sections=all"], "GC stack maps"),
            (["--fwhole-program-devirt"], "--lto=thin"),
        ]:
            with self.subTest(flags=flags):
                result = subprocess.run([self.cjc, "hello.cj", *flags], cwd=self.root,
                                        capture_output=True, text=True)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(diagnostic, result.stderr)

    def test_basic_block_address_map_preserves_gc_and_eh(self):
        (self.root / "bb_gc_eh.cj").write_text("""
import std.runtime.gc
func run(n: Int64): Int64 {
    var s = 0
    for (i in 0..n) {
        if ((i & 3) == 0) {
            let a = Array<Int64>(16, repeat: i)
            s += a[0]
        } else if (i == 50) {
            gc()
            throw Exception("boom")
        } else {
            s += i * 2
        }
    }
    return s
}
main() {
    var acc = 0
    try { acc += run(100) } catch (e: Exception) { acc += 777 }
    gc()
    println("bb=${acc}")
}
""")
        # Warm the default ThinLTO cache without --basic-block-address-map first;
        # the subsequent ThinLTO BB-addr-map build in the same directory must not
        # silently reuse cached objects that omit .llvm_bb_addr_map.
        self.run_tool(self.cjc, "bb_gc_eh.cj", "-O2", "--dy-std", "--lto=thin", "-o", self.root / "bb_thinlto_warm")
        for mode, extra in [
            ("nonlto", ["--basic-block-sections=labels"]),
            ("thinlto", ["--lto=thin", "--basic-block-address-map"]),
            ("fulllto", ["--lto=full", "--basic-block-sections=labels"]),
        ]:
            with self.subTest(mode=mode):
                out = self.root / f"bb_{mode}"
                self.run_tool(self.cjc, "bb_gc_eh.cj", "-O2", "--dy-std", *extra, "-o", out)
                self.assertEqual(self.run_tool(str(out)), "bb=777\n")
                sections = self.run_tool("readelf", "-SW", out)
                for section in [".llvm_bb_addr_map", "cjmeta_stackmap", "cjmeta_funcmap3", ".symtab"]:
                    self.assertIn(" " + section + " ", sections)

    def test_thinlto_wpd_cross_package_class_and_interface(self):
        wpd_dir = self.root / "wpd"
        wpd_dir.mkdir()
        (wpd_dir / "lib.cj").write_text("""
package wpdlib
public abstract class Base {
    public func compute(x: Int64): Int64
}
public interface IWork {
    func work(x: Int64): Int64
}
public interface IMulti {
    func calc(x: Int64): Int64
}
public func runAll(b: Base, w: IWork, m: IMulti, n: Int64): Int64 {
    var acc = 0
    for (i in 0..n) {
        acc += b.compute(i) + w.work(i) + m.calc(i)
    }
    return acc
}
""")
        (wpd_dir / "app.cj").write_text("""
package wpdapp
import wpdlib.*
public class OnlyDerived <: Base {
    public override func compute(x: Int64): Int64 { x * 3 + 7 }
}
public class OnlyImpl <: IWork {
    public func work(x: Int64): Int64 { x * 5 + 11 }
}
public class MultiA <: IMulti {
    public func calc(x: Int64): Int64 { x + 2 }
}
public class MultiB <: IMulti {
    public func calc(x: Int64): Int64 { x * 2 }
}
main() {
    let b: Base = OnlyDerived()
    let w: IWork = OnlyImpl()
    let m1: IMulti = MultiA()
    let m2: IMulti = MultiB()
    println("${runAll(b, w, m1, 100)},${runAll(b, w, m2, 100)}")
}
""")
        objdump = Path(os.environ["CANGJIE_HOME"]) / "third_party/llvm/bin/llvm-objdump"
        subprocess.check_call([
            str(self.cjc), "lib.cj", "-O2", "--lto=thin", "--fwhole-program-devirt",
            "--disable-reflection", "--output-type=staticlib", "-o", "libwpdlib.a"
        ], cwd=wpd_dir)
        subprocess.check_call([
            str(self.cjc), "app.cj", "-O2", "--lto=thin", "--fwhole-program-devirt",
            "--disable-reflection", "--static-std", "--emit-relocs",
            "-L.", "-lwpdlib", "-o", "app_wpd"
        ], cwd=wpd_dir)
        self.assertEqual(subprocess.check_output(["./app_wpd"], cwd=wpd_dir, text=True),
                         "46550,51300\n")
        dis = subprocess.check_output([str(objdump), "-d", "app_wpd"], cwd=wpd_dir, text=True)
        run_all = re.search(r"^[0-9a-f]+ <_CN6wpdlib6runAll[^>]*>:\n(.*?)(?=\n\n|\Z)", dis, re.M | re.S)
        self.assertIsNotNone(run_all)
        body = run_all.group(1)
        # Single-impl interface call devirtualized to direct call; multi-impl stays indirect.
        self.assertIn("_CN6wpdapp8OnlyImpl4workHl", body)
        self.assertRegex(body, r"callq\s+\*%")


if __name__ == "__main__":
    unittest.main()
