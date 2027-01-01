#!/usr/bin/env node
/**
 * node build/release-notes.mjs generate --version v0.0.11 [--from v0.0.10] [--to HEAD]
 *   [--override tools=../cjcj-tools] [--highlights highlights.json] [--assets assets.txt] [--out notes.md]
 * node build/release-notes.mjs todo [--from v0.0.10] [--to HEAD] [--api-next api/next]
 * node build/release-notes.mjs check [--version v0.0.11 --file notes.md]
 * node build/release-notes.mjs reset
 *
 * Highlights (file or inline JSON): {overview, highlights: [string], benchmarks: [{name, scenario, result}]}.
 * Assets: one filename per line, or a JSON array of filenames / GitHub asset records.
 */
import fs from 'node:fs';
import path from 'node:path';
import { main, parseCliArgs, runCapture } from './common.mjs';
import { parseSeedVersion } from './ci/release-seed.mjs';

const categories = {
  feat: '新增功能', perf: '性能优化', fix: '问题修复', refactor: '代码重构', build: '构建与依赖', docs: '文档更新',
};
const installer = 'curl -sSf https://cjv.zxilly.com/install.sh | sh -s -- --default-toolchain cjcj';
const forbidden = [
  /co[\s-]*authored[\s-]*by/i,
  /(?<![a-z0-9])(?:ai|llm|openai|anthropic|chatgpt|gpt|codex|claude|sonnet|opus|haiku|gemini|copilot|deepseek|grok|qwen|llama|mistral|kimi|chatglm)(?![a-z])/i,
  /\b(?:o1|o3|o4)(?:-mini|-pro)?\b/,
  /人工智能|大语言模型|大模型生成|智能助手|通义千问|豆包|文心一言/i,
];
const placeholder = /(?<![a-z0-9])(?:TODO|TBD)(?![a-z0-9])|\{\{[^{}\n]*\}\}|\.{3,}|…|待补充|待填写/i;

function releaseVersion(raw) {
  const version = parseSeedVersion(raw);
  if (!version) throw Error('missing --version');
  return version;
}

function pinsByKey(pins) {
  if (!pins?.repos || typeof pins.repos !== 'object' || Array.isArray(pins.repos))
    throw Error('expected build/pins.json with a repos object');
  const repos = new Map();
  for (const [key, pin] of Object.entries(pins.repos)) {
    const name = path.basename(pin?.url ?? key, '.git');
    if (!/^[\w-][\w.-]*$/.test(name) || !/^[a-f0-9]{40}$/i.test(pin?.sha))
      throw Error(`invalid build/pins.json entry: ${key}`);
    repos.set(key, { name, sha: pin.sha });
  }
  return repos;
}

/** Compare two parsed build/pins.json snapshots. A null endpoint means an addition or removal. */
export function diffPins(before, after) {
  const oldPins = pinsByKey(before);
  const newPins = pinsByKey(after);
  const changes = [];
  for (const key of new Set([...oldPins.keys(), ...newPins.keys()])) {
    const oldPin = oldPins.get(key);
    const newPin = newPins.get(key);
    if (oldPin?.sha !== newPin?.sha || oldPin?.name !== newPin?.name) {
      changes.push({ key, name: (newPin ?? oldPin).name, from: oldPin?.sha ?? null, to: newPin?.sha ?? null });
    }
  }
  return changes;
}

/** Group subject strings or {repo, subject} records, retaining the originating repository. */
export function classifyCommits(commits) {
  const groups = Object.fromEntries(Object.keys(categories).map(key => [key, []]));
  for (const commit of commits) {
    const { repo = 'cjcj', subject } = typeof commit === 'string' ? { subject: commit } : commit;
    const match = /^(\w+)(?:\(([^)]+)\))?!?:\s*(.+)$/i.exec(subject.trim());
    if (!match) continue;
    const [, type, scope, text] = match;
    const key = type.toLowerCase();
    if (!Object.hasOwn(groups, key)) continue;
    if (/\bwip\b|\bwork in progress\b|\bmerge (?:branch|pull request|remote-tracking)/i.test(subject)) continue;
    if (forbidden.some(pattern => pattern.test(subject)) || placeholder.test(subject)) continue;
    groups[key].push({ repo, scope, subject: text });
  }
  return groups;
}

function git(cwd, ...args) {
  return runCapture('git', args, { cwd, stdio: ['ignore', 'pipe', 'pipe'], env: { ...process.env, GIT_NO_LAZY_FETCH: '1' } });
}

