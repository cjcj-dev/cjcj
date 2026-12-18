import fs from 'node:fs';
import path from 'node:path';

export const hasExtendedTools = platform => ['linux-x64', 'windows-x64'].includes(platform.key);

export function javaInteropFiles(tuple) {
  return [
    ...['internal', 'lang'].flatMap(name =>
      ['cjo', 'bc'].map(ext => 'modules/' + tuple + '/java.' + name + '.' + ext),
    ),
    ...['internal', 'lang'].map(name => 'runtime/lib/' + tuple + '/libjava.' + name + '.so'),
    ...['internal', 'internalFFI', 'lang'].map(name => 'lib/' + tuple + '/libjava.' + name + '.a'),
    'lib/library-loader.jar',
  ];
}

/** tools/bin executables a Release SDK ships on this host (without the platform suffix). */
export function releaseTools(platform) {
  const tools = ['cjfmt', 'hle', 'cjcov', 'cjtrace-recover', 'cjcompat'];
  if (hasExtendedTools(platform)) tools.push('LSPServer', 'cjhead', 'cjlint', 'cjprof');
  return tools;
}

// Check the staged tree even when packaging a resumed host-sdk artifact.
export function assertSdkComponents(sdk, platform, profile) {
  const required = [
    'bin/cjc' + platform.exe,
    'modules/' + platform.tuple + '/std/std.core.cjo',
    'tools/bin/cjpm' + platform.exe,
    'tools/config/cangjie-repo.toml',
  ];
  if (profile === 'release') {
    if (hasExtendedTools(platform)) required.push('tools/share/java/cjprof.jar');
    required.push(...releaseTools(platform).map(name => 'tools/bin/' + name + platform.exe));
    if (platform.key === 'linux-x64') required.push(...javaInteropFiles(platform.tuple));
  } else if (profile !== 'ci' || platform.os !== 'linux') {
    throw Error('invalid SDK profile for ' + platform.key);
  }
  for (const rel of required) {
    const stat = fs.statSync(path.join(sdk, rel), { throwIfNoEntry: false });
    if (!stat?.isFile() || !stat.size) throw Error('missing ' + profile + ' SDK component: ' + rel);
  }
}
