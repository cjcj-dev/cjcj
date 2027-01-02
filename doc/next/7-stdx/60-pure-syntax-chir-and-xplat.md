### 纯仓颉 `stdx.syntax` / `stdx.chir` 与跨平台构建修复

- `stdx.syntax` 与 `stdx.chir` 分别改用纯仓颉语法解析与内部线协议绑定，移除原生 C++ 解析库、构建期 `flatc` 代码生成与旧版 FlatBuffers CMake 文件，并在 `wasm32-wasi` 与 `wasm32-js` 目标启用 `stdx.syntax`。
- 加固 `stdx.chir` 与 `stdx.syntax` 安全性：支持加载经优化的 `VOID` 返回类型 CHIR 包，显式校验缺失的 `Expression` 结果、非法 `RuneLiteral` 标量码点及负值注解索引（统一抛出 `CHIRException`）；拒绝在表达式位置或带后续词法单元的片段中使用 `_` 通配符。
- 跨平台构建与兼容性修复：对齐 Windows LLP64 下 OpenSSL 与 JSON 原生 C 编译单元的 `-Werror` 类型与浮点比较检查，兼容 OpenSSL 3 与 OpenSSL 4 头文件，并修复 Darwin/Linux/Windows 交叉构建的 `stdx` 产物布局与可重定位宏库 RPATH。
