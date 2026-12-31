"""End-to-end checks. Run with the rebuilt compiler SDK's envsetup.sh sourced."""

import json
import os
import re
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


def compose_v2():
    fixture = here / "v2"
    source = here / "compose_v2.cj"
    native = work / ("compose_v2" + suffix)
    wasm = work / "compose_v2.wasm"
    run(compiler, source, "--output-type=dylib", "-o", native)
    run(compiler, source, "--target=wasm32-wasi", "-o", wasm)
    run(compiler, fixture / "compose_rt.cj", "--output-type=staticlib", "-o", "libcompose_rt.a")
    trace = """true
startRestartGroup(796681944)
startRestartGroup(1810023091)
Button(OK)
endRestartGroup()
endRestartGroup()
"""
    libs = ["-L.", "-lui_lib", "-lcompose_rt"]
    for plugin in (native, wasm):
        args = [compiler, "--plugin", plugin]
        for option, expected in [
            ("metrcs=true", "unknown option cangjie.compose:metrcs (valid options: metrics, changed, runtime)"),
            ("metrics=yes", "expected BOOL for cangjie.compose:metrics"),
            ("changed=7.5", "expected INT for cangjie.compose:changed"),
        ]:
            output = run(*args, "--plugin-option", "cangjie.compose:" + option, "input.cj", fail=True)
            assert expected in output, output
        output = run(*args, fixture / "ui_lib.cj", "--output-type=staticlib", "-o", "libui_lib.a")
        assert "functions=" not in output, output
        # A separate interface-only build must also run lowering before publication.
        interface = work / ("interface-" + plugin.suffix)
        interface.mkdir()
        run(*args, fixture / "ui_lib.cj", "--experimental", "--output-type=cjo", "-o", interface)
        for directory in (work, interface):
            data = (directory / "ui_lib.cjo").read_bytes()
            assert all(key in data for key in (b"compose.arity", b"compose.stable", b"compose.tag", b"cjcj.hidden"))
        bad = fixture / "bad.cj"
        output = run(*args, bad, *libs, "-o", "bad", fail=True)
        for text in ("[COMPOSE001] Only composable functions can call Button", "bad.cj:5:20",
                     "ui_lib.cj:9:1: Declared here", "Use a composable caller",
                     "fix: Annotate the caller with @Composable"):
            assert text in output, output
        if probe := os.environ.get("CJCJ_DIAGNOSTIC_PROBE"):
            assert "verified insertion" in run(probe, work, bad, plugin)
        output = run(*args, "--plugin-option", "cangjie.compose:metrics=true", fixture / "app.cj",
                     "--dump-chir", *libs, "-o", "app")
        assert "functions=" in output, output
        dump = next((work / "app_CHIR").glob("*_PLUGIN.chirtxt")).read_text()
        assert "group 0($composer, $changed)" in dump and "Int32 = Constant 7" in dump
        assert re.search(r"Apply @\S+Button\S+, %\d+, \$composer, \$changed", dump)
        result = run(work / "app")
        assert result == trace, result
        print(f"{plugin.name} validated options, COMPOSE001 and cross-package lowering\n{result}", flush=True)
        # An unlowered caller must never link against the hidden-parameter ABI.
        assert "Button" in run(compiler, fixture / "app.cj", *libs, "-o", "unlowered", fail=True)
        # Optimized CJO exports must not inline the original source body.
        run(*args, "-O2", fixture / "ui_lib.cj", "--output-type=staticlib", "-o", "libui_lib.a")
        run(*args, "-O2", fixture / "app.cj", *libs, "-o", "optimized")
        assert run(work / "optimized") == trace
        print(f"{plugin.name} optimized trace matched", flush=True)
        for file in ("ui_lib.cjo", "libui_lib.a", "app", "optimized"):
            (work / file).unlink()
        shutil.rmtree(work / "app_CHIR")

    required = source.read_text().replace('defaultVal: "compose_rt"', "required: true")
    (work / "required.cj").write_text(required)
    plugin = work / ("required" + suffix)
    run(compiler, "required.cj", "--output-type=dylib", "-o", plugin)
    output = run(compiler, "--plugin", plugin, "input.cj", fail=True)
    assert "missing required option cangjie.compose:runtime" in output, output


def edits_v2():
    for extension, flags in [(suffix, ["--output-type=dylib"]), (".wasm", ["--target=wasm32-wasi"])]:
        plugin = work / ("edits" + extension)
        run(compiler, here / "edits_v2.cj", *flags, "-o", plugin)
        run(compiler, "--plugin", plugin, here / "v2/edits.cj", "-o", "edits-app")
        assert run(work / "edits-app").splitlines() == ["file", "decl", "42", "replaced", "true", "file"]
        print(f"{plugin.name} generated files, replaced a body, rewrote calls and inserted post-opt code", flush=True)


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
    run("wasm-tools", "component", "wit", root / "schema/cjcj-plugin.wit")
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
    compose_v2()
    edits_v2()
    incremental()
    if shutil.which("wasmtime") and shutil.which("wasm-tools"):
        commands()
