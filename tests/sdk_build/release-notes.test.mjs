import assert from 'node:assert/strict';
import { execFileSync, spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { repo } from '../../build/common.mjs';
import { classifyCommits, diffPins, generateReleaseNotes, validateReleaseNotes } from '../../build/release-notes.mjs';

const script = path.join(repo, 'build/release-notes.mjs');
const cli = (cwd, ...args) => spawnSync(process.execPath, [script, ...args], { cwd, encoding: 'utf8' });
const pin = (name, sha) => ({ url: `https://github.com/cjcj-dev/${name}.git`, sha });

function fixture(t) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'cjcj-notes-'));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  return dir;
}

function copyNext(cwd) {
  const next = path.join(cwd, 'doc/next');
  fs.cpSync(path.join(repo, 'doc/next'), next, { recursive: true });
  return next;
}

function repository(root, name) {
  const cwd = path.join(root, name);
  fs.mkdirSync(path.join(cwd, 'build'), { recursive: true });
  const git = (...args) => execFileSync('git', args, { cwd, encoding: 'utf8' }).trim();
  git('init', '-q');
  function commit(subject, repos) {
    if (repos) {
      fs.writeFileSync(path.join(cwd, 'build/pins.json'), JSON.stringify({ repos }));
      git('add', 'build/pins.json');
    }
    git('-c', 'user.name=Fixture', '-c', 'user.email=test@example.org', '-c', 'commit.gpgSign=false',
      'commit', '--allow-empty', '-qm', subject);
    return git('rev-parse', 'HEAD');
  }
  return { cwd, commit, git };
}

