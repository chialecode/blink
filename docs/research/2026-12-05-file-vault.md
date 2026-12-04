# M5 文件即正本预研与六维选型研究（2026-12-05）

本记录按[开源选型规则](../dev-rules/sources-and-safety.md#oss-policy)与[文件即正本设计 §12](../design/file-vault.md#spikes)完成 M5 文件即正本开工前全部五项专项预研（`SPK-FV-01`～`SPK-FV-05`，跟踪 [#68](https://github.com/chialecode/blink/issues/68)），细化 [DEC-037](../decisions.md#dec-037) 的工程基线与依赖锁定方案，对应有效决定见 [DEC-038](../decisions.md#dec-038)，上游平台风险登记见 [OSS-006 / OSS-007](../delivery/roadmap.md#oss)。

> **证据口径与安静隔离声明**：查询与实测日期为 **2026-12-05（UTC+8）**，7 天依赖冷却基线为 **`<= 2026-11-28`（UTC）**。全文严格区分**静态资料与上游源码审计**（官方平台文档、Flutter `3.50.0` / Dart `3.14.0` 源码、`pub.dev` / GitHub API 与 [OSV 漏洞库](https://api.osv.dev/v1/querybatch)实时查询）与**本机 Windows 实测原型证据**（在 Windows 11 Build 26300 / Dart `3.14.0` / SQLite `3.54.1` 宿主机隔离临时目录静默运行并在结束时完整清理，零弹窗、零抢焦点、零修改仓内文件、零触碰本机真实 `blink` / `blink-dev` 数据目录）。无对应真机环境的验证项均明确记为 `not-run` 并标注后续闭环节点。

<a id="overview"></a>
## 1. 结论总览、新增依赖与落地约束

### 1.1 五项预研核心结论速览

| 预研编号 | 核心问题 | 实测 / 查证关键结论 | 落地选型与架构定案 |
| --- | --- | --- | --- |
| [`SPK-FV-01`](#spk-fv-01) | 三端桌面递归文件监视、事件风暴、网络盘降级与自回声抑制 | `dart:io` 三端不对称（Win 64 KiB 溢出抛无 `osError` 异常且删/改根目录静默幻觉；macOS 静默忽略 `MustScanSubDirs`；Linux 忽略 `recursive` 且丢 `IN_Q_OVERFLOW`）；`package:watcher 1.2.1` 无排除过滤（穿透 `.blink/` 与嵌套库）且删根发射 `1,203` 条伪 `REMOVE` | **零新增运行时依赖**：在 `packages/blink_core` 基于 `dart:io` 自研约 500～650 行 `BlinkVaultWatcher`（Windows 独立 Watcher Isolate + 父目录哨兵 + 溢出先重挂后补扫；Linux `watch-then-list` 过滤树 + `ENOSPC` 降级；300 ms 防抖 + 预期哈希两段式回声抑制 + 获焦与周期对账），`apps/blink_client` 复用既有 `win32 6.4.0` 做 `GetDriveTypeW` 网络盘探测 |
| [`SPK-FV-02`](#spk-fv-02) | `50,000` 文件首扫、增量对账、主循环抖动与界面虚拟化 | 后台 Isolate 剪枝同步扫 50k 文件仅 `1,157 ms` / `71.73 MiB` RSS；暴露现行 `BfmEngine` **9.8× 解析浪费**、现行 `fts_search_service` 按 `UNINDEXED doc_id` 删除导致 **86.6× 退化**及 `File.openRead()` 多占 **`+106 MiB` RSS**；无 `itemExtent` 列表跳深行直接卡死（`>13 s`） | **三阶段渐进首扫**（Stage 1 `1.55 s` 建树、Stage 2 优化后 `4.14 s` 索引 35k MD、Stage 3 `256 KiB` 缓冲流式媒体哈希）；单后台 DB Writer Actor（Stage 1 `500` 行 + `5 ms` 让渡，Stage 2 `200～300` 篇，实测 0 帧 `>33.3 ms`、并发速记 P95 `1.05 ms`）；目录树用 `SliverFixedExtentList(28.0)`、媒体网格用单扁平 `SliverVariedExtentList`（首帧快 `4.7×`）+ 磁盘 `320px` 预缓存缩略图 + 有界内存 LRU |
| [`SPK-FV-03`](#spk-fv-03) | 视频/音频播放与 SVG/HEIC/AVIF 解码六维查证与许可审计 | 审计 201 个传递包（215 包-版本对），OSV `Pub` **0 漏洞**；拦截 `media_kit`（传递 `dbus` `MPL-2.0` + 捆绑 `LGPL` + Linux `GPL`）、`fvp`（闭源 `libmdk` 密钥水印 + 捆绑 `LGPL`）、`audioplayers_linux`（GStreamer `LGPL` 破 CI）、`heic_native`/`imcodec_native`（捆绑 `LGPL-3.0`）与 `flutter_avif`（停滞 + 拖入 `sqflite`） | **方案 D1（全宽松零红线、Linux CI 零改动、NSIS 增量 `< 0.5 MiB`）**：`video_player 2.14.1` + `video_player_win 3.3.2` 封装于 `BlinkMediaController` 统一承载四端音视频（预留全宽松 D2 `just_audio` + `just_audio_windows` 替换槽），Linux 及缺解码器交系统默认程序；`flutter_svg 2.5.1` 配 `packages/blink_sanitizer` `standaloneSvg` 防 DoS 闸口；HEIC/AVIF 零新增插件，复用 Flutter `3.50.0` 引擎平台回退 |
| [`SPK-FV-04`](#spk-fv-04) | 跨平台文件名、长路径、Unicode NFC、大小写判重与同步映射 | Win11 下 Dart 写入保留名（含上标 `COM¹..³`/`LPT¹..³`）造出 `cmd`/PowerShell 删不掉的毒文件，冒号 `:` 静默写 NTFS ADS、`U+0000` 静默截断覆写；`Directory.list` 存在 `dirLen >= 258` 断崖、SQLite WAL `dbLen >= 252` 断崖；`460/512` 兼容汉字经 NFC 不可逆坍缩；Dart `'\u0130'.toLowerCase() == 'i'` 存在缺陷 | `packages/blink_core` 引入唯一纯 Dart 新依赖 **`unorm_dart 0.3.4`**（MIT，0 依赖，Unicode 18.0）+ ASCII/CJK 零分配快路径；前置拦截 32 项保留名/ADS/`U+0000`/尾点空格；Windows 扫描与深 SQLite 走 `\\?\` 并在 `p.relative` 前剥离；`canonical_key` 采用 `CaseFolding C+F` + NFC；`vault_files` 落三路径（`rel_path`/`local_rel_path`/`os_rel_path`）+ 逐段 `[<sha6>]` 零乒乓映射 |
| [`SPK-FV-05`](#spk-fv-05) | format 1 → format 2 迁移演练、旧版拒开实测与崩溃恢复 | format 1 `blink.db` 实为 **21 表 + 6 视图**（无 `entry_attachments`/`sync_ops`，`BfmEngine.parse` 不提 `blink-blob://`）；12 组旧版实测确认完整保留 5 必填字段时稳定抛 `protocol_mismatch` 且 `zeroDiff=true`，同时标红 **4 项真实隐患（R1～R4）**：缺字段两步建空库、Android 同根启动时序、云中继未检单批协议号、只读 WAL 重建 `-wal`/`-shm` | 固化 `SYN-F1-STD` 12 类确定性夹具、`.blink/migration.json` Schema、6 条构建校验栅栏、`committing` 10 点（`C-01`～`C-10`）与 `rolling_back` 8 点（`R-01`～`R-08`）幂等前滚矩阵、5 门控 30 天回滚（首同步永久锁死），以及同步协议升 `v3` + 云中继独立前缀 `v3/` + `legacy_entry_id`/`migration_base_sha256` 离线跟随迁移协议 |

### 1.2 新增依赖锁定建议与 7 天冷却约束（2026-12-05 UTC+8）

M5 全部五项预研合计仅新增 **4 个直接依赖**（全部为宽松开源许可，0 弱传染/强传染/闭源依赖，0 OSV 漏洞，Linux CI 零改动，Windows NSIS 安装包增量 `< 0.5 MiB`）：

| 落位包 | 新增依赖与锁定版本 | 发布日期（UTC）与冷却状态 | 许可证（直接 / 传递） | 用途与冷却期锁定提醒 |
| --- | --- | --- | --- | --- |
| `packages/blink_core` | `unorm_dart: 0.3.4` | `2026-11-27`（满 7 天冷却） | `MIT` / 0 传递依赖 | 纯 Dart Unicode 18.0 NFC 归一化（外包 `BlinkUnicodeNormalizer` ASCII/CJK 零分配快速路径） |
| `apps/blink_client` | `video_player: 2.14.1`（含 `video_player_android: 2.13.0`、`video_player_avfoundation: 2.12.5`） | `2026-10-02` / `2026-11-19` / `2026-11-25`（均满冷却） | 全 `BSD-3-Clause`（复用已批准 `html 0.15.7`） | 方案 D1 Android / iOS / macOS 流式视频与音频播放；**注意**：`video_player_avfoundation 2.12.6` 于 `2026-12-03` 发布，**`2026-12-10` 前须锁定 `2.12.5`** |
| `apps/blink_client` | `video_player_win: 3.3.2` | `2026-11-22`（满 7 天冷却） | `BSD-3-Clause` + MIT `WIL` + 系统 Media Foundation | 方案 D1 Windows 流式视频与音频播放（约 `130 KiB` DLL，NSIS 增量 `< 0.1 MiB`）；封装于 `BlinkMediaController` 抽象层 |
| `apps/blink_client` | `flutter_svg: 2.5.1`（锁 `vector_graphics: 1.3.1`、`vector_graphics_compiler: 1.3.7`、`vector_graphics_codec: 1.2.0`） | `2026-11-25` / `2026-11-11` / `2026-11-23` / `2026-11-10`（均满冷却） | `MIT` / `BSD-3-Clause`（复用已有 `xml 7.1.0`、`petitparser 7.1.0`） | 本地 `.svg` 离线查看（须先过 `standaloneSvg` 净化）且直接复用 M6/M7 `fwfh_svg 0.16.1`；**注意**：`vector_graphics 1.3.2`（`2026-12-01`）与 `vector_graphics_compiler 1.3.8`（`2026-11-30`）在 **`2026-12-08` / `2026-12-07` 前须锁旧版** |

- **零新增依赖项**：文件监视（纯 Dart `dart:io` + 复用既有 `win32 6.4.0`）、HEIC/AVIF 查看（复用 Flutter `3.50.0` 引擎内置平台回退 + 系统默认程序）、`canonical_key`（纯 Dart 静态 `CaseFolding C+F` 差表）。

### 1.3 面向 `#69`～`#76` 落地约束总表

按 GitHub 实际 M5 拆分 issue 逐项映射前置约束与复用资产：

| Issue | 主题 | 必须落地的预研约束与直接复用项 |
| --- | --- | --- |
| [#69](https://github.com/chialecode/blink/issues/69) | `blink_core` 文件即正本数据层（`.blink` 布局、文件身份与监视、原子写入、版本历史与回收站） | ① 落地 `BlinkVaultWatcher`（独立 Watcher Isolate、6 步前置排除、Windows 父目录哨兵 + 溢出重挂补扫、Linux `watch-then-list` + `ENOSPC` 降级、回声抑制两段状态机、`vault.json` 存活性 3 步门禁、300 ms 防抖与获焦/周期对账）；② 落地三阶段渐进首扫与单后台 DB Writer Actor（Stage 1 `500` 行 + `5 ms` 让渡，Stage 2 `200～300` 篇，IPC `>= 100 ms` 节流）；③ 哈希改用 `RandomAccessFile.readIntoSync` 复用 `256 KiB` 缓冲（省 `106 MiB` RSS）；④ 引入 `unorm_dart 0.3.4`，落地 `vault_path_rules.dart`（32 项保留名、ADS/`U+0000` 拦截、`\\?\` 扫描与剥离、`FsCapabilities.probe`、`canonical_key`、三路径列、`atomic_io.dart` 超长名短临时文件、`runner.exe.manifest` `<longPathAware>true</longPathAware>`）；⑤ `VaultManager` 补齐 `format_version < 1` 拦截；`apps/blink_client` Android `BlinkPaths.resolve` 加前置格式探针（解决 R2） |
| [#70](https://github.com/chialecode/blink/issues/70) | `blink_core` 小记/笔记/待办/链接/私密改为从文件读写与派生 | ① 前置落地两项引擎性能修复：`BfmEngine` 静态正则 + 单遍字符短路（提速 `9.8×`）与 `fts.db` 增加 `fts_doc_map(doc_id, is_private, fts_rowid)` 按 `rowid` 删除（提速 `86.6×`）；② 双链与文件名匹配统一基于 NFC `rel_path` 与 `canonical_key`（同文件仅改大小写按 `file_id != self` 放行），复用 `splitStemAndExt` 与 `deduplicateFileName`；③ 保留 `[[entry:...]]`/`blink-blob://` 兼容认读与 `![[ai:<uuid>]]` 派生槽原样 |
| [#71](https://github.com/chialecode/blink/issues/71) | 迁移：数据库正本（format 1）→ 文件即正本（format 2） | ① 固化 `SYN-F1-STD` 12 类确定性夹具（含 Android 同根与 Schema v1 变体）及 `MigrationFaultHook` 18 点崩溃注入测试（`C-01`～`C-10`、`R-01`～`R-08`）；② `building` 只读不可变 `VACUUM INTO` 快照并在 `committing` 前关闭源库（R4）；③ 落实 6 条构建校验栅栏（含 `assertLegacyVaultJsonGuardCompatible()` 防 R1 两步建空库）、`.blink/migration.json` Schema、独立扫描改写 `blink-blob://` 去重、同文多行待办改写后指纹、`sync_conflicts` 联迁冲突副本、`sync_devices` 原样保留、5 门控 30 天回滚；④ 文件名清洗与截断统一复用 `SPK-FV-04` 预算（`<= 180` UTF-8 字节且 `<= 180` UTF-16 码元） |
| [#72](https://github.com/chialecode/blink/issues/72) | 同步：文件级操作、同目录冲突副本、私密中继过滤与移动端按需下载 | ① 同步协议升 `v3`，云中继先更新 `vault.meta.enc` 再切换独立前缀 `v3/oplogs/` 与 `v3/blobs/`（R3），客户端拆出独立 `protocolMismatch` UI 状态；② 落三路径零乒乓映射（`rel_path`/`local_rel_path`/`os_rel_path` + `M-INV-1`～`M-INV-3`）、Linux 大小写双文件确定性选主（文件按 `file_id` UUIDv7 升序、目录按原段 UTF-8 升序）与跨时区确定性冲突副本截断（`<= 200` UTF-8 字节 / `<= 180` UTF-16 码元）；③ 首版 `file.put` 保留 `legacy_entry_id` 与 `migration_base_sha256` 支撑离线旧设备跟随迁移；首次 format 2 同步置 `format2_sync_occurred = '1'` 永久锁回滚；④ 批量外部删除待确认态禁发 `file.delete`，大媒体进同步出队前补齐完整 `content_sha256` |
| [#73](https://github.com/chialecode/blink/issues/73) | 桌面：资源管理器首页、文件操作、标签页泛化、打开方式注册表与图片查看器 | ① 目录树强制 `CustomScrollView` + `SliverFixedExtentList.builder(itemExtent: 28.0, addAutomaticKeepAlives: false)` 懒展开（单目录 `< 2 ms`）；② 引入 `flutter_svg 2.5.1`（按冷却锁子包）并在 `packages/blink_sanitizer` 新增 `SanitizeProfile.standaloneSvg` 防 DoS 闸口（拒 DTD/实体、限 `5 MiB` / 20k 节点 / `<use>` 展开预算 / `viewBox`）；③ HEIC/AVIF 零新增插件，复用 Flutter `3.50.0` 原生回退 + 失败显式原因与系统默认程序打开（复用 `win32 6.4.0` `ShellExecuteW`、`open`/`xdg-open`）；④ Windows 根路径 `> 160` 警告与完整路径 `> 240` 缩短提示 |
| [#74](https://github.com/chialecode/blink/issues/74) | 桌面：媒体模式（取代附件）与视频/音频打开方式 | ① 媒体网格采用单扁平 `SliverVariedExtentList.builder`（`40px` 月头 + `172px` 多列行，查询放后台 Isolate 或按月分页，避免 `17.52 ms` 主线程查询卡首帧）；② 落地缩略图双层缓存：`.blink/cache/thumbs/<sha[0:2]>/<sha>_320.jpg` 磁盘 LRU（桌面 `512 MiB`）+ 内存 `ImageCache`（桌面 `64 MiB / <= 200 项`）+ `ResizeImage` + 视口 LIFO 并发信号量 `4`（离屏取消）；③ 引入方案 D1 `video_player 2.14.1` + `video_player_win 3.3.2`，经 `BlinkMediaController` 抽象层承载四端视频与音频（`@t[mm:ss]` 跳转、保调倍速、`BLINK_QUIET=1` 静音桩；Linux 与缺解码器诚实降级系统默认程序；实机原型若暴露纯音频短板可无缝切音频分支至 D2 `just_audio` + `just_audio_windows`）；④ 实测 VS 2026 `/W4 /WX` 与 `windows-2025` CI 编译，打包收录第三方 `LICENSE` |
| [#75](https://github.com/chialecode/blink/issues/75) | 外部改动审阅、历史版本面板与给 AI 的数据文件夹说明 | ① 消费 `BlinkVaultWatcher` 的外部改动批次、批量删除超阈值（`> 20` 文件或 `> 10%`）待确认队列与 `vault_unavailable` 诚实提示；② 展示仅正规化差异碰撞（`normalization_collision`）与跨端本地映射提示条（含解除冲突重命名引导） |
| [#76](https://github.com/chialecode/blink/issues/76) | 移动端：文件页（取代笔记入口）、全屏打开方式与大文件按需下载 | ① 收紧移动端内存预算（`PRAGMA cache_size=-8000`、`ImageCache <= 32 MiB / <= 100 项`、磁盘缩略图 LRU `128 MiB`、解码并发 `2`，常态 RSS `< 140 MiB`）；② 复用 `video_player_android 2.13.0`（确认 `minSdk >= 24`）与 Android `FlutterImageDecoder`（HEIC 9+ / AVIF 12+）+ `MainActivity.kt` `FileProvider` 系统默认程序打开；③ 同步落地 Android 同根 `settings/`/`run/` 前置探针与迁移热刷新（R2） |

### 1.4 本轮 `not-run` 未运行验证项与后续闭环安排

| 未运行项 | 状态与原因 | 后续补齐节点 |
| --- | --- | --- |
| Linux `inotify` 逐子目录 `watch-then-list`、外部移入子树、符号链接跳过与 `ENOSPC` 降级实测 | `not-run`（本机为 Windows 11，已完成 Dart `3.14.0` C++ 源码核实） | `#69` 编写跨平台测试并在 GitHub Actions `ubuntu-24.04`（`repository-quality`）真实运行，`ENOSPC` 另配依赖注入桩 |
| macOS `FSEvents` 100 ms 合并、启动预热、APFS/HFS+ NFD 归一化与外部改名 | `not-run`（无 macOS 宿主机，已完成源码与 APFS/TN1150 规范核实） | macOS 阶段实机回归；NFC 归一化与乱序合并逻辑先在 `#69` 用纯 Dart 单测全覆盖 |
| 真实 SMB/NAS 与 OneDrive 同步盘的挂载探测（`GetDriveTypeW`）与高延迟并发压测 | `not-run`（遵守安静回环测试铁律，不连接真实远端共享） | `#69` 通过可注入 `VaultVolumeProbe` 单测验证自动降级状态机，真实盘符归入人工检查项 |
| `video_player_win 3.3.2` 在 Visual Studio Build Tools 2026 `/W4 /WX` 与 `windows-2025` CI 编译，以及 Windows 11 / Android 实机音视频冒烟 | `not-run`（本轮为纯预研查证，未改动 `pubspec.yaml`） | `#74` / `#76` 首个媒体原型 PR 实测编译、纯音频 `seekTo`/保调倍速与 `BLINK_QUIET=1` 静音桩（决定维持 D1 或音频分支切 D2） |
| Flutter Release AOT 桌面真机 GPU 光栅与 Android 中端真机 `DevTools` 帧时序 + 12MP 照片缩略图内存峰值 | `not-run`（本轮实验二在无头 Debug JIT + 软件光栅验证算法量级差异） | `#73` / `#74` / `#76` 实现后在 Windows Release 与 Android 真机复核 UI/Raster 双轨 `< 16.67 ms` |
| HDD / USB 移动盘 / 强实时杀毒环境 50k 扫盘缩放实测 | `not-run`（本机隔离盘为 NVMe SSD） | `#69` 按 `3×～15×` 裕量设计渐进骨架首屏与非阻塞 UI，实机作为性能回归补充 |
| 完整 format 1 → format 2 迁移执行与 `C-01`～`C-10` / `R-01`～`R-08` 18 点崩溃注入端到端演练 | `not-run`（本轮实测覆盖 12 组旧版拒开矩阵 + Suite 2 实库翻转与 WAL 句柄验证，迁移代码归 `#71`） | `#71` 实现 `SYN-F1-STD` 与 `MigrationFaultHook` 全量自动化回归 |

### 1.5 有效决定与 `needs-user` 评估结论

1. **新增技术栈决定 [DEC-038](../decisions.md#dec-038)**：细化 [DEC-037](../decisions.md#dec-037)，锁定上述 4 个全宽松依赖、零弱传染许可例外（无需新增类似 [DEC-026](../decisions.md#dec-026) 的 LGPL 专门登记）与五项预研工程基线，并同步登记 [OSS-006 / OSS-007](../delivery/roadmap.md#oss)。
2. **无需新建阻塞型 `needs-user` issue**：全部推荐方案均严格遵守 [DEC-007](../decisions.md#dec-007) 许可红线与既有原文/隐私不变量，且具备可逆隔离边界（如 `BlinkMediaController` 抽象层可在不改 UI 的前提下切换音频至方案 D2 或未来官方 Windows 插件）。**仅当**用户后续明确提出“Windows/macOS/Linux 零系统扩展开箱内置播放 MKV/WebM/HEVC 视频、Linux 内置音视频播放，或 Windows/Linux 零系统扩展内置解码 HEIC”等必然触碰 `DEC-007` 许可红线或大幅改动 CI / 安装包体积的诉求时，才应新建 `needs-user` issue 请用户拍板。

---

<a id="spk-fv-01"></a>
## 2. SPK-FV-01：三端桌面递归文件监视、事件风暴、网络盘降级与回声抑制

### 2.1 三端底层机制与 Dart `3.14.0` 源码核实对比

逐行核实 Dart SDK `3.14.0` 官方源码（`runtime/bin/file_system_watcher_{win,macos,linux}.cc`、`runtime/bin/eventhandler_win.cc`、`sdk/lib/_internal/vm/bin/file_patch.dart`）：

| 对比维度 | Windows（`ReadDirectoryChangesW`） | macOS（`FSEvents` vs `kqueue`） | Linux（`inotify`） |
| --- | --- | --- | --- |
| **系统原生递归能力** | **原生支持**（`bWatchSubtree = TRUE`），仅占 1 个根目录句柄 | `FSEvents` **原生支持**单流递归；`kqueue`（`EVFILT_VNODE`）**不支持递归**且每目标占 1 个 fd，面对数万文件必触 `EMFILE`，不适用 | **内核不支持递归**，必须逐子目录调用 `inotify_add_watch` |
| **`dart:io` `Directory.watch(recursive: true)` 实际底层** | `CreateFileW` + 异步 `IOCP` + `ReadDirectoryChangesW`（**支持递归**） | `FSEventStreamCreate` + 串行 `dispatch_queue`（**支持递归**；iOS 编译期桩返回 `isSupported = false`） | 进程内单一 `inotify_init1(IN_CLOEXEC)` fd + 单目录 `inotify_add_watch`（**完全忽略 `recursive` 参数，不支持递归**） |
| **缓冲区 / 队列上限与溢出行为** | Dart 硬编码 `kBufferSize = 64 * 1024`（**64 KiB**，恰为 SMB 协议上限）。溢出时 IOCP 完成 `bytes == 0`（`ERROR_NOTIFY_ENUM_DIR`），Dart 误作 EOF 抛 `FileSystemException("Directory watcher closed unexpectedly")`（`osError == null`） | `fseventsd` 聚合下发；溢出时内核置 `MustScanSubDirs` / `KernelDropped` / `UserDropped`。**Dart `3.14.0` `ConvertEventFlags` 未映射任何溢出位，静默丢弃** | 受 `fs.inotify.max_user_watches`（常见默认 8,192～65,536，耗尽报 `ENOSPC` / `errorCode = 28`）与 `max_queued_events`（默认 16,384）约束；`IN_Q_OVERFLOW`（`wd == -1`）在 **Dart `3.14.0` 中被静默丢弃** |
| **合并延迟与事件顺序** | 微秒～毫秒级实时送达；单次写入常触发 2 次 `MODIFY` | Dart 硬编码 `latency = 0.10`（100 ms 合并，未设 `NoDefer`）；允许回放监视启动前短暂历史事件（`dart-lang/sdk#14373`）；跨批次可乱序 | 毫秒级实时送达；单次写入触发 `IN_MODIFY` + `IN_CLOSE_WRITE`；跨目录移动带相同 `uint32_t cookie` |
| **重命名 / 移动语义** | 同目录重命名合并为 `FileSystemMoveEvent`（Dart 硬编码 `cookie = 1`）；**跨子目录移动与跨缓冲边界拆分为 `DELETE + CREATE`** | `FSEvents` 仅标记 `ItemRenamed` 无配对；Dart 靠回调时 `File::GetType` 转为 `CREATE` 或 `DELETE`，**永不发出 `FileSystemMoveEvent`** | 同 `inotify` 实例内按内核 `cookie` 配对；跨批次或移入/移出监视树退化为 `CREATE` / `DELETE` |
| **目录判定与路径规范化** | 原生无目录位，回调同步查 `_isDirectoryIgnoringLinksSync` → **所有 `DELETE` 的 `isDirectory` 恒为 `false`**；NTFS 默认大小写不敏感 | 事件含 `ItemIsDir` 位；`realpath` 展开 `/var` → `/private/var`；**HFS+ 强制 NFD、APFS 保留输入字节形态**，需统一转 NFC | 事件含 `IN_ISDIR` 位；ext4/btrfs 默认区分大小写并保留原始字节 |
| **句柄锁定与根目录变更** | 持 `FILE_SHARE_READ \| WRITE \| DELETE` 句柄：不锁子目录与根目录自身重命名/删除，**但锁定父/祖先目录重命名（`osCode = 5`）**；根目录被外部改名/删除时**根流静默不报错不关闭**，改名后仍以旧路径前缀上报幻觉事件 | 不持打开句柄，不阻塞重命名/删除；`RootChanged` 位被忽略，`is_self` 删除/改名发 `kDeleteSelf` 关闭流 | 按 inode 追踪不阻塞重命名/删除；监听 `IN_DELETE_SELF \| IN_MOVE_SELF`；目录移走重建时旧 `wd` 可能残留 |
| **新子目录与移入子树盲区** | 移入外部非空目录仅发 1 条目录 `CREATE`（内部文件零事件）→ 须递归补扫 | 移入外部非空目录仅收目录变更，须递归补扫 | **两大竞态**：① 新建子目录后立即写文件早于 `add_watch` → 必须严格 **先 `watch(dir)` 后 `listSync(followLinks: false)`**；② 外部移入子树仅根目录收 `IN_MOVED_TO` → 必须递归注册 watch 并补扫全部内部文件 |
| **网络盘（SMB / NFS / 同步盘）可靠性** | SMB 强制限制缓冲区 `<= 64 KiB`（超限 `ERROR_INVALID_PARAMETER`），OpLocks 刷新易触发溢出 | `FSEvents` 依赖本地 `.fseventsd`，对 NFS / 多数 SMB 不可靠 | `inotify` 仅本地 VFS 钩子，**对 NFS / SMB / CIFS 远端写入完全无事件** |

- **三端源码级关键防线**：① Windows 通过 `error is FileSystemException && error.message.startsWith('Directory watcher closed unexpectedly')` 精准识别 64 KiB 溢出并执行先重挂后补扫；② macOS 与 Linux 因 `dart:io` 静默吞掉内核溢出位，**窗口获焦补扫 + 周期轻量增量对账在本地盘同样是必需兜底**；③ Linux 遍历器先跳过 `.blink/`（含 `history/` 256 分桶）、隐藏目录、嵌套 `vault.json` 与符号链接，将 50,000 文件知识库的目录 watch 数压缩至数百～数千，遇 `ENOSPC`（`errorCode == 28`）即切入 `degraded_polling`。

### 2.2 Dart 封装方案六维选型查证（2026-12-05 UTC+8）

| 组件与来源 | 稳定版本、发布日期与冷却 | 维护状态与 OSV | 直接与传递许可证 | 五端 / CLI / 离线适配 | 集成成本与体积 | 自研与适配边界及选型结论 |
| --- | --- | --- | --- | --- | --- | --- |
| **Dart SDK 标准库 `dart:io` `Directory.watch`**（[dart-lang/sdk](https://github.com/dart-lang/sdk/tree/3.14.0)） | 随 Dart `3.14.0`（`2026-11-04`，满冷却） | Google Dart 官方活跃维护；SDK 内置零新增托管包 | **BSD-3-Clause**（零额外传递依赖） | Win/macOS 原生递归；Linux 单目录 `inotify`；移动端不启用；`blink_core` 与 CLI 100% 离线共用 | **0 字节**新增包体、零 `pubspec.lock` 变动 | **PRIMARY**：自研约 500～650 行纯 Dart `BlinkVaultWatcher`（内置前置过滤、Win 独立 Isolate + 父目录哨兵 + 溢出恢复、Linux `watch-then-list`、回声抑制与降级对账），严格守卫 `INV-02`/`INV-06`/`INV-11`/`INV-12` |
| **`package:watcher`**（[pub.dev](https://pub.dev/packages/watcher)、[GitHub](https://github.com/dart-lang/tools/tree/main/pkgs/watcher)） | `1.2.1`（`2026-01-08`，满冷却；已在根 `pubspec.lock` 作传递依赖） | Dart 工具组活跃维护（2026-12-04 仍有提交，30 天下载 1,591 万）；OSV：**0 漏洞** | 直接与传递（`async`、`path`、`collection`、`meta`）全 **BSD-3-Clause**（0 OSV） | 纯 Dart，支持五端与 CLI；1.2.0 起 Windows 默认独立 Isolate | 极小纯 Dart | **不直接采用（仅吸收三端避坑模式）**：源码与 Exp 2C 证实 4 处硬冲突——① **无排除过滤器**，监视 `.blink/` WAL 与嵌套 `vault.json`（违反 `INV-06`）；② 内存复制 50k 文件树且溢出时洪泛全库伪 `MODIFY`；③ 删根时主动发全库伪 `REMOVE`（实测 `1,203` 条，危及 `INV-11`）；④ 拆分 `MOVE` 丢失目录 O(1) 改名语义 |
| **`dart_fsnotify`**（[pub.dev](https://pub.dev/packages/dart_fsnotify)） | `0.1.0`（`2026-03-16`，满冷却） | 极早期个人包（0 star、30 天下载 36）；OSV：0 | MIT / BSD-3-Clause | 仅透传 `Directory.watch(recursive: recursive)`，**Linux 递归失效**且 `followLinks: true` 违反 `INV-12` | 纯 Dart，无平台修复 | **拒绝** |
| **`directory_monitor`**（[pub.dev](https://pub.dev/packages/directory_monitor)） | `1.0.1`（`2025-07-10`，满冷却） | 源仓库 GitHub 返回 404（维护 `unknown`，1 like）；OSV：0 | BSD-3-Clause / `ffi`、`path`、`package_config` | 面向 CLI，拉入不必要依赖 | 上游失联不可审计 | **拒绝** |
| **`watch_recursively`**（[pub.dev](https://pub.dev/packages/watch_recursively)） | `0.9.3`（`2020-05-02`） | 停维 6 年+，不兼容 Dart 3；OSV：0 | **`license:unknown`** | 不兼容 Dart 3 | 无法集成 | **拒绝** |
| **`dispatch_source_watcher`**（[pub.dev](https://pub.dev/packages/dispatch_source_watcher)） | `0.2.1`（`2022-07-20`） | 4 年未更新；OSV：0 | MIT | 仅 iOS Flutter 插件（违反 `INV-02`） | 原生维护债 | **拒绝** |
| **自研三端原生 FFI（Win/macOS/Linux）** | 仓内自研 | 随仓维护 | Apache-2.0 | 理论上可调大本地缓冲或读溢出位，但 Windows SMB 仍死锁 64 KiB | **极高**：三端 C/ObjC/FFI Build Hooks | **暂不引入（过度设计）**：纯 Dart 独立 Isolate + 补扫对账已 100% 闭合；仅 `apps/blink_client` 复用既有 `win32 6.4.0` 调 `GetDriveTypeW` 探测网络盘 |

### 2.3 本机 Windows 实测原型证据

测试环境（脱敏）：Windows 11 Build 26300、Intel Core i5-14600K、64 GiB RAM、本地 SSD、Dart `3.14.0`，4 组纯 Dart 原型脚本在 `<systemTemp>/blink_spk_fv01_*` 静默运行并完整清理（`tempExists=false`）。

#### 1. 基础操作、目录联接与句柄锁定（Exp 1 / 1B / 2D / 4A）

| 场景编号与操作 | 耗时 | 实测事件序列 / 错误码 | 对 `#69` 的直接约束 |
| --- | --- | --- | --- |
| `1a` / `1b` 新建与修改 `note.md` | `2 ms` / `<1 ms` | 新建 `+6ms CREATE` + `+6ms MODIFY`；修改 `+0ms MODIFY × 2` | 单次保存可触发 2 条 `MODIFY`，需防抖且回声命中后须保留至 TTL 满 |
| `1c` 同目录重命名 `note.md` → `note_renamed.md` | `1 ms` | `+1ms MOVE(path=note.md, dest=note_renamed.md, isDir=false)` | 直接迁移 `file_id` |
| `1d` **跨子目录移动** `subA/cross.md` → `subB/cross.md` | `<1 ms` | **`+1ms DELETE(subA/cross.md)` → `+1ms CREATE(subB/cross.md)`** → `+1ms MODIFY(subB)` | Windows 跨目录移动**不发 `MOVE`**，必须在 300 ms 批内按 `(byte_size, content_sha256)` 配对保 `file_id` |
| `1f` 递归新建 4 级目录并 0ms 建文件 | `1 ms` | `+1ms` 收齐全部 4 级目录 + 文件共 10 条事件 | Windows 原生递归无 Linux 新目录竞态 |
| `1g` 重命名非空目录 `deep/l1` → `deep/l1_renamed` | `1 ms` | `+1ms MOVE(isDir=true)` + `MODIFY(deep)`（**无子文件事件**） | 收到目录 `MOVE` 须批量改写 `vault_files` 对应前缀 |
| `1h` 库外移入含 5 文件目录 `imported_dir` | `1 ms` | **仅 `+1ms CREATE(imported_dir, isDir=true)`（内部 5 文件零事件）** | 收到非忽略非软链目录 `CREATE` 必须递归补扫内部文件 |
| `1i` 递归删除非空目录 `deep` | `<1 ms` | 9 条 `DELETE`/`MODIFY`，**全部 `isDirectory == false`** | 绝不可信 `FileSystemDeleteEvent.isDirectory`，须查索引前缀判定 |
| `1j` 目录联接 `mklink /J linked_dir <库外>` 及内部改写 | `30 ms` | 创建联接 `+31ms CREATE(isDir=false)`；目标及经联接改写 **0 条事件** | `ReadDirectoryChangesW` 天然不跟随联接；扫描保持 `followLinks: false`（`INV-12`） |
| 监视期间重命名**父目录** | 失败 | `FileSystemException("Rename failed")`，**`osCode = 5`**（`ERROR_ACCESS_DENIED`） | 切换数据文件夹或退出前必须先同步取消监视释放句柄 |
| 监视期间外部**重命名根目录自身**（`orig_vault` → `renamed_vault`） | 成功 | **根流 `errors=[]`、`onDone=false`**；随后向 `renamed_vault/after_rename.md` 写入，**旧根流竟以不存在的旧前缀 `orig_vault/after_rename.md` 上报幻觉 `CREATE`/`MODIFY`**；仅父目录哨兵收 `MOVE(orig_vault)` | 必须启用**父目录非递归哨兵** + `vault.json` 存活性门禁，失活立即停用旧流并进 `vault_unavailable`（`INV-11`） |
| 监视期间外部**删除根目录自身** | 成功 | 根流仅发子文件 `DELETE` 后**静默无错不结束**；父目录哨兵收 `DELETE(del_vault)` | 提交任何删除前必验根存在与 `vault.json` 可读，防伪全库删除 |
| 原子 `rename` / 读被占文件 | 失败 | `osCode = 5` / `32` / `33`（拒绝/共享/锁冲突） | 监视器读哈希遇 `5/32/33` 退避重试（`200 ms → 1 s → 3 s`，最多 3 次），不误报删除 |
| 监视缺失目录 / 缺失盘符 | 立即报错 | `Failed to watch path`：缺失目录 `osCode = 2`、缺失盘符 `osCode = 3` | 映射为 `vault_unavailable`（`INV-11`），3 s 指数退避重探 |

#### 2. 事件风暴、64 KiB 溢出自愈与 `watcher 1.2.1` 对照（Exp 2 / 4B / 4C）

| 实验场景 | 写入规模与模式 | 写入耗时 | 原始事件数 | 唯一 `.md` 捕获率 | 溢出与恢复 | 300 ms 防抖合批 / 补扫耗时 |
| --- | --- | --- | --- | --- | --- | --- |
| `Exp 2A-1..3` 同 Isolate 阻塞 `150 / 350 / 600 ms` | 2,000 文件 / 20 目录 | `333～486 ms` | `1` | `0 / 2,000`（**丢 100%**） | 均触发 `Directory watcher closed unexpectedly (osCode=null)` | — |
| `Exp 2B-1` **独立 Watcher Isolate** | 1,000 文件 / 20 目录（单写者） | `275 ms` | `3,043` | `1,000 / 1,000`（**0% 丢**） | **0 次** | 折叠为 **`1` 批**（`2.93×`）；冷扫 `32 ms` / 增量 0% `35 ms` |
| `Exp 2B-2` **独立 Watcher Isolate** | 2,000 文件 / 40 目录（单写者） | `490 ms` | `6,074` | `2,000 / 2,000`（**0% 丢**） | **0 次** | 折叠为 **`1` 批**（`2.92×`）；冷扫 `50 ms` / 增量 0% `53 ms` |
| `Exp 2B-3` **独立 Watcher Isolate** | 5,000 文件 / 50 目录（~15.5k ev/s） | `973 ms` | `15,069` | `5,000 / 5,000`（**0% 丢**） | **0 次** | 折叠为 **`1` 批**（`2.95×`）；冷扫 `178 ms` / 增量 0% `136 ms` |
| `Exp 4B` **独立 Isolate + 长路径高并发** | **4 并发写者 × 500 文件**（~140 字符相对路径） | `204 ms` | `1,730` | `578 / 2,000`（**丢 71.1%**） | **5 次溢出** | 证实溢出重连 + 增量补扫不可或缺 |
| `Exp 4C` **端到端溢出自愈闭环** | 阻塞 `250 ms` + 2,000 文件后重挂补扫 | `508 ms` | 溢出中断 | 补扫找回 **`2,000 / 2,000`（100%）** | 重挂 **`20 ms`**；`postRecoveryLiveEventSeen=true` | 增量补扫 **`54 ms`**（单路径 `statSync` 50/200/500/1k/2k 耗时 `1/4/7/15/34 ms`） |
| `Exp 2C` 对照 `package:watcher 1.2.1` | 1,000 用户文件 + `.blink/db/` + 200 文件嵌套库 | — | `ready=226 ms` | `.blink/` 与嵌套库均穿透上报（各 1 批） | 删除根目录瞬间发射 **`1,203` 条伪 `ChangeType.REMOVE`**（`errors=[]`） | 证实不可直接接入运行时索引 |

#### 3. 自身原子写入真实序列与回声抑制验证（Exp 3A / 3B）

复刻现有 `packages/blink_core/lib/src/utils/atomic_io.dart`（临时名格式为 `.<原文件名>.<微秒时间戳>.<4位十六进制>.blink-tmp`，忽略规则须匹配 `basename.endsWith('.blink-tmp')`）：

- **原子新建（3 条）**：`CREATE(.blink-tmp)` → `MODIFY(.blink-tmp)` → `MOVE(.blink-tmp -> 目标文件)`。
- **原子覆写已有文件（4 条，关键陷阱）**：`CREATE(.blink-tmp)` → `MODIFY(.blink-tmp)` → **`DELETE(目标文件)`** → **`MOVE(.blink-tmp -> 目标文件)`**。
  - 若过滤阶段仅见 `event.path` 结尾为 `.blink-tmp` 便整条丢弃 `MOVE`，就会只剩前面的 `DELETE(目标文件)` 而把正常保存误判为“外部删除”。正确做法是对 `FileSystemMoveEvent` 分别过滤 `path` 与 `destination`，丢弃 `.blink-tmp` 源端、保留真实目标端入脏集合，防抖后按磁盘存在性与 SHA-256 裁定。
- **回声抑制状态机对抗实测（Exp 3B）**：
  - `3B-1` 110 次快速 BLINK 原子写（50 新建 + 50 中文名覆写 + 10 连写，389 条原始事件过滤 330 条临时文件）：误报外部改动 **`0 / 110`（100% 抑制）**；
  - `3B-2` 20 轮 BLINK 写 `V1` 后 `5～35 ms`（远小于 5 s TTL）内外部并发覆写 `V2`：检出外部改动 **`20 / 20`（0 漏报）**；
  - `3B-3` 5 s TTL 内“BLINK 写 `V1` → 外部写 `V2` → 外部回退 `V1`”：检出外部改动 **`2 / 2`**（见外部哈希即清旧已完成预期槽）；
  - `3B-4` 中断原子写残留 `.blink-tmp` 直接删除：误报 **`0` 次**。

### 2.4 `BlinkVaultWatcher` 分层架构与推荐参数默认值

```text
apps/blink_client (UI / Platform)
 ├── WindowFocusListener ──(窗口获焦事件)──┐
 └── Win32VolumeProbe (复用 win32 6.4.0)   │ 注入可选 VaultVolumeProbe
                                           ▼
packages/blink_core (纯 Dart，零 Flutter 依赖)
 └── VaultWatchCoordinator (状态机: active | degraded_polling | vault_unavailable)
      ├── VaultWatcherIsolate (专用轻量化 Isolate，仅抽干 OS 事件与前置路径过滤，永不做 SQLite/哈希)
      │    ├── Windows: Directory.watch(recursive: true) + ParentDirSentinel + 溢出自动重挂
      │    ├── macOS:   Directory.watch(recursive: true) + 200ms 预热 + NFC 归一化
      │    └── Linux:   FilteredInotifyTree (跳过 .blink/、隐藏项、嵌套 vault.json、符号链接；watch-then-list；ENOSPC 降级)
      ├── DebounceAndStormCoalescer (300 ms 防抖 / 1,500 ms 最大饥饿 / 超阈值升级增量全扫)
      ├── EchoSuppressor (忽略 .blink-tmp 源端 + 预期路径/哈希/动作/TTL 两段式状态机)
      └── IncrementalReconciler (根目录 vault.json 存活性门禁 → stat(size,mtime) 增量差值 → DELETE+CREATE 移动配对 → 批量删除阈值门控)
```

- **前置 6 步排除顺序**：① 统一 `/` 并在 macOS 做 NFC（保留 `os_rel_path`）；② 丢弃 `.blink` / `.blink/**` 与根 `vault.json`；③ 对 `MOVE` 分端过滤 `.blink-tmp`（保留非临时目标端），其余事件 `basename.endsWith('.blink-tmp')` 丢弃；④ 丢弃嵌套 `vault.json`（含 `channel`）子目录前缀；⑤ 未开“显示隐藏文件”时跳过点开头项，但 **`.blink-private` 永远放行**；⑥ 遍历一律 `followLinks: false`。
- **回声抑制两段式契约**：写入前 `beginSelfWrite(canonicalPath, expectedSha256)`（`inFlight` 兜底 `30 s`）→ 落盘 `commitSelfWrite` 转 `expiresAt = now + 5 s`（失败 `abort`）。防抖后算磁盘哈希（大二进制先比 `byte_size`）：命中活跃预期则清理更早旧项并保留命中项至 `expiresAt`（吞尾随重复 `MODIFY`）；未命中则判真实外部修改并**清除全部已完成旧槽**（保留 `inFlight` 项）。自身移动/删分别登记 `expectAbsent(5s)` 与目标 `expectSha256(5s)`。
- **根目录存活性门禁与网络盘降级**：提交删除前必验 ① `vaultRoot` 存在、② `vault.json` 可读有效、③ `vault_id` 与 `channel` 匹配，任一失败即进 `vault_unavailable` 严禁发删除或同步墓碑。满足以下任一即切 `degraded_polling`（温和非阻塞提示）：Windows UNC 路径、`GetDriveTypeW == DRIVE_REMOTE (4)`、POSIX 挂载类型为 `cifs`/`smb`/`smbfs`/`nfs`/`nfs4`/`fuse.sshfs`/`davfs`、Linux `ENOSPC (28)`、或 60 s 内连续溢出 `>= 3` 次（OneDrive/iCloud 等本地同步盘维持原生监视 + 非阻塞提示，不强制轮询）。

| 参数项 | 推荐默认值 | 依据与边界说明 |
| --- | --- | --- |
| 防抖窗口 `debounceWindow` / 最大等待 `maxBatchWait` | **`300 ms`** / **`1,500 ms`** | 对齐 `file-vault.md §4`；1k～5k 突发压为 1 批，单次感知 `< 0.5 s`，防持续写入饿死 |
| 风暴切增量全扫阈值 | 单批脏路径 **`> 500`** 或原始事件 **`> 1,500 ev/s`** 或任意溢出异常 | 静默 `500 ms`（上限 `2,000 ms`）后执行一次增量全扫 |
| Windows 溢出重挂退避 | `10 ms → 100 ms → 500 ms → 2,000 ms`；先重挂后补扫；`60 s` 内 `>= 3` 次降级，5 min 后试恢 | 实测重挂 `20 ms`，先重挂确保补扫期新变更不漏 |
| 回声抑制 `TTL` / `inFlight` 超时 | **`5 s`** / **`30 s`** | 哈希校验消除纯时间窗吞外部编辑风险 |
| 被占用文件读取重试（Windows `osCode = 5/32/33`） | `200 ms → 1,000 ms → 3,000 ms`（最多 3 次） | 仍占用则留待下次获焦/周期对账重试，不误判删除 |
| macOS 启动预热 / 窗口获焦补扫冷却 | **`200 ms`** / **`2 s`** | 过滤 FSEvents 历史重放与高频 Alt-Tab 重复扫描 |
| 周期轻量对账间隔（本地正常态 / 降级态） | 本地 **`5 分钟`** / 降级前台 **`15 s`**、托盘后台 **`60 s`** | 兜底 macOS/Linux 静默溢出盲区与网络盘/`ENOSPC` |
| 根目录失活探测重试 / 批量外部删除保护阈值 | **`3 s`**（指数上限 `30 s`）/ **`> 20` 文件或 `> 10%` 已索引文件** | 严格对齐 `INV-11` 与 `file-vault.md §6` |

---

<a id="spk-fv-02"></a>
## 3. SPK-FV-02：50,000 文件首扫、增量对账与界面虚拟化性能基准

### 3.1 脱敏硬件基线、测量口径与 50,000 文件合成夹具

- **宿主机与工具链（脱敏）**：Windows 11 Pro for Workstations（Build 26300，x64）、Intel Core i5-14600K（14 核 20 线程，3.50 GHz）、64 GB RAM、2 TB NVMe SSD（NTFS，隔离临时目录 `<systemTemp>/blink_spk_fv02_*`）、Flutter `3.50.0` / Dart `3.14.0`、`sqlite3 3.9.1`（内嵌 SQLite `3.54.1`）、`crypto 3.0.8`、`markdown 7.3.1`、`path 1.9.1`。
- **测量口径**：① 实验一后端扫描/哈希/SQLite/Isolate 全部经 `dart build cli` 编译为独立 AOT 进程逐阶段测量精确 `ProcessInfo.maxRss`（空载 AOT RSS 仅 `13.7 MiB`，而 `dart run` JIT 空载即占 `239.8 MiB` 编译器内存），并附 1 条 JIT 对照；SQLite PRAGMA 与现行 `vault_schema.dart` 完全一致（`WAL`、`NORMAL`、`busy_timeout=15000`、`foreign_keys=ON`、`temp_store=MEMORY`、`cache_size=-32000`）。② 实验二 Flutter 虚拟化通过无头 `flutter test --no-pub`（`BLINK_QUIET=1`、`1280×800`、`dpr=1.0`，预热 1 轮）运行，反映 Debug JIT + 软件光栅下的布局/绘制算法量级差异（Release AOT Dart CPU 帧耗时通常再降 `2×～3×`，真机 GPU 合成留待 `#73`/`#74` 复核）。
- **50,000 文件合成夹具（总占用 `1,953.83 MiB`、`451` 个可见子目录）**：
  - `25,000` 篇小记 `.md`（84 月度目录，350～600 B）+ `10,000` 篇笔记 `.md`（含 `1,510` 篇宽目录 `笔记/大目录` 与 `200` 篇 `.blink-private` 私密目录，1.2～4.5 KiB）= `35,000` 篇 Markdown（`21.78 MiB`）；
  - `10,500` 张图片（16～63 KiB）+ `2,500` 音频/电子书（64～255 KiB）+ `1,950` 短视频/其他（128～383 KiB）+ `50` 个大体积文件（4～22 MiB，合计 ~650 MiB）= `15,000` 二进制/媒体（`1,932.05 MiB`）；
  - 另含 **`973` 个跳过与边界陷阱文件**：根 `vault.json`（format 2）、`.blink/`（200）、`.git/`（200）、`.tool-cache/`（50）、20 个隐藏/`.blink-tmp`、1 个 `.blink-private` 及 1 个嵌套库 `备份/旧设备库/vault.json`（含 `500` 篇 `.md`，精确跳过 0 泄漏）。

### 3.2 实验一：50,000 文件首扫、两大引擎瓶颈、增量对账与主循环抖动

#### 1. 纯目录枚举与 `stat` 对比（50,000 文件）

| 实现方式 | 遍历文件数 | 耗时（ms） | 吞吐（文件/s） | 结束 RSS（MiB） | 峰值 RSS（MiB） | 结论 |
| --- | --- | --- | --- | --- | --- | --- |
| 剪枝同步栈 `listSync(recursive: false)`（无 `statSync`） | `50,000` | `363` | `137,741` | `67.35` | `67.37` | 仅目录项枚举极快 |
| 剪枝同步栈 `listSync` + `statSync`（第 1 轮 / 第 2 轮） | `50,000` | `1,121` / `1,102` | `44,603` / `45,372` | `68.45` / `68.39` | `68.80` / `69.12` | `statSync` 占 67%（~740 ms，未复用 `WIN32_FIND_DATA`） |
| 朴素 `listSync(recursive: true)` + `statSync`（未剪枝） | `50,973` | `975` | `52,280` | `68.69` | `73.63` | 误入 `.git/`、`.blink/` 与嵌套库，**禁止使用** |
| 剪枝异步流 `list()` + 串行 `stat()`（并发 1） | `50,000` | `2,489` | `20,088` | `69.65` | `69.66` | 跨事件循环/线程池开销达同步的 `2.25×` |
| 剪枝异步流 `list()` + 并发 `stat()`（并发 32 / 64） | `50,000` | `1,009` / `1,055` | `49,554` / `47,393` | `71.00` / `71.09` | `72.77` / `72.91` | 超 32 并发收益递减 |
| **后台 `Isolate` 剪枝 `listSync` + `statSync`**（推荐） | `50,000` | **`1,157`** | **`43,215`** | **`70.75`** | **`71.73`** | 不阻塞 UI，天然先检 `vault.json`/`.blink-private` |
| 对照：`dart run`（JIT）剪枝 `listSync` + `statSync` | `50,000` | `1,217` | `41,085` | `283.65` | `321.16` | 编译器常驻高出 ~252 MiB |

#### 2. SHA-256 哈希吞吐与 SQLite `vault_files` 批量事务对比

| 哈希策略 | 文件数 / 体积 | 耗时（ms） | 吞吐（MB/s） | 峰值 RSS（MiB） | 评价 |
| --- | --- | --- | --- | --- | --- |
| 全部 Markdown 全量 SHA-256（`readAsBytesSync`） | `35,000` / `21.78 MiB` | `938` | `23.2`（open/close 主导） | `69.95` | 与 Stage 2 UTF-8/BFM 合并单次读盘 |
| 全部二进制流式（**`RandomAccessFile.readIntoSync` 复用 `256 KiB` 缓冲**） | `15,000` / `1,932.05 MiB` | **`10,150`** | **`190.3`** | **`69.33`** | **推荐**：比 `openRead()` 省 **`106 MiB` RSS** 且快 **14%**（同步改造现有 `BlobStore._sha256File`） |
| 全部二进制流式（`File.openRead()` 异步流） | `15,000` / `1,932.05 MiB` | `11,576` | `166.9` | **`175.13`** | 每块新建 `Uint8List` 推高 GC 与堆峰值 `2.5×` |
| 混合指纹（`<= 1 MiB` 全量；`> 1 MiB` 首/中/尾各 64 KiB + `byte_size`） | `15,000`（50 采样） | `7,601` | `254.2`（等效） | `69.34` | 大媒体首扫临时快速指纹，同步前由 Stage 3 补完整 `content_sha256` |
| 单文件 `100 MiB` 合成视频全量 vs 采样 | `1` / `100 MiB` | `509` vs `1.04` | `196.5`（单核上限） | `69.70` | 50 GB 视频全量纯 Dart 需 ~254 s，绝不可阻塞首屏 |

`vault_files` 50,000 行批量入库（`BEGIN IMMEDIATE` + `PreparedStatement`）：

| 批大小（行） | 事务次数 | 总耗时（ms） | 单事务 P50 / P95 / Max（ms） | Checkpoint 前 WAL（MiB） | Checkpoint 后 DB（MiB） | 峰值 RSS（MiB） |
| --- | --- | --- | --- | --- | --- | --- |
| **`500`**（推荐 Stage 1） | `100` | `440` | **`3.43` / `12.07` / `16.43`** | **`4.44`** | `24.40` | `99.07` |
| `1,000` | `50` | `413` | `6.43` / `17.50` / `21.56` | `4.65` | `24.40` | `98.11` |
| `2,000` | `25` | `378` | `12.18` / `25.51` / `26.47` | `5.23` | `24.40` | `99.13` |
| `5,000` | `10` | `391` | `42.28` / `53.95` / `53.95` | `5.71` | `24.40` | `98.62` |
| `50,000`（单事务） | `1` | `421` | **`421.32` / `421.32` / `421.32`** | `24.62` | `24.40` | `98.13` |

#### 3. 现行引擎两大重大瓶颈实测与修复收益

1. **瓶颈 #1：现行 `BfmEngine` 存在 `9.8×` 解析浪费（`#70` 必改）**
   - 审计 `packages/blink_core/lib/src/bfm/bfm_engine.dart`：`toPlainText()` 与 `_stripInlineToPlainText()` 在循环内**逐行新建 7 个 `RegExp(...)`**，且 `parse()` 与 `toPlainText()` 分两遍拆分全文。
   - 优化方案：正则全提为 `static final` + 合并单遍索引提取 + 对不含 `` ` ``/`[`/`#`/`@`/`http` 的普通行加快速短路。35,000 篇 Markdown（产出 `32,386` 常规、`2,614` 私密、`68,433` 标签、`35,000` 链接、`21,167` 待办，`.blink/db/blink.db = 55.57～57.93 MiB`，`.blink/index/fts.db = 58.71～59.53 MiB`）实测：

| 解析器与批大小 | 阶段 1 骨架（ms） | 阶段 2 总计（ms） | 读盘+UTF-8+SHA（ms） | BFM 解析+纯文本（ms） | CJK 预分词（ms） | 派生表写入（ms） | FTS5 写入（ms） | 峰值 RSS（MiB） |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 现行 `BfmEngine` 双遍（`batch=1000`） | `413` | **`10,525`** | `1,604` | **`6,168`**（占 58.6%） | `622` | `917` | `1,156` | `159.66` |
| 优化单遍+静态正则（`batch=500`） | `735` | `5,425` | `1,442` | `825` | `684` | `1,096` | `1,320` | `154.55` |
| **优化单遍+静态正则（`batch=1000`）** | `411` | **`4,143`** | `1,075` | **`630`（提速 9.8×）** | `545` | `803` | `1,035` | `159.57` |
| 优化单遍+静态正则（`batch=2000`） | `409` | **`3,955`** | `1,064` | **`622`（提速 9.9×）** | `545` | `660` | `1,010` | `166.31` |

   - 35,000 文档 CJK FTS5 双表检索（`fts_normal` + `fts_private` 各取 Top 50）全部 6 类查询（单字 `构`、4 字 `增量对账`、5 字 `个人知识库`、英文 `SQLite`、中英混合 `中文全文检索 WAL`、高频 `专题笔记`）实测 **`3.61～9.82 ms`**，全部 `< 10 ms`。
   - **三阶段渐进首扫 vs 一次性阻塞**：一次性阻塞需 `>= 15.8 s`（大媒体库数分钟）；推荐三阶段：**Stage 1** 建树可交互（50k 文件 **`1.55 s`**，首层 **`< 150 ms`**）→ **Stage 2** 按 `mtime` 倒序渐进 MD/派生/FTS5（35k 篇 **`4.14 s`**）→ **Stage 3** 低优先级流式媒体完整 SHA-256（大媒体先写快速指纹、同步出队前补齐）。

2. **瓶颈 #2：现行 `fts_search_service.dart` 存在 `O(K × N)` 全表扫描退化，加 `fts_doc_map` 提速 `86.6×`（`#70` 必改）**
   - 现行 `_removeDocInTx()` 对 `UNINDEXED` 的 `doc_id` 列执行 `DELETE FROM fts_normal|fts_private WHERE doc_id = ?`，每删 1 篇扫描 35,000 行（~24 ms/次），导致 1% 增量对账中仅 400 篇 FTS5 更新就占 **`9,529 ms`**（89%）。
   - 修复方案：在 `.blink/index/fts.db` 增加常规 B-Tree 映射表 `fts_doc_map(doc_id TEXT PRIMARY KEY, is_private INTEGER NOT NULL, fts_rowid INTEGER NOT NULL)`（同属可重建索引，35,000 文档初建仅 `53 ms`），改按 `WHERE rowid = ?` 删除并记 `lastInsertRowId`，400 篇更新降至 **`110.07 ms`（提速 `86.6×`）**。

| 增量对账场景 | 子步骤分解 | 实测耗时（ms） | 峰值 RSS（MiB） | 正确性核验 |
| --- | --- | --- | --- | --- |
| 启动载入 50,000 条 `vault_files` 元数据 | `SELECT file_id, rel_path, byte_size, mtime_us, content_sha256, kind` | **`67`** | `+73.85` 增量 | 全量载入 |
| **0% 变更增量对账** | Walk+Stat + `(byte_size, mtime_us)` 比对 | **`1,115`** | `86.41` | 0 哈希、0 写入 |
| **1% 变更（现行 `WHERE doc_id = ?`）** | Walk `1,090` + Diff `7` + Hash/BFM `86` + **DB/FTS `9,529`** | **`10,714`** | `174.90` | 500 改 + 50 移（`50/50` 保 `file_id`）+ 50 增 + 50 删触发 `>20` 暂存 |
| **1% 变更（修复 `fts_doc_map` 按 `rowid` 删）** | Walk `1,090` + Diff `7` + Hash/BFM `86` + **FTS `110.07`** + 主库 `~10` | **`~1,303`** | `74.42`（FTS 专项） | **FTS 提速 `86.6×`** |
| **批量外部删除（6,000 文件 ≈ 12%）** | 全扫 + 缺失差分 + 双阈值（`> 20` 且 `> 10%`） | **`979`** | — | 精确拦截 6,100 缺失，0 误删索引、0 墓碑 |

#### 4. 主 Isolate `16 ms` 心跳抖动与并发 `INV-04` 速记争用实测

主 Isolate 开启 `16 ms` 周期心跳模拟 60 fps UI 循环，同时在 `worker_wal*` 策略下每 `80 ms` 执行 `BEGIN IMMEDIATE` 写 `editor_drafts` 模拟 `INV-04`（`< 16 ms` 零等待速记）：

| 策略与写批大小 | IPC 消息数 | 总耗时（ms） | 主心跳 P50 / P95 / Max（ms） | `> 33.3 ms` / `> 50 ms` | 并发速记 P50 / P95 / Max（ms） | 峰值 RSS（MiB） |
| --- | --- | --- | --- | --- | --- | --- |
| `idle_baseline`（3 s 空载） | `0` | `3,005` | `15.55` / `16.18` / `31.21` | `0` / `0` | — | `14.96` |
| `per_file_ipc`（逐文件消息，无写库） | `50,001` | `1,145` | `15.63` / `16.24` / `30.91` | `0` / `0` | — | `70.30` |
| `batched_main_db`（主线程 `batch=1000` 写库） | `51` | `1,449` | `15.55` / `30.14` / **`80.09`** | `1` / **`1`** | — | `109.04` |
| `worker_wal` Stage 1 紧循环（`batch=500`，无让渡） | `6` | `1,895` | `15.41` / `46.41` / `77.27` | `6` / `4` | `0.10` / **`61.27`** / `61.99` | `81.02` |
| `worker_wal` Stage 1 紧循环（`batch=2000`，无让渡） | `4` | `1,589` | `15.45` / `30.68` / `46.80` | `3` / `0` | `0.09` / `31.30` / `31.30` | `79.71` |
| `worker_wal` Stage 1 紧循环（`batch=10000`，无让渡） | `3` | `1,616` | `15.43` / `30.48` / `93.72` | `2` / `2` | `0.10` / **`78.24`** / `78.24` | `82.50` |
| **`worker_wal_stage2` 真实 IO+解析+双库（`batch=200`）** | `40` | `5,764` | **`15.62` / `17.10` / `32.11`** | **`0` / `0`** | **`0.08` / `1.05` / `16.55`** | `113.62` |
| `worker_wal_stage2` 真实 IO+解析+双库（`batch=1000`） | `24` | `5,414` | `15.55` / `16.42` / `31.60` | `0` / `0` | `0.09` / `16.09` / `17.78` | `118.47` |

- **根因与根治方案**：Windows 默认系统时钟节拍为 `15.625 ms`；后台 Isolate 紧循环跨连接抢 WAL 锁并触发自动 checkpoint 时，主线程 `BEGIN IMMEDIATE` 撞锁会令 SQLite `sqliteDefaultBusyCallback` 的 `Sleep(1..25)` 被圆整为 `15.6～62 ms`。**根治**：① 绝不放主线程批量写库；② Stage 1 每 `500` 行让渡 `5 ms`，Stage 2 取 `batch = 200～300`；③ 在 `#69` 将 `blink.db` 写操作统一收敛至**单一后台 DB Writer Actor**（优先队列：用户速记/草稿最高优插队，扫描批次低优排空），主 UI 只做只读 WAL 查询与异步入队，IPC 按 `>= 100 ms` 节流发送聚合进度与脏目录集合。

### 3.3 实验二：Flutter `3.50.0` 目录树与媒体网格虚拟化及缩略图 LRU

#### 1. SQLite 视图查询基线（50,000 行）

- 根层展开：`0.07 ms`；月度目录（349 行）：`0.41 ms`；极端宽目录（1,510 行）：`1.63 ms`；全部 387 目录分组计数：`5.06 ms`；媒体模式全量 13,496 项查询：**`17.52 ms`**（超过 1 帧，**必须放后台 Isolate 或按月分页拉取**）。

#### 2. 50,364 行扁平化目录树虚拟化（`260×756` 侧栏，`28px` 行高，极端全展开最坏场景）

| 方案 | 首帧（ms） | 60 帧平滑滚动 均 / P95 / Max（ms） | 60 帧 `> 16.67 ms` | 跨 50,000 行跳转 均 / Max（ms） | 模型操作微基准 |
| --- | --- | --- | --- | --- | --- |
| `ListView.builder` **无 `itemExtent`**（反例） | `31.48` | `5.31` / `7.50` / `8.20` | `0` | 跳第 1,000 行 **`308.53 ms`**；跳第 3,000 行 **`783.11 ms`**（`O(N)`，跳 50k 卡死 `> 13 s`） | — |
| `ListView.builder` + `itemExtent: 28.0` | `43.23` | `7.32` / `10.53` / `14.20` | `0` | `28.84` / `31.23`（含默认 KeepAlive） | 重建 50,364 轻量节点 `8.69 ms`（RSS `+3.62 MiB`） |
| **`CustomScrollView` + `SliverFixedExtentList.builder(itemExtent: 28.0, addAutomaticKeepAlives: false)`**（推荐） | **`24.67`** | **`4.13` / `6.28` / `8.94`** | **`0`** | **`16.79` / `19.73`**（Debug JIT；Release AOT 预计 `< 6 ms`） | 懒插/删 1,510 行宽目录 **`0.072 / 0.080 ms`** |

#### 3. 15,000 项按月分组媒体网格虚拟化（`920×756` 主面板，84 个月，5 列 `160px`）

| 布局方案 | 视觉结构 | 首帧（ms） | 60 帧平滑滚动 均 / P95 / Max（ms） | 深跳转至第 84 月 均 / Max（ms） | 跳转 `> 16.67 ms` |
| --- | --- | --- | --- | --- | --- |
| 多 Sliver（84 × `SliverToBoxAdapter` + 84 × `SliverGrid` = 168 Sliver） | 每月独立 `SliverGrid.builder` | `84.22` | `6.39` / `8.61` / `8.89` | `23.20` / `39.50` | `3/4` |
| **单扁平 `SliverVariedExtentList.builder`**（推荐，Flutter 3.50.0 原生内置） | `3,118` 混合行（84 个 `40px` 月头 + 3,034 个 `172px` 五列行） | **`17.93`（快 4.7×）** | **`4.18` / `6.60` / `8.63`** | **`11.30` / `15.63`（降 60%）** | **`0/4`** |

#### 4. 缩略图解码与有界 `64 MiB` RGBA LRU 实测

基于真实 `1024×768` PNG（`681.0 KiB`）与预缓存 `320×240` PNG（`207.4 KiB`）经 `ui.instantiateImageCodec` 实测：

| 解码方式 | 解码耗时 均 / P95 / Max（ms） | 单张 RGBA 内存 | 关键发现 |
| --- | --- | --- | --- |
| 全分辨率原图解码（`1024×768`） | `4.84` / `12.37` / `12.37` | `3,072 KiB`（12MP 照片达 `48 MiB`） | 10 张 12MP 即超缓存上限 |
| 实时缩放解码（`targetWidth: 320`） | `5.53` / `6.81` / `8.43` | `300 KiB`（省 `10.2×～160×`） | 仍需解压完整原图再缩放，连续 260 张突发解码期间进程瞬时 RSS 抬升 **`+248.93 MiB`** |
| **磁盘预缓存缩略图解码（`.blink/cache/thumbs/`，`320×240`）** | **`1.12` / `1.39` / `1.69`** | **`300 KiB`** | **比实时缩放快 `4.9×`**，彻底消除原图解压瞬时内存尖峰 |
| 有界 `64 MiB` RGBA LRU（260 张顺序注入） | — | 稳态 `218` 张（`63.87 MiB`） | 精确驱逐并 `dispose()` 42 张，防长时间滑动 OOM |

### 3.4 桌面/移动内存预算与外推边界

- **推荐常态总内存预算（50,000 文件 + 15,000 媒体）**：**桌面端 `~180～260 MiB`**（AOT 壳 `60～90 MiB` + SQLite `blink.db` `cache_size=-32000` 与 `fts.db` `-16000` 共 `48～64 MiB` + 懒加载目录树 `< 2 MiB` + 缩略图内存 LRU `<= 64 MiB` / `<= 200 项` + 扫描期临时工作区 `15～25 MiB`）；**移动端 `< 140 MiB`**（收紧 `cache_size=-8000`、`ImageCache <= 32 MiB` / `<= 100 项`、磁盘缩略图 LRU `128 MiB`、解码并发信号量 `2`；桌面磁盘 LRU `512 MiB`、并发 `4`、视口 LIFO 优先并取消离屏任务）。
- **外推与演进边界**：HDD/USB/SMB 或强实时杀毒环境可能把 50k 扫盘放大 `5×～15×`，冷开机页缓存可能慢 `1.5×～2.5×`，依靠三阶段骨架首屏避免阻塞 UI；首版坚持纯 Dart `dart:io`，未来面向 `200,000+` 超大库再评估按平台引入 Windows `FindFirstFileExW` / POSIX `readdir` + `fstatat` 消除二次 `stat` 开销。

---

<a id="spk-fv-03"></a>
## 4. SPK-FV-03：视频/音频播放与 SVG/HEIC/AVIF 图像解码六维选型与许可证审计

查询日期：**2026-12-05（UTC+8）**，7 天依赖冷却基线：**`<= 2026-11-28`（UTC）**。通过 `pub.dev` API、GitHub API（及上游 `CMakeLists.txt`/`build.gradle*`/`podspec`/`hook/build.dart`/C++/Kotlin/Swift 源码）与 OSV 漏洞库实时核验。

### 4.1 推荐架构（方案 D1）与音频替换槽（方案 D2）

| 媒体领域 | 推荐选型与冷却锁版本（`<= 2026-11-28`） | 许可证（直接 / 传递 / 原生） | 五端覆盖与降级策略 | NSIS 增量与 CI 影响 |
| --- | --- | --- | --- | --- |
| **视频与音频播放（主选 D1）** | `video_player 2.14.1`（`video_player_android 2.13.0`、冷却锁 `video_player_avfoundation 2.12.5`）+ `video_player_win 3.3.2`，封装于 `apps/blink_client` 内部 `BlinkMediaController` 抽象层 | 全宽松：`BSD-3-Clause`（复用已批准 `html 0.15.7`；`video_player_win` 用 MIT WIL + 系统 Media Foundation）；0 `LGPL`/`GPL`/`MPL-2.0` | **Windows / Android / macOS / iOS** 四端内置流式音视频（`seekTo`、`@t[mm:ss]`、保调倍速）；**Linux** 与缺系统解码器容器诚实提示原因 + 系统默认程序打开（`INV-11`） | Windows 仅增 ~`130 KiB` DLL（NSIS `< 0.1 MiB`）；**Linux CI 零改动** |
| **音频播放（可替换预留槽 D2）** | 仅当 M5 实机原型暴露 `video_player` 纯音频短板（或 M8 需移动锁屏焦点）时，在 `BlinkMediaController` 音频分支切入 `just_audio 0.10.6` + `just_audio_windows 0.2.4`（**严禁引入 `just_audio_media_kit`**） | 全宽松：`Apache-2.0` / `MIT`；0 `LGPL`/`GPL`/`MPL-2.0` | 四端内置 + Linux 降级；**注意** `just_audio 0.10.6` 锁 Android `media3 1.4.1`，与 `video_player_android 2.13.0` 的 `media3 1.9.2` 共存须实测 Gradle 对齐，且拖入 38 传递包（含 `path_provider`） | Windows 无额外第三方 DLL；Linux CI 零改动 |
| **SVG 图像查看** | `flutter_svg 2.5.1`（冷却锁 `vector_graphics 1.3.1`、`vector_graphics_compiler 1.3.7`、`vector_graphics_codec 1.2.0`）+ `packages/blink_sanitizer` 新增 `standaloneSvg` 净化闸口 | 全宽松：`MIT` / `BSD-3-Clause`（复用已锁定 `xml 7.1.0`、`petitparser 7.1.0`） | **五端全离线一致渲染**；与 M6/M7 既定 Surface 1 `fwfh_svg 0.16.1`（`flutter_svg: ^2.0.0`）100% 复用 | 纯 Dart AOT 约 `0.1～0.2 MiB`；Linux CI 零改动 |
| **HEIC / AVIF 图像查看** | **零新增原生插件**：复用 Flutter `3.50.0` 引擎内置平台回退（Darwin `ImageIO`、Android `ImageDecoder`、Windows `WIC`）+ 系统默认程序兜底 | **零新增依赖**（规避 `libheif`/`libde265` `LGPL-3.0` 与 `flutter_avif` 膨胀） | iOS/macOS/Android 原生支持；Windows 装系统扩展时自动解码，缺失时清晰提示；Linux 诚实回退系统默认程序 | **0 字节增量**；Linux CI 零改动 |
| **系统默认程序打开** | 复用既有 `win32 6.4.0`（`ShellExecuteW`）与 Android `MainActivity.kt` `MethodChannel`（`Intent.ACTION_VIEW` + `FileProvider`），macOS/Linux 调 `open` / `xdg-open` | 全宽松 / 零新增插件 | 五端完整覆盖，对原件只读且失败显式反馈（`INV-01`/`INV-11`） | 0 增量 |

### 4.2 OSV 漏洞与全量传递依赖许可证红线审计

递归展开全部评估根包共 **201 个托管包 / 215 个包-版本对**，批量查询 OSV `Pub` 生态返回 **0 已知漏洞**（注：Pub OSV 不覆盖原生捆绑 C/C++/Rust 库如 `libmpv`/`FFmpeg`/`libmdk`/`libheif`/`SoLoud` 的历史 CVE）。审计精准命中以下 `DEC-007` 红线与伪装陷阱：

| 根候选包 | 隐藏传递 / 原生二进制红线 | 精确依赖链或源码证据 | 合规判定 |
| --- | --- | --- | --- |
| `media_kit_video 2.0.1` | 传递 **`dbus 0.8.1`（`MPL-2.0`）** | `media_kit_video 2.0.1` → `wakelock_plus` → `dbus 0.8.1`（`MPL-2.0`） | **违反 [DEC-007](../decisions.md#dec-007)** |
| `media_kit_libs_*` | 随包捆绑 **`libmpv` + `FFmpeg`（`LGPL-3.0`/`LGPL-2.1+`）**；Linux 链接系统 `libmpv2`（Ubuntu 24.04 为 **`GPL-2.0+`**） | Windows `CMakeLists.txt` 下载 `mpv-dev-x86_64-20241021-git-0f78584.7z` 入 `bundled_libraries`（`libmpv-2.dll`）；上游 `ffmpeg.cmake` 含 `--disable-gpl --enable-version3`（`LGPL-3.0`）；Android/iOS/macOS 均随包捆绑；Linux `pkg_check_modules(mpv)` | **违反 [DEC-007](../decisions.md#dec-007) 与 §1.1**（禁止随包分发 LGPL、Linux 触 GPL 且破 CI） |
| `fvp 0.40.0` | 核心 **`libmdk` 闭源商业/免费密钥授权**，并随包捆绑 **`FFmpeg`（`LGPL-2.1+`）** | `wang-bin/mdk-sdk` 无 OSI 开源许可（`license: None`），缺密钥末帧加二维码水印；`fvp/windows/CMakeLists.txt` 捆绑 `MDK_RUNTIME`/`MDK_FFMPEG`/`MDK_LIBASS` | **违反 [DEC-007](../decisions.md#dec-007)**（闭源 + 捆绑 LGPL） |
| `audioplayers 6.8.1` | `audioplayers_linux 4.3.0` 硬依赖 **GStreamer 1.0（`LGPL-2.1+`，部分插件 `GPL`）** | `packages/audioplayers_linux/linux/CMakeLists.txt` 强制 `pkg_check_modules(GSTREAMER REQUIRED ...)` | **未登记弱传染 + 直接破坏 Linux CI** |
| `flutter_soloud 5.4.0` | Linux `os_decoder_linux.cpp` 运行期 `dlopen` 系统 **`libavformat`/`libavcodec`（FFmpeg `LGPL`/`GPL`）** | 动态加载 `libavformat.so.58~63` 解 M4A/AAC；另有倍速变调与桌面整块解码 PCM 硬伤 | **规避拒绝** |
| `flutter_sound 9.30.0` | 直接许可证 **`MPL-2.0`** | pub.dev 标签 `license:mpl-2.0` | **违反 [DEC-007](../decisions.md#dec-007)** |
| `dart_vlc 0.4.0` | 已停止维护且为 **`LGPL-2.1`** | `isDiscontinued: true`，`license:lgpl-2.1` | **拒绝** |
| `heic_native 1.2.0` / `imcodec_native 0.2.9` | 挂 `MIT` 牌，实则随包捆绑或编入 **`libheif` + `libde265`（双 `LGPL-3.0`）** | `heic_native` CMake 捆绑 `third_party/` 双库；`imcodec-native/native/cmake/sources.cmake` 编译 `libheif 1.21.2` + `libde265 1.1.2` | **严重伪装陷阱，违反 [DEC-007](../decisions.md#dec-007)** |
| `video_player 2.14.1` / `fwfh_svg 0.16.1` | 传递 `html 0.15.7`（pub.dev 标 `unknown`） | 已锁仓内 `pubspec.lock` 且[来源与安全 §1.1](../dev-rules/sources-and-safety.md#license-boundary)已核验批准为 MIT/BSD-3-Clause 组合许可 | **合规放行** |

### 4.3 视频与音频候选六维对比及五端格式支持矩阵

| 组件与来源 | 评估版本与发布日期（UTC） | 维护状态与 OSV | 许可证（直接 / 传递 / 原生） | 五端 / `@t[mm:ss]` / 倍速 / 流式 | CI 与 NSIS 增量 | 结论 |
| --- | --- | --- | --- | --- | --- | --- |
| **官方 `video_player`**（[pub.dev](https://pub.dev/packages/video_player)、[GitHub](https://github.com/flutter/packages/tree/main/packages/video_player/video_player)，含 `_android`、`_avfoundation`、`_platform_interface`） | 主包 `2.14.1`（`2026-10-02`）；Android `2.13.0`（`2026-11-19`）；AVF 锁 **`2.12.5`**（`2026-11-25`，最新 `2.12.6` 于 `2026-12-03` 冷却中）；interface `6.9.0`（`2026-07-06`） | 官方高频维护（仓库 `2026-12-04` 活跃，月下载 444 万+）；0 OSV | 全 `BSD-3-Clause`（13 宽松传递包）；Android Media3 ExoPlayer `1.9.2`（`Apache-2.0`，`minSdk 24`）；Apple AVFoundation | Android/iOS/macOS 离线流式，源码核实均兼容纯音频、`seekTo` 精确、保调倍速 | Linux CI 零影响 | **推荐底座（D1）** |
| **`video_player_win`**（[pub.dev](https://pub.dev/packages/video_player_win)、[GitHub](https://github.com/jakky1/video_player_win)） | `3.3.2`（`2026-11-22`，满冷却） | 社区活跃（`2026-11-22` 更新，42 stars，月下载 24.1 万）；0 OSV | `BSD-3-Clause`；3 宽松传递包；系统 Media Foundation + MIT WIL | Windows 硬件加速；实查 `my_grabber_player.cpp` 检 `HasVideo()` 兼容纯音频、保调倍速 | 约 `130 KiB` DLL（NSIS `< 0.1 MiB`）；CMake 经 `nuget.exe` 下 SHA-256 校验 WIL（须实测 VS 2026 `/W4 /WX`）；Linux CI 零影响 | **推荐 Win 桥接（D1）** |
| `video_player_macos`（[pub.dev](https://pub.dev/packages/video_player_macos)） / `meta-flutter/video_player_linux`（[GitHub](https://github.com/meta-flutter/video_player_linux)） | `2.0.1`（`2023-03-23`）/ pub.dev 404（最后推送 `2024-03-11`） | 已由官方 `video_player_avfoundation` 取代 / 停滞（0 stars）；0 OSV（后者未入 pub） | BSD-3-Clause / 嵌入式 GStreamer 模板 | 不适用 | 无保障 | **放弃** |
| `media_kit` + `_video` + `_libs_*`（[pub.dev](https://pub.dev/packages/media_kit)、[GitHub](https://github.com/media-kit/media-kit)） | `media_kit 1.2.6`（`2025-12-13`）；`_video 2.0.1`（`2025-12-02`）；`_libs_windows_video 1.0.11`（`2025-03-24`，Win 预编译库 `2024-10-21`）；`_libs_linux 1.2.1`（`2025-03-24`）；`_libs_android_video 1.3.8`（`2025-10-05`）；`_libs_{ios,macos}_video 1.1.4`（`2023-09-27`） | 仓库零星推送（`2026-11-23`），pub 主包近 1 年未发版；0 Pub OSV | **三重红线**：`dbus` `MPL-2.0` + 捆绑 `LGPL-3.0` + Linux `GPL` `libmpv2` | 五端全格式最强 | **破 Linux CI**；NSIS **`+15～25 MiB`**；Android 4 ABI `+23.6 MiB` | **拒绝（`DEC-007` 红线）** |
| `fvp` + `libmdk`（[pub.dev](https://pub.dev/packages/fvp)、[GitHub](https://github.com/wang-bin/fvp)、[mdk-sdk](https://github.com/wang-bin/mdk-sdk)） | `fvp 0.40.0`（`2026-11-06`）；`mdk-sdk v0.40.1`（`2026-11-06`） | 单作者活跃（369 stars，月下载 3.9 万）；0 Pub OSV | **双重红线**：`libmdk` 闭源商业密钥 + 捆绑 `LGPL` FFmpeg | 五端全格式 | 单架构 `+10 MiB`，默认 SourceForge 无强制 SHA-256 | **拒绝（闭源 + LGPL）** |
| `just_audio` + `just_audio_windows`（[pub.dev](https://pub.dev/packages/just_audio)、[GitHub](https://github.com/ryanheise/just_audio)、[just_audio_windows](https://github.com/bdlukaa/just_audio_windows)） | `just_audio 0.10.6`（`2026-06-29`）；`just_audio_windows 0.2.4`（`2026-11-25`，已修 VS 2026 C++20）；`audio_session 0.2.4`（`2026-06-29`） | 活跃（月下载 173 万）；0 OSV | 全宽松 `Apache-2.0`/`MIT`（Win 0 NuGet / 0 第三方 DLL，WinRT `MediaPlayer`） | 四端专用音频流式 + 焦点；无 Linux | Linux CI 零影响；拖入 38 包（含 `path_provider`）且 Android `media3 1.4.1` vs `1.9.2` 需对齐 | **保留为 D2 音频备选槽** |
| `audioplayers`（[pub.dev](https://pub.dev/packages/audioplayers)、[GitHub](https://github.com/bluefireteam/audioplayers)） | `6.8.1`（`2026-06-27`） | 活跃（2,146 stars，月下载 195 万）；0 OSV | Dart `MIT`；Linux 强链 GStreamer `LGPL`/`GPL` | Android 用旧 `MediaPlayer` 弱于 Media3 | **破 Linux CI**；拖入 44 包 | **拒绝** |
| `flutter_soloud`（[pub.dev](https://pub.dev/packages/flutter_soloud)、[GitHub](https://github.com/alnitak/flutter_soloud)） | 冷却锁 `5.4.0`（`2026-11-26`；最新 `5.5.0` 于 `2026-12-03` 冷却中） | 高度活跃（427 stars，月下载 21.8 万）；0 OSV | `MIT`/`zlib`/`BSD`；Linux `dlopen` FFmpeg | **两大硬伤**：① 倍速会变调；② Win/Linux M4A 整块解 PCM 进 RAM（1h ≈ `1.38 GB`，违背 §11 流式约束） | 预编译 Native Assets + 38 包，拉长 CI | **不推荐** |

**方案 D1 五端格式支持矩阵（静态核实，待 `#74`/`#76` 实机冒烟）**：

| 媒体与编码 | Windows（Media Foundation） | Android（Media3 ExoPlayer `1.9.2`） | macOS / iOS（AVFoundation） | Linux |
| --- | --- | --- | --- | --- |
| 视频 `.mp4`/`.m4v`（H.264+AAC）、`.mov`（常规） | 开箱原生硬件加速 | 开箱原生 | 开箱原生 | 系统默认程序（`xdg-open`） |
| 视频 HEVC / H.265 | 需已装系统 HEVC 扩展，缺失降级 | 现代设备硬件支持 | 开箱原生 | 系统默认程序 |
| 视频 `.webm`（VP8/VP9/AV1） | 需 Web Media / AV1 扩展，缺失降级 | 开箱原生 | 不原生支持 → 提示 + 系统默认程序 | 系统默认程序 |
| 视频 `.mkv`（Matroska） | 常见 H.264/AAC 部分支持，非常规轨降级 | 开箱原生（常见轨） | 不原生支持 → 提示 + 系统默认程序 | 系统默认程序 |
| 音频 `.mp3` / `.m4a` / `.aac` / `.wav` / `.flac` | 开箱原生（Win10/11 内置 FLAC） | 开箱原生 | 开箱原生（macOS 10.13+/iOS 11+） | 系统默认程序 |
| 音频 `.ogg` / `.opus` | 需 Web Media Extensions（Win11 多预装），缺失降级 | 开箱原生 | 容器受限 → 提示 + 系统默认程序 | 系统默认程序 |

### 4.4 Flutter `3.50.0` 平台图像解码矩阵、`standaloneSvg` 防 DoS 与 HEIC/AVIF

1. **Flutter `3.50.0` 引擎内置图像解码五端实况（直查 `image_generator_registry.cc` / `FlutterImageDecoder.java`）**：
   - 五端无条件内置 APNG + 7 个 Skia 编解码器：`PNG`、`JPEG`/`JPG`、`WebP`、`GIF`、`BMP`、`WBMP`、`ICO`（引擎不内置 SVG/HEIC/AVIF 软解器）。
   - 五端平台回退（零新增插件）：

| 平台 | Flutter `3.50.0` 引擎回退机制 | HEIC / HEIF 原生支持 | AVIF 原生支持 |
| --- | --- | --- | --- |
| **iOS / macOS** | `SkImageGeneratorCG::MakeFromEncodedCG`（Apple `ImageIO`） | 原生支持（iOS 11+ / macOS 10.13+） | 原生支持（iOS 16+ / macOS 13+） |
| **Android** | `FlutterJNI.decodeImage` → `FlutterImageDecoder`（`API >= 28`，含 HEIF 旋转修正） | 原生支持（Android 9 / API 28+） | 原生支持（Android 12 / API 31+；14+ 完整） |
| **Windows** | `SkImageGeneratorWIC::MakeFromEncodedWIC`（Windows Imaging Component） | 条件原生（已装 *HEIF/HEVC* 系统扩展时解码，缺扩展抛异常降级） | 条件原生（已装 *AV1* 扩展时解码，Win11 22H2+ 多预装） |
| **Linux** | **无平台回退**（未注册 GdkPixbuf） | 不支持 → 显式原因 + 系统默认程序 | 不支持 → 显式原因 + 系统默认程序 |

2. **SVG 选型与 `packages/blink_sanitizer` `standaloneSvg` 防 DoS 契约**：
   - **选型与官方来源**：采用 **`flutter_svg 2.5.1`**（`2026-11-25` UTC，[pub.dev](https://pub.dev/packages/flutter_svg)、[GitHub](https://github.com/flutter/packages/tree/main/third_party/packages/flutter_svg)，MIT，21 宽松传递包，0 OSV，与 M6/M7 `fwfh_svg 0.16.1` 直接复用）及底层 [vector_graphics](https://github.com/flutter/packages/tree/main/packages/vector_graphics)（冷却锁 `vector_graphics 1.3.1` [`2026-11-11`，`1.3.2` 于 `2026-12-01` 冷却中]、`vector_graphics_compiler 1.3.7` [`2026-11-23`，`1.3.8` 于 `2026-11-30` 冷却中]、`vector_graphics_codec 1.2.0` [`2026-11-10`]，均 `BSD-3-Clause`、0 OSV）；不选 `jovial_svg 1.1.31`（`2026-09-29` UTC，[pub.dev](https://pub.dev/packages/jovial_svg)，BSD-3-Clause，0 OSV），避免与 `fwfh_svg` 形成双 SVG 引擎冗余。
   - **禁止复用现有 AI 档位**：现有 `surface1Native`/`surface2Sandbox` 会硬性剔除所有字面颜色值（强制 `var(--blink-*)`），会导致用户本地彩色 SVG 变黑/透明。
   - **新增 `SanitizeProfile.standaloneSvg`**（纯 Dart 内存只读净化，绝不改盘，`INV-01`；渲染走 `SvgPicture.string(sanitizedSvg)`，严禁 `SvgPicture.network`）：
     - **保留**：静态色值（`#hex`/`rgb`/`rgba`/`hsl`/`hsla`/命名色）、渐变/裁剪/蒙版、`<symbol>`、局部 `<use href="#id">` 及安全位图内嵌 `data:image/{png,jpeg,webp,gif,bmp};base64,...`。
     - **剥离**：`<script>`、`<foreignObject>`、`<iframe>`/`<object>`/`<embed>`、`<a>` 外链、SMIL（`<animate*>`/`<set>`）、全部 `on*` 事件、任何非 `#id` 且非允许位图 `data:` 的 `href`/`xlink:href`（含 `http://`/`https://`/`file://`/`javascript:`/`data:image/svg+xml`/`data:text/html`）、内联样式中的 `@import` 与非本地 `url(...)`（复用既有 CSS L3 转义解码）。
     - **防 DoS 硬门控（预处理 + 后台 Isolate，超时 `3 s`）**：原始文件 `<= 5 MiB`；拒绝含 `<!DOCTYPE` / `<!ENTITY` 输入；元素总数 `<= 20,000`、DOM 深度 `<= 64`、内嵌 Base64 解码总字节 `<= 4 MiB`；`<use href="#id">` 环路检测 + 嵌套深度 `<= 8` + 展开实例 `<= 500`（防 SVG Billion Laughs）；钳制 `viewBox`/`width`/`height <= 16,384 × 16,384`；超限或复杂高级特性失败时底栏提供“用系统默认程序打开”（`INV-11`）。

3. **HEIC / AVIF 候选查证摘要（官方来源与 UTC 发布日期）**：
   - **拒绝 `LGPL-3.0` 伪装包**：`heic_native 1.2.0`（`2026-11-13`，[pub.dev](https://pub.dev/packages/heic_native)，0 Pub OSV）与 `imcodec_native 0.2.9`（`2026-11-15`，[pub.dev](https://pub.dev/packages/imcodec_native)，0 Pub OSV）均挂 `MIT` 实则随包捆绑/编译 `libheif` + `libde265`（双 `LGPL-3.0`）。
   - **不适用 / 无增量价值**：纯 Dart `image 4.13.1`（`2026-11-14`，[pub.dev](https://pub.dev/packages/image)，MIT，0 OSV）不支持 HEIC/AVIF；跳过平台转码封装 `heif_converter 1.0.7`（`2026-07-18`，[pub.dev](https://pub.dev/packages/heif_converter)）、`heic_to_png_jpg 0.1.2`（`2026-05-31`，[pub.dev](https://pub.dev/packages/heic_to_png_jpg)）、`flutter_heic_to_jpg 1.0.0`（`2025-07-15`）、`flutter_image_compress 2.5.1`（`2026-07-25`）、`platform_image_converter 2.4.0`（`2026-11-12`）（均 MIT、0 OSV，但 Flutter `3.50.0` 引擎已原生接通系统解码且转码包无法弥补缺系统扩展的 Win/Linux）。
   - **AVIF 拒绝与观察清单**：拒绝 `flutter_avif 3.1.0`（`2025-09-20`，[pub.dev](https://pub.dev/packages/flutter_avif)、[GitHub](https://github.com/yekeskin/flutter_avif)，0 Pub OSV；停更 14 月+、Win/Linux/Android/macOS/iOS 膨胀 `5.1～29.6 MiB`、拖入 58 包含 `sqflite` 污染架构）与 `flutter_libavif 0.1.1`（`2026-08-29`，[pub.dev](https://pub.dev/packages/flutter_libavif)、[GitHub](https://github.com/dartgfx/libavif)，0 OSV；要求全构建机装 Rust+CMake+Meson+Ninja+NASM）；宽松架构的 `avif_native 0.2.0`（`2026-10-29`，[pub.dev](https://pub.dev/packages/avif_native)、[GitHub](https://github.com/Zhangw1998/avif_native)，MIT + `libavif`/`dav1d` BSD-2-Clause，0 OSV，Win x64 `decode-dav1d` 压缩 `0.83 MiB`，但仅 1 star 尚处早期）记入 `LOOP` 观察清单。

### 4.5 CI、Windows NSIS 安装包体积与 M5 落地核验

按[NSIS 安装器选型记录](2026-11-24-nsis-installer.md#checks)的基线（解压 ~`28 MiB`，solid zlib 安装包 ~`11.5 MiB`）与 `.github/workflows/ci.yml`（`ubuntu-24.04`，仅 `pkg-config libgtk-3-dev libx11-dev libxi-dev`）：方案 D1 **Linux CI 零改动**、**Windows NSIS 净增量 `< 0.5 MiB`**（`video_player_win` `< 0.1 MiB` + `flutter_svg` `0.1～0.2 MiB`）、Android 满足 `minSdk >= 24` 与 JDK 17。M5 `#73`/`#74` 落地时须完成冷却锁核验（`scripts/deps.py --audit`）、VS 2026 `/W4 /WX` 与 `windows-2025` Release 编译、四端合成音视频冒烟（`BLINK_QUIET=1` 静音桩）、`standaloneSvg` 对抗单测及第三方 `LICENSE` 打包收录。

---

<a id="spk-fv-04"></a>
## 5. SPK-FV-04：跨平台文件名、长路径、Unicode NFC 与同步映射

本机实测环境（脱敏）：Windows 11 Build 26300（x64、NTFS、注册表 `LongPathsEnabled = 0` 默认关闭）、Dart `3.14.0`、Python SQLite `3.53.1`，隔离临时目录运行并完整清理；依赖查证日期 `2026-12-05`（UTC+8），冷却基线 `<= 2026-11-28`（UTC）。

### 5.1 Windows 32 项保留名、高危非法字符与长路径断崖实测

#### 1. 保留设备名“静默造毒文件”实测与 32 项精确集合

| 测试样例 | Win32 `GetFullPathNameW` 裸名 | Win32 完整路径 | Dart `3.14.0` 写入 | `cmd.exe` `type`/`del` | PowerShell 读/删 | 实测风险 |
| --- | --- | --- | --- | --- | --- | --- |
| `NUL` / `Nul` / `NUL.` | `\\.\NUL` | `\\.\NUL` | 报错 `osCode=161` | 拒绝 | 拒绝 | 硬失败（Python 静默吞进空设备） |
| `CON` / `PRN` / `AUX` / `COM1`～`9` / `LPT1`～`9` | `\\.\<名>` | `<DIR>\<名>` | **落盘为真实文件** | **失败（退出码 1，删不掉）** | 失败（同 `CON.md`） | Win10 失败；Win11 造出外部不可删毒文件 |
| **`COM¹`～`COM³` / `LPT¹`～`LPT³`** | **`\\.\COM¹`（设备！）** | `<DIR>\COM¹` | 落盘为真实文件 | **失败（删不掉）** | **失败（删不掉）** | Win11 仍把 ISO-8859-1 上标 `¹²³` 当设备名 |
| `CON.md` / `nul.txt` / `COM¹.md` / `NUL .md` | `<CWD>\<名>` | `<DIR>\<名>` | 落盘为真实文件 | **全部失败（11/11 删不掉）** | `CON.md`/`COM¹.md` 连 `-LiteralPath -Force` 都删不掉 | 绝不可依赖 `dart:io` 抛错兜底 |
| **`CONIN$` / `CONOUT$`** | **`\\.\CONIN$`（设备！）** | `<DIR>\CONIN$` | 落盘为真实文件 | 需拦截 | 需拦截 | 纳入保留集合 |
| `CON1` / `COM10` / `NULL` / `_CON` / `my.CON` / `.CON` / `.blink-private` | 普通文件 | 普通文件 | 正常落盘 | 正常 | 正常 | **合法文件名，禁止误杀** |

- **32 项保留名精确判定（文件与目录全部路径段均适用）**：取段内首个 `.` 之前子串 `head` → 剥离 `head` 末尾全部 ASCII 空格与 `.` 得 `stem` → ASCII 大写（保留 `¹²³`）后核对集合（由传统 22 项 + 6 项上标 `COM¹..³`/`LPT¹..³` + `CONIN$`/`CONOUT$` 2 项 + 防御性 `COM0`/`LPT0` 2 项构成，合计 **32 项**）：`CON`、`PRN`、`AUX`、`NUL`、`CONIN$`、`CONOUT$`、`COM0`～`COM9`、`COM¹`、`COM²`、`COM³`、`LPT0`～`LPT9`、`LPT¹`、`LPT²`、`LPT³`。

#### 2. 非法字符、NTFS ADS、`U+0000` 与尾点/空格实测

| 字符类别 | 实测样例 | Dart `3.14.0` Windows 实测行为 | 真实落盘结果 | BLINK 策略 |
| --- | --- | --- | --- | --- |
| 保留符号 `< > " \| ? *` 与 C0 `U+0001..U+001F` | `a<b.md`、`a\tb.md` | 抛 `FileSystemException (osCode=123)` | 未创建 | Windows 同步触发映射，生成/改名一律剔除 |
| **冒号 `:`** | **`note:2026.md`** | **静默成功（零异常！）** | **落盘 0 字节 `note` + 不可见 NTFS ADS `:2026.md`** | **最高危静默丢数据**：触碰 `dart:io` 前绝对拦截 |
| **空字节 `U+0000`** | **`a\u0000b.md`** | **静默成功（零异常！）** | **于 `\u0000` 截断并写入/覆写同目录文件 `a`** | **全平台硬禁止**，同步载荷直接拒收/净化 |
| 尾点与尾空格 | `foo.`、`foo `、`foo. . ` | **静默成功并剥离尾点/尾空格** | `foo.` 落盘为 `foo`（**静默覆写已有 `foo`**） | Windows 非法，触发映射或生成剥离 |
| DEL `U+007F`、C1 `U+0080..009F`、Bidi `U+202E` | `a\u202eb.md` | 允许落盘 | 可欺骗扩展名显示 | BLINK 生成/改名剔除；外部已有允许索引并可提示 |
| `""`、`.`、`..`、`/`、`\` | `...` 等 | 越权或 `osCode=3` | — | 单段内全平台硬禁止 |

#### 3. 长路径、`Directory.list` 258 断崖、SQLite 252 断崖与三档预算

| 探测维度 | 精确断崖 / 上限 | 原始路径（无 `\\?\`） | 扩展前缀（`\\?\`） | 工程动作 |
| --- | --- | --- | --- | --- |
| 单段长度（NTFS vs POSIX） | NTFS `255 UTF-16` / POSIX `255 UTF-8 字节`（仅 85 汉字！） | 255 OK / 256 `ERR(123)` | 同左（仍限 255） | 生成/跨端安全段预算同时满足 **`<= 180` UTF-8 字节且 `<= 180` UTF-16 码元** |
| Dart `File` 读写/`stat`/`rename`/`delete`/`watch` | `fullLen = 235..420` | 全部 OK（VM 自动补前缀） | 全部 OK | 超过 260 外部 `cmd.exe` 输出 `MISSING`（默认程序不可用） |
| **Dart `Directory.listSync` 与 `recursive: true`** | **`dirLen <= 257` vs `>= 258`** | **`dirLen = 258..377` 抛 `PathNotFoundException (errno=3)`**（`258 + "\*" + NUL = 261 > 260`） | **`dirLen = 258..301` 及 `360` 递归全部 OK** | **`#69` Windows 扫描器必用 `toWindowsExtendedPath`（先规范化 `/` 与 `..`）枚举** |
| **SQLite WAL（`LongPathsEnabled=0`）** | **`dbLen <= 250` vs `>= 252`** | **`dbLen >= 252` 报 `unable to open database file`**（预留 `-journal` +8） | **`dbLen = 252..280` 全部 OK** | 深路径 SQLite 打开统一走 `\\?\` |
| `package:path 1.9.1` 混用 `\\?\` | `p.windows.relative(r'\\?\<V>\a', from: r'<V>')` | **混用时返回原绝对路径（剥离失败）** | 须统一先 `stripWindowsExtendedPath` | 路径工具层统一封装前缀转换与剥离 |
| `atomic_io.dart` `siblingTempFile` 膨胀 | 临时名 `+33` 字符 | 单段 `baseLen > 222` 撞穿 255 上限 | — | 当 `base` 超 180 UTF-8 字节或 180 UTF-16 时改用短名 `.<sha256(base)[0:12]>.<8位nonce>.blink-tmp`（32 字节；或保留微秒戳+4位随机共 45 字节，均远低于 255 单段上限且匹配 `.*.blink-tmp`） |
| `runner.exe.manifest` `longPathAware` | 当前缺失 | 仅声明 `PerMonitorV2` | 须与系统注册表 `LongPathsEnabled=1` 同时生效 | 补加 `<longPathAware>true</longPathAware>` 作纵深加固，但不替代 240 预警与 `\\?\` |

- **三档路径预算动作**：① 选择 `<BLINK_VAULT_DIR>` 时 Windows 根长 **`> 160`** UTF-16 码元发出非阻塞提醒（预留 `.blink\db\backups\` 临时名 `+82` 字符与 `.blink\trash\<ts>\` `+29` 字符）；② 新建/改名/移动完整路径 **`> 240`** 字符按设计 §2 温和提示缩短；③ 跨端同步入 Windows 完整路径 **`> 255`** 时自动触发本地段压缩映射至 `<= 240` 字符以内。

### 5.2 Unicode NFC 六维查证、`460` 兼容汉字与 `os_rel_path` 保护

| 候选方案与来源 | 评估版本（UTC） | 维护状态与 OSV | 许可证（直接 / 传递） | 五端 / CLI / 离线适配 | 结论 |
| --- | --- | --- | --- | --- | --- |
| **`unorm_dart`**（[pub.dev](https://pub.dev/packages/unorm_dart)、[GitHub](https://github.com/yshrsmz/unorm-dart)） | **`0.3.4`**（`2026-11-27T02:35Z`，满冷却） | 活跃（`0.3.3` 升 **Unicode 18.0.0** 并压缩常量表省 952 KB AOT，`0.3.4` 修韩文 `U+D7A4` 边界；跑官方 `NormalizationTest.txt`；30 天下载 63.7 万）；**0 OSV 漏洞** | **`MIT` / 0 传递依赖** | 五端 + CLI 全纯 Dart 离线一致；~230 KB 源码（首次调用解包） | **推荐采用**（外包 ~15 行 ASCII/CJK 零分配快速路径） |
| `unicode`（[pub.dev](https://pub.dev/packages/unicode)、[GitHub](https://github.com/mezoni/unicode)） | `1.1.9`（`2026-01-21`） | 低频（1 star）；0 OSV | BSD-3-Clause / `archive`、`posix` | **经源码核实不含 NFC/NFD 归一化**（无 CCC 排序与规范组合） | **拒绝**（能力缺失） |
| `string_normalizer`（[pub.dev](https://pub.dev/packages/string_normalizer)） / `normalizer` | `0.4.0`（`2025-10-20`）/ `0.0.3+4`（`2025-10-03`） | 正常；0 OSV | MIT | 语义为去变音符（`é -> e`），非 NFC | **拒绝** |
| `intl4x`（[pub.dev](https://pub.dev/packages/intl4x)） + `icu4x`（[pub.dev](https://pub.dev/packages/icu4x)） / `icu_kit`（[pub.dev](https://pub.dev/packages/icu_kit)） | `1.0.1`（`2026-09-23`）/ `2.4.0`（`2026-10-22`）/ `0.2.0`（`2026-07-17`） | 活跃；0 OSV | BSD-3-Clause / `Unicode-3.0` | `intl4x` 未暴露 Normalizer API；`icu4x` 拖入 Rust Native Assets | **拒绝**（成本过高） |
| OS 原生 / FFI 归一化 | 随 OS 漂移 | 取决于宿主 | 系统 API / Linux `libicu` | **跨端 Unicode 版本不一致**导致 `canonical_key` 漂移 | **拒绝** |

- **ASCII/CJK 零分配快速路径数学证明**：穷举验证全部 `1,114,112` 个 Unicode 码点证实，凡每 UTF-16 码元均位于 `[0x0000..0x007F] ∪ [0x3400..0x4DBF] ∪ [0x4E00..0x9FFF]` 的字符串，无任何分解/非零 CCC 且任意两字符无规范组合对（0 反例），可 O(n) 零分配直接返回且不触发 `unormdata` 解包（绕开上游 issue #3）。
- **字符集往返风险与 `os_rel_path` 刚性约束**：
  - **兼容汉字不可逆坍缩**：`U+F900..U+FAFF` 中有 **`460 / 512`** 个兼容汉字（如 `福 U+FA1B -> 福 U+798F`、`神 -> 神`）及单码点符号（`Å`/`Ω`/`K`）经 NFC 不可逆转换（仅 12 个特例如 `﨎`/`﨑` 不变）。严禁使用 NFKC（会误改康熙部首、全角与上标）。若在 NTFS/ext4 上直接用 NFC 路径打开含兼容汉字或外部 NFD 的磁盘文件会报 `ENOENT`——因此**索引与同步统一 NFC `rel_path`，磁盘读写必须独立持久化真实码点 `os_rel_path`**，不静默改写未冲突外部文件（`INV-01`）。
  - 日文浊音（`が` vs `か+゙`）、韩文音节（`한` vs Jamo）、拉丁多附加符经 NFC 无损统一；Emoji ZWJ（`👨‍👩‍👧‍👦`、`🇨🇳`、`1️⃣`）截断必须使用已锁定的 `package:characters 1.4.1` 按 grapheme cluster 切分。
  - **仅正规化差异重名冲突**：NTFS/ext4 同目录同时存在 `é.md` 与 `e\u0301.md`（或 `福.md` 与 `福.md`）时绝不删盘，优先原生 NFC（`os_rel_path == toNfc(os_rel_path)`）胜出，次序按 `file_id`（UUIDv7）升序再按 `os_rel_path` UTF-8 序；落败方保留磁盘原件并标记 `path_conflict_kind = 'normalization_collision'` 提示用户重命名。

### 5.3 五类文件系统探测、`CaseFolding C+F` `canonical_key` 与冲突副本确定性

- **运行期卷探测（`FsCapabilities.probe`）**：严禁按 OS 类型硬编码文件系统行为（Windows 可开目录级大小写敏感、macOS 有区分大小写 APFS、Linux 可挂 SMB/NTFS）。打开库时于 `.blink/.fs-probe/` 执行 `< 2 ms` 双微型探针（`CaseProbe.tmp` vs `caseprobe.tmp` 得 `isCaseInsensitive`；NFD `e\u0301_probe.tmp` vs NFC `\u00E9_probe.tmp` 得 `isNormalizationInsensitive`；本机 NTFS 实测 `true` / `false`）。
- **确定性 `canonical_key` 不可用 Dart `toLowerCase()`**：
  - 实测 Dart `3.14.0` 中 `'\u0130'.toLowerCase()`（土耳其语带点大写 `İ`）返回 ASCII `i`（`U+0069`，丢失上点），既不符 NTFS（`İ != i`）也不符 APFS（`İ == i\u0307 != i`），且漏折叠希腊词尾 `ς`（`U+03C2` → `σ`）等 21 个单字符项。
  - **确定性公式**：`canonicalKey(relPath) = toNfc(unicodeCaseFoldFull(toNfc(relPath)))`（严格按 Unicode `CaseFolding.txt` 状态 `C+F`、排除土耳其专规 `T`，全区域无关；在 `toLowerCase()` 之上仅需约 **124 项**静态映射 + 1 条切罗基区间规则 `0x13A0..0x13F5` / `0x13F8..0x13FD` / `0xAB70..0xABBF`，零外部依赖并配纯 ASCII 零分配快速路径）。
  - **同文件仅改大小写重命名**：实测 Windows NTFS 上 `Note.md` → `note.md` 与 `SubDir` → `subdir` 均原生成功；判重必须按 `WHERE canonical_key = ? AND file_id != ? AND deleted_at IS NULL` 排除自身 `file_id`。
- **Linux `Note.md` 与 `note.md` 共存同步至 Windows/macOS**：绝不反向改名 Linux 原文件（`INV-01`）；大小写不敏感接收端**文件级**按 `file_id`（UUIDv7）升序选主（先创建者留原位，与同步到达顺序无关，乱序收敛 100% 一致）、**目录级**按原始目录段 UTF-8 字节序升序选主（如 `Notes` < `notes`，零依赖增删历史、避免整夹搬迁抖动），落败方走本地安全映射并提示。
- **扩展名拆分、` (2)` 幂等与冲突副本截断**：
  - `splitStemAndExt` 保护隐藏点文件（`.gitignore` → `.gitignore (2)`）、7 项复合归档扩展名（`.tar.{gz,bz2,xz,zst,lz,lz4,br}`）及仅匹配 `^(?=.*[A-Za-z])[A-Za-z0-9]{1,16}$` 的常规单段后缀（保护 `release.v2.0`、`2026.12 会议`）。
  - ` (2)` 仅在 `baseStem` 非空、无前导零且 `2 <= n < 1,000,000` 时递增（防大数溢出，保护 `foo (0).md`/`foo (1).md`/`foo (02).md`），连续 `10,000` 次撞槽熔断为短哈希后缀。
  - 冲突副本 `<名> (冲突副本 <设备名> <YYYY-MM-DD HHmm>).<扩展名>`：时间戳优先取落败操作带偏移本地壁钟（缺省统一 UTC，禁按接收端本地时区）；设备名净化并按 `characters` 截断至 `<= 32` UTF-8 字节且 `<= 24` grapheme；单段总预算 **`<= 200` UTF-8 字节且 `<= 180` UTF-16 码元**，超限时对 `stem` 按 grapheme 截断并附 `~<sha256(stem)[0:4]>` 防撞。

### 5.4 三路径零乒乓同步映射契约、核心算法与 `PT-01`～`PT-16` 边界用例

1. **`.blink/db` `vault_files` 持久化三路径列**：

```sql
rel_path            TEXT NOT NULL,  -- 规范逻辑路径：UTF-8 NFC、'/' 分隔、全设备共识（写入同步流）
canonical_key       TEXT NOT NULL,  -- toNfc(unicodeCaseFoldFull(rel_path))，跨端统一判重键
local_rel_path      TEXT NOT NULL,  -- 本机落盘安全相对路径（NFC、'/' 分隔）；正常情况下 == rel_path
local_canonical_key TEXT NOT NULL,  -- 本机落盘路径的 canonical_key（大小写不敏感 FS 上对活动行建 UNIQUE）
os_rel_path         TEXT NOT NULL,  -- 本机磁盘真实码点相对路径（保留外部 NFD / 兼容汉字，活动行 UNIQUE）
remap_reason        TEXT NULL       -- NULL | 'win_reserved' | 'invalid_chars' | 'trailing_dot_space'
                                    --      | 'case_collision' | 'norm_collision' | 'segment_too_long'
                                    --      | 'path_too_long' | 'parent_remapped'
```

2. **逐段确定性安全映射算法**：逐段检测本机合法性；仅非法段替换非法字符为 `_`、剥尾点/尾空格、保留名段首加 `_`（空回退 `_unnamed`），并在扩展名前（目录在段尾）附 ` [<sha256(orig_seg)[0:6]>]`（如 `Q&A: 2026?.md` → `Q&A_ 2026_ [8a3f1c].md`、`CON.md` → `_CON [9f4a21].md`、目录 `2026: Q4/` → `2026_ Q4 [3a7f9c]/`）；大小写/正规化落败方同法附 ` [<sha6>]`；Windows 全路径 `> 255` 时从最长非根段起按 grapheme 截断附 `~<sha6>` 压至 `<= 240`；最终本机撞槽套 ` (2)` 兜底。
3. **三条零乒乓不变量（以 A 端 Linux `Notes/CON.md` ↔ B 端 Windows `Notes/_CON [9f4a21].md` 为例）**：
   - **`M-INV-1`（线协议纯粹性）**：同步流 `SyncOpEnvelope` 只传输规范 NFC `rel_path`，`local_rel_path` 与 `os_rel_path` 严禁进入同步流；首次映射落盘绝不回发 `file.move`。
   - **`M-INV-2`（编辑不触发改名）**：B 端（BLINK 或外部编辑器经临时文件替换）修改 `Notes\_CON [9f4a21].md` 后仍在同一 `local_rel_path`，仅发出 `file.put(file_id, rel_path: 'Notes/CON.md', ...)`，A 端原地更新而不改名；仅当 B 端用户主动改名或资源管理器把映射文件改为其他路径时才发出 `file.move` 同步更名；双链 `[[CON]]`、Markdown 链接与冲突副本均基于逻辑 `rel_path` 解析与计算（`INV-01` 不改原文）。
   - **`M-INV-3`（单向自动治愈与冷恢复守卫）**：A 端改合法名（如 `Archive/Report.md`）后 B 端自动迁回并清零 `remap_reason`；收到 `file.delete` 时按 `local_rel_path` 移入 `.blink/trash/`；极端丢库冷恢复重连已有对端时**先拉远端元数据按 `content_sha256` 认领 `file_id` 再推本地新增**，防映射文件被误推成重复副本。
4. **核心纯 Dart 算法骨架（可直落 `packages/blink_core/lib/src/paths/vault_path_rules.dart`）**：

```dart
String toNfc(String input) {
  for (var i = 0; i < input.length; i++) {
    final cu = input.codeUnitAt(i);
    if (cu < 0x80 || (cu >= 0x3400 && cu <= 0x4DBF) || (cu >= 0x4E00 && cu <= 0x9FFF)) {
      continue;
    }
    return unorm.nfc(input);
  }
  return input;
}

String canonicalKey(String relPath) {
  var allAscii = true;
  for (var i = 0; i < relPath.length; i++) {
    if (relPath.codeUnitAt(i) >= 0x80) { allAscii = false; break; }
  }
  if (allAscii) return relPath.toLowerCase();
  final buf = StringBuffer();
  for (final cp in toNfc(relPath).runes) {
    final ov = _caseFoldFullOverrides[cp]; // ~124 项 UCD CaseFolding C+F 差表（含 U+0130->i\u0307, U+00DF->ss, U+03C2->\u03C3）
    if (ov != null) { buf.write(ov); }
    else if (cp >= 0x13A0 && cp <= 0x13F5) { buf.writeCharCode(cp); }
    else if (cp >= 0x13F8 && cp <= 0x13FD) { buf.writeCharCode(cp - 8); }
    else if (cp >= 0xAB70 && cp <= 0xABBF) { buf.writeCharCode(cp - 0x97D0); }
    else { buf.write(String.fromCharCode(cp).toLowerCase()); }
  }
  return toNfc(buf.toString());
}

String toWindowsExtendedPath(String absWinPath) {
  if (absWinPath.startsWith(r'\\?\')) return absWinPath;
  final norm = p.windows.normalize(absWinPath).replaceAll('/', r'\');
  return norm.startsWith(r'\\') ? r'\\?\UNC\' + norm.substring(2) : r'\\?\' + norm;
}

String stripWindowsExtendedPath(String path) {
  if (path.startsWith(r'\\?\UNC\')) return r'\\' + path.substring(8);
  return path.startsWith(r'\\?\') ? path.substring(4) : path;
}
```

5. **16 项跨端路径边界测试用例清单（`PT-01`～`PT-16`，供 `#69`/`#70`/`#71`/`#72` 复用）**：

| 编号 | 类别 | 输入 / 场景 | 预期行为与断言 | 归属 |
| --- | --- | --- | --- | --- |
| `PT-01` | Windows 保留名 | `CON`、`nul.txt`、`PRN.tar.gz`、`NUL   .md`、`COM¹.md`、`LPT³ .txt`、`CONIN$`、目录 `AUX/` | `isWindowsReservedSegment == true`；同步入 Win 映射为 `_<名> [<6hex>].<ext>` | `#69`/`#71`/`#72` |
| `PT-02` | 保留名非误杀 | `CON1.md`、`COM10.md`、`NULL.md`、`_CON.md`、`my.CON`、`.CON`、`.blink-private` | `isWindowsReservedSegment == false`，原样放行 | `#69`/`#71` |
| `PT-03` | ADS 与 NUL 注入 | `2026: 复盘.md`、`a\u0000b.md`、`a<b\|c?d*e.md`、`a\tb.md`、`a\nb.md` | `U+0000` 全平台硬拒绝；`:` 映射为 `_` 附 `[<6hex>]`，绝不造 NTFS ADS | `#69`/`#71`/`#72` |
| `PT-04` | 尾点/空格与 Bidi | `draft.`、`draft...`、`todo `、`a. . `、`...`、`report\u202Edm.exe` | BLINK 生成全清理；同步入 Win 触发本地映射；`.`/`..` 全平台拒绝 | `#69`/`#71`/`#72` |
| `PT-05` | Win 258 目录悬崖 | 构造嵌套子目录达 `dirLen == 258` 与 `360`（`LongPathsEnabled=0`） | `toWindowsExtendedPath` + `stripWindowsExtendedPath` 完整枚举零异常 | `#69` |
| `PT-06` | 240 预警与原子膨胀 | 路径长 `242` 字符、单段 `230` 字符保存 | 弹出 `> 240` 提示；`siblingTempFile` 切短名 `.<hash12>.<nonce>.blink-tmp` 不超 255 | `#69` |
| `PT-07` | 中日韩/兼容汉字/Emoji NFC | `笔记.md`、`福.md`（`U+FA1B`）、`か\u3099.md`、`한.md`、`e\u0302\u0323.md`、`👨‍👩‍👧‍👦.md` | 索引 `rel_path` 统一 NFC；`os_rel_path` 保留原盘码点读写零 `ENOENT`；中文/ASCII 命中快路径 | `#69`/`#71` |
| `PT-08` | 正规化重名冲突 | NTFS/ext4 同目录共存 `é.md` 与 `e\u0301.md`（或 `福.md` 与 `福.md`） | 均不删盘；原生 NFC 占规范逻辑名，落败方标 `normalization_collision` 并提示 | `#69`/`#72`/`#75` |
| `PT-09` | `canonical_key` 边界 | `I.md` vs `ı.md`、`İ.md` vs `i.md` vs `i\u0307.md`、`Σ` vs `σ` vs `ς`、`Straße` vs `STRASSE` vs `STRAẞE` | `I != ı`、`İ == i\u0307 != i`、`Σ == σ == ς`、`straße == strasse == straße`（全区域一致） | `#69`/`#70`/`#72` |
| `PT-10` | 仅改大小写重命名 | Win/macOS 将 `Note.md` → `note.md`、`SubDir` → `subdir` | 排除自身 `file_id` 不误报重名，原地改名并产生 `file.move` | `#69`/`#70` |
| `PT-11` | 多点后缀与 ` (2)` 幂等 | `.gitignore`、`archive.tar.gz`、`v1.2.3.md`、`2026.12 会议`、`foo (2).md`、`foo (0).md`、`foo (02).md`、超大数 | 依次产出 `.gitignore (2)`、`archive (2).tar.gz`、`v1.2.3 (2).md`、`2026.12 会议 (2)`、`foo (3).md`、`foo (0) (2).md`、`foo (02) (2).md`、超大数加 ` (2)` | `#69`/`#70`/`#71`/`#72` |
| `PT-12` | 冲突副本跨时区截断 | 80 汉字长名 + 含 `/:` 40 字符设备名 + `👨‍👩‍👧‍👦` 主干，UTC+8 与 UTC-5 并发改 | 两端算出字节一致逻辑冲突副本名，`<= 200` UTF-8 字节且 `<= 180` UTF-16，无损坏代理对/ZWJ | `#72` |
| `PT-13` | 非法名编辑零乒乓 | Linux `Q&A: 2026?.md`/`CON.md` 同步 Win → Win 含外部编辑器改正文 → 回传 Linux | Win 映射落盘，回传仅发 `file.put(原名)`、0 条 `file.move`；Linux 原名与 `[[CON]]` 零断裂 | `#72` |
| `PT-14` | 大小写双文件乱序到达 | Linux `Note.md`（早 `F1`）与 `note.md`（晚 `F2`）按 `F1→F2` 与 `F2→F1` 分别到 Win | 均收敛为 `Note.md` 归 `F1`、`note [<6hex>].md` 归 `F2`，Linux 原文件不改 | `#72` |
| `PT-15` | 非法目录整夹映射与治愈 | Linux `2026: Q4/{a,b}.md` 同步 Win → Linux 后改目录为 `2026-Q4/` | Win 同置于 `2026_ Q4 [<6hex>]/`，收到改名后整夹迁回 `2026-Q4/` 并清 `remap_reason` | `#72` |
| `PT-16` | 单段 255 UTF-8 保护 | Win 建 100 汉字文件名（300 UTF-8 字节）同步至 Linux/Android | 接收端检测超 255 字节触发 `segment_too_long` 本地安全截断映射，不报 `ENAMETOOLONG` | `#72` |

---

<a id="spk-fv-05"></a>
## 6. SPK-FV-05：Format 1 → Format 2 迁移演练方案、旧版拒开实测与崩溃前滚矩阵

本机实测环境（脱敏）：Windows x64、Dart `3.14.0`、SQLite `3.54.1`（`sqlite3 3.9.1`），隔离临时目录调用当前 `main` `packages/blink_core` 与 `packages/blink_cli` 执行并完整清理。

### 6.1 当前 `main` Format 1 真实基线审计与纠偏

1. **`vault.json` 与 `VaultManager.open()` 真实判定顺序**：现行常量 `currentVaultFormatVersion = 1`、`currentVaultSchemaVersion = 2`；`VaultMetadata` 固定写出 5 键（int `format_version`、int `schema_version`、小写 RFC 9562 UUIDv7 `vault_id`、`channel`、`created_at_utc`）。`_loadOrCreateVaultMetadata()` **先校验 5 项字段类型与 UUIDv7 正则**（不符即调 `preserveCorruptFile()` 改名为 `.corrupt-*` 并抛 `ioError`），**随后**才判断 `formatVersion > 1 || schemaVersion > 2` 抛 `protocolMismatch`（不写盘、不建 `db/`，CLI 退出码 `2`）。
2. **`db/blink.db` 真实结构纠偏（21 表 + 6 视图）**：
   - 21 张表：`vault_meta`、`raw_entries`、`raw_tasks`、`media_blobs`、`raw_sources`、`raw_source_chapters`、`raw_annotations`、`raw_marginalia_turns`、6 张 `ai_*`（`ai_entry_enrichments`、`ai_task_candidates`、`ai_echo_links`、`ai_syntheses`、`ai_user_principles`、`ai_bfm_links`）、5 张同步表（`sync_oplog`、`outbox_ops`、`sync_devices`、`sync_conflicts`、`sync_state`）、2 张本地辅助表（`media_cache_index`、`editor_drafts`）；6 张隔离视图：`v_normal_{entries,tasks,sources,annotations,bfm_links,syntheses}`。
   - **4 项关键基线纠偏**：① **不存在 `entry_attachments` 或 `sync_ops` 表**，附件关联存于 `raw_entries.{audio_blob_sha256, image_blob_sha256s}` 与 `raw_sources.{file_blob_sha256, cover_blob_sha256}`，同步操作存于 `sync_oplog`/`outbox_ops`；② `editor_drafts.privacy_locked` 为**三态整数**（`0`=未锁、`1`=锁私密、`2`=显式降级意图），迁移 Step 2 自动落盘强制 `allowPrivacyDowngrade = false`；③ **`BfmEngine.parse()` 不提取 `blink-blob://<64-hex>`**，迁移须单独在代码围栏/行内代码外扫描改写并与列附件去重防文末重复嵌入；④ `sync_conflicts.local_copy_id` 对应 `raw_entries` 中一条真实独立记录（首行固定 `[离线冲突副本 · <deviceName> <UTC>]`，次行 `来源条目：[[entry:<id>|原文条目]]`），须联迁为同目录冲突副本而非普通笔记。另须兼容未升过 M4 的 Schema v1 库（无 `sync_conflicts` 表与部分列）。
3. **Android 同根目录基线**：未设 `BLINK_DATA_DIR` 时 `dataRoot == defaultVaultDir == <AppFilesDir>/blink[-dev]`，同根子目录为 `settings/`（`desktop.json`/`sync.json`）与 `run/`（`lifecycle.json`）；`credentials/` 位于 `<noBackupFilesDir>`、`cache/` 位于 `<AppCacheDir>`，已在库外无需搬迁。

### 6.2 旧版本打开 Format 2 `vault.json` 实测矩阵与 4 项标红隐患（R1～R4）

在隔离临时目录执行 12 组 `VaultManager.open()` / `BlinkCliRunner` 用例（Suite 1）及 1 组完整真实 format 1 样本库翻转实测（Suite 2，含 `active=6, private=2, trashed=1, openTasks=2, blobs=2, latestSeq=11, pendingOutbox=10, openConflicts=1, mirrorWm=11`，`VACUUM INTO` 快照 `274,432 bytes` `< 50 ms`）：

| 用例编号 | `vault.json` 构造与前置状态 | 实测异常 / 退出码 | 目录树差异（`zeroDiff`） | 结论 |
| --- | --- | --- | --- | --- |
| `1A_std_f2_s2` | 完整 5 字段，`format_version: 2, schema_version: 2`，连开 2 次 | 两次均抛 `protocol_mismatch` | `zeroDiff=true` | **通过** |
| `1B_f2_s3_extra_fields` | 完整 5 字段，`format=2, schema=3` + 额外扩展键，连开 2 次 | 两次均抛 `protocol_mismatch` | `zeroDiff=true` | **通过**：扩展键安全忽略 |
| `1C_f2_wrong_channel` | `format=2, channel="blink-dev"` 以 `blink` 通道打开 | `protocol_mismatch`（先于通道校验） | `zeroDiff=true` | **通过** |
| `1D_f2_mid_committing` | `committing` 中途：`vault.json=2` 且根目录仍有旧 `db/` 与 `.blink/migration.json` | `protocol_mismatch` | `zeroDiff=true` | **通过**：验证提交首步先写 `vault.json` 有效 |
| `1E` / `1F` / `1G` / `1I`（负例） | 缺 `schema_version` / 缺 `created_at_utc` / 非 UUIDv7 / 浮点 `2.0`，各连开 2 次 | **第 1 次抛 `io_error` 改名 `vault.json.corrupt-*`；第 2 次成功新建空 format 1 库（`newVaultId=true`）** | 8 处差异（新建 `db/`、`index/`、`blobs/`） | **红线 R1 复现**：两步静默建空库灾难 |
| `1H_utf8_bom_check` | 带 UTF-8 BOM 合法 format 2 JSON | 抛 `protocol_mismatch` | `zeroDiff=true` | 通过（仍强制无 BOM 写出） |
| `1J_f1_s3_future_schema` | `format=1, schema=3` | 抛 `protocol_mismatch` | `zeroDiff=true` | **通过** |
| `1K_trap_format_version_0` | 负例：`format_version: 0, schema_version: 2` | **成功打开 `fmt=0` 并建库** | 6 处差异 | **隐患**：未拦截 `formatVersion < 1` |
| `1L_cli_on_f2` | `BlinkCliRunner` 执行 `sync devices` 打开 `1A` | `exitCode=2`，stderr 结构化 JSON `protocol_mismatch` | `zeroDiff=true` | **通过** |
| `Suite 2` 实库翻转 | 真实 format 1 库关闭后将 `vault.json` 翻为 `2`，旧版重开 | 抛 `protocol_mismatch` | `zeroDiff=true`（12 文件逐字节不变） | **通过** |

**4 项标红隐患与前置修复要求**：

- **红线 `R1`（高危 — `vault.json` 向后守卫契约）**：format 2 `vault.json` 永久必须保留全部 5 必填字段与精确类型（JSON 整数 `format_version`/`schema_version`、小写 UUIDv7 `vault_id`、`channel`、`created_at_utc`，无 BOM，扩展字段仅新键追加）；`#71` 构建栅栏内置 `assertLegacyVaultJsonGuardCompatible()` 复刻旧版解析校验；`#69` 在新版 `VaultManager` 补齐 `formatVersion < 1 || schemaVersion < 1` 拦截并将版本上限校验提前。
- **红线 `R2`（高危 — Android 同根启动时序）**：`apps/blink_client/lib/main.dart` 在 `VaultManager.open()` 之前就初始化 `DesktopSettingsStore`/`DesktopLifecycleController`/`BlinkSyncController` 指向根目录 `settings/` 与 `run/`。`#69`/`#71` 必须在 `BlinkPaths.resolve()`（Android 分支）增加只读前置探针 `probeVaultStorageRootLayout(channelRoot)`，按 `vault.json` `format_version` 与 `.blink/migration.json` `phase` 决定指向根目录或 `.blink/{settings,run}`，并在迁移提交完成后热刷新配置句柄。
- **红线 `R3`（高危 — 云中继协议升级竞态）**：旧版 `EncryptedRelayTransport.pullOps()` 仅首次调 `checkHealth()` 检 `vault.meta.enc`，不校验单批密文 `protocol_version`，且 `sync_engine.dart` 对未知 `entity_type` 返回 `false` 静默推水位。`#72` 必须升 `currentSyncProtocolVersion = 3`（直连头 `X-Blink-Protocol: 3` 令老端即获 `426`），云中继升级时**先**原子更新 `vault.meta.enc` 为 `protocol_version: 3`，**再**将全部 format 2 对象写入隔离前缀 `v3/oplogs/<device_id>/...` 与 `v3/blobs/...`；客户端将 `protocolMismatch` 从 `channelMismatch` 拆出独立升级提示文案。
- **提醒 `R4`（中危 — 只读重开 WAL 重建 `-wal`/`-shm`）**：Suite 2 实测 `checkpointAndClose()` 后仅以 `OpenMode.readOnly` 巡检库即会重建 `-wal`/`-shm`。`#71` Step 2 产出 `VACUUM INTO` 快照后立即关闭旧 `blink.db`/`fts.db`，Step 3（`building`）**只读独立快照副本**，确保 Step 4（`committing`）在 Windows 移动 `db/` → `.blink/legacy/db/` 时零文件句柄锁。

### 6.3 确定性合成样本集规格（`SYN-F1-STD` 12 类真实边界）

面向 `#71` 单测与崩溃注入回归的 100% 确定性夹具（可注入时钟 `T0 = 2026-12-04T16:30:12.000Z`、主偏移 `UTC+08:00` + 负偏回归 `UTC-05:00`、固定合法 UUIDv7 常量、短魔数确定性合成 Blob）：

1. **7 类 `media_blobs`**：共享图 `B_SHARED_PNG`（被普通/私密/回收站/内联 `blink-blob://` + 列数组双重引用 → 仅物化 1 份且标 `private (referenced)`，不重复追加）、音频 `B_AUDIO_M4A`、多图 `B_PHOTO_WEBP`、仅回收站引用 `B_TRASH_ONLY_JPG`（落 `.blink/trash/<ts>/附件/...`）、未引用孤儿 `B_ORPHAN_PDF`（物化并记 `unreferenced_blobs`）、带参数 MIME `B_CUSTOM_BIN`（回退 `.bin`）、磁盘缺失 `B_MISSING_FILE`（报 `W_MISSING_BLOB_FILE` 不造假文件）。
2. **7 条小记**：同秒 2 条（按 `(created_at_utc ASC, id ASC)` 稳定分 `...153012.md` 与 ` (2).md`）、正/负偏移跨年跨日、带非 `Z` 偏移时间串、含 `@t[00:03]` 语音小记、多图小记、缺失 Blob 小记。
3. **9 条笔记**：同名 2 篇、仅大小写差异 2 篇（即使在 Linux 迁移也按大小写不敏感判重追加 ` (2)`）、含非法字符与尾点标题、Windows 保留名（`# CON`/`# aux.txt`）、纯空白正文（回退 `笔记/未命名笔记.md`）、260 汉字+ZWJ 超长标题（按 grapheme 安全截断 `<= 120` UTF-8 字节）、全链接与待办总览。
4. **4 条 `#private` 边界**：正文已有 `#private`（不重复追加）、仅 `privacy_level='private'`（文末补 `\n\n#private`）、仅代码围栏内含 `#private`（围栏外补写）、**末尾未闭合代码围栏**（后置断言检出 `hasPrivateToken==false` 后改顶部安全前置 `#private\n\n`）。
5. **2 条回收站条目**：普通小记与私密带双附件笔记（均落 `.blink/trash/<ts>/<相对路径>`、不入 FTS5）。
6. **旧链接全集与去重**：`[[entry:...]]` 改写为相对路径（指向回收站或缺失 UUID 原样保留并计 `broken_or_trashed_links`）；普通引私密保持脱敏边界；`[[book:...]]`/`[[ann:...]]`/`@book:` 按实体文件改写或保留兼容；`![[ai:...]]` 原样保留；行内 `blink-blob://` 独立扫描改写并防文末重复嵌入；代码围栏/反引号内绝不改写。
7. **`raw_tasks` 重复清单与改写后指纹**：同文连续两行 `- [ ] 核对数据`（仅第 2 行有 `focus_date`）+ 含旧链接的行 + 已完成/延后/放弃 + 伴读待办；先按 `origin_line_index` 对齐再以**链接改写后**的最终文本算 `(file_id, sha256(collapseWs(nfc(text.trim()))), occurrence_index)`。
8. **`sync_conflicts`**：1 条 `open`（`local_copy_id` 迁为同目录 `<主名> (冲突副本 <设备> <本地时间>).md`，次行链接改写）+ 1 条 `resolved`。
9. **4 条三态 `editor_drafts`**：`inbox`、`entry:<normal>`、`entry:<private>` 过期/`privacy_locked=2`（强制 `allowPrivacyDowngrade=false` 护私密）与孤儿草稿恢复。
10. **`mirror/` 与预存外部用户文件**：`mirror/` 整夹移 `.blink/legacy/mirror/`；根目录已有用户笔记绝不覆盖（同名避让 ` (2)`）。
11. **`SYN-F1-ANDROID` 变体**：根目录含 `settings/` 与 `run/`，提交时移入 `.blink/` 并留 `.blink/legacy/android_settings_backup/`，回滚原样归位。
12. **`SYN-F1-SCHEMA-V1` 变体**：`format=1, schema=1`（无 `sync_conflicts` 表与 `outbox_ops` 新列），读取前对快照容错兼容。

### 6.4 干跑报告、6 条构建校验栅栏与 `.blink/migration.json` Schema

- **干跑报告（`MigrationDryRunReport`，只读零落盘）**：展示各分类计数、预计新增占用与磁盘空间门槛（`>= 2.2 × 预计占用 + 64 MiB`，不足阻断 `E_STORAGE_FULL`）、草稿/补 `#private`/改名/改链接与未同步 `outbox_ops` 提醒；区分阻断项（空间不足、`E_BLOB_HASH_MISMATCH`、嵌套 `vault.json` 冲突）与可确认继续告警项。
- **6 条构建校验栅栏（全部通过才允许进入 `committing`）**：
  1. **条目守恒**：`count(migrated_active_md) + count(migrated_trashed_md) == count(raw_entries_after_draft_flush)` 且每条 `raw_entries.id` 唯一对应 `vault_files.legacy_entry_id`；
  2. **Blob 守恒与字节校验**：`count(materialized_active_blobs) + count(materialized_trashed_blobs) + count(recorded_missing_blobs) == count(media_blobs)`，全部已物化文件 `byte_size` 与流式 SHA-256 严格匹配；
  3. **文本历史首版一致**：每个迁出 `.md` 在 `.blink/migrating/blink_internal/history/<sha[0:2]>/<sha>` 存在且 `file_revisions` 含 `(file_id, sha, origin='migration')`；
  4. **隐私零降级（`INV-03`）**：全部私密条目 `file_privacy.is_private == 1` 且 `BfmEngine.parse(file).hasPrivateToken == true`；私密引用附件全标私密；`fts_normal` 与私密 `file_id` 交集为 0；
  5. **旧版拒开自检（防 R1）**：`.blink/migrating/vault.json.v2` 通过 `assertLegacyVaultJsonGuardCompatible()`；
  6. **数据库完整与无锁**：新库 `blink.db`/`fts.db` 通过 `integrity_check == 'ok'` 与 `foreign_key_check` 为空，`wal_checkpoint(TRUNCATE)` 后关闭，且旧库已全关无锁。

**`.blink/migration.json` 完整 JSON Schema（同目录 `.blink-tmp` 原子覆写）**：

```json
{
  "$schema": "https://json-schema.org/draft/2020-12/schema",
  "title": "BlinkVaultMigrationLog",
  "type": "object",
  "required": [
    "log_version", "migration_id", "vault_id", "channel",
    "from_format", "to_format", "phase", "started_at_utc",
    "migration_tz_offset_minutes", "is_android_co_rooted",
    "backup", "counts", "ops"
  ],
  "properties": {
    "log_version": { "type": "integer", "const": 1 },
    "migration_id": { "type": "string", "pattern": "^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$" },
    "vault_id": { "type": "string", "pattern": "^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$" },
    "channel": { "type": "string", "enum": ["blink", "blink-dev"] },
    "from_format": { "type": "integer", "const": 1 },
    "to_format": { "type": "integer", "const": 2 },
    "from_schema_version": { "type": "integer", "minimum": 1 },
    "to_schema_version": { "type": "integer", "minimum": 3 },
    "phase": { "type": "string", "enum": ["building", "committing", "done", "rolling_back"] },
    "started_at_utc": { "type": "string", "format": "date-time" },
    "committing_started_at_utc": { "type": ["string", "null"], "format": "date-time" },
    "completed_at_utc": { "type": ["string", "null"], "format": "date-time" },
    "rollback_eligible_until_utc": { "type": ["string", "null"], "format": "date-time" },
    "rollback_started_at_utc": { "type": ["string", "null"], "format": "date-time" },
    "migration_tz_offset_minutes": { "type": "integer", "minimum": -720, "maximum": 840 },
    "is_android_co_rooted": { "type": "boolean" },
    "migrated_from_oplog_seq": { "type": "integer", "minimum": 0 },
    "backup": {
      "type": "object",
      "required": ["snapshot_db_rel_path", "snapshot_db_sha256", "vault_json_f1_rel_path", "vault_json_f1_sha256", "vault_json_v2_sha256"],
      "properties": {
        "snapshot_db_rel_path": { "type": "string" },
        "snapshot_db_sha256": { "type": "string", "pattern": "^[0-9a-f]{64}$" },
        "vault_json_f1_rel_path": { "type": "string" },
        "vault_json_f1_sha256": { "type": "string", "pattern": "^[0-9a-f]{64}$" },
        "vault_json_v2_sha256": { "type": "string", "pattern": "^[0-9a-f]{64}$" }
      }
    },
    "counts": {
      "type": "object",
      "required": ["active_entries", "trashed_entries", "conflict_copies", "materialized_blobs", "missing_blobs", "drafts_flushed", "links_rewritten", "private_tags_appended"],
      "properties": {
        "active_entries": { "type": "integer", "minimum": 0 },
        "trashed_entries": { "type": "integer", "minimum": 0 },
        "conflict_copies": { "type": "integer", "minimum": 0 },
        "materialized_blobs": { "type": "integer", "minimum": 0 },
        "missing_blobs": { "type": "integer", "minimum": 0 },
        "drafts_flushed": { "type": "integer", "minimum": 0 },
        "links_rewritten": { "type": "integer", "minimum": 0 },
        "private_tags_appended": { "type": "integer", "minimum": 0 }
      }
    },
    "ops": {
      "type": "array",
      "items": {
        "type": "object",
        "required": ["seq", "op_id", "kind", "src", "dst"],
        "properties": {
          "seq": { "type": "integer", "minimum": 1 },
          "op_id": { "type": "string" },
          "kind": { "type": "string", "enum": ["write_vault_json_v2", "move_dir", "move_file", "cleanup_dir"] },
          "src": { "type": "string" },
          "dst": { "type": "string" },
          "expected_sha256": { "type": ["string", "null"], "pattern": "^[0-9a-f]{64}$" },
          "optional": { "type": "boolean", "default": false }
        }
      }
    },
    "migrated_files_manifest": {
      "type": "array",
      "items": {
        "type": "object",
        "required": ["rel_path", "file_id", "initial_sha256", "kind", "is_private"],
        "properties": {
          "rel_path": { "type": "string" },
          "file_id": { "type": "string" },
          "legacy_entry_id": { "type": ["string", "null"] },
          "legacy_blob_sha256": { "type": ["string", "null"] },
          "initial_sha256": { "type": "string", "pattern": "^[0-9a-f]{64}$" },
          "kind": { "type": "string", "enum": ["memo", "note", "conflict_copy", "attachment", "source"] },
          "is_private": { "type": "boolean" }
        }
      }
    },
    "rollback_plan": {
      "type": ["object", "null"],
      "required": ["delta_dir_rel_path", "delta_md_stage_rel_path", "rollback_ops"],
      "properties": {
        "delta_dir_rel_path": { "type": "string" },
        "delta_md_stage_rel_path": { "type": "string" },
        "delta_md_stage_sha256": { "type": "string", "pattern": "^[0-9a-f]{64}$" },
        "rollback_ops": {
          "type": "array",
          "items": {
            "type": "object",
            "required": ["seq", "op_id", "kind"],
            "properties": {
              "seq": { "type": "integer", "minimum": 1 },
              "op_id": { "type": "string" },
              "kind": {
                "type": "string",
                "enum": ["move_delta_binary", "delete_migrated_file", "prune_empty_dir", "restore_dir", "import_delta_md", "restore_vault_json_v1", "cleanup_dir"]
              },
              "src": { "type": ["string", "null"] },
              "dst": { "type": ["string", "null"] },
              "expected_sha256": { "type": ["string", "null"], "pattern": "^[0-9a-f]{64}$" },
              "optional": { "type": "boolean", "default": false }
            }
          }
        }
      }
    }
  }
}
```

- **固定提交顺序（`ops[]`）**：① `write_vault_json_v2`（最先落闸阻断旧版）→ ② `move_dir` 归档 `db`/`index`/`blobs`/`mirror` 至 `.blink/legacy/`（Android 同根追加 `settings`/`run` → `.blink/`）→ ③ `move_dir` 安装 `.blink/{db,index,history,trash,cache}` → ④ `move_file` 逐叶子文件移入根目录（兼容已有用户子目录，按 `expected_sha256` 幂等自证）→ ⑤ `cleanup_dir` 删除 `.blink/migrating` → 原子写 `phase = "done"`。
- **镜像反序回滚（`rollback_ops[]`）**：① `move_delta_binary` 移新增/改二进制至 `迁移后新增文件 <YYYY-MM-DD>/` → ② `delete_migrated_file` + `prune_empty_dir` 清理迁移产出与空目录 → ③ `restore_dir` 归位 `.blink/legacy/`（及 Android `settings`/`run`；`legacy/db` 受损则回退 `backup.snapshot_db_rel_path`）→ ④ `import_delta_md` 以预生成 `delta_entry_uuidv7` + `INSERT OR IGNORE` 幂等导入迁移后 MD 并重建 FTS5 → ⑤ **`restore_vault_json_v1` 最后一步**翻回 `format_version = 1` → ⑥ 归档 `migration.json` 至 `.blink/migration-history/`。

### 6.5 `C-01`～`C-10` 与 `R-01`～`R-08` 中断前滚矩阵与故障注入框架

启动打开数据文件夹前必先检 `.blink/migration.json`：`phase == "building"` 直接删 `.blink/migrating/` 与日志按 format 1 启动；`phase == "committing"` 无条件逐条幂等重放 `ops[]`（`move_file` 依 `src`/`dst` 存在性与 `expected_sha256` 自证，双在且匹配删 `src`、不匹配覆写 `dst`）；`phase == "rolling_back"` 忽略 30 天期限无条件重放 `rollback_ops[]`。在 `#71` 迁移执行器暴露 `@visibleForTesting typedef MigrationFaultHook = void Function(String checkpointId);` 注入模拟崩溃并验证黄金对照组字节一致与旧版探针 `protocol_mismatch + zeroDiff`：

| 编号 | 阶段与精确中断点 | 磁盘残留态 | 重启后确定性恢复与必验不变量 |
| --- | --- | --- | --- |
| `C-01` | `building` 写暂存中途崩溃 | 根目录 100% format 1，`.blink/migrating/` 残缺 | 删暂存与日志按 format 1 启动；原库字节零变 |
| `C-02` | 写 `phase=committing` 后、未改 `vault.json` 前崩溃 | `vault.json=1`，暂存完整且已过栅栏 | 检测 `committing` 立即前滚全量 `ops[]` 至 `done`，条目/Blob/隐私 100% 守恒 |
| `C-03` | `write_vault_json_v2` 刚完成、未删暂存 `vault.json.v2` | `vault.json=2`，旧 `db/` 仍在根 | 旧版误开必 `protocol_mismatch + zeroDiff`；新版见 `sha256` 匹配删暂存副本并继续前滚 |
| `C-04` | `db/` 已移 `.blink/legacy/db/`，`index/`/`blobs/`/`mirror/` 仍在根 | 新旧混合中间态 | 跳过 `db`，补移其余旧目录并继续装入 `.blink/*` 与用户文件 |
| `C-05` | Android 同根：`settings/` 已移 `.blink/`，`run/` 仍在根 | 配置已迁、运行目录未迁 | `probeVaultStorageRootLayout` 见 `committing` 推迟设置写盘，先完成前滚再绑定 `.blink/{settings,run}` |
| `C-06` | `.blink/db` 已装入，`history/`/`trash/` 仍在暂存 | 内部目录半装态 | 跳过 `db`，补移 `index`/`history`/`trash`/`cache` 后继续用户文件 |
| `C-07` | 用户文件移至第 `K / N` 个时断电 | 用户目录半移态 | 前 `K` 条 `src` 缺且 `sha256(dst)` 匹配跳过，继续移第 `K+1..N` 条，无重名副本 |
| `C-08` | 单个 `move_file` 复制完未删 `src` 时崩溃 | `src` 与 `dst` 同时存在 | 校验 `sha256(dst)`：匹配删 `src`，不匹配用 `src` 原子覆盖 `dst` |
| `C-09` | 全部文件移完、`.blink/migrating/` 已删，写 `phase=done` 前崩溃 | 完整 format 2 树，日志仍 `committing` | 重放 `ops[]` 全命中幂等跳过，原子写 `phase=done`，逐字节等同无崩溃组 |
| `C-10` | 多重中断（如 `C-04` 恢复途中再于 `C-07` 崩溃） | 多次中断态 | 每次从 `ops[0]` 幂等重放并最终收敛至 `done` |
| `R-01` | 生成 `delta_md.json` 中途、尚未改 `phase=rolling_back` | `phase` 仍 `done`，用户文件未动 | 删除 `.blink/rollback_staging/`，继续 format 2 正常运行 |
| `R-02` | 已写 `phase=rolling_back` 与 `rollback_plan`，尚未移文件 | `vault.json=2`，`delta_md.json` 校验落盘 | 启动见 `rolling_back` 直接前滚全部 `rollback_ops[]` 回到 format 1 |
| `R-03` | `move_delta_binary` 移新增二进制至一半崩溃 | 部分在原位、部分在目标夹 | 按 `expected_sha256` 跳过已移项，0 个新二进制丢失 |
| `R-04` | `delete_migrated_file` 删迁移产出至一半崩溃 | 部分 `小记/`/`笔记/` 仍在根 | 续删清单剩余项并仅删空目录（不动预存文件），`delta_md.json` 安全存留 |
| `R-05` | `.blink/legacy/db` 已回根，`blobs/` 与 Android `settings/` 仍在 `.blink/` | 半恢复态，`vault.json` 仍 `2` | 旧版仍因 `format=2` 拒开；新版补移其余目录归位 |
| `R-06` | `import_delta_md` 导入 3 篇导到第 2 篇时崩溃 | 第 1～2 篇已入库，第 3 篇未入 | 凭预生成 `delta_entry_uuidv7` + `INSERT OR IGNORE` 补导第 3 篇并重建 FTS5，**零重复笔记** |
| `R-07` | `restore_vault_json_v1` 已将 `vault.json` 翻回 `1`，未归档日志前崩溃 | 完整 format 1，日志仍 `rolling_back` | 启动优先检 `.blink/migration.json`，见 `vault.json` 已匹配 `vault_json_f1_sha256` 仅清理归档，防死循环 |
| `R-08` | 回滚中途跨过 30 天有效期 | `phase=rolling_back` 且已超期 | 30 天门控仅拦**新发起**回滚，恢复 `rolling_back` 忽略期限直接完成 |

### 6.6 30 天回滚 5 门控与离线旧设备跟随迁移协议

1. **30 天回滚 5 条硬门控**（任一不通过即禁用并给诚实原因）：① **状态门控**：`phase == "done"` 且本机为执行迁移设备（从设备不提供回滚）；② **期限门控**：`nowUtc <= completed_at_utc + 30 days`；③ **零 Format 2 同步门控**：`sync_state['format2_sync_occurred']` 为 `'0'` 或空、无远端 format 2 `sync_oplog` / 已推水位、无对端 `last_format2_sync_at`（**首次与任意对端或云中继完成 format 2 同步即永久置 `'1'` 禁用本机回滚**）；④ **归档完整门控**：`.blink/legacy/{db,blobs}` 与 `vault.json.f1` 存在且 SHA-256 校验通过；⑤ **静默独占门控**：已停监视器/同步/后台任务且全部草稿落盘。回滚时未改迁移文件安全删除，迁移后新增/改动 Markdown 加前缀 `[迁移后版本 · <原相对路径>]` 并按 `INV-03` 强保私密作为新 `diary` 导入（绝不覆写原条目），新增/改动非 Markdown 原样移至 `迁移后新增文件 <YYYY-MM-DD>/<原相对路径>`。
2. **离线旧设备“跟随迁移（Follower Upgrade）”补推协议**：旧端（协议 v2）离线携未推 `outbox_ops` 连上已升 format 2（协议 v3）的对端或云中继时，先获 `protocol_mismatch` 无损等待；升级到 M5 后探测对端 `vault_id` 一致且 `protocol_version == 3`，**严禁独立本地随机重造 `file_id`**，而是：① 落盘本地草稿并 `VACUUM INTO` 备份；② 冻结提取本地未推 `pending_f1_ops` 及引用 `blobs/`；③ 复用原 `sync_devices` 令牌与主密钥（免重配对）拉取远端 format 2 目录树与 `vault_files`（含 **`legacy_entry_id`** 与迁移首版 **`migration_base_sha256`**）；④ 逐条转换 `pending_f1_ops`（`create` 生成新 `file_id` 与路径；`update` 命中 `legacy_entry_id` 时以 `migration_base_sha256` 为 `base_sha256`，远端未改则快进更新、远端已改则按 §9 全序生成同目录冲突副本零丢字；`soft_delete` 遵循编辑胜出删除；`raw_task` 映至新 `file_id` 保留 `focus_date`；`privacy_level='private'` 恒胜且绝不经中继出境）；⑤ 经 `.blink/migration.json` 提交本地目录并立即推送转换后文件操作。