function revision(cwd, ref) {
  if (!ref) throw Error('missing git revision (--from or --to)');
  return git(cwd, 'rev-parse', '--verify', '--end-of-options', `${ref}^{commit}`).trim();
}

function snapshot(cwd, ref) {
  const sha = revision(cwd, ref);
  return { sha, pins: JSON.parse(git(cwd, 'show', `${sha}:build/pins.json`)) };
}

function history(cwd, repo, from, to) {
  return git(cwd, 'log', '--no-merges', '--format=%s', `${from}..${to}`, '--')
    .trim().split('\n').filter(Boolean).map(subject => ({ repo, subject }));
}

function pinSummary({ name, from, to }) {
  if (!from) return `新增 ${name}，固定到 \`${to.slice(0, 12)}\``;
  if (!to) return `移除 ${name}（原为 \`${from.slice(0, 12)}\`）`;
  return `更新 ${name}：\`${from.slice(0, 12)}..${to.slice(0, 12)}\``;
}

function line(value) {
  if (typeof value !== 'string' || !value.trim() || /[\r\n]/.test(value)) throw Error('expected non-empty single-line text');
  return value.trim();
}

// Older checkouts without doc/next still use the committed multi-repository history.
function legacyNotes(cwd, overrides, start, end, number, overview) {
  const commits = history(cwd, 'cjcj', start.sha, end.sha);
  const changes = diffPins(start.pins, end.pins);
  for (const change of changes) {
    const { key, name, from, to } = change;
    const dir = path.resolve(cwd, overrides[key] ?? overrides[name] ?? `../${name}`);
    // A sibling may be missing, shallow, or on a different fork. Never substitute its HEAD.
    if (from && to && fs.existsSync(path.join(dir, '.git'))) {
      try {
        commits.push(...history(dir, name, from, to));
        continue;
      } catch {
        // Both endpoints must be available to describe individual commits.
      }
    }
    commits.push({ repo: 'cjcj', subject: `build: ${pinSummary(change)}` });
  }

  const groups = classifyCommits(commits);
  const included = Object.keys(groups).filter(key => groups[key].length);
  overview ??= included.length
    ? `本次发布包括${included.map(key => `${categories[key]} ${groups[key].length} 项`).join('、')}。`
    : `本次发布提供 cjcj ${number} 工具链，安装和升级方式如下。`;
  const intro = [
    `# cjcj v${number}`,
    line(overview),
    '### 安装与升级',
    '推荐使用仓颉版本管理器 [cjv](https://github.com/Zxilly/cjv)。首次安装请先运行第一条命令：',
    `\`\`\`bash\n${installer}\ncjv install cjcj-${number} -c stdx -t wasm\n\`\`\``,
    '也可从本页 Release 资产下载对应平台的归档包，使用配套的 `.sha256` 文件校验。' +
      '参阅 [cjcj 文档](https://cjcj.zxilly.com) 与 [cjcj-docs](https://github.com/cjcj-dev/cjcj-docs)。',
  ].join('\n\n');
  const body = [];
  if (included.length) body.push('## 更新日志');
  for (const key of included) {
    body.push(`### ${categories[key]}`, groups[key].map(({ repo, scope, subject }) =>
      `- \`${repo}\`${scope ? `（${scope}）` : ''}：${subject}`).join('\n'));
  }
  const pins = pinsByKey(end.pins);
  const footer = [];
  if (pins.size) {
    const rows = [...pins.values()].map(({ name, sha }) => `| ${name} | \`${sha}\` |`);
    footer.push('## 仓库固定版本', ['| 仓库 | 提交 |', '|---|---|', `| cjcj | \`${end.sha}\` |`, ...rows].join('\n'));
  }
  return { intro, body, footer };
}

const numeric = new Intl.Collator('en', { numeric: true });

// Use repository-relative slash paths for Git and never descend through symlinks.
function filesUnder(root, prefix = '') {
  const entries = fs.readdirSync(path.join(root, prefix), { withFileTypes: true });
  entries.sort((a, b) => numeric.compare(a.name, b.name) || (a.name < b.name ? -1 : 1));
  return entries.flatMap(entry => {
    const file = prefix + entry.name;
    if (entry.isDirectory()) return filesUnder(root, file + '/');
    return entry.isFile() ? [file] : [];
  });
}

