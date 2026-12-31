#!/usr/bin/env python3
"""Exercise optimization remarks with a built cjc and its matching SDK."""
import argparse
import json
from pathlib import Path
import subprocess
import tempfile


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("compiler", type=Path)
    compiler = parser.parse_args().compiler.resolve()
    with tempfile.TemporaryDirectory() as directory:
        root = Path(directory)
        source = root / "remarks.cj"
        source.write_text("""\
func increment(n: Int64): Int64 { n + 1 }
func fib(n: Int64): Int64 {
    if (n < 2) { return n }
    return fib(n - 1) + fib(n - 2)
}
main(): Int64 { increment(fib(5)) }
""", encoding="utf-8")

        def compile_chir(*flags, jobs=1):
            command = [compiler, source, "-O2", "--jobs", str(jobs), "--emit-chir=opt",
                       "-o", root / "out.chir", *flags]
            result = subprocess.run(command, cwd=root, text=True, capture_output=True, timeout=120)
            assert result.returncode == 0, result.stderr
            return result.stderr

        path = root / "remarks.json"
        output = f"--opt-remarks={path}"
        compile_chir(output, "--opt-remarks-format=json")
        chir = (root / "out.chir").read_bytes()
        data = path.read_bytes()
        remarks = json.loads(data)
        assert isinstance(remarks, list) and remarks
        fields = ("pass", "function", "outcome", "reason", "detail")
        for row in remarks:
            assert set(row) == set(fields) and all(isinstance(row[k], str) for k in fields), row
            assert row["outcome"] in ("applied", "missed") and row["function"] and row["reason"], row
        assert remarks == sorted(remarks, key=lambda r: tuple(r[k] for k in fields))
        assert any(r["pass"] == "inline" and r["outcome"] == "applied" and
                   "increment" in r["detail"] for r in remarks), remarks
        assert any(r["pass"] == "inline" and r["outcome"] == "missed" and
                   r["reason"] == "recursive" and "fib" in r["detail"] for r in remarks), remarks

        path.unlink()
        compile_chir(output, jobs=4)
        assert path.read_bytes() == data, "parallel output differs from single-worker output"
        path.unlink()
        assert "[inline] applied" in compile_chir("--opt-remarks")
        assert json.loads(compile_chir("--opt-remarks", "--opt-remarks-format=json")) == remarks
        (root / "out.chir").unlink()
        before = set(root.iterdir())
        assert "[inline]" not in compile_chir()
        assert set(root.iterdir()) - before == {root / "out.chir"}
        assert (root / "out.chir").read_bytes() == chir, "recording changed optimized CHIR"
        assert not path.exists() and not list(root.glob("*.json"))


if __name__ == "__main__":
    main()
