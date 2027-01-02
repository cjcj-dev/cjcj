### IR 校验、交叉宏解析与平台修复

- 文本 IR 后端新增结构化 IR 校验，在 `LLVMTextVerifier` 中严格强制 `invoke` 结果仅沿正常后继边支配其使用点；在运行时降级前遵守显式严格 IR 校验选项，并修复基本块末尾 statepoint 重写时的空迭代器风险。
- 修复交叉编译（含 `wasm32-*` 与原生交叉目标）期间主机执行宏包的 `.cjo` 依赖解析，在保持目标优先顺序的同时对标准宏包及宏内部私有传递导入启用受控主机回退并隔离目标链接输入（#967）。
- Darwin SDK 打包并校验用于 `-g` 调试签名的 `lib/entitlement.plist`；编译器驱动 `--diff-opt` 子进程启动改用 `posix_spawn` 替代 `fork`（#966）。
- 浏览器 Wasm SDK 与驱动进一步加固：校验 CHIR 与浏览器编译产物并隔离 Wasm 执行环境，支持在 WebAssembly SDK 中分发 `std.ast` 与 `stdx.syntax`。
