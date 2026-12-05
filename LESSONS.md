# 教训

开发中踩过、值得后来者避开的坑。每条：**规则** → 原因 → 证据（PR 号或日期）→ 出现次数。出现 3 次的提升进[开发规则](docs/dev-rules/workflow.md#lessons)或 [AGENTS](AGENTS.md)，并从这里删除。对其他项目也适用的教训，去那些仓库开 issue 分享。

## 本机环境

- **Windows 上 Python 调子进程必须显式 `encoding="utf-8", errors="replace"`。** 本机 Python 的 ANSI 代码页可能是 cp936 且 UTF-8 模式关闭，`text=True` 遇到 UTF-8 输出会抛异常并让 `stdout=None`。证据：#2（2026-11-23）。出现 1 次。
- **在 Windows 上用 Python 改文本文件要保留原换行符。** `Path.write_text` 会把 `\n` 写成 `\r\n`，整个文件被改成 CRLF，`check_docs.py` 与源码匹配型测试随之失败。读写用字节（`read_bytes` / `write_bytes`）或 `newline=""`。证据：2026-11-24。出现 1 次。
- **从 Agent 命令里启动常驻程序要先脱离作业对象。** Agent 的命令沙箱结束时会结束作业里的全部进程，托盘常驻的开发版会被一起关掉；先经 `explorer.exe` 的 `Shell.Application.ShellExecute` 启动，不行再 `CREATE_BREAKAWAY_FROM_JOB`（已写进[开发版自动安装](docs/dev-rules/engineering.md#dev-install)）。证据：#2。出现 1 次。
- **同一个克隆里同时只跑一个门禁。** 两次 `flutter test` 会争用 `apps/blink_client/build/native_assets/windows/sqlite3.dll`，后一次报“Flutter failed to delete file”。在 Agent 里推送时，pre-push 触发的整套快速门禁（`check.py --quick`）要用工具自带的后台运行，不要在命令末尾加 `&`：外壳退出后原生门禁进程仍在跑，Git Bash 的普通 `ps` 看不到，要用 `tasklist` 或 `ps -W` 查残留的 `python.exe` / `dart.exe`。证据：#77（2026-12-04）。出现 1 次。
- **推送前先检出要推送的分支。** pre-push 钩子对当前检出的工作区（含未提交改动）跑门禁，而不是对被推送的分支；在别的分支上执行推送，等于没有验证被推送的内容。证据：#77（2026-12-04）。出现 1 次。

## CI

- **Linux CI 跑 `flutter test` 前要装 GTK 3、X11、Xi 开发包。** 托盘/窗口插件在构建钩子里编译原生代码，缺头文件时 `flutter test` 直接失败（`pkg-config --cflags gtk+-3.0 x11 xi failed`）。证据：#2。出现 1 次。
- **测试里不要写死会过期的日期。** 固定的 Cookie 过期时间、证书有效期或“未来”日期到期后测试会突然失败；用相对当前时间计算。证据：2026-11-24 另一个项目的 CI。出现 1 次。

## 打包与安装

- **NSIS 静默安装写不进文件时不会失败。** `/S` 下 `File` 遇到被占用或没有写权限的文件只置错误标志就跳过，安装器照常写卸载项、返回 0，留下新旧混装；`File` 前 `ClearErrors`、之后检查 `${Errors}` 并以退出码 `8` 结束（写卸载项之前）。证据：[#27](https://github.com/chialecode/blink/issues/27)。出现 1 次。
- **NSIS 的 `/D=` 必须放在命令行最后且不加引号。** 加了引号 NSIS 不认它，引号里的内容还会混进其他参数；`GetOptions` 也取不到整段加了引号的 `"/X=带空格的值"`，要先换成 `/X="带空格的值"` 再取。证据：[#26](https://github.com/chialecode/blink/pull/26)。出现 1 次。
- **单实例互斥量没了不等于进程已经结束。** 进程退出时先放开互斥量，映像与 DLL 要到进程真正结束才放开；只等互斥量再停 0.25 秒，安装器写文件时撞上占用（#27 之后是退出码 `8`，之前是静默的新旧混装）。按完整程序路径等进程结束（等待句柄有信号），NSIS 里等到 exe 能以写方式打开。证据：[#31](https://github.com/chialecode/blink/issues/31)。出现 1 次。

## 桌面与原生插件

- **`tray_manager 0.9.0`（`nativeapi 0.6.2`）里 `MenuItemClickedEvent` 必须监听在 `MenuItem` 上，不能监听在 `Menu` 上。** `Menu.addListener` 与 `MenuItem.addListener` 共享同一签名 `FutureOr<void> Function(MenuEvent)`，在 `Menu` 上匹配 `MenuItemClickedEvent` 静态分析不报错，但原生实现（Windows/macOS/Linux）里 `Menu` 只派发 `MenuOpenedEvent`/`MenuClosedEvent`，点击事件仅在被点击的 `MenuItem` 实例上派发；回调内应经 `Timer.run` 让出后再执行退出或销毁，避免在原生事件投递栈中同步释放菜单项。证据：[#82](https://github.com/chialecode/blink/issues/82)（2026-12-05）。出现 1 次。
- **Windows Dart FFI 不得依赖跨 FFI 调用的 `GetLastError()`（含 `package:win32` 的 `Win32Result.error`）决定控制流，且命名管道不得在双端无界调用 `FlushFileBuffers`。** Dart VM 在 FFI 返回后的安全点、GC、分配慢路径或 JIT OSR 期间经 `TlsGetValue()` 会把线程 `LastError` 清零（`ERROR_SUCCESS = 0`），导致 `CreateFile` 丢失 `ERROR_FILE_NOT_FOUND`/`ERROR_PIPE_BUSY`，并让 `ConnectNamedPipe`/`ReadFile`/`WriteFile` 无法区分 `ERROR_IO_PENDING` 与同步失败；同时在超长请求场景下双端同步 `FlushFileBuffers` 会互相等待对方排空缓冲区造成永久死锁。命名管道异步 I/O 应直接用返回 `NTSTATUS` 的 `ntdll` 调用（`NtFsControlFile`/`NtReadFile`/`NtWriteFile`/`NtCancelIoFileEx`），`CreateFile` 遇 `ERROR_SUCCESS` 时有界重试，客户端不调用 `FlushFileBuffers`，服务端用受 `stopEvent` 与超时约束的重叠读等待对端断开。证据：[#78](https://github.com/chialecode/blink/issues/78)（2026-12-05）。出现 1 次。
