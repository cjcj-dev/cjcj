#!/usr/bin/env node
/**
 * node build/release-notes.mjs generate --version v0.0.11 --from v0.0.10 [--to HEAD]
 *   [--override tools=../cjcj-tools] [--highlights highlights.json] [--assets assets.txt] [--out notes.md]
 * node build/release-notes.mjs check --version v0.0.11 --file notes.md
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
const placeholder = /(?<![a-z0-9])(?:TODO|TBD)(?![a-z0-9])|\.{3,}|…|待补充|待填写/i;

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

function snapshot(cwd, ref) {
  if (!ref) throw Error('missing git revision (--from or --to)');
  const sha = git(cwd, 'rev-parse', '--verify', '--end-of-options', `${ref}^{commit}`).trim();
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

/** Generate and validate Markdown from committed snapshots only, never from the working tree. */
export function generateReleaseNotes({ version, from, to = 'HEAD', cwd = process.cwd(), overrides = {}, highlights = {}, assets = [] }) {
  const number = releaseVersion(version);
  const start = snapshot(cwd, from);
  const end = snapshot(cwd, to);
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
  const overview = included.length
    ? `本次发布包括${included.map(key => `${categories[key]} ${groups[key].length} 项`).join('、')}。`
    : `本次发布提供 cjcj ${number} 工具链，安装和升级方式如下。`;
  if (Array.isArray(highlights)) highlights = { highlights };
  if (!highlights || typeof highlights !== 'object') throw Error('invalid highlights JSON');
  const { highlights: items = [], benchmarks = [] } = highlights;
  if (!Array.isArray(items) || !Array.isArray(benchmarks)) throw Error('invalid highlights JSON');
  const blocks = [
    `# cjcj v${number}`,
    line(highlights.overview ?? overview),
    '### 安装与升级',
    '推荐使用仓颉版本管理器 [cjv](https://github.com/Zxilly/cjv)。首次安装请先运行第一条命令：',
    `\`\`\`bash\n${installer}\ncjv install cjcj-${number} -c stdx -t wasm\n\`\`\``,
    '也可从本页 Release 资产下载对应平台的归档包，使用配套的 `.sha256` 文件校验。' +
      '参阅 [cjcj 文档](https://cjcj.zxilly.com) 与 [cjcj-docs](https://github.com/cjcj-dev/cjcj-docs)。',
  ];
  if (assets.length) blocks.push('发布资产：\n\n' + assets.map(asset => `- \`${line(asset.name ?? asset)}\``).join('\n'));
  if (items.length) blocks.push('## 重点更新', items.map(item => `- ${line(item)}`).join('\n'));
  if (included.length) blocks.push('## 更新日志');
  for (const key of included) {
    blocks.push(`### ${categories[key]}`, groups[key].map(({ repo, scope, subject }) =>
      `- \`${repo}\`${scope ? `（${scope}）` : ''}：${subject}`).join('\n'));
  }
  if (benchmarks.length) {
    const rows = benchmarks.map(({ name, scenario, result }) =>
      '| ' + [name, scenario, result].map(cell => line(cell).replaceAll('|', '\\|')).join(' | ') + ' |');
    blocks.push('## 性能基准', ['| 优化项 | 测试场景 | 实测结果 |', '|---|---|---:|', ...rows].join('\n'));
  }
  const pins = pinsByKey(end.pins);
  if (pins.size) {
    const rows = [...pins.values()].map(({ name, sha }) => `| ${name} | \`${sha}\` |`);
    blocks.push('## 仓库固定版本', ['| 仓库 | 提交 |', '|---|---|', `| cjcj | \`${end.sha}\` |`, ...rows].join('\n'));
  }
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
  const expected = `cjv install cjcj-${number}`;
  if (!lines.some(text => text.trim() === expected || text.trim().startsWith(expected + ' ')))
    errors.push(`missing exact command: ${expected}`);
  for (const [, actual] of markdown.matchAll(/\bcjv\s+install\s+["']?cjcj-([\w.+-]+)/gi)) {
    if (actual !== number) errors.push(`stale cjv version: ${actual}; expected ${number}`);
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
  if (options._.length !== 1 || !['generate', 'check'].includes(mode))
    throw Error('usage: release-notes.mjs generate --version TAG --from REF | check --version TAG --file NOTES');
  const allowed = mode === 'check' ? ['file'] : ['from', 'to', 'highlights', 'assets', 'override', 'out'];
  for (const [key, value] of Object.entries(options)) {
    if (!['_', 'version', ...allowed].includes(key)) throw Error(`unknown option --${key}`);
    if (!value || value === true) throw Error(`missing value for --${key}`);
  }
  const { version, file, highlights, assets, out } = options;
  if (mode === 'check') {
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
