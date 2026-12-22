#!/usr/bin/env python3
"""Compare optimized Cangjie programs with their -O0 behaviour. See README.md.

Exit status: 0 all equal, 1 a divergence, 2 no divergence but a configuration could not be tested.
"""
import argparse
import difflib
import os
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import shlex
import shutil
import signal
import subprocess
import sys
import tempfile

from generate import generate

HERE = Path(__file__).resolve().parent
CONFIGS = {
    'O0': ['-O0'],
    'O2': ['-O2'],
    'O2-g': ['-O2', '-g'],
    'O3': ['-O3'],
    'thinlto': ['-O2', '--lto=thin', '--dy-std'],
    'thinlto-static': ['-O2', '--lto=thin', '--static-std'],
}
HELLO = 'main() { println("hello") }\n'
# Planted fault, and the kind of failure the runner must report for it.
PLANTS = {'stdout': 'stdout', 'stderr': 'stderr', 'exit': 'exit code', 'throw': 'exit code',
          'hang': 'timeout', 'build': 'build'}


def execute(command, cwd, env, timeout):
    """Return (status, stdout, stderr); status is an exit code, a negative signal or 'timeout'."""
    process = subprocess.Popen(command, cwd=cwd, env=env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                               stderr=subprocess.PIPE, start_new_session=True)
    try:
        out, err = process.communicate(timeout=timeout)
        return process.returncode, out, err
    except subprocess.TimeoutExpired:
        os.killpg(process.pid, signal.SIGKILL)
        out, err = process.communicate()
        return 'timeout', out, err


class Suite:
    def __init__(self, sdk, out, options):
        self.sdk, self.out, self.options = sdk, out, options
        self.pool = ThreadPoolExecutor(options.jobs)
        llvm = sdk / 'third_party/llvm'
        self.llvm_bin = llvm / 'bin'
        libraries = [sdk / 'runtime/lib/linux_x86_64_cjnative', sdk / 'tools/lib', llvm / 'lib']
        self.env = {key: value for key, value in os.environ.items() if not key.startswith('cj')}
        self.env.update(CANGJIE_HOME=str(sdk), NO_COLOR='1', LD_LIBRARY_PATH=':'.join(map(str, libraries)))
        self.heaps = {'default': self.env, 'stress': {**self.env, 'cjHeapSize': options.heap}}

    def command(self, source, config, plant=None, extra=()):
        cfg = ['--cfg', f'plant={plant}'] if plant else []
        return [str(self.sdk / 'bin/cjc'), '-Woff', 'all', *CONFIGS[config], *cfg, *extra, source.name, '-o', 'program']

    def build(self, source, config, plant=None):
        """Build in a fresh directory, so a failed build can never run a stale program."""
        work = self.out / 'work' / source.stem / config
        shutil.rmtree(work, ignore_errors=True)
        work.mkdir(parents=True)
        shutil.copy(source, work)
        status, out, err = execute(self.command(source, config, plant), work, self.env, self.options.timeout * 4)
        (work / 'build.log').write_bytes(out + err)
        if status == 0 and not (work / 'program').is_file():
            status = 'no output file'
        return work, status

    def check(self, source, config, oracle, plant=None):
        """Return the failures of one configuration as (config, heap, kind, detail)."""
        work, status = self.build(source, config, plant)
        if status != 0:
            return [(config, '-', 'build', f'status {status}, see {config}/build.log')]
        failures = []
        for heap, env in self.heaps.items():
            for attempt in range(self.options.repeat):
                status, out, err = result = execute(['./program'], work, env, self.options.timeout)
                for name, data in (('status', str(status).encode()), ('stdout', out), ('stderr', err)):
                    (work / f'{heap}.{attempt}.{name}').write_bytes(data)
                kinds = [kind for kind, a, b in zip(('exit code', 'stdout', 'stderr'), result, oracle) if a != b]
                if kinds:
                    kind = 'timeout' if status == 'timeout' else kinds[0]
                    failures.append((config, heap, kind, f'run {attempt}: status {status}, differs in {", ".join(kinds)}'))
                    break
        return failures

    def case(self, source, configs, plants=None):
        plants = plants or {}
        work, status = self.build(source, 'O0', plants.get('O0'))
        if status != 0:
            return [('O0', '-', 'build', f'status {status}, see O0/build.log')]
        oracle = execute(['./program'], work, self.env, self.options.timeout)
        for name, data in (('status', str(oracle[0]).encode()), ('stdout', oracle[1]), ('stderr', oracle[2])):
            (work.parent / f'oracle.{name}').write_bytes(data)  # the O0 directory is rebuilt below
        if oracle[0] != 0 or oracle[2]:
            return [('O0', 'default', 'oracle', f'status {oracle[0]}, {len(oracle[2])} bytes on stderr')]
        # O0 is built and run again against its own first run: this exposes flaky cases and collector bugs at O0.
        checks = [self.pool.submit(self.check, source, config, oracle, plants.get(config))
                  for config in ['O0', *configs]]
        return [failure for check in checks for failure in check.result()]

    def evidence(self, source, failures):
        """Keep the source, commands, outputs and the O0 against failing optimized IR."""
        target = self.out / 'failures' / source.stem
        shutil.rmtree(target, ignore_errors=True)
        shutil.copytree(self.out / 'work' / source.stem, target, ignore=shutil.ignore_patterns('*.cjo'))
        lines, texts = [], {}
        for config in ['O0', *sorted({f[0] for f in failures} - {'O0'})]:
            temps = target / config / 'temps'
            temps.mkdir()
            command = self.command(source, config, extra=['--save-temps', 'temps'])
            lines += [f'# {config}', shlex.join(command)]
            execute(command, target / config, self.env, self.options.timeout * 4)
            text = []
            for bitcode in sorted(temps.glob('*.opt.bc')) or sorted(temps.glob('*.bc')):
                execute([str(self.llvm_bin / 'llvm-dis'), bitcode.name], temps, self.env, 60)
                text += bitcode.with_suffix('.ll').read_text(errors='replace').splitlines(True)
            texts[config] = text
            if config != 'O0':
                diff = difflib.unified_diff(texts['O0'], text, 'O0', config)
                (target / f'O0-{config}.ll.diff').write_text(''.join(diff))
        lines += ['# failures', *(' | '.join(f) for f in failures)]
        (target / 'report.txt').write_text('\n'.join(lines) + '\n')


