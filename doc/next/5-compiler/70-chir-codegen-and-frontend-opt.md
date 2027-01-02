### CHIR、CodeGen 与前端优化

- 优化 CHIR 的 SROA、逃逸分析、类型收窄与调用图热路径；CodeGen 缓存溢出内建函数并优化 `HomePlan` 与冷路径异常抛出外提；LLVM 后端按槽位索引支配屏障并在 Mach-O ICF 中保留仓颉函数映射。
- `cjc` 内置纯仓颉 `LSPMacroServer` 调度并作为编译器别名部署；移除早期遗留的 `--fno-chir-devirtualization` 绕行选项、不再生成未使用的 `StdxChirFormat_generated.h`，并去除面向纯仓颉 `std.ast` 的 C++ 标准库链接参数。
- Sema、Parse、Modules 与 Macro 优化并加固：共享泛型约束检查、精简引用候选表与冗余遮蔽检查、减少词法前瞻与 `TokenSerialization` 临时分配；完善不完整引用、泛型目标与声明在语义分析、AST 哈希及宏输出中的错误恢复，并将缺失 `exclave` 块引用的损坏 CJO 诊断为显式错误。
