### Darwin 16 KiB 页对齐与 Linux 加载器隔离

- Darwin 虚拟内存操作（`darwin_vmem` 中的 `vmemCommitReserved`、`vmemDiscardPages`、`vmemUncommitReserved`、`vmemGuardPages` 与 `vmemRelease`）及调度器栈/保护页统一按硬件页大小（Apple Silicon 为 16 KiB、Intel 为 4 KiB）对齐并检查范围溢出，避免非整页释放被向下截断。
- Linux 下的运行时构建脚本不再将 `third_party/llvm/lib` 写入 `LD_LIBRARY_PATH`，避免覆盖外部交叉工具链（如 `llvm-mingw`）自身的动态库解析。
