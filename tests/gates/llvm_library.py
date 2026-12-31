"""Locate the LLVM shared library shipped with a Cangjie SDK."""
from pathlib import Path


def discover_llvm_library(sdk: Path) -> Path:
    lib_dir = sdk / 'third_party' / 'llvm' / 'lib'
    candidates = []
    for pattern in ('libLLVM.so.23*', 'libLLVM.so.21*', 'libLLVM.so.15*', 'libLLVM*.so*'):
        candidates.extend(sorted(lib_dir.glob(pattern)))
    if not candidates:
        raise FileNotFoundError(f'no LLVM shared library under {lib_dir}')
    return candidates[0]
