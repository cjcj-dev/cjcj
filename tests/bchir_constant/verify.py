#!/usr/bin/env python3
"""Check product-emitted final CHIR, independently of compiler exit status.

Print every target observation, including failure. A missing dump or unsuccessful
compiler invocation is reported separately and is not counted as a valid cut.
"""
import argparse
import json
from pathlib import Path
import re


EXPECTED = {
    'literals': ['41', 'true'], 'load_control': ['41', '41'],
    'scalars': ['-17', '2.5', "'x'", '29'], 'enum': ['1', '1'],
    'nested': [['41', 'true'], ['1.5', "'x'"]], 'scalar': '41',
}


def arena_value(text, name):
    if name == 'scalar':
        result = re.search(r'^global @_CNat6answerE: Ref<Int64> = (-?\d+)$', text, re.M)
        return result[1] if result else None
    symbol = '6values' if name == 'nested' else '4pair'
    body = text.partition(f'func @_CGVat{symbol}Hv: () -> Void {{\n')[2].partition('\n}')[0]
    # Follow the stored value through definitions in program order. Unused
    # literals elsewhere in the initializer cannot satisfy the assertion.
    values = {}
    for line in body.splitlines():
        store = re.fullmatch(r'\s*Store (%\d+), @_CNat' + symbol + 'E', line)
        if store:
            return values.get(store[1])
        definition = re.fullmatch(r'\s*(%\d+): .* = (\w+) (.*)', line)
        if not definition:
            continue
        ref, op, args = definition.groups()
        if op == 'Constant':
            if args == 'Rune(120)':
                args = "'x'"
            elif re.fullmatch(r'-?\d+\.\d+', args):
                args = str(float(args))
            values[ref] = args
        elif op == 'ClassStaticCast' and name == 'enum':
            values[ref] = values.get(args)
        elif op == 'Tuple':
            values[ref] = [values.get(arg) for arg in args.split(', ')]
    return None


def check(path, name):
    text = path.read_text()
    expected = EXPECTED[name]
    if 'func @_CGV' in text or name == 'scalar':
        values = arena_value(text, name)
        print('TARGET_LITERAL', name, values, 'expected', expected)
        return values == expected
    functions = re.split(r'(?=^.*\bFunc @)', text, flags=re.M)
    body = next((f for f in functions if 'srcCodeIdentifier: gv$_pair,' in f), '')
    definitions = dict(re.findall(r'^\s*(%\w+):.*? = (.*)$', body, re.M))
    tuples = re.findall(r'= Tuple\(([^\n]*)\)', body)
    args = tuples[-1].split(', ') if tuples else []
    expressions = [definitions.get(arg, '') for arg in args]
    # Source literal text is present either as the operand (upstream layout) or
    # in the old diagnostic comment. Check value and producer, never line count.
    values = []
    for expr in expressions:
        if name == 'enum' and expr.startswith('TypeCast('):
            ref = re.search(r'TypeCast\((%\w+)', expr)
            expr = definitions.get(ref[1], '') if ref else ''
        match = re.search(r'Constant\(([^)]*)\)(?:\s*//\s*(.*))?', expr)
        value = (match[1] or match[2] or '').strip() if match else None
        if value is not None and re.fullmatch(r'-?[0-9]+(?:\.[0-9]+)?[iuf]', value):
            value = value[:-1]
        values.append(value)
    ok = len(values) == len(expected) and all(
        v is not None and (v == e or (name == 'scalars' and e == '2.5' and float(v) == 2.5))
        for v, e in zip(values, expected))
    if name == 'enum':
        ok = ok and 'Load(@_CNat6chosenE)' not in body
    print('TARGET_LITERAL', json.dumps(dict(name=name, values=values, expected=expected,
                                            passed=ok, path=str(path))))
    return ok


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('root', type=Path)
    p.add_argument('--case', action='append', choices=EXPECTED)
    args = p.parse_args()
    results = []
    for name in (args.case or EXPECTED):
        directory = args.root / ('core-' + name)
        record = json.loads((directory / 'result.json').read_text())
        dumps = list((directory / 'output_CHIR').glob('*_EraseUselessDebugExpr.chirtxt'))
        if record['rc'] != 0 or len(dumps) != 1:
            print('ENTRY_FAILURE', name, 'compiler_rc=', record['rc'], 'dumps=', dumps)
            results.append(False)
        else:
            results.append(check(dumps[0], name))
    raise SystemExit(0 if all(results) else 1)


if __name__ == '__main__':
    main()