test('real v0.0.11 fragments generate publishable notes without Git or empty sections', t => {
  const cwd = fixture(t);
  copyNext(cwd);
  const version = 'v0.0.11';
  const notes = generateReleaseNotes({ cwd: repo, version });
  assert.deepEqual(notes.match(/^## .+$/gm), ['## 工具链', '## 运行时', '## 编译器', '## 标准库', '## 扩展库 stdx']);
  for (const text of ['cjv install cjcj-0.0.11 -c stdx -t wasm', 'cjv.zxilly.com/install.sh', 'build-dependencies',
    'cjcj-dev/cjcj-libs', 'cjtrace-recover', 'IOCP', '@llvm.cj.get.thread.id', '`lex`', '--packages', 'JsonTape'])
    assert.ok(notes.includes(text), text);
  assert.doesNotMatch(notes, /\{\{|RELNOTE|## 语言/);
  const run = cli(cwd, 'generate', '--version', version, '--out', 'notes.md');
  assert.equal(run.status, 0, run.stderr);
  assert.equal(fs.readFileSync(path.join(cwd, 'notes.md'), 'utf8'), notes);
  const checked = cli(cwd, 'check', '--version', version, '--file', 'notes.md');
  assert.equal(checked.status, 0, checked.stderr);
});

test('check without arguments validates the working-tree draft without writing a release', t => {
  const cwd = fixture(t);
  const next = copyNext(cwd);
  const checked = cli(cwd, 'check');
  assert.equal(checked.status, 0, checked.stderr);
  assert.deepEqual(fs.readdirSync(cwd), ['doc']);
  assert.match(cli(cwd, 'check', '--version', 'v0.0.11').stderr, /missing --file/);
  fs.writeFileSync(path.join(next, '6-stdlib/99-broken.md'), 'TODO');
  assert.match(cli(cwd, 'check').stderr, /placeholder: TODO/);
});

test('assembly sorts numerically, expands versions and appends only changed pins at committed endpoints', t => {
  const { cwd, commit } = repository(fixture(t), 'cjcj');
  const next = copyNext(cwd);
  fs.writeFileSync(path.join(next, '3-tools/2-first.md'), 'First {{VERSION}} / {{VERSION_NO_V}}');
  fs.mkdirSync(path.join(next, '10-last'));
  fs.writeFileSync(path.join(next, '10-last/0-heading.md'), '## Last');
  fs.writeFileSync(path.join(next, '10-last/1-note.md'), 'Last change');
  const a = pin('unchanged', 'a'.repeat(40));
  const from = commit('build: pins', { a, tools: pin('tools', 'b'.repeat(40)), old: pin('old', 'c'.repeat(40)) });
  const to = commit('feat: not release prose', { a, tools: pin('tools', 'd'.repeat(40)), added: pin('added', 'e'.repeat(40)) });
  commit('build: later', {});
  const notes = generateReleaseNotes({ cwd, version: '0.0.11-rc.1', from, to });
  assert.match(notes, /First v0\.0\.11-rc\.1 \/ 0\.0\.11-rc\.1[^]*build-dependencies[^]*JsonTape[^]*Last change[^]*\| tools \| `b+` \| `d+` \|/);
  assert.match(notes, /\| old \| `c+` \| - \|/);
  assert.match(notes, /\| added \| - \| `e+` \|/);
  assert.doesNotMatch(notes, /unchanged|not release prose|\{\{/);
});

test('generate validates assembled fragments and locked install template before touching --out', t => {
  const cwd = fixture(t);
  const next = copyNext(cwd);
  const out = path.join(cwd, 'notes.md');
  fs.writeFileSync(out, 'previous');
  const intro = path.join(next, '1-intro.md');
  const template = fs.readFileSync(intro, 'utf8');
  for (const invalid of [template.replace(' -c stdx -t wasm', ''), template.replace('install.sh', 'bad.sh'),
    template.replace('{{VERSION_NO_V}}', '0.0.11'), template.replace('### 安装与升级', '### 安装')]) {
    fs.writeFileSync(intro, invalid);
    const run = cli(cwd, 'generate', '--version', 'v0.0.11', '--out', 'notes.md');
    assert.equal(run.status, 1);
    assert.equal(run.stdout, '');
    assert.equal(fs.readFileSync(out, 'utf8'), 'previous');
  }
  fs.writeFileSync(intro, template);
  fs.writeFileSync(path.join(next, '2-language/10-note.md'), 'TODO');
  assert.throws(() => generateReleaseNotes({ cwd, version: '0.0.11' }), /placeholder/);
});

test('todo reports every marker, missing trailer reference and API file, then accepts completed fragments', t => {
  const { cwd, commit, git } = repository(fixture(t), 'cjcj');
  const next = copyNext(cwd);
  const api = path.join(cwd, 'api/next');
  fs.mkdirSync(api, { recursive: true });
  fs.writeFileSync(path.join(api, '123.txt'), 'new API');
  fs.writeFileSync(path.join(api, '124.txt'), 'other API');
  const from = commit('feat: outside range\n\nRELNOTE=yes');
  commit('docs: mention RELNOTE=yes in subject');
  commit('docs: example\n\nRELNOTE=yes\n\nThis is not a trailer.');
  commit('fix: unrelated\n\nRELNOTE=no');
  const missing = commit('feat: pending\n\nRELNOTE=yes');
  const to = commit('feat: another change #124\n\nRELNOTE=yes');
  const note = path.join(next, '6-stdlib/20-123.md');
  fs.writeFileSync(note, 'Change\nTODO: finish\n**TBD**');
  const args = ['todo', '--from', from, '--api-next', 'api/next'];
  const bad = cli(cwd, ...args);
  assert.equal(bad.status, 1);
  for (const expected of ['20-123.md:2', 'TODO', '20-123.md:3', 'TBD', missing.slice(0, 7), 'pending',
    to.slice(0, 7), 'another change', '124.txt']) assert.ok(bad.stderr.includes(expected), bad.stderr);
  assert.doesNotMatch(bad.stderr, /outside range|unrelated|mention RELNOTE|example|123\.txt/);
  fs.writeFileSync(note, `Change\n<!-- ${missing.slice(0, 10)} -->`);
  fs.writeFileSync(path.join(next, '6-stdlib/30-124.md'), 'Another change (#124)');
  git('add', 'doc/next/6-stdlib/20-123.md');
  commit('feat: include fragment\n\nRELNOTE=yes');
  commit('feat: see doc/next/6-stdlib/30-124.md\n\nRELNOTE=yes');
  const clean = cli(cwd, ...args);
  assert.equal(clean.status, 0, clean.stderr);
  commit('fix: missing doc/next/3-tools/99-absent.md\n\nRELNOTE=yes');
  assert.equal(cli(cwd, ...args, '--to', to).status, 0);
  assert.equal(cli(cwd, ...args).status, 1);
  assert.equal(cli(cwd, 'todo', '--from', 'bogus').status, 1);
});

test('reset removes only consumed files and leaves a reusable skeleton', t => {
  const cwd = fixture(t);
  const next = copyNext(cwd);
  fs.writeFileSync(path.join(next, '2-language/keep.txt'), 'unrelated');
  const external = path.join(cwd, 'external');
  fs.mkdirSync(external);
  fs.writeFileSync(path.join(external, '10-keep.md'), 'outside');
  fs.symlinkSync(external, path.join(next, '8-link'), 'junction');
  const keep = ['README.md', '1-intro.md', '2-language/keep.txt', ...fs.readdirSync(next)
    .filter(name => fs.lstatSync(path.join(next, name)).isDirectory()).map(name => `${name}/0-heading.md`)];
  const before = keep.map(file => fs.readFileSync(path.join(next, file), 'utf8'));
  for (let i = 0; i < 2; i++) {
    const run = cli(cwd, 'reset');
    assert.equal(run.status, 0, run.stderr);
    assert.equal(fs.readFileSync(path.join(external, '10-keep.md'), 'utf8'), 'outside');
    assert.deepEqual(keep.map(file => fs.readFileSync(path.join(next, file), 'utf8')), before);
    const notes = generateReleaseNotes({ cwd, version: '0.0.12' });
    assert.deepEqual(notes.match(/^#+ .+$/gm), ['# cjcj v0.0.12', '### 安装与升级']);
  }
});

test('diffPins distinguishes additions, updates and removals from unchanged pins', () => {
  const a = 'a'.repeat(40);
  const b = 'b'.repeat(40);
  const before = { repos: { tools: pin('cjcj-tools', a), llvm: pin('cjcj-llvm', a), old: pin('old', b) } };
  const after = { repos: { tools: pin('cjcj-tools', b), llvm: pin('cjcj-llvm', a), cjcjLibs: pin('cjcj-libs', b) } };
  assert.deepEqual(diffPins(before, after), [
    { key: 'tools', name: 'cjcj-tools', from: a, to: b },
    { key: 'old', name: 'old', from: b, to: null },
    { key: 'cjcjLibs', name: 'cjcj-libs', from: null, to: b },
  ]);
  assert.throws(() => diffPins({}, after), /pins.json/);
  assert.throws(() => diffPins(before, { repos: { tools: pin('tools', 'HEAD') } }), /tools/);
});

test('classifyCommits preserves scopes and provenance, omitting internal and unpublishable subjects', () => {
  const groups = classifyCommits([
    'feat(parser)!: 新语法', { repo: 'cjcj-runtime', subject: 'perf(gc): 减少分配' },
    'fix: handle null', 'refactor(a,b): split', 'build: pin tools', 'docs: 新示例',
    'Merge pull request #42', 'fix: merge branch master', 'fixup! fix: retry', 'test: fixtures',
    'wip: draft', 'feat: [WIP] draft', 'fix: work in progress', 'docs: TODO', 'fix: Opus audit findings',
  ]);
  assert.deepEqual(groups.feat, [{ repo: 'cjcj', scope: 'parser', subject: '新语法' }]);
  assert.deepEqual(groups.perf, [{ repo: 'cjcj-runtime', scope: 'gc', subject: '减少分配' }]);
  assert.deepEqual(Object.values(groups).flat().map(item => item.subject),
    ['新语法', '减少分配', 'handle null', 'split', 'pin tools', '新示例']);
});

test('generation uses committed endpoints for cjcj, siblings and overrides, with SHA fallback for missing history', t => {
  const root = fixture(t);
  const main = repository(root, 'cjcj');
  const libs = repository(root, 'cjcj-libs');
  const tools = repository(root, 'custom tools');
  repository(root, 'cjcj-runtime'); // checkout exists but does not contain the pinned commits
  const before = {
    cjcjLibs: pin('cjcj-libs', libs.commit('feat: old libs')),
    tools: pin('cjcj-tools', tools.commit('feat: old tools')),
    runtime: pin('cjcj-runtime', 'a'.repeat(40)), llvm: pin('cjcj-llvm', 'b'.repeat(40)),
    old: pin('retired', 'e'.repeat(40)),
  };
  main.commit('feat: old main', before);
  main.git('tag', 'v0.0.10');
  libs.commit('fix: WIP temporary');
  const after = {
    cjcjLibs: pin('cjcj-libs', libs.commit('feat(io): 支持流式读取')),
    tools: pin('cjcj-tools', tools.commit('perf: 更快的索引')),
    runtime: pin('cjcj-runtime', 'c'.repeat(40)), llvm: pin('cjcj-llvm', 'd'.repeat(40)),
    new: pin('added', 'f'.repeat(40)),
  };
  const to = main.commit('fix(parser): 修复解析', after);
  libs.commit('feat: later libs');
  tools.commit('fix: later tools');
  main.commit('feat: later main', {});
  fs.writeFileSync(path.join(main.cwd, 'build/pins.json'), 'not JSON');
  const args = { version: 'v0.0.11', from: 'v0.0.10', to, cwd: main.cwd, overrides: { tools: tools.cwd } };
  const notes = generateReleaseNotes(args);
  assert.match(notes, /### 新增功能\n\n- `cjcj-libs`（io）：支持流式读取/);
  assert.match(notes, /### 性能优化\n\n- `cjcj-tools`：更快的索引/);
  assert.match(notes, /### 问题修复\n\n- `cjcj`（parser）：修复解析/);
  assert.match(notes, /cjcj-runtime：`aaaaaaaaaaaa\.\.cccccccccccc`/);
  assert.match(notes, /cjcj-llvm：`bbbbbbbbbbbb\.\.dddddddddddd`/);
  assert.match(notes, /新增 added/);
  assert.match(notes, /移除 retired/);
  assert.ok(notes.includes(`| cjcj-libs | \`${after.cjcjLibs.sha}\` |`));
  assert.ok(notes.includes(`| cjcj | \`${to}\` |`));
  assert.doesNotMatch(notes, /old |later |temporary|### 代码重构|## 性能基准/);
  const run = cli(main.cwd, 'generate', '--version=v0.0.11', '--from', args.from, '--to', to,
    '--override', `tools=${tools.cwd}`, '--override', `cjcj-libs=${libs.cwd}`);
  assert.equal(run.status, 0, run.stderr);
  assert.equal(run.stdout, notes);
});

test('CLI round trip uses HEAD, accepts highlights, benchmarks and assets, and checks the written Markdown', t => {
  const { cwd, commit } = repository(fixture(t), 'cjcj');
  const from = commit('build: initial', {});
  commit('docs: 更新指南');
  const version = 'v0.0.11-rc.1';
  const highlights = { overview: '本版改进了调试体验。', highlights: ['支持分步执行'],
    benchmarks: [{ name: '解析', scenario: 'A|B', result: '2×' }] };
  fs.writeFileSync(path.join(cwd, 'highlights.json'), JSON.stringify(highlights));
  fs.writeFileSync(path.join(cwd, 'assets.txt'), 'sdk.zip\nsdk.zip.sha256\n');
  const args = ['generate', '--version', version, '--from', from];
  const run = cli(cwd, ...args, '--highlights', 'highlights.json', '--assets', 'assets.txt', '--out', 'notes.md');
  assert.equal(run.status, 0, run.stderr);
  assert.equal(run.stdout, '');
  const notes = fs.readFileSync(path.join(cwd, 'notes.md'), 'utf8');
  assert.ok(notes.startsWith(`# cjcj ${version}\n\n${highlights.overview}\n\n### 安装与升级`));
  assert.ok(notes.includes('curl -sSf https://cjv.zxilly.com/install.sh | sh -s -- --default-toolchain cjcj'));
  assert.ok(notes.includes('cjv install cjcj-0.0.11-rc.1 -c stdx -t wasm'));
  assert.match(notes, /Release 资产.*\.sha256.*https:\/\/cjcj\.zxilly\.com.*github\.com\/cjcj-dev\/cjcj-docs/);
  assert.match(notes, /- `sdk.zip`\n- `sdk.zip.sha256`/);
  assert.match(notes, /## 重点更新\n\n- 支持分步执行/);
  assert.match(notes, /### 文档更新\n\n- `cjcj`：更新指南/);
  assert.ok(notes.includes('| 解析 | A\\|B | 2× |'));
  assert.doesNotMatch(notes, /仓库固定版本/);
  const check = cli(cwd, 'check', '--version', version, '--file', 'notes.md');
  assert.equal(check.status, 0, check.stderr);
  fs.writeFileSync(path.join(cwd, 'assets.json'), JSON.stringify({ assets: [{ name: 'sdk.zip' }, { name: 'sdk.zip.sha256' }] }));
  const inline = cli(cwd, ...args, '--highlights', JSON.stringify(highlights), '--assets', 'assets.json');
  assert.equal(inline.status, 0, inline.stderr);
  assert.equal(inline.stdout, notes);
  const bad = cli(cwd, ...args, '--highlights', '["TBD"]', '--out', 'notes.md');
  assert.equal(bad.status, 1);
  assert.match(bad.stderr, /placeholder/);
  assert.equal(fs.readFileSync(path.join(cwd, 'notes.md'), 'utf8'), notes);
});

// Offline structural excerpt of https://github.com/cjcj-dev/cjcj/releases/tag/v0.0.10.
// Keep the shell comments, heading hierarchy, benchmark and trailing documentation section.
const liveStructure = `# cjcj v0.0.10

本次更新包含 wasm32-js 宿主接口和增量编译改进。

### 安装与升级

推荐使用仓颉版本管理器 [\`cjv\`](https://github.com/Zxilly/cjv) 安装或升级：

\`\`\`bash
# Linux / macOS / 鸿蒙首次安装
curl -sSf https://cjv.zxilly.com/install.sh | sh -s -- --default-toolchain cjcj

# 安装 v0.0.10 与常用组件（-t wasm 统一包含 wasm32-wasi / wasip2 / wasip3 / js）
cjv install cjcj-0.0.10 -c stdx -t wasm
\`\`\`

可下载 Release 资产并用 \`.sha256\` 校验。见 [cjcj 文档](https://cjcj.zxilly.com) 与 [cjcj-docs](https://github.com/cjcj-dev/cjcj-docs)。

---

## 重点更新

### 1. 原生 JavaScript 驱动的 \`wasm32-js\`（0 WASI 导入）

- 原生宿主 ABI。

### 2. 编译器与工具链新特性

- JSON 诊断 v2。

### 3. 运行时、网络与标准库性能

| 优化项 | 测试场景 | 实测结果 |
|---|---|---:|
| Flat JSON Tape | JSON 解析 | **4×** |

### 4. 形式化验证闭环修复与正确性加固

- 编译器
  - 校验模块导入。

### 5. 代码架构收拢与仓颉惯用法重构

- 拆分大文件。

## 安装与文档

- 完整文档与升级指南：https://docs.cjcj.dev/
- 预编译归档与 SHA-256 校验和见 Assets。
`;

test('check accepts the live v0.0.10 structure and rejects isolated installation or attribution regressions', t => {
  const dir = fixture(t);
  function check(notes) {
    fs.writeFileSync(path.join(dir, 'notes.md'), notes);
    return cli(dir, 'check', '--version', 'v0.0.10', '--file', 'notes.md');
  }
  const valid = check(liveStructure);
  assert.equal(valid.status, 0, valid.stderr);
  for (const [notes, diagnostic] of [
    [liveStructure.replace(/```bash[^]*?```/, ''), /missing cjv.zxilly.com\/install.sh.*\nmissing exact command/],
    [liveStructure.replace('cjcj-0.0.10', 'cjcj-0.0.9'), /stale cjv version: 0.0.9/],
    [liveStructure + '\nGenerated with Claude Code', /forbidden AI attribution/],
    [liveStructure + '\nCo-Authored-By: Example', /Co-Authored-By/],
  ]) {
    const result = check(notes);
    assert.equal(result.status, 1, result.stderr);
    assert.match(result.stderr, diagnostic);
    assert.doesNotMatch(result.stderr, /empty section|documentation link/);
  }
});

test('validation checks exact versions everywhere and does not accept hidden or misplaced installation instructions', () => {
  const validate = text => validateReleaseNotes(text, '0.0.10');
  assert.equal(validate(liveStructure.replaceAll('\n', '\r\n')), true);
  for (const [text, message] of [
    [liveStructure.replace(/^本次更新.*$/m, ''), /empty section: cjcj v0.0.10/],
    [liveStructure.replace('### 安装与升级', '## 安装与升级'), /### 安装与升级/],
    [liveStructure.replace('### 安装与升级', '```\n### 安装与升级\n```'), /### 安装与升级/],
    [liveStructure.replace('### 安装与升级', '<!-- ### 安装与升级 -->'), /### 安装与升级/],
    [liveStructure.replace('curl -sSf', '# curl -sSf'), /install.sh/],
    [liveStructure.replace('cjv install', '# cjv install'), /missing exact command/],
    [liveStructure.replace('```bash', '### 其他\n```bash'), /missing exact command/],
    [liveStructure.replace('cjcj-0.0.10', 'cjcj-0.0.100'), /stale cjv version/],
    [liveStructure + '\n`cjv install cjcj-0.0.10-beta`', /stale cjv version/],
    [liveStructure + '\ncjv install "cjcj-0.0.9"', /stale cjv version/],
    [liveStructure.replace('cjcj.zxilly.com', 'cjcj.zxilly.com.example.org'), /documentation link/],
    [liveStructure.replace('https://cjcj.zxilly.com', '') + '```\nhttps://cjcj.zxilly.com\n```', /documentation link/],
    [liveStructure.replace('# cjcj v0.0.10', '# cjcj v0.0.9'), /expected # cjcj/],
    [liveStructure + '\n下载 cjcj v0.0.9', /stale/],
    [liveStructure + '\n下载 cjcj-0.0.9-linux-x64.tar.gz', /stale/],
    [liveStructure + '\n{{VERSION}}', /placeholder/],
  ]) assert.throws(() => validate(text), message);
});

test('validation rejects empty sibling or terminal sections, placeholders, model names and attribution markers', () => {
  for (const bad of ['## 空白\n\n## 非空\n内容', '### 空白\n<!-- hidden -->\n---', '## 空白\n```\n```', '## 空白\n- '])
    assert.throws(() => validateReleaseNotes(liveStructure + bad, 'v0.0.10'), /empty section/);
  for (const bad of ['TODO', '**TBD**', '__TODO__', '- ...', '…', '待补充'])
    assert.throws(() => validateReleaseNotes(liveStructure + bad, 'v0.0.10'), /placeholder/);
  for (const bad of ['由 AI 生成', 'ChatGPT', 'GPT-4o', 'Codex', 'Gemini', 'GitHub Copilot', 'DeepSeek', 'Opus', '__Claude__', 'o3-mini',
    '<!-- co-authored-by: test -->', 'Co Authored By: Example'])
    assert.throws(() => validateReleaseNotes(liveStructure + bad, 'v0.0.10'), /forbidden AI attribution/);
});

test('an unchanged range keeps the install instructions but emits no empty tables or headings', t => {
  const { cwd, commit } = repository(fixture(t), 'cjcj');
  const from = commit('build: initial', {});
  const notes = generateReleaseNotes({ cwd, version: '0.0.11', from });
  assert.deepEqual(notes.match(/^#+ .+$/gm), ['# cjcj v0.0.11', '### 安装与升级']);
  assert.equal(validateReleaseNotes(notes, 'v0.0.11'), true);
});

test('CLI refuses invalid input instead of silently defaulting or producing partial notes', t => {
  const { cwd, commit } = repository(fixture(t), 'cjcj');
  const from = commit('build: no pins file');
  commit('build: add pins', {});
  for (const [args, error] of [
    [['check'], /missing --file/],
    [['generate', '--from', from], /missing --version/],
    [['generate', '--version', 'bogus', '--from', from], /invalid .*version/],
    [['generate', '--version', 'v0.0.11'], /--from/],
    [['generate', '--version', 'v0.0.11', '--from', from], /build\/pins.json/],
    [['generate', '--version', 'v0.0.11', '--from', 'bad-ref'], /bad-ref/],
    [['generate', '--override', 'tools'], /override/],
    [['generate', '--fro', 'master'], /unknown option/],
  ]) {
    const run = cli(cwd, ...args);
    assert.equal(run.status, 1);
    assert.match(run.stderr, error);
    assert.equal(run.stdout, '');
  }
});
