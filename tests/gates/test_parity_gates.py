"""Run the gate CLIs against deterministic compiler and disassembler fixtures."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

GATES = Path(__file__).resolve().parent


class ParityGates(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.corpus = self.root / 'corpus'
        self.corpus.mkdir()
        (self.corpus / 'sample.cj').touch()
        self.ref = self.root / 'bin/cjc'
        self.cand = self.root / 'candidate'
        self.env = dict(os.environ, CANGJIE_HOME=tmp.name, DIFFTEST_TC=tmp.name,
                        DIFFTEST_SELF=str(self.cand), DIFFTEST_REF=str(self.ref),
                        TYPEDEFGATE_OUT=tmp.name, CJ_HOST_RTLIB='')

    def tool(self, path, body):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text('#!/bin/sh\nset -eu\nif [ "$1" = --version ]; then exit 0; fi\n' + body)
        path.chmod(0o755)

    def check_gate(self, cmd, status):
        result = subprocess.run(cmd, env=self.env, text=True, capture_output=True, timeout=30)
        self.assertEqual(result.returncode, status, result.stdout + result.stderr)
        return result.stdout

    def test_bitcode(self):
        for case, status in [('identical', 0), ('failed-compile', 1), ('failed-dis', 1),
                             ('empty', 1), ('different', 1)]:
            for gate in ['bcgate.py', 'sc_bcgate.py']:
                with self.subTest(case=case, gate=gate):
                    for compiler in [self.cand, self.ref]:
                        value = int(case == 'different' and compiler == self.cand)
                        self.tool(compiler, f'''while [ "$1" != --save-temps ]; do shift; done
echo {value} > "$2/main.bc"
touch "$2/extra.bc"
exit {int(case == 'failed-compile')}
''')
                    self.tool(self.root / 'third_party/llvm/bin/llvm-dis', f'''
echo '; ModuleID = test'
if [ "${{1##*/}}" = extra.bc ]; then exit {int(case == 'failed-dis')}; fi
if [ "{case}" = empty ]; then exit 0; fi
echo 'define i32 @f() {{'
echo "  ret i32 $(cat "$1")"
echo '}}'
''')
                    args = ['--corpus', self.corpus] if gate == 'bcgate.py' else ['--no-cache', 'basic']
                    out = self.check_gate([sys.executable, '-B', GATES / gate, '--self', self.cand, *args], status)
                    if gate == 'bcgate.py':
                        self.assertIn(f'fully-identical samples: {1 - status}/1', out)
                    elif case not in ('identical', 'different'):
                        self.assertIn('basic: ERROR', out)

    def test_typedef(self):
        def reject(message, rc=1, pos='1:2'):
            return f"echo 'error: {message}\n ==> sample.cj:{pos}\n1 error generated' >&2\nexit {rc}"

        def product(rc):
            return f'''printf '#!/bin/sh\\nexit {rc}\\n' > "$3"\nchmod +x "$3"'''

        diag = 'incompatible type at ' + 'x' * 130
        for case, ref, cand, status in [
            ('success', product(0), product(0), 0),
            ('exact rejection', reject(diag), reject(diag), 0),
            ('empty', 'exit 1', 'exit 1', 1),
            ('summary only', 'echo 1 error generated; exit 1', 'echo 1 error generated; exit 1', 1),
            ('one failed', product(0), reject(diag), 1),
            ('timeout vs signal', 'exit 124', 'exit 139', 1),
            ('same timeout', reject(diag, 124), reject(diag, 124), 1),
            ('same crash', reject(diag, 139), reject(diag, 139), 1),
            ('partial match', reject('bad type'), reject('bad type alias'), 1),
            ('prefix', reject(diag + 'A'), reject(diag + 'B'), 1),
            ('location', reject(diag), reject(diag, pos='2:1'), 1),
            ('failed product', product(139), product(139), 1),
        ]:
            with self.subTest(case=case):
                self.tool(self.ref, ref)
                self.tool(self.cand, cand)
                out = self.check_gate(['zx', GATES / 'typedefgate.mjs', self.corpus], status)
                self.assertIn(f'TOTAL=1  PASS={1 - status}', out)

    def test_unexpected_outcome(self):
        for sample, body in [('basic_alias.cj', 'echo "error: unexpected\n ==> basic_alias.cj:1:2" >&2\nexit 1'),
                             ('cycle_simple.cj', '''printf '#!/bin/sh\\nexit 0\\n' > "$3"\nchmod +x "$3"''')]:
            with self.subTest(sample=sample):
                next(self.corpus.glob('*.cj')).rename(self.corpus / sample)
                self.tool(self.ref, body)
                self.tool(self.cand, body)
                out = self.check_gate(['zx', GATES / 'typedefgate.mjs', self.corpus], 1)
                self.assertIn('TOTAL=1  PASS=0  MISMATCH=1', out)


if __name__ == '__main__':
    unittest.main()
