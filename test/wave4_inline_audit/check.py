"""Exercise O2 source export and early lambda inlining with an installed SDK."""

import argparse
import os
from pathlib import Path
import re
import subprocess


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("sdk", type=Path)
    parser.add_argument("out", type=Path)
    parser.add_argument("--backend", choices=("external", "in-process"), default="external")
    args = parser.parse_args()
    sdk, out = args.sdk.resolve(), args.out.resolve()
    sources = Path(__file__).resolve().parent
    runtime = sdk / "runtime/lib/linux_x86_64_cjnative"
    llvm = sdk / "third_party/llvm"
    env = dict(os.environ, CANGJIE_HOME=str(sdk),
               CJCJ_INPROCESS_BACKEND="1" if args.backend == "in-process" else "0",
               LD_LIBRARY_PATH=os.pathsep.join(map(str, (runtime, sdk / "tools/lib", llvm / "lib"))))
    flags = ["-O2", "-j", "12", "--no-sub-pkg", "--int-overflow=wrapping", "--diagnostic-format=noColor"]
    failures = []

    def case(name, check):
        try:
            check()
            print(f"PASS {name}", flush=True)
        except (AssertionError, subprocess.CalledProcessError) as error:
            failures.append(name)
            print(f"FAIL {name}: {error}", flush=True)

    def run(argv, cwd, log):
        cwd.mkdir(parents=True, exist_ok=True)
        with (cwd / log).open("w") as stream:
            subprocess.run(argv, cwd=cwd, env=env, stdout=stream, stderr=subprocess.STDOUT, check=True)

    def compile_cj(directory, inputs, flags_extra, log):
        run([sdk / "bin/cjc", *inputs, *flags, *flags_extra], directory, log)

    def provider(package):
        directory = out / package
        compile_cj(directory, sorted((sources / package).glob("*.cj")),
                   ["--output-type=staticlib", "-o", f"lib{package}.a"], "provider.log")
        assert (directory / f"{package}.cjo").is_file()
        return directory

    def consumer(name, link=None, extra=(), *, output=None):
        directory = out / (output or name)
        options = [*extra, "--dump-chir", "-o", "fixture"]
        if link is not None:
            options.extend([f"--import-path={link}", "-L", link, f"-l{link.name}"])
        compile_cj(directory, [sources / f"{name}.cj"], options, "consumer.log")
        run([directory / "fixture"], directory, "runtime.log")
        return directory

    def stage(directory, name):
        paths = list((directory / "fixture_CHIR").glob(f"*_{name}.chirtxt"))
        assert len(paths) == 1, (name, paths)
        return paths[0].read_text()

    def fields():
        directory = consumer("fields", provider("field_safety"))
        ast = stage(directory, "AST_CHIR")
        bodies = set(re.findall(r"^func @_CN12field_safety\d+([A-Z]\w*Field)6<init>[^\n]*\{", ast, re.M))
        assert "SmallField" in bodies, bodies
        assert "ForeignField" not in bodies, "the foreign initializer was source-exported"
        assert "BudgetField" not in bodies, "the combined initializer budget was exceeded"

    def dependencies():
        directory = consumer("dependencies", provider("generic_dependencies"))
        ast = stage(directory, "AST_CHIR")
        assert re.search(r"^func [^\n]*generic_dependencies[^\n]*4leaf[^\n]*\{", ast, re.M), \
            "the eligible transitive generic body is missing"
        assert not re.search(r"^func [^\n]*generic_dependencies[^\n]*9forwarded[^\n]*\{", ast, re.M), \
            "the caller of an oversized generic body was source-exported"

    def properties():
        directory = consumer("properties", provider("private_properties"))
        ast = stage(directory, "AST_CHIR")
        bodies = set(re.findall(r"^func @_CN18private_properties\w*\d(readBig|writeBig|readTiny)[^\n]*\{", ast, re.M))
        assert bodies == {"readTiny"}, f"unexpected source-exported property callers: {bodies}"

    def no_merge():
        directory = consumer("no_merge", extra=["--fno-chir-merge-blocks"])
        probe = r"^func @_CN7default5probeH[^\n]*\{\n(.*?)^}"
        before = re.search(probe, stage(directory, "FunctionInline"), re.M | re.S)
        after = re.search(probe, stage(directory, "LambdaInline"), re.M | re.S)
        assert before and " = Lambda" in before[1], "probe must start with a lambda"
        assert after and " = Lambda" not in after[1], "early inlining did not remove the lambda"
        assert stage(directory, "LambdaInline") == stage(directory, "MergingBlockAfterInline"), \
            "the compiler still ran block merging"

    def no_merge_constprop():
        def probe(directory):
            body = re.search(r"^func @_CN7default5probeHl[^\n]*\{\n(.*?)^}",
                             stage(directory, "RulesChecking"), re.M | re.S)
            assert body, "probe is missing after RulesChecking"
            return body[1]

        no_merge_flag = "--fno-chir-merge-blocks"
        unfolded = consumer("no_merge_constprop", extra=[no_merge_flag, "--fno-chir-constant-propagation"],
                            output="no_merge_constprop_unfolded")
        merged = consumer("no_merge_constprop", output="no_merge_constprop_merged")
        unmerged = consumer("no_merge_constprop", extra=[no_merge_flag])
        assert "Branch " in probe(unfolded), "probe needs a branch for ConstProp to fold"
        assert probe(merged).count("block #") == 1, "block merging must collapse the probe"
        body = probe(unmerged)
        assert "Branch " not in body, "ConstProp did not fold the branch"
        assert body.count("block #") > 1, "ConstProp merged blocks despite --fno-chir-merge-blocks"

    case("constructor initializer with duplicate private class names", lambda: provider("constructors"))
    case("automatic export of duplicate private generic nominal names", lambda: provider("generic_nominals"))
    case("private generic type arguments absent from a call signature", lambda: provider("generic_type_arguments"))
    case("private generic types named only in type tests and patterns", lambda: provider("internal_type_nodes"))
    case("foreign initializer and shared constructor budget", fields)
    case("transitive generic body export and specialization", dependencies)
    case("cross-package private property accessors", properties)
    case("early lambda inlining with block merging disabled", no_merge)
    case("ConstProp with block merging disabled", no_merge_constprop)
    case("raw-array acquire and release at runtime", lambda: consumer("raw_data"))
    return int(bool(failures))


if __name__ == "__main__":
    raise SystemExit(main())
