import os
import lit.formats

config.name = "cjcj-llvm-passes"
config.test_format = lit.formats.ShTest()
config.suffixes = [".ll"]
config.test_source_root = os.path.dirname(__file__)
config.test_exec_root = os.environ.get(
    "CJCJ_LLVM_TEST_EXEC_ROOT", "/tmp/cjcj-llvm-pass-lit/exec"
)
llvm_bin = os.environ.get("CJCJ_LLVM_BIN")
test_tools = os.environ.get("CJCJ_LLVM_TEST_TOOLS")
if llvm_bin or test_tools:
    config.environment["PATH"] = os.pathsep.join(
        p for p in (test_tools, llvm_bin, config.environment.get("PATH", "")) if p
    )
config.substitutions.append(
    (
        "%llvmshlibdir",
        os.environ.get("CJCJ_LLVM_SHLIBDIR", "/tmp/cjcj-llvm-pass-lit/lib"),
    )
)
