#!/usr/bin/env python3
"""Exercise CLI stdout and atexit diagnostics on an existing product compiler."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess


DIAGNOSTIC = re.compile(
    r'^CJCJ_JOBSERVER acquired=(\d+) released=(\d+) active=(\d+) '
    r'peak=(\d+) held_tokens=(\d+)$', re.M)
FALLBACK_WARNING = ('warning: CJPM_JOBSERVER is enabled but no usable GNU jobserver '
                    'was inherited; using -j fallback')
FIFO_WARNING = 'warning: unusable inherited GNU jobserver FIFO; using -j fallback'


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--compiler', type=Path, required=True)
    parser.add_argument('--source', type=Path, required=True)
    parser.add_argument('--out', type=Path, required=True)
    parser.add_argument('--only', choices=['version', 'scan'])
    args = parser.parse_args()
    compiler = args.compiler.resolve(strict=True)
    source = args.source.resolve(strict=True)
    args.out.mkdir(parents=True, exist_ok=False)
    results = []

    def check(name, passed, detail):
        results.append(dict(name=name, passed=bool(passed), detail=detail))
        print(f'TARGET {name}: {"PASS" if passed else "FAIL"} {detail}', flush=True)

    runs = {}
    clean_env = dict(os.environ)
    for key in ('CARGO_MAKEFLAGS', 'MAKEFLAGS', 'MFLAGS', 'CJPM_JOBSERVER', 'CJCJ_JOBSERVER_TRACE'):
        clean_env.pop(key, None)

    def run_compiler(label, flags, *, pass_fds=(), **env):
        command = [str(compiler), *flags]
        run = subprocess.run(command, env={**clean_env, **env}, pass_fds=pass_fds,
                             capture_output=True, timeout=120)
        (args.out / (label + '.stdout')).write_bytes(run.stdout)
        (args.out / (label + '.stderr')).write_bytes(run.stderr)
        (args.out / (label + '.rc')).write_text(str(run.returncode) + '\n')
        runs[label] = dict(command=command, rc=run.returncode,
                           stdout=run.stdout.decode(), stderr=run.stderr.decode())
        check(label + '-exit', run.returncode == 0, f'rc={run.returncode}')
        return runs[label]

    def check_scan(mode, *, slots=0, warning=None, jobs=2, **env):
        label = 'scan-' + mode
        flags = ['-p', str(source), '--scan-dependency', '-j', str(jobs)]
        run = run_compiler(label, flags, CJCJ_JOBSERVER_TRACE='1', **env)
        check(label + '-stdout', run['stdout'] == runs['scan-off']['stdout'], 'same scan output')
        stats = DIAGNOSTIC.findall(run['stderr'])
        balanced = False
        if len(stats) == 1:
            acquired, released, active, peak, held = map(int, stats[0])
            if slots:
                within_limit = 0 < peak <= slots and acquired >= peak
            else:
                within_limit = peak == acquired == 0
            balanced = within_limit and acquired == released and active == held == 0
        check(label + '-budget', balanced, f'exit statistics={stats}')
        warnings = [line for line in run['stderr'].splitlines() if 'warning:' in line]
        check(label + '-warnings', warnings == ([warning] if warning else []), f'warnings={warnings}')

    for name, flags in [('version', ['-v']),
                        ('scan', ['-p', str(source), '--scan-dependency'])]:
        if args.only and args.only != name:
            continue
        for trace in (False, True):
            label = f'{name}-{"on" if trace else "off"}'
            fifo = args.out / (label + '.fifo')
            os.mkfifo(fifo)
            fd = os.open(fifo, os.O_RDWR | os.O_NONBLOCK)
            try:
                os.write(fd, b'+')
                env = dict(MAKEFLAGS=f'--jobserver-auth=fifo:{fifo.resolve()}', CJPM_JOBSERVER='1')
                if trace:
                    env['CJCJ_JOBSERVER_TRACE'] = '1'
                run_compiler(label, flags, **env)
                try:
                    token = os.read(fd, 2)
                except BlockingIOError:
                    token = b''
                check(label + '-fifo', token == b'+', f'returned={token!r}')
            finally:
                os.close(fd)
                fifo.unlink()

        off, on = runs[name + '-off'], runs[name + '-on']
        check(name + '-stdout-stable', off['stdout'] == on['stdout'], 'trace off/on byte comparison')
        for suffix in ('off', 'on'):
            output = runs[name + '-' + suffix]['stdout']
            if name == 'scan':
                try:
                    value = json.loads(output)
                    valid = isinstance(value, (list, dict))
                except json.JSONDecodeError:
                    valid = False
            else:
                # Match cjpm's consumption of everything after Target: as a triple.
                target = output.split('Target:', 1)[-1].strip()
                valid = ('Cangjie Compiler:' in output and
                         re.fullmatch(r'[\w]+-[\w]+-[\w]+-[\w]+', target) is not None)
            check(name + '-' + suffix + '-protocol', valid, 'complete stdout consumed')
        diagnostic = DIAGNOSTIC.findall(on['stdout'] + on['stderr'])
        check(name + '-diagnostic-channel', len(diagnostic) == 1 and
              'CJCJ_JOBSERVER' not in on['stdout'], 'atexit statistics exclusively on stderr')
        check(name + '-trace-off', 'CJCJ_JOBSERVER' not in off['stdout'] + off['stderr'],
              'no statistics with trace unset')
        check(name + '-lease-balance', len(diagnostic) == 1 and
              diagnostic[0][0] == diagnostic[0][1] and diagnostic[0][2] == '0' and
              diagnostic[0][4] == '0', f'exit statistics={diagnostic}')

        if name == 'scan':
            # An empty FIFO permits exactly one worker even with -j 2.
            fifo = (args.out / 'inherited.fifo').resolve()
            os.mkfifo(fifo)
            auth = f'--jobserver-auth=fifo:{fifo}'
            try:
                check_scan('inherited', MAKEFLAGS=auth, slots=1)
                check_scan('disabled', MAKEFLAGS=auth, CJPM_JOBSERVER='0')
                check_scan('standalone')
                check_scan('unusable', MAKEFLAGS=auth + '.missing', warning=FIFO_WARNING)
                check_scan('fallback', CJPM_JOBSERVER='1', jobs=1, slots=1, warning=FALLBACK_WARNING)
                check_scan('negative', MAKEFLAGS='--jobserver-auth=3,4 --jobserver-auth=-2,-2')
                check_scan('last-fds', MAKEFLAGS=auth + '\t--jobserver-fds=-2,-2', CJPM_JOBSERVER='1')
                check_scan('last-auth', MAKEFLAGS='--jobserver-fds=-2,-2 ' + auth, slots=1)
            finally:
                fifo.unlink()

            reader, writer = os.pipe()
            pipe_auth = f'--jobserver-fds={reader},{writer}'
            inherited = (reader, writer)
            try:
                check_scan('closed-pipe', MAKEFLAGS=pipe_auth)
                check_scan('blocking-pipe', MAKEFLAGS=pipe_auth, pass_fds=inherited)
                check('blocking-flags', os.get_blocking(reader), 'shared reader kept blocking')
                os.set_blocking(reader, False)
                check_scan('empty-pipe', MAKEFLAGS=pipe_auth, pass_fds=inherited, slots=1)
                os.write(writer, b'X')
                check_scan('seeded-pipe', MAKEFLAGS=pipe_auth, pass_fds=inherited, slots=2)
                check_scan('pipe-override', MAKEFLAGS=pipe_auth + ' --jobserver-auth=-2,-2',
                           pass_fds=inherited)
                check_scan('wrong-writer', MAKEFLAGS=f'--jobserver-auth={reader},{reader}',
                           pass_fds=inherited)
                os.set_blocking(writer, False)
                check_scan('wrong-reader', MAKEFLAGS=f'--jobserver-auth={writer},{writer}',
                           pass_fds=inherited)
                sentinel = (args.out / 'regular-file').resolve()
                sentinel.write_bytes(b'untouched')
                with sentinel.open('r+b') as file:
                    fd = file.fileno()
                    os.set_blocking(fd, False)
                    check_scan('regular-path', MAKEFLAGS=f'--jobserver-auth=fifo:{sentinel}',
                               warning=FIFO_WARNING)
                    check_scan('regular-reader', MAKEFLAGS=f'--jobserver-auth={fd},{writer}',
                               pass_fds=(fd, writer))
                    check_scan('regular-writer', MAKEFLAGS=f'--jobserver-auth={reader},{fd}',
                               pass_fds=(reader, fd))
                    check('regular-file-intact', file.tell() == 0 and sentinel.read_bytes() == b'untouched',
                          'file contents and offset preserved')
                try:
                    token = os.read(reader, 2)
                except BlockingIOError:
                    token = b''
                check('pipe-token-intact', token == b'X', f'returned={token!r}')
            finally:
                os.close(reader)
                os.close(writer)

    record = dict(compiler=str(compiler),
                  compiler_sha256=hashlib.sha256(compiler.read_bytes()).hexdigest(),
                  source=str(source), runs=runs, results=results)
    (args.out / 'result.json').write_text(json.dumps(record, indent=2) + '\n')
    return 0 if all(item['passed'] for item in results) else 1


if __name__ == '__main__':
    raise SystemExit(main())
