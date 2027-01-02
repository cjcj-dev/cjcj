# cjcj {{VERSION}}

本版完成全部核心组件的去 C++ 化与独立仓整合：`std.ast`、`stdx.syntax`、`stdx.chir` 与全部开发工具切换为纯仓颉实现，移除旧版 C++ 编译器、FlatBuffers、boundscheck 与运行时依赖，并在 `wasm32-wasi` 与 `wasm32-js` 目标启用 `std.ast` 与 `stdx.syntax`。同时为 `cjpm` 引入 Cargo 风格的 `build.cj` 构建脚本、集成 `sccache` 编译缓存，并带来 CHIR/CodeGen/前端优化以及多项跨平台与正确性修复。

### 安装与升级

推荐使用仓颉版本管理器 [cjv](https://github.com/Zxilly/cjv)。首次安装请先运行第一条命令；已有 `cjv` 的用户可直接运行第二条命令升级。

```bash
curl -sSf https://cjv.zxilly.com/install.sh | sh -s -- --default-toolchain cjcj
cjv install cjcj-{{VERSION_NO_V}} -c stdx -t wasm
```

也可从 Release 资产下载对应平台的归档包，用配套的 `.sha256` 文件校验。参阅 [cjcj 文档](https://cjcj.zxilly.com) 与 [cjcj-docs](https://github.com/cjcj-dev/cjcj-docs)。
