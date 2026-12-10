/**
 * Language-level checks for an installed SDK: parsing of the `[package]
 * compile-option` string from cjpm.toml (TOML string decoding plus shell-like
 * argument splitting) and the runtime's deferred gc_unit language tests, run
 * against the installed compiler and runtime libraries.
 */

import assert from 'node:assert/strict';
import fs from 'node:fs/promises';
import path from 'node:path';
import { ensureDir, run } from '../common.mjs';

export function packageCompileOptions(manifest, source = 'cjpm.toml') {
  const fail = (why) => {
    throw new Error(`${source}: [package] compile-option ${why}`);
  };
  let table = '';
  let value;
  for (const [index, raw] of manifest.split(/\r?\n/).entries()) {
    const line = raw.trim();
    if (line === '' || line.startsWith('#')) continue;
    const header = line.match(/^\[(\[?)\s*([A-Za-z0-9_.-]+)\s*\]\1\s*(?:#.*)?$/);
    if (header) {
      table = header[1] ? `[${header[2]}]` : header[2];
      continue;
    }
    if (table === '' && /^package\s*\.\s*compile-option\s*=/.test(line)) {
      fail(`as a dotted key on line ${index + 1} is not supported`);
    }
    if (table !== 'package') continue;
    const entry = line.match(/^(?:compile-option|"compile-option"|'compile-option')\s*=\s*(.*)$/);
    if (!entry) continue;
    if (value !== undefined) fail(`is defined again on line ${index + 1}`);
    value = decodeString(entry[1], (why) => fail(`on line ${index + 1} ${why}`));
  }
  return splitArguments(value ?? '', fail);
}

const BASIC_ESCAPES = { b: '\b', t: '\t', n: '\n', f: '\f', r: '\r', '"': '"', '\\': '\\' };

function decodeString(text, fail) {
  let body;
  let rest;
  if (text.startsWith('"""') || text.startsWith("'''")) {
    fail('is a multi-line string, which is not supported');
  } else if (text.startsWith('"')) {
    const match = text.match(/^"((?:[^"\\]|\\.)*)"(.*)$/);
    if (!match) fail('is an unterminated string');
    body = match[1].replace(
      /\\(?:u([0-9A-Fa-f]{4})|U([0-9A-Fa-f]{8})|(.))/g,
      (all, short, long, single) => {
        if (single !== undefined) {
          if (!Object.hasOwn(BASIC_ESCAPES, single)) fail(`has an invalid escape ${all}`);
          return BASIC_ESCAPES[single];
        }
        const code = parseInt(short ?? long, 16);
        if (code > 0x10ffff || (code >= 0xd800 && code <= 0xdfff))
          fail(`has an invalid escape ${all}`);
        return String.fromCodePoint(code);
      },
    );
    rest = match[2];
  } else if (text.startsWith("'")) {
    const match = text.match(/^'([^']*)'(.*)$/);
    if (!match) fail('is an unterminated string');
    [, body, rest] = match;
  } else {
    fail(`must be a string, found ${JSON.stringify(text)}`);
  }
  if (!/^\s*(?:#.*)?$/.test(rest))
    fail(`has unexpected text after the string: ${JSON.stringify(rest.trim())}`);
  return body;
}

function splitArguments(options, fail) {
  const argument = /\s*(?:"((?:[^"\\]|\\.)*)"|'([^']*)'|([^\s"']+))(?=\s|$)/y;
  const result = [];
  let at = 0;
  while (!/^\s*$/.test(options.slice(at))) {
    argument.lastIndex = at;
    const match = argument.exec(options);
    if (!match) fail(`has unsupported quoting near ${JSON.stringify(options.slice(at).trim())}`);
    if (match[1] !== undefined) {
      try {
        result.push(JSON.parse(`"${match[1]}"`));
      } catch {
        fail(`has an invalid escape in the argument "${match[1]}"`);
      }
    } else {
      result.push(match[2] ?? match[3]);
    }
    at = argument.lastIndex;
  }
  return result;
}

export async function installedLanguage(inputs, sdk, platform, work, env) {
  const root = path.resolve(inputs);
  const runtime = root + '/runtime';
  const unit = runtime + '/tests/gc_unit';
  const bin = sdk + '/bin/cjc';
  const dir = work + '/gc-unit';
  const library = sdk + '/runtime/lib/' + platform.tuple;
  ensureDir(dir);
  const status = Object.fromEntries(
    (await fs.readFile(runtime + '/CMakebuild/gc-unit.status', 'utf8'))
      .trim()
      .split(/\r?\n/)
      .map((field) => [field.split('=')[0], field.slice(field.indexOf('=') + 1)]),
  );
  assert.equal(status.GATE, 'PASS');
  assert.equal(status.CPP_SUITE, 'PASS');
  assert.equal(status.LANGUAGE_TESTS, 'LANGUAGE_DEFERRED');
  for (const file of [
    bin,
    library + '/libcangjie-runtime.so',
    library + '/libboundscheck.so',
    sdk + '/runtime/include/schedule.h',
    sdk + '/lib/' + platform.tuple + '/libcangjie-std-core.a',
    sdk + '/third_party/llvm/bin/llc',
    sdk + '/third_party/llvm/bin/opt',
  ])
    await fs.access(file);
  const opt = {
    env: {
      ...env,
      GC_UNIT_SOURCE_ROOT: root,
      GC_UNIT_OUT: dir,
      CJC: bin,
      CANGJIE_HOME: sdk,
      GC_UNIT_CJC_RUNTIME_LIB_DIR: library,
      GCV2_RUNTIME_LIB_DIR: library,
      GCV2_RUNTIME_OUTPUT_ROOT: sdk + '/runtime',
      GCV2_RUNTIME_BUILD_DIR: runtime + '/CMakebuild',
      SIGNAL_TEST_OUTPUT: dir + '/so-reentry',
    },
  };
  // Use the installed compiler and tuple for the legacy source payloads. The
  // pinned helper expects a producer workspace that is absent after unpacking.
  const scripts = dir + '/payloads';
  await fs.cp(unit, scripts, {
    recursive: true,
    filter: (file) => path.basename(file) !== 'language_toolchain.sh',
  });
  await fs.writeFile(
    scripts + '/language_toolchain.sh',
    [
      'gc_unit_language_admit() {',
      '  test -x "$CJC" && test -f "$GCV2_RUNTIME_LIB_DIR/libcangjie-runtime.so" || return',
      `  export GC_UNIT_LANGUAGE_IDENTITY='{"mode":"installed-sdk"}'`,
      '}',
      'gc_unit_language_environment() { export CJC_BIN="$CJC"; }',
      'gc_unit_language_compile() { local rc=0; "$CJC" "$@" || rc=$?; echo "$rc" >> "$GC_UNIT_OUT/compile.rc"; return "$rc"; }',
    ].join('\n') + '\n',
  );
  run('bash', [scripts + '/run_finalizer_trigger.sh'], opt);
  run('bash', [scripts + '/run_phase_entry_trigger.sh'], opt);
  if (status.SO_REENTRY_BOUNDED_CAN_RUN === '1')
    run('bash', [unit + '/run_so_reentry_bounded.sh'], opt);
  if (status.SEGMENTED_ARRAY_MANAGED_CAN_RUN === '1') {
    await fs.copyFile(runtime + '/CMakebuild/cj_gc_unit', dir + '/cj_gc_unit');
    run('bash', [scripts + '/run_segmented_array_managed.sh', 'both'], opt);
  }
}
