"""Check that only initialization-only callees move to the startup section."""

import argparse
import os
from pathlib import Path
import re
import subprocess


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("sdk", type=Path)
    parser.add_argument("out", type=Path)
    options = parser.parse_args()
    sdk, out = options.sdk.resolve(), options.out.resolve()
    out.mkdir(parents=True, exist_ok=True)
    env = dict(os.environ, CANGJIE_HOME=str(sdk), CJCJ_INPROCESS_BACKEND="0")
    source = Path(__file__).with_name("library.cj").resolve()
    subprocess.run([sdk / "bin/cjc", source, "-O0", "--output-type=staticlib",
                    f"--save-temps={out}", "-o", out / "libfixture.a"], cwd=out, env=env, check=True)
    bc, = [path for path in out.glob("*.bc") if not path.name.endswith(".opt.bc")]
    ir = subprocess.check_output([sdk / "third_party/llvm/bin/llvm-dis", bc, "-o", "-"], env=env, text=True)
    (out / "frontend.ll").write_text(ir)
    attributes = dict(re.findall(r'^attributes #(\d+) = \{ (.*) \}', ir, re.M))

    def is_startup(symbol):
        definitions = re.findall(rf'^define [^\n]*@[^\n(]*{re.escape(symbol)}[^\n(]*\([^\n]*', ir, re.M)
        assert len(definitions) == 1, (symbol, definitions)
        group = re.search(r"\) #(\d+)\b", definitions[0])
        return group is not None and '"cjinit"' in attributes[group[1]]

    expected = {"8initOnlyHl": True, "12sharedHelperHl": False,
                "9incrementHl": False, "7Counter6<init>Hl": False}
    actual = {name: is_startup(name) for name in expected}
    for name, value in actual.items():
        print(f"{'PASS' if value == expected[name] else 'FAIL'} {name} startup={value}")
    return int(actual != expected)


if __name__ == "__main__":
    raise SystemExit(main())
