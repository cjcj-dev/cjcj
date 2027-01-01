### LLVM 后端安全降级、LTO 链接校验与浏览器编译器加固

- LLVM 后端对 `CJ_MCC_*` / `CJ_Safepoint_Stub` 调用降级严格校验托管函数与目标架构前提（修复非托管调用、32 位目标与尾调用的误改写），以 `@llvm.cj.get.thread.gc.data` 内建指令替代代理槽内联汇编，并将 TSan 运行时钩子改为强符号依赖、ASan 按函数门控。
- 移除 LTO 链接器选项中无条件传入的 `--allow-multiple-definition`，使重复强符号定义在 ThinLTO 与 FullLTO 下均正常报错。
- 浏览器内置 Wasm 后端对 `try`/`catch` 异常边与未列入白名单的外部包初始化器改为显式报错而非静默忽略，同时修复浏览器 LLVM 后端挂载缓存仅比对首尾字节导致复用过期归档的问题。
