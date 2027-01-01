import atexit
import os
import shutil
import tempfile

import lit.formats

config.name = "cjcj-llvm-passes"
config.test_format = lit.formats.ShTest()
config.suffixes = [".ll"]
config.test_source_root = os.path.dirname(__file__)
exec_parent = os.environ.get("CJCJ_LLVM_TEST_EXEC_ROOT")
if exec_parent:
    os.makedirs(exec_parent, exist_ok=True)
work = tempfile.TemporaryDirectory(prefix="cjcj-llvm-pass-lit-", dir=exec_parent)
atexit.register(work.cleanup)
config.test_exec_root = work.name
llvm_bin = os.environ.get("CJCJ_LLVM_BIN")
test_tools = os.environ.get("CJCJ_LLVM_TEST_TOOLS")
if llvm_bin or test_tools:
    config.environment["PATH"] = os.pathsep.join(
        p for p in (test_tools, llvm_bin, config.environment.get("PATH", "")) if p
    )
shlibdir = os.environ.get("CJCJ_LLVM_SHLIBDIR")
if not shlibdir:
    opt = shutil.which("opt", path=config.environment.get("PATH"))
    if not opt:
        lit_config.fatal("Set CJCJ_LLVM_BIN to the directory containing opt")
    shlibdir = os.path.join(os.path.dirname(os.path.realpath(opt)), "..", "lib")
config.substitutions.append(("%llvmshlibdir", shlibdir))