function isFragment(file) {
  return /^\d+-[^/]+\/(?!0-heading\.md$|README\.md$)[^/]+\.md$/.test(file);
}

function assemble(root, number, start, end, overview) {
  const files = new Set(filesUnder(root));
  const read = file => {
    if (!files.has(file)) throw Error(`missing doc/next/${file}`);
    const text = fs.readFileSync(path.join(root, file), 'utf8').trim();
    if (!text) throw Error(`empty doc/next/${file}`);
    return text;
  };
  const expand = text => text.replaceAll('{{VERSION}}', `v${number}`).replaceAll('{{VERSION_NO_V}}', number);
  const template = read('1-intro.md');
  if (!template.startsWith('# cjcj {{VERSION}}') || !template.includes('cjv install cjcj-{{VERSION_NO_V}} -c stdx -t wasm'))
    throw Error('doc/next/1-intro.md must retain the version and cjv install template');
  const intro = expand(template);
  const body = [];
  if (overview != null) body.push(line(overview));
  let previous;
  for (const file of files) {
    if (!isFragment(file)) continue;
    const section = path.posix.dirname(file);
    if (section !== previous) body.push(expand(read(`${section}/0-heading.md`)));
    body.push(expand(read(file)));
    previous = section;
  }
  const footer = [];
  if (start) {
    const cell = sha => sha ? `\`${sha}\`` : '-';
    const rows = diffPins(start.pins, end.pins).map(pin => `| ${pin.name} | ${cell(pin.from)} | ${cell(pin.to)} |`);
    if (rows.length) footer.push('## 仓库固定版本变更', ['| 仓库 | 原提交 | 新提交 |', '|---|---|---|', ...rows].join('\n'));
  }
  return { intro, body, footer };
}

/** Assemble working-tree fragments; only the optional pin diff comes from Git. */
export function generateReleaseNotes({ version, from, to = 'HEAD', cwd = process.cwd(), overrides = {}, highlights = {}, assets = [] }) {
  const number = releaseVersion(version);
  const root = path.join(cwd, 'doc/next');
  const hasFragments = fs.existsSync(root);
  if (!hasFragments && !from) throw Error('missing doc/next (legacy generation requires --from)');
  const start = from && snapshot(cwd, from);
  const end = from && snapshot(cwd, to);
  if (Array.isArray(highlights)) highlights = { highlights };
  if (!highlights || typeof highlights !== 'object') throw Error('invalid highlights JSON');
  const { highlights: items = [], benchmarks = [] } = highlights;
  if (!Array.isArray(items) || !Array.isArray(benchmarks)) throw Error('invalid highlights JSON');
  const { intro, body, footer } = hasFragments
    ? assemble(root, number, start, end, highlights.overview)
    : legacyNotes(cwd, overrides, start, end, number, highlights.overview);
  const blocks = [intro];
  if (assets.length) blocks.push('发布资产：\n\n' + assets.map(asset => `- \`${line(asset.name ?? asset)}\``).join('\n'));
  if (items.length) blocks.push('## 重点更新', items.map(item => `- ${line(item)}`).join('\n'));
  blocks.push(...body);
  if (benchmarks.length) {
    const rows = benchmarks.map(({ name, scenario, result }) =>
      '| ' + [name, scenario, result].map(cell => line(cell).replaceAll('|', '\\|')).join(' | ') + ' |');
    blocks.push('## 性能基准', ['| 优化项 | 测试场景 | 实测结果 |', '|---|---|---:|', ...rows].join('\n'));
  }
  blocks.push(...footer);
  const notes = blocks.join('\n\n') + '\n';
  validateReleaseNotes(notes, number);
  return notes;
}

