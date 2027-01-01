### 静态链接信号符号与任务局部存储修复

- 移除运行时合并目标中对 `signal` / `sigprocmask` 的转发桩与导出，并将 ELF 静态库符号可见性收敛为与动态库一致（通过系统库零冲突门禁），解决 `--static` 可执行文件调用 `signal` / `sigprocmask` 或 `std.process` 时触发 PLT 自循环挂起的问题；同时补齐 `AddHandlerToSignalStack` 的信号处理器注册。
- 将 `CJThreadKeyCreate`、`CJThreadSetspecific`、`CJThreadGetspecific` 直接接入调度器线程局部键并在任务退出时执行析构清理，修复 `RunCJTaskWithLocal` 忽略任务局部数据的问题。
