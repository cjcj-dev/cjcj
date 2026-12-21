#!/usr/bin/env python3
"""Run the focused resolver tests with CJPM's test-enabled dependencies.

The cache tests use a CJPM test build. Integration-only runs can link
directly against ordinary release archives from cjpm build.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
from llvm_library import discover_llvm_library
import subprocess
import time


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--build-tree', type=Path, required=True)
    parser.add_argument('--sdk', type=Path, required=True)
    parser.add_argument('--interface-tree', type=Path,
                        help="Reuse one CJO interface snapshot while linking each arm's product archives")
    parser.add_argument('--out', type=Path, required=True)
    parser.add_argument('--integration-only', action='store_true')
    parser.add_argument('--target-dir', type=Path,
                        help="CJPM test target directory, or a release stage to reuse with --integration-only")
    args = parser.parse_args()
    tree, sdk, out = (p.resolve() for p in (args.build_tree, args.sdk, args.out))
    interface_tree = (args.interface_tree or tree).resolve()
    out.mkdir(parents=True, exist_ok=True)
    temporary = out / 'tmp'
    temporary.mkdir(exist_ok=True)
    env = os.environ.copy()
    env['CANGJIE_HOME'] = str(sdk)
    env['TMPDIR'] = str(temporary)
    env['PATH'] = os.pathsep.join([str(sdk / 'bin'), str(sdk / 'tools/bin'), env['PATH']])
    env['LD_LIBRARY_PATH'] = ':'.join(str(sdk / p) for p in (
        'runtime/lib/linux_x86_64_cjnative', 'lib/linux_x86_64_cjnative',
        'third_party/llvm/lib', 'tools/lib')) + ':/usr/lib/x86_64-linux-gnu'
    names = ['ResolverTestSupport_test.cj', 'GIMResolverIntegration_test.cj']
    if not args.integration_only:
        names.append('OverrideFunctionResolver_test.cj')
    names.append('FrozenModalInstantiation_test.cj')
    target = (args.target_dir or out / 'target').resolve()
    stage = (args.target_dir or tree / 'target').resolve()
    reuse_release = args.integration_only and (stage / 'release').is_dir()
    if reuse_release:
        target = stage
    interfaces = interface_tree / 'target' if args.interface_tree else target
    resolver = Path('packages/compiler_unittest/src/resolver_tests')
    sources = [tree / resolver / name for name in names]
    executable = out / 'resolver-tests'
    compiler = [str(sdk / 'bin/cjc'), '--diagnostic-format=noColor', '--trimpath', str(tree)]
    imports = ['--import-path', str(interfaces / 'release')]
    inputs = list(sources) + [Path(__file__).resolve()]
    # The cache tests need @When[test] on sema and matching exports throughout
    # its dependency graph. Keep this build under --out by default.
    if not reuse_release:
        prepare = [str(sdk / 'tools/bin/cjpm'), 'test', '-m', 'packages/compiler_unittest', '--no-run',
                   '--target-dir', str(target)]
        inputs.append(sdk / 'tools/bin/cjpm')
    else:
        # Stage builds omit the downstream compiler test harness.
        harness = out / 'compiler_unittest@cjcj'
        harness.mkdir(exist_ok=True)
        src = tree / 'packages/compiler_unittest/src'
        prepare = [*compiler, '-p', str(src), '--export-for-test', '--output-type=staticlib',
                   *imports, '--output-dir', str(harness), '-o', 'libcompiler_unittest@cjcj.a']
        inputs += sorted(p for p in src.glob('*.cj') if not p.name.endswith('_test.cj'))
        imports = ['--import-path', str(out), *imports]
    record = {'prepare': prepare, 'affinity': sorted(os.sched_getaffinity(0)),
              'uptime_before': subprocess.check_output(['uptime'], text=True).strip()}
    start = time.monotonic()
    with (out / 'build.log').open('w') as log:
        rc = subprocess.call(prepare, cwd=tree, env=env, stdout=log, stderr=subprocess.STDOUT)
    if rc:
        record.update(build_rc=rc, build_wall=time.monotonic() - start)
        (out / 'result.json').write_text(json.dumps(record, indent=2) + '\n')
        return rc

    # Link only the selected tests, optionally against a common CJO snapshot.
    command = [*compiler, '--test', '-O0', *imports, *map(str, sources), '-o', str(executable)]
    archives = []
    for directory in sorted((target / 'release').iterdir()):
        if not directory.is_dir() or directory.name in ('bin', 'unittest_bin'):
            continue
        if reuse_release and directory.name == 'compiler_unittest@cjcj':
            continue
        archives += sorted(directory.glob('*.a'))
        inputs += sorted((interfaces / 'release' / directory.name).glob('*.cjo'))
    if reuse_release:
        archives.append(harness / 'libcompiler_unittest@cjcj.a')
    shim = tree / 'runtime_shim/cjselfhost_llvmshim.o'
    config = tree / 'runtime_shim/cjc_runtime_config.o'
    shims = [shim, tree / 'runtime_shim/cjc_llvm_backend.o', config]
    llvm = discover_llvm_library(sdk)
    command += ['--link-options=' + ' '.join([
        '--export-dynamic', '--start-group', *map(str, archives), '--end-group', *map(str, shims),
        str(llvm), '-lstdc++'])]
    inputs += archives + shims + [sdk / 'bin/cjc', llvm]
    inputs += sorted((sdk / 'runtime/lib/linux_x86_64_cjnative').glob('*.so'))
    inputs += [sdk / 'lib/linux_x86_64_cjnative/libcangjie-std-core.a']
    (out / 'inputs.sha256').write_text(''.join(f'{digest(p)}  {p}\n' for p in inputs))
    record['command'] = command
    with (out / 'build.log').open('a') as log:
        record['build_rc'] = subprocess.call(command, cwd=tree, env=env, stdout=log, stderr=subprocess.STDOUT)
    record['build_wall'] = time.monotonic() - start
    if record['build_rc'] == 0:
        record['elf_sha256'] = digest(executable)
        start = time.monotonic()
        with (out / 'test.log').open('w') as log:
            record['test_rc'] = subprocess.call([str(executable), '--no-color', '--show-all-output',
                                                '--no-progress'], cwd=tree, env=env,
                                               stdout=log, stderr=subprocess.STDOUT)
        record['test_wall'] = time.monotonic() - start
    record['uptime_after'] = subprocess.check_output(['uptime'], text=True).strip()
    (out / 'result.json').write_text(json.dumps(record, indent=2) + '\n')
    return record.get('test_rc', record['build_rc'])


if __name__ == '__main__':
    raise SystemExit(main())
