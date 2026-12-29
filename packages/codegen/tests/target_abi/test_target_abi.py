"""Run with CJC pointing at the compiler under test and CANGJIE_HOME at its SDK."""

import os
import re
from pathlib import Path
import subprocess
import tempfile
import unittest


CJC = os.environ.get("CJC", "cjc")
HERE = Path(__file__).resolve().parent


class TargetABI(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)

    def run_tool(self, *args, cwd=None, **kwargs):
        return subprocess.check_output(args, cwd=cwd or self.root, text=True, **kwargs)

    def test_mixed_dylib(self):
        # CJPM marks leaf packages --no-sub-pkg. Without it, internal members
        # already have external linkage for use by subpackages.
        lib = self.root / "app.cj"
        lib.write_text("""package fountain::app
public class App {
    internal static var dynamicLibraries = true
    internal static var unrelated = false
    public init(flag: Bool) { dynamicLibraries = flag }
    public static func state(): Bool { dynamicLibraries }
}
""")
        client = self.root / "client.cj"
        client.write_text("""import fountain::app.*
main() {
    App(false)
    println(App.state())
}
""")
        symbol = "_CN12fountain:app3App16dynamicLibrariesE"
        for opt in ("O0", "O2"):
            target = self.root / opt
            target.mkdir()
            self.run_tool(CJC, "-" + opt, "--no-sub-pkg", "--dy-std", "--output-type=dylib",
                          "-Woff", "unused", lib, "-o", "libapp.so", cwd=target)
            exports = self.run_tool("readelf", "--dyn-syms", "--wide", target / "libapp.so")
            with self.subTest(dylib=opt):
                self.assertRegex(exports, rf"(?m)OBJECT\s+GLOBAL\s+DEFAULT\s+\d+\s+{re.escape(symbol)}$")
                self.assertNotIn("unrelatedE", exports)

        # The client must consume the optimized .cjo even when linking the
        # unoptimized library. Using the O0 interface alone can mask the bug.
        for interface, opt in (("O2", "O2"), ("O2", "O0"), ("O0", "O0")):
            self.run_tool(CJC, "-O2", "--dy-std", "--import-path", interface,
                          "-L", opt, "-lapp", client, "-o", "client")
            if interface == "O2":
                self.assertIn(symbol, self.run_tool("nm", "-D", "-u", "./client"))
            env = os.environ.copy()
            env["LD_LIBRARY_PATH"] = str(self.root / opt) + ":" + env.get("LD_LIBRARY_PATH", "")
            self.assertEqual(self.run_tool("./client", env=env), "false\n")

    def test_wasm_layout(self):
        dis = Path(os.environ["CANGJIE_HOME"]) / "third_party/llvm/bin/llvm-dis"
        for opt in ("-O0", "-O2"):
            with self.subTest(opt=opt):
                temps = self.root / opt[1:]
                temps.mkdir()
                self.run_tool(CJC, opt, "--target=wasm32-wasi", "--save-temps=" + str(temps),
                              "-Woff", "unused", HERE / "layout.cj", "-o", "layout.wasm")
                self.run_tool("wasm-validate", "--enable-all", "layout.wasm")
                ir = "\n".join(self.run_tool(dis, path, "-o", "-") for path in temps.glob("*.bc")
                               if not path.name.endswith(".opt.bc"))
                for name in ("Maybe", "Maybe:0", "Maybe:1", "Entry", "Store"):
                    self.assertRegex(ir, f'@"layout:{name}.ti" = .*%TypeInfo .*i32 4, ptr null, i32 0, i8 4,')
                self.assertRegex(ir, r'@"layout:Item.ti" = .* !Reflection ')
                self.assertIn("inttoptr (i32 1 to ptr)", ir)
                self.assertNotRegex(ir, r"getelementptr .*?, i64 ")
                self.assertNotRegex(ir, r"@llvm\.(?:memcpy|memmove|memset|cj\.gc(?:read|write)\.struct)\..*?\.i64\(")
                if opt == "-O0":
                    self.assertRegex(ir, r"getelementptr inbounds \[3 x i64\], ptr .*, i32 0, i32 %")
                    self.assertIn("@llvm.cj.gcwrite.struct.p0.i32(", ir)


if __name__ == "__main__":
    unittest.main()
