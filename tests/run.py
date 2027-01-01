#!/usr/bin/env python3
"""Run a regression suite from the checkout root. See tests/README.md for inputs."""
import argparse
from pathlib import Path
import subprocess
import sys


ROOT = Path(__file__).resolve().parents[1]
INTERPRETERS = {'.py': sys.executable, '.mjs': 'node', '.sh': 'bash'}
# Provide usage only for scripts that do not handle --help themselves.
SUITES = {
    'fresh_array_fill': ('fresh_array_fill/run.py', None),
    'generic_tuple_payload': ('generic_tuple_payload/run.mjs', None),
    'llvm_cross_matrix': ('llvm_cross_matrix/run.py', None),
    'matrix_differential': ('integration/wasm_js_interop/matrix_differential/run.mjs',
                            '[--filter REGEXP] [--out DIR] [--reuse] [--split]'),
    'objc_preamble_unit.py': ('gates/objc_preamble_unit.py', None),
    'plugins': ('plugins/run.py', '(requires an activated compiler SDK)'),
    'primitive_loop_codegen': ('integration/primitive_loop_codegen/check.py', None),
    'store_strength': ('integration/store_strength/run.sh', '(see tests/integration/store_strength/README.md)'),
    'store_strength_aggregate': ('integration/store_strength/run_aggregate.sh',
                                 '(see tests/integration/store_strength/README.md)'),
    'store_strength_checker': ('integration/store_strength/test_checker.py', None),
    'wasip3': ('wasip3/run.mjs', 'SDK [CJC_FLAGS ...]'),
    'windows_linker_response': ('windows_linker_response/linker-response.mjs', 'ABSOLUTE_CJC NEW_WORK_DIR'),
}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--list', action='store_true', help='show suites and their entry points')
    parser.add_argument('suite', nargs='?', choices=SUITES)
    parser.add_argument('args', nargs=argparse.REMAINDER, help='arguments for the selected entry point')
    args = parser.parse_args()
    if args.list:
        for name, (entry, _) in SUITES.items():
            print(f'{name}\ttests/{entry}')
        return
    if not args.suite:
        parser.error('select a suite from --list')

    entry, usage = SUITES[args.suite]
    if usage and args.args == ['--help']:
        print(f'usage: python3 tests/run.py {args.suite} {usage}')
        return
    script = ROOT / 'tests' / entry
    result = subprocess.run([INTERPRETERS[script.suffix], script, *args.args], cwd=ROOT)
    return result.returncode if result.returncode >= 0 else 128 - result.returncode


if __name__ == '__main__':
    sys.exit(main())
