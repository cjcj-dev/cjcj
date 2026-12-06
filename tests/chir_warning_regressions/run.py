#!/usr/bin/env python3
"""Run with an SDK started via envsetup.sh, or its environment and a stage1 binary.

    python3 tests/chir_warning_regressions/run.py /path/to/cjc /fresh/output/dir
"""

import argparse
from pathlib import Path
import re
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'chir_builder'))
from decoded_compare import Package


class Chir(Package):
    # Union tags and table slots are defined in CHIRFlatBufferSchema.cj.
    FUNCTION, BLOCK = 11, 12
    EXPRESSION, LAMBDA, MULTI_BRANCH = 1, 16, 17
    EXIT, CONSTANT = 4, 65

    def __init__(self, path):
        super().__init__(path.read_bytes())
        self.values = self.vector(self.root, 16)
        self.expressions = self.vector(self.root, 20)
        self.value_tags = self.pointer(self.root, 14) + 4
        self.expr_tags = self.pointer(self.root, 18) + 4

    def ids(self, obj, slot):
        vector = self.pointer(obj, slot)
        if not vector:
            return []
        return [self.number('I', vector + 4 + 4 * i) for i in range(self.number('I', vector))]

    def functions(self):
        for i, obj in enumerate(self.values):
            if self.data[self.value_tags + i] == self.FUNCTION:
                yield self.string(self.pointer(obj, 4), 8), self.scalar(obj, 20)

    def block(self, block_id):
        if self.data[self.value_tags + block_id - 1] != self.BLOCK:
            raise ValueError(f'expected block at value ID {block_id}')
        return self.values[block_id - 1]

    def group_blocks(self, group_id):
        return [self.block(i) for i in self.ids(self.values[group_id - 1], 8)]

    def block_expressions(self, block):
        for i in self.ids(block, 8):
            obj = self.expressions[i - 1]
            tag = self.data[self.expr_tags + i - 1]
            yield tag, obj, obj if tag == self.EXPRESSION else self.pointer(obj, 4)

    def location(self, base):
        loc = self.pointer(base, 8) if base else 0
        if not loc:
            return ('', 0, 0, 0, 0)
        coords = []
        for slot in (8, 10):
            pos = self.pointer(loc, slot)
            coords.extend((self.scalar(pos, 4), self.scalar(pos, 6)) if pos else (0, 0))
        return (self.string(loc, 4), *coords)


def source_range(source, token):
    line, = [(n, text) for n, text in enumerate(source.read_text().splitlines(), 1) if token in text]
    n, text = line
    col = text.index(token) + 1
    return (str(source), n, col, n, col + len(token))


def check_enum(chir, _source):
    constructors = [name for name, _ in chir.functions() if re.search(r'6BoxOpt\S*E4(?:Some|Pair|None)H', name)]
    return [('no enum constructor functions', constructors, [])]


def check_match(chir, source):
    function, = [body for name, body in chir.functions() if 'SeparateGcU8toFilter' in name]
    blocks = chir.group_blocks(function)
    table, = [expr for block in blocks for tag, _, expr in chir.block_expressions(block)
              if tag == chir.MULTI_BRANCH]
    cases = [chir.block(i) for i in chir.ids(table, 8)[2:]]  # Skip selector and default.
    patterns = ('AllPoints', 'GCOnly', 'WithoutGCOnly')
    expected = [source_range(source, f'case {name}') for name in patterns]
    expected = [(file, row, start + len('case '), row, end) for file, row, start, _, end in expected]

    first_lambda, = [node for tag, node, _ in chir.block_expressions(cases[0]) if tag == chir.LAMBDA]
    body = chir.group_blocks(chir.scalar(first_lambda, 18))
    expressions = [expr for block in body for _, _, expr in chir.block_expressions(block)]
    exits = [chir.location(chir.pointer(expr, 4)) for expr in expressions if chir.scalar(expr, 6, 'B') == chir.EXIT]
    constants = [chir.location(chir.pointer(expr, 4)) for expr in expressions
                 if chir.scalar(expr, 6, 'B') == chir.CONSTANT]
    true_range = source_range(source, '=> true')
    file, row, start, _, end = true_range
    literal_range = (file, row, start + len('=> '), row, end)
    return [
        ('match case block locations', [chir.location(chir.pointer(chir.pointer(block, 4), 4)) for block in cases], expected),
        ('lambda exit locations', exits, [literal_range, ('', 0, 0, 0, 0)]),
        ('lambda constant location', constants, [literal_range]),
    ]


def run(command, log):
    result = subprocess.run(command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=120)
    log.write_text(result.stdout)
    if result.returncode:
        raise RuntimeError(f'{command} exited {result.returncode}. See {log}')
    return result.stdout


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('compiler', type=Path)
    parser.add_argument('out', type=Path)
    args = parser.parse_args()
    args.out.mkdir(parents=True, exist_ok=True)

    checks = []
    for fixture, warning, inspect_chir in (
        ('generic_enum', 'unused variable', check_enum),
        ('trivial_match', 'unreachable expression', check_match),
    ):
        source = Path(__file__).resolve().with_name(fixture + '.cj')
        executable = args.out / fixture
        raw = executable.with_suffix('.bchir')
        command = [str(args.compiler.resolve()), str(source), '-O2', '--diagnostic-format=noColor']
        diagnostics = run(command + ['-o', str(executable)], executable.with_suffix('.compile.log'))
        warnings = [line for line in diagnostics.splitlines() if line.startswith(f'warning: {warning}')]
        checks.append((f'{fixture} diagnostics', warnings, []))
        run([executable.resolve()], executable.with_suffix('.run.log'))
        checks.append((f'{fixture} execution', 0, 0))
        run(command + ['--emit-chir=raw', '-o', str(raw)], executable.with_suffix('.chir.log'))
        checks.extend(inspect_chir(Chir(raw), source))

    for name, actual, expected in checks:
        if actual == expected:
            print(f'PASS {name}')
        else:
            print(f'FAIL {name}\n  actual: {actual}\n  expected: {expected}')
    return 0 if all(actual == expected for _, actual, expected in checks) else 1


if __name__ == '__main__':
    raise SystemExit(main())
