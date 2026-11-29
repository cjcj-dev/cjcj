#!/usr/bin/env python3
"""Check the emitted LLVM attachments, run the dispatch, then check GlobalDCE's missing-metadata control."""
import argparse
from pathlib import Path
import re
import subprocess
import tempfile


def output(*args, cwd=None):
    return subprocess.check_output(args, cwd=cwd, text=True)


def trees(ir, attachment):
    nodes = dict(re.findall(r'^!(\d+) = !\{(.*)\}$', ir, re.M))

    def decode(index):
        return tuple(label or decode(child) for label, child in
                     re.findall(r'!"([^"]+)"|!(\d+)', nodes[index]))

    return [decode(index) for index in re.findall(r'!' + attachment + r' !(\d+)', ir)]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ('cjc', 'llvm-dis', 'opt'):
        parser.add_argument('--' + name, type=Path, required=True)
    args = parser.parse_args()
    fixtures = Path(__file__).resolve().parent
    with tempfile.TemporaryDirectory() as temp:
        work = Path(temp)
        exe = work / 'dispatch'
        output(args.cjc, fixtures / 'nested.cj', '--save-temps', work, '-o', exe, cwd=work)
        result = output(exe, cwd=work).strip()
        assert result == '42', result
        calls, impls = [], []
        for bc in sorted(work.glob('*.bc')):
            if not bc.name.endswith('.opt.bc'):
                ir = output(args.llvm_dis, bc, '-o', '-')
                calls.extend(trees(ir, 'objType'))
                impls.extend(trees(ir, 'inheritedType'))
        def triple(arg):
            return ('vfetree:Triple.tt', ('vfetree:Pair.tt', arg, 'Bool.ti'), 'Int64.ti', 'Bool.ti')
        assert triple(('$g',)) in calls, calls
        assert triple('Int64.ti') in impls, impls
        print('dispatch=42; objType and inheritedType contain the expected trees')

    ir = output(args.opt, '-passes=globaldce', '--cangjie-pipeline',
                '--enable-cangjie-typeinfo-elimination=false', '-S',
                fixtures / 'missing-metadata.ll', '-o', '-')
    assert '@annotated = global [2 x i8*] [i8* bitcast (i32 ()* @live to i8*), i8* null]' in ir
    assert '@unannotated = global [1 x i8*] [i8* bitcast (i32 ()* @keep to i8*)]' in ir
    assert '@other = global [1 x i8*] [i8* bitcast (i32 ()* @alsoLive to i8*)]' in ir
    assert '@different = global [1 x i8*] zeroinitializer' in ir
    print('GlobalDCE retained the live slot and the unannotated table; removed the unused annotated slot')


if __name__ == '__main__':
    main()
