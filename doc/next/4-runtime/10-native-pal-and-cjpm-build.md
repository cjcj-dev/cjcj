Darwin 和 Windows 的平台抽象层（PAL）移除了 `epoll` 和 Linux 系统调用模拟，调度器分别直接使用 `kevent` 和 IOCP。运行时还移除了 34 个不再使用的 C++ 符号别名和 43 个废弃的 PAL 接口。

在 `cjcj-runtime` 根目录运行 `cjpm build` 即可构建运行时。嵌入仓颉程序时请使用 `runtime/include/Cangjie.h`。新构建的运行时只安装这一个公开头文件，不再依赖旧版 C++ 运行时的内部头文件。