// Only real headings delimit sections. Shell comments in fenced installation examples are content.
function sections(markdown, errors) {
  const result = [];
  let fence;
  for (const text of markdown.replace(/<!--[\s\S]*?(?:-->|$)/g, '').split(/\r?\n/)) {
    const marker = /^ {0,3}(`{3,}|~{3,})(.*)$/.exec(text);
    if (marker && !fence) {
      fence = marker[1];
      continue;
    }
    if (marker && marker[1].startsWith(fence) && !marker[2].trim()) {
      fence = undefined;
      continue;
    }
    const heading = !fence && /^ {0,3}(#{1,6})(?:[ \t]+(.*))?$/.exec(text);
    if (heading) {
      const title = heading[2]?.trim();
      if (!title) errors.push('empty section heading');
      result.push({ title, depth: heading[1].length, lines: [], prose: [] });
    } else if (result.length) {
      result.at(-1).lines.push(text);
      if (!fence) result.at(-1).prose.push(text);
    }
  }
  if (fence) errors.push('unclosed code fence');
  for (const [i, section] of result.entries()) {
    if (section.depth !== 1 && result[i + 1]?.depth > section.depth) continue;
    const body = section.depth === 1 ? section.prose : section.lines;
    if (!body.some(text => /[\p{L}\p{N}]/u.test(text))) errors.push(`empty section: ${section.title}`);
  }
  return result;
}

/** Throws with all diagnostics on failure, so a CI caller cannot accidentally ignore a false result. */
export function validateReleaseNotes(markdown, version) {
  const number = releaseVersion(version);
  const errors = [];
  const parts = sections(markdown, errors);
  if (parts[0]?.depth !== 1 || parts[0]?.title !== `cjcj v${number}`) errors.push(`expected # cjcj v${number}`);
  const installs = parts.filter(part => part.depth === 3 && part.title === '安装与升级');
  if (installs.length !== 1) errors.push('expected exactly one ### 安装与升级 heading');
  const lines = installs[0]?.lines ?? [];
  if (!lines.some(text => /^\s*curl\s+(?:-\S+\s+)*https:\/\/cjv\.zxilly\.com\/install\.sh(?:\s|$)/.test(text)))
    errors.push('missing cjv.zxilly.com/install.sh in 安装与升级');
  const expected = `cjv install cjcj-${number} -c stdx -t wasm`;
  if (!lines.some(text => text.trim() === expected))
    errors.push(`missing exact command: ${expected}`);
  for (const [, actual] of markdown.matchAll(/\bcjv\s+install\s+["']?cjcj-([\w.+-]+)/gi)) {
    if (actual !== number) errors.push(`stale cjv version: ${actual}; expected ${number}`);
  }
  for (const [, actual] of markdown.matchAll(/\bv(\d+\.\d+\.\d+(?:-[\w.-]+)?)\b/g)) {
    if (actual !== number) errors.push(`stale version: v${actual}; expected v${number}`);
  }
  // Archive names append a platform after the version, e.g. cjcj-0.0.11-linux-x64.tar.gz.
  for (const [, core] of markdown.matchAll(/\bcjcj[- ](\d+\.\d+\.\d+)\b/g)) {
    if (core !== number.split('-')[0]) errors.push(`stale cjcj version: ${core}; expected ${number}`);
  }
  if (!/https:\/\/cjcj\.zxilly\.com(?=[/\s)>]|$)/.test(parts.flatMap(part => part.prose).join('\n')))
    errors.push('missing documentation link https://cjcj.zxilly.com');
  for (const pattern of forbidden) {
    const match = pattern.exec(markdown);
    if (match) errors.push(`forbidden AI attribution, model name or Co-Authored-By marker: ${match[0]}`);
  }
  const unfinished = placeholder.exec(markdown);
  if (unfinished) errors.push(`placeholder: ${unfinished[0]}`);
  if (errors.length) throw Error(errors.join('\n'));
  return true;
}

function missingCommits(cwd, from, to, fragments) {
  const range = `${revision(cwd, from)}..${revision(cwd, to)}`;
  // Let Git identify the trailer block; a mention in prose is not a request.
  const fields = git(cwd, '-c', 'trailer.separators=:=', 'log', '-z',
    '--format=%H%x00%B%x00%(trailers:key=RELNOTE,valueonly)', range, '--').split('\0');
  const text = [...fragments.values()].join('\n');
  const hashes = text.match(/\b[a-f0-9]{7,40}\b/g) ?? [];
  const issues = new Set(text.match(/#\d+\b/g));
  const missing = [];
  for (let i = 0; i < fields.length - 1; i += 3) {
    const sha = fields[i];
    const message = fields[i + 1];
    if (!/^yes\s*$/im.test(fields[i + 2])) continue;
    if (hashes.some(hash => sha.startsWith(hash))) continue;
    if (message.match(/#\d+\b/g)?.some(issue => issues.has(issue))) continue;
    if (message.match(/doc\/next\/[^\s`]+?\.md\b/g)?.some(file => fragments.has(file))) continue;
    const changed = git(cwd, 'diff-tree', '--root', '--no-commit-id', '--name-only', '--diff-filter=AM',
      '-r', '-z', sha, '--', 'doc/next').split('\0');
    if (!changed.some(file => fragments.has(file)))
      missing.push(`RELNOTE=yes without fragment: ${sha.slice(0, 12)} ${message.split('\n')[0]}`);
  }
  return missing;
}

function todo(cwd, { from, to = 'HEAD', 'api-next': apiNext }) {
  const root = path.join(cwd, 'doc/next');
  const problems = [];
  const fragments = new Map();
  const names = new Set();
  for (const file of filesUnder(root)) {
    const text = fs.readFileSync(path.join(root, file), 'utf8');
    for (const [i, line] of text.split(/\r?\n/).entries()) {
      if (/(?<![a-zA-Z0-9])(?:TODO|TBD)(?![a-zA-Z0-9])/.test(line))
        problems.push(`doc/next/${file}:${i + 1}: ${line.trim()}`);
    }
    if (!isFragment(file)) continue;
    if (!text.trim()) {
      problems.push(`empty fragment: doc/next/${file}`);
      continue;
    }
    fragments.set(`doc/next/${file}`, text);
    const name = path.basename(file, '.md');
    names.add(name);
    names.add(name.replace(/^\d+-/, ''));
  }
  if (from) problems.push(...missingCommits(cwd, from, to, fragments));
  if (apiNext) {
    for (const file of filesUnder(path.resolve(cwd, apiNext))) {
      if (!names.has(path.parse(file).name)) problems.push(`missing API fragment: ${apiNext}/${file}`);
    }
  }
  if (problems.length) throw Error(problems.join('\n'));
}

function reset(cwd) {
  const root = path.join(cwd, 'doc/next');
  if (!fs.lstatSync(path.join(cwd, 'doc')).isDirectory() || !fs.lstatSync(root).isDirectory())
    throw Error('reset requires a real doc/next directory');
  for (const file of filesUnder(root).filter(isFragment)) fs.unlinkSync(path.join(root, file));
}

function readAssets(file) {
  const text = fs.readFileSync(file, 'utf8').trim();
  if (!/^[\[{]/.test(text)) return text.split(/\r?\n/).filter(Boolean);
  const value = JSON.parse(text);
  const assets = value.assets ?? value;
  if (!Array.isArray(assets)) throw Error('expected an array of release assets');
  return assets;
}

function cli() {
  const options = parseCliArgs();
  const [mode] = options._;
  const allowed = {
    generate: ['version', 'from', 'to', 'highlights', 'assets', 'override', 'out'],
    todo: ['from', 'to', 'api-next'],
    check: ['version', 'file'],
    reset: [],
  };
  if (options._.length !== 1 || !Object.hasOwn(allowed, mode))
    throw Error('usage: release-notes.mjs generate | todo | check | reset (see doc/next/README.md)');
  for (const [key, value] of Object.entries(options)) {
    if (key !== '_' && !allowed[mode].includes(key)) throw Error(`unknown option --${key}`);
    if (!value || value === true) throw Error(`missing value for --${key}`);
  }
  if (options.to && !options.from) throw Error('--to requires --from');
  if (mode === 'todo') return todo(process.cwd(), options);
  if (mode === 'reset') return reset(process.cwd());
  const { version, file, highlights, assets, out } = options;
  if (mode === 'check') {
    if (!file && !version && fs.existsSync('doc/next')) {
      // Exercise template expansion and the same validator before a version is assigned.
      generateReleaseNotes({ version: '0.0.0' });
      return;
    }
    if (!file) throw Error('missing --file');
    validateReleaseNotes(fs.readFileSync(file, 'utf8'), version);
    return;
  }
  const overrides = Object.create(null);
  for (const pair of options.override ?? []) {
    const match = /^([^=]+)=(.+)$/.exec(pair);
    if (!match || overrides[match[1]]) throw Error(`invalid or duplicate --override ${pair} (expected key=directory)`);
    overrides[match[1]] = match[2];
  }
  const notes = generateReleaseNotes({
    version, from: options.from, to: options.to, overrides,
    highlights: highlights && JSON.parse(/^[\[{]/.test(highlights.trim()) ? highlights : fs.readFileSync(highlights, 'utf8')),
    assets: assets && readAssets(assets),
  });
  if (out) fs.writeFileSync(out, notes);
  else process.stdout.write(notes);
}

if (main(import.meta.url)) {
  try {
    cli();
  } catch (error) {
    console.error(`release-notes: ${error.message}`);
    process.exitCode = 1;
  }
}
