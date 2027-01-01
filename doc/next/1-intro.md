# cjcj {{VERSION}}

本版为 `cjpm` 引入 Cargo 风格的 `build.cj` 构建脚本。标准库和扩展库迁至独立仓库。编译器减少了语法分析和字符串拼接中的临时分配，并修复了 WASI 目标在 `-O2` 下的编译问题。

### 安装与升级

推荐使用仓颉版本管理器 [cjv](https://github.com/Zxilly/cjv)。首次安装请先运行第一条命令；已有 `cjv` 的用户可直接运行第二条命令升级。

```bash
curl -sSf https://cjv.zxilly.com/install.sh | sh -s -- --default-toolchain cjcj
cjv install cjcj-{{VERSION_NO_V}} -c stdx -t wasm
```

也可从 Release 资产下载对应平台的归档包，用配套的 `.sha256` 文件校验。参阅 [cjcj 文档](https://cjcj.zxilly.com) 与 [cjcj-docs](https://github.com/cjcj-dev/cjcj-docs)。
