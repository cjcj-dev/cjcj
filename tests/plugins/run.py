"""End-to-end checks. Run with the rebuilt compiler SDK's envsetup.sh sourced."""

import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

here = Path(__file__).resolve().parent
root = here.parent.parent
sdk = Path(os.environ["CANGJIE_HOME"])
compiler = sdk / "bin" / "cjc"
imports = sdk / "share" / "cjcj" / "cjo"
suffix = {"darwin": ".dylib", "win32": ".dll"}.get(sys.platform, ".so")


def run(*args, fail=False, env=None):
    result = subprocess.run(args, cwd=work, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                            text=True, timeout=90, env=env)
    if (result.returncode != 0) != fail or result.returncode < 0:
        raise AssertionError(f"{args} exited {result.returncode}\n{result.stdout}")
    return result.stdout


def build():
    for name in ("compose", "metrics", "legacy"):
        run(compiler, here / f"{name}.cj", "--import-path", imports,
            "--output-type=dylib", "-o", name + suffix)
    # Use the exact same JSON codec on both sides of the wire.
    codec = (root / "packages/frontend/src/PluginJson.cj").read_text()
    (work / "codec.cj").write_text(codec.replace("package cjcj::frontend", "package compose_wasi", 1))
    run(compiler, "--target=wasm32-wasi", here / "compose_wasi.cj", "codec.cj", "-Woff", "unused",
        "-o", "compose.wasm")
    print("Built native compose, metrics, legacy and Cangjie wasm32-wasi plugins", flush=True)


def compose(plugin):
    args = ["--plugin", work / ("metrics" + suffix), "--plugin", work / plugin,
            "--plugin-option", "compose:generate=true", "--plugin-arg", "metrics:mode=count"]
    output = run(compiler, *args, "--diagnostic-format", "json", here / "invalid.cj", "-o", "bad", fail=True)
    result = json.loads(output)
    assert result["Num"]["Errors"] == 1, output
    diag = result["Diags"][0]
    assert diag["Severity"] == "error" and "non-@Composable function calls @Composable title" in diag["Message"]
    assert diag["Location"] == dict(File=str(here / "invalid.cj"), Line=10, Column=5), diag
    assert diag["Helps"][0]["Message"] == "Annotate the caller with @Composable", diag
    output = run(compiler, *args, here / "valid.cj", "-o", "valid")
    events = ["[compose] pre", "[metrics] pre functions=", "[compose] post", "[metrics] post functions="]
    assert all(output.count(event) == 1 for event in events), output
    assert list(map(output.index, events)) == sorted(map(output.index, events)), output
    assert run(work / "valid").strip() == "42"
    print(f"{plugin} rejected invalid.cj:10:5, generated helper, ran both CHIR stages in order and printed 42",
          flush=True)


def incremental():
    metrics = work / ("metrics" + suffix)
    args = [compiler, "--incremental-compile", "--experimental", "--plugin", metrics]
    first = ["--plugin-option", "metrics:mode=count"]
    second = ["--plugin-option", "extra:flag=one"]

    def check(rebuilt, options):
        output = run(*args, *options, "input.cj", "-o", "cached")
        assert ("[metrics] pre" in output) == rebuilt, output
        assert run(work / "cached").strip() == "ok"

    check(True, first + second)
    check(False, second + first)
    second[1] = "extra:flag=two"
    check(True, first + second)
    check(False, first + second)
    # Replace a valid library at the original path without changing the CLI.
    source = (here / "metrics.cj").read_text().replace('"1.0"', '"1.1"')
    (work / "metrics.cj").write_text(source)
    run(compiler, "metrics.cj", "--import-path", imports, "--output-type=dylib", "-o", metrics)
    check(True, first + second)
    check(False, first + second)
    # Even unchanged input must run again after an explicit descriptor opt-out.
    source = source.replace("PLUGIN_STAGE_CHIR_POST_OPT)", "PLUGIN_STAGE_CHIR_POST_OPT, incremental: false)")
    (work / "metrics.cj").write_text(source)
    run(compiler, "metrics.cj", "--import-path", imports, "--output-type=dylib", "-o", metrics)
    check(True, first + second)
    check(True, first + second)
    print("Cache reuse, option reordering, option and binary changes, and opt-out passed", flush=True)


def commands():
    run("wasm-tools", "component", "wit", root / "wit/cjcj-plugin.wit")
    adapter = os.environ.get("WASI_PREVIEW1_COMMAND_ADAPTER")
    run(sys.executable, here / "command.py", work, *([adapter] if adapter else []))
    for name in ["probe.wasm"] + (["probe-p2.wasm"] if adapter else []):
        output = run(compiler, "--plugin", work / name, "input.cj", "-o", "probe")
        assert "[probe] WASI command ran" in output, output
        print(f"Wasmtime command {name} passed", flush=True)
    if not adapter:
        print("Set WASI_PREVIEW1_COMMAND_ADAPTER for the optional Preview 2 command check")
    for program, message in [("unreachable", "wasmtime exited"), ("(loop $l br $l)", "timeout")]:
        (work / "failure.wat").write_text(
            '(module (memory (export "memory") 1) (func (export "_start") ' + program + '))')
        run("wasm-tools", "parse", "failure.wat", "-o", "failure.wasm")
        output = run(compiler, "--plugin", work / "failure.wasm", "input.cj", "-o", "fail", fail=True)
        assert message in output or (message == "timeout" and
                                     ("interrupt" in output or "timed out" in output)), output
    print("WIT, trap and timeout checks passed", flush=True)


with tempfile.TemporaryDirectory(prefix="cjcj-plugins-") as temp:
    work = Path(temp)
    (work / "input.cj").write_text('main() { println("ok") }\n')
    build()
    for lang, phrase in [("en", "Set a compiler plugin option"), ("zh", "设置编译插件选项")]:
        assert phrase in run(compiler, "--lang", lang, "--help")
    assert "<id>:<key>=<value>" in run(compiler, "--plugin-option", "bad", "input.cj", fail=True)
    # Red-green controls isolate the plugin effects from ordinary compiler diagnostics.
    run(compiler, here / "invalid.cj", "-o", "baseline")
    assert run(work / "baseline").strip() == "42"
    assert "composeHelper" in run(compiler, here / "valid.cj", "-o", "missing", fail=True)
    compose("compose" + suffix)
    compose("compose.wasm")
    out = run(compiler, "--plugin", work / ("legacy" + suffix), "--plugin", work / ("metrics" + suffix),
              "--plugin-option", "metrics:mode=count", "input.cj", "-o", "old")
    assert "legacy pre" in out and "[metrics] post" in out and run(work / "old").strip() == "ok"
    print("CLI, controls and legacy chaining passed", flush=True)
    incremental()
    if shutil.which("wasmtime") and shutil.which("wasm-tools"):
        commands()
