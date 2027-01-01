### LLVM 跨平台代码生成

互斥锁快速路径改用 LLVM 内建函数 `@llvm.cj.get.thread.id`，避免调用图记录不存在的线程 ID 函数，解决由此引起的 COFF 链接错误，并移除 `stripPseudoCallsFromCGProfile` 补丁。

另有 7 项跨目标修复，涵盖 PGO、LTO 和指针宽度处理。例如，链接时优化会保留必要的栈检查和轮询点，写屏障和根映射按目标布局确定指针宽度。
