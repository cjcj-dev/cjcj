# 编写下一版发布说明

每项面向用户的改动，在相应章节新建一个 `数字-主题.md`，例如 `3-tools/40-cjfmt.md`。用中文简述变化、影响和必要的迁移步骤，可用三级标题。章节与片段按数字排序；只有 `0-heading.md` 的章节不发布。只更新 `1-intro.md` 的概述，保留版本占位符和安装模板。

需要发布说明的提交，在提交消息末尾空一行，单独写 `RELNOTE=yes`。同一提交添加或修改片段，或在消息中写明已有片段的路径（如 `doc/next/3-tools/40-cjfmt.md`）。事后补写时也可在片段中用 HTML 注释标注原提交哈希（至少 7 位）或双方共同引用的 `#问题号`。

在仓库根目录运行：

```sh
node build/release-notes.mjs todo --from v0.0.10 --to HEAD
node build/release-notes.mjs generate --version v0.0.11 --from v0.0.10 --out notes.md
node build/release-notes.mjs check --version v0.0.11 --file notes.md
node build/release-notes.mjs reset
```

- `todo` 列出未完成标记和缺少片段的提交，有遗漏时退出码为 1。省略 `--from` 则不查提交。可加 `--api-next 目录`，每个 API 文件应有同名片段（忽略扩展名和片段排序前缀），如 `123.txt` 对应 `6-stdlib/20-123.md`。
- `generate` 合并工作区片段并替换版本号。指定 `--from` 时追加到 `--to`（默认 `HEAD`）的依赖固定版本差异。校验通过才写入 `--out`，省略时输出到终端。
- `check` 不带参数时在内存中合并并检查 `doc/next` 草稿。发布时同时指定 `--version` 和 `--file`，复核最终文件的版本、安装命令、文档链接、未完成标记和署名。
- `reset` 仅在发布完成后运行。它删除各章的正文片段，保留本指南、引言和章节标题。请检查删除清单后提交。