def self_test(suite):
    """Plant each kind of fault in each configuration; every one must be reported, and nothing else."""
    source = HERE / 'control/planted.cj'
    configs = [c for c in CONFIGS if c not in ('O0', 'thinlto-static')]
    passed = True
    for kind, expected in [('none', None), *PLANTS.items()]:
        for victim in configs:
            plants = {config: 'none' for config in CONFIGS}
            plants[victim] = kind
            found = suite.case(source, configs, plants)
            good = ({(f[0], f[2]) for f in found} == {(victim, expected)}) if expected else not found
            passed &= good
            print(f'{"ok" if good else "WRONG":5} plant={kind} in {victim}: '
                  + ('; '.join(' | '.join(f) for f in found) or 'no divergence'), flush=True)
            if kind == 'none':
                break
    return passed


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('sdk_path', nargs='?', type=Path)
    parser.add_argument('out_path', nargs='?', type=Path)
    parser.add_argument('--sdk', type=Path, help='default: $CANGJIE_HOME')
    parser.add_argument('--out', type=Path, help='logs and binaries; default: a new temporary directory')
    parser.add_argument('--case', action='append', help='only run this case or fuzz_SEED')
    parser.add_argument('--fuzz', type=int, default=24, metavar='N', help='number of generated programs')
    parser.add_argument('--seed', type=int, default=1, help='first generator seed')
    parser.add_argument('--repeat', type=int, default=2, help='runs of each binary under each heap size')
    parser.add_argument('--heap', default='8MB', help='cjHeapSize of the stress runs')
    parser.add_argument('--timeout', type=int, default=60, help='seconds for one run')
    parser.add_argument('--jobs', type=int, default=min(12, os.cpu_count() or 1))
    parser.add_argument('--keep', action='store_true', help='keep the binaries of passing programs')
    parser.add_argument('--self-test', action='store_true', help='check that planted faults are detected')
    options = parser.parse_args()
    sdk = options.sdk or options.sdk_path or os.environ.get('CANGJIE_HOME')
    if not sdk or not (Path(sdk) / 'bin/cjc').is_file():
        parser.error('pass --sdk PATH or set CANGJIE_HOME to an SDK containing bin/cjc')
    out = (options.out or options.out_path or Path(tempfile.mkdtemp(prefix='gc-opt-diff-'))).resolve()
    out.mkdir(parents=True, exist_ok=True)
    suite = Suite(Path(sdk).resolve(), out, options)
    print(execute([str(suite.sdk / 'bin/cjc'), '-v'], out, suite.env, 60)[1].decode().strip())
    print(f'sdk {suite.sdk}\nout {out}', flush=True)
    if options.self_test:
        options.timeout = min(options.timeout, 5)
        return 0 if self_test(suite) else 1

    generated = out / 'generated'
    generated.mkdir(exist_ok=True)
    hello = generated / 'hello.cj'
    hello.write_text(HELLO)
    configs = [config for config in CONFIGS if config != 'O0']
    failures = suite.case(hello, configs)
    blocked = [config for config in configs if any(f[0] == config for f in failures)]
    if failures:
        suite.evidence(hello, failures)
        if any(f[0] == 'O0' for f in failures):
            blocked = configs
        for failure in failures:
            print('BLOCKED hello world: ' + ' | '.join(failure), flush=True)
    configs = [config for config in configs if config not in blocked]
    if not configs:
        return 1
    sources = sorted((HERE / 'cases').glob('*.cj'))
    for seed in range(options.seed, options.seed + options.fuzz):
        path = generated / f'fuzz_{seed}.cj'
        path.write_text(generate(seed))
        sources.append(path)
    if options.case:
        sources = [s for s in sources if s.stem in options.case]
    if not sources:
        parser.error('no case selected')

    def job(source):
        failures = suite.case(source, configs)
        if failures:
            suite.evidence(source, failures)
        if not options.keep:
            shutil.rmtree(out / 'work' / source.stem)
        return failures

    red = 0
    print('case'.ljust(26) + ''.join(c.ljust(16) for c in ['O0', *configs]), flush=True)
    with ThreadPoolExecutor(options.jobs) as pool:
        for source, failures in zip(sources, pool.map(job, sources)):
            red += bool(failures)
            broken = any(f[0] == 'O0' and f[2] in ('build', 'oracle') for f in failures)
            cells = []
            for config in ['O0', *configs]:
                found = next((f for f in failures if f[0] == config), None)
                cells.append(f'{found[2]}/{found[1]}' if found else 'not run' if broken else 'ok')
            print(source.stem.ljust(26) + ''.join(cell.ljust(16) for cell in cells), flush=True)
            for failure in failures:
                print('  RED ' + ' | '.join(failure), flush=True)
    print(f'{len(sources)} programs, {red} red; configurations: O0 {" ".join(configs)}; '
          f'blocked: {" ".join(blocked) or "none"}')
    return 1 if red else 2 if blocked else 0


if __name__ == '__main__':
    sys.exit(main())
