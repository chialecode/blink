# 数据设计：文件即正本便携库、BFM v1、统一文档 AST、双表面 HTML 与文件级同步

本文件定义 BLINK 的纯 Dart **Format 2 文件即正本便携存储**（`sqlite3 3.9.1` Native Assets + `.blink/db/blink.db` + 隔离 `.blink/index/fts.db`，见 [DEC-030](../decisions.md#dec-030)、[DEC-037](../decisions.md#dec-037)、[DEC-040](../decisions.md#dec-040)）、原文/派生双层实体、**BLINK 扩展 Markdown（BFM v1）**、跨五端共享的统一文档块级 AST（`.runes` 码点偏移）与伴读锚点、双表面受控 HTML 与锁定 `<blink-*>` 标签契约，以及统一 `SyncTransport` 协议 v3（直连 `FileDirectShelfServer` LAN/Tailscale + 客户端 `XChaCha20-Poly1305` E2EE WebDAV/S3 `v3/` 异步中继）、并发冲突保护和 M8 AI 综述导出（`insights/`）。文件目录布局、监视器、规则分层与多库契约见[文件即正本设计](file-vault.md#goals)，系统拓扑与接口见[系统架构设计](architecture.md#topology)，双轨无服务端 AI 与纯 Dart 阅读管线见[AI 扩展与阅读管线设计](agent-and-reader.md#dual-speed-agent)，选型查证见[纯 Dart 架构演进研究](../research/2026-11-22-pure-dart-pivot.md#storage-sync)。

<a id="layers"></a>
## 1. 单文件夹便携库与原文/派生双层数据模型

### 1.1 单文件夹便携库布局（`<BLINK_VAULT_DIR>`，Format 2 唯一格式）与 SQLite 事务纪律

BLINK 采用零 Docker、零外部数据库服务、零 Python 运行时的纯 Dart 自包含架构（[DEC-022](../decisions.md#dec-022)、[DEC-030](../decisions.md#dec-030)、[DEC-031](../decisions.md#dec-031)），并以 **Format 2 文件即正本数据文件夹**为全端唯一存储格式（[DEC-037](../decisions.md#dec-037)、[DEC-040](../decisions.md#dec-040)）。桌面三端（`Windows / macOS / Linux`）将全部用户知识资产收敛于单个用户可控的便携目录 `<BLINK_VAULT_DIR>`（已安装端默认位于系统“文档”目录：Windows 经 `SHGetKnownFolderPath(FOLDERID_Documents)` 解析的 `<Documents>\blink`、macOS `~/Documents/blink`、Linux `${XDG_DOCUMENTS_DIR:-~/Documents}/blink`，开发通道为 `blink-dev`；源码构建默认隔离于 `<repoRoot>/.local/blink-dev/vault`），应用本地设置、运行期 `ipc.json`、缓存与凭据独立存放于 OS 应用本地目录（如 `%LOCALAPPDATA%\blink[-dev]`），**复制这一个便携目录即可完成 100% 知识资产备份与跨机/NAS 迁移**；移动端（`Android / iOS`）在应用私有沙盒中运行完全一致的 Format 2 文件库并按需下载/释放大体积媒体原件（Android 同根应用本地文件 `settings/`、`run/`、`logs/`、`share_inbox/` 固定存放于 `<filesDir>/blink[-dev]/.blink/`，详见[文件即正本设计](file-vault.md#layout)）：

```text
<BLINK_VAULT_DIR>/                               # 复制单个文件夹即可备份与迁移全部知识资产
├── vault.json                                   # format_version: 2、schema_version: 3、vault_id (UUIDv7)、channel
├── .blink-rules.json                            # 可选：工作区忽略规则、单文件同步上限与元文档分层
├── .blink/                                      # 隐藏内部目录：资源管理器隐藏、不索引、不作为文件同步
│   ├── db/
│   │   ├── blink.db                             # SQLite3 WAL 主库：文件身份/私密/历史/派生/同步表与 M6～M8 批注/ai_*
│   │   └── backups/                             # 原子 VACUUM INTO 热快照
│   ├── index/
│   │   └── fts.db                               # 100% 可清空重建的隔离 CJK FTS5 库（fts_normal / fts_private / fts_doc_map）
│   ├── history/<sha256[0:2]>/<sha256>           # 文本文件历史版本（内容寻址去重）
│   ├── trash/<删除时间>/<原相对路径>              # 应用内删除与同步收到的删除（永久保留，DEC-034）
│   └── cache/                                   # 可整夹删除的缩略图与封面缓存（INV-09）
├── 小记/2026/12/2026-12-04 153012.md            # 每条小记一个开放 Markdown 文件，按年月自动归档
├── 笔记/                                         # 默认长笔记目录（可在设置中调整）
├── 附件/                                         # 粘贴或拖入笔记的附件默认目录（可在设置中调整）
└── 用户自建的任意文件夹/…                         # 任意用户文件（Markdown、图片、视频、音频、PDF、EPUB 等）
```

> 遇到 `vault.json` 含 `format_version < 2` 的目录时，客户端与 `blink_cli` 一律按不支持的旧格式诚实拒绝（`protocol_mismatch`）且零磁盘写入（[DEC-040](../decisions.md#dec-040)、[文件即正本 §10](file-vault.md#migration)）。

**存储安全与工程纪律**：

1. **便携库零明文凭据（`INV-08`）**：设备同步令牌、WebDAV/S3 凭据、E2EE 同步主密钥、`local_with_private` 本地 MCP 令牌及可选内置直连 OpenAI 兼容 API Key **严禁**存入 `<BLINK_VAULT_DIR>`、`vault.json`、`.blink/db/blink.db` 或任何用户目录，全部仅存于各设备 OS 原生安全密钥库；桌面端运行期 loopback IPC 令牌文件 `ipc.json`（`0600` 权限，每次启动轮换）亦存放于 OS 运行期目录（`%LOCALAPPDATA%/blink[-dev]/run/ipc.json`、`$XDG_RUNTIME_DIR/blink[-dev]/ipc.json`、`~/Library/Caches/blink[-dev]/run/ipc.json`），确保热拷贝便携库绝不夹带任何活态会话令牌。
2. **统一 SQLite Pragmas 与单写者串行**：`packages/blink_core`（`sqlite3 3.9.1` Native Assets，经 Dart Build Hooks 自动随五端与 CLI 分发原生 SQLite 库）每次建连强制执行：`PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL; PRAGMA busy_timeout=15000; PRAGMA foreign_keys=ON; PRAGMA temp_store=MEMORY; PRAGMA cache_size=-32000;`。全部写事务采用 `BEGIN IMMEDIATE` 避免读写锁升级死锁；模式升级与“立即备份数据”执行 `VACUUM INTO <tmp>` + `flush` + 原子重命名写入 `.blink/db/backups/`（`INV-07`）；退出与切库执行 `PRAGMA wal_checkpoint(TRUNCATE)` 将 `-wal`/`-shm` 折叠回 `.blink/db/blink.db`，保证冷拷贝零损坏。
3. **禁止将活态 `.blink/db/blink.db` 置于外部网盘实时目录**：OneDrive / iCloud / Dropbox 的文件级块同步会撕裂 SQLite WAL 与 `-shm`；若系统“文档”目录已被重定向至 OneDrive，设置页展示温和非阻塞提示但不强制改写默认位置，建议多机实时同步一律走 BLINK 内置文件级 `SyncTransport` v3（§5）或将数据文件夹切至非网盘目录，外部云盘仅可备份 `.blink/db/backups/` 快照或静态离线备份。
4. **双层权限隔离（`INV-01`、`INV-09`）**：

| 维度 | 原文正本层（Raw Layer：用户文件 + 结构化批注） | 派生智能层（AI Index Layer：`ai_*` / `.blink/index/fts.db` / `.blink/cache/`） |
| --- | --- | --- |
| 数据性质 | 数据文件夹内 `.blink/` 以外的真实用户文件（**BFM v1** Markdown 小记与笔记、图片、视频、音频、原书 PDF/EPUB 等）与 `.blink/db/blink.db` 中的结构化伴读批注和只增伴读问答（M6 `raw_annotations` / `raw_marginalia_turns`） | `.blink/index/fts.db`、`.blink/cache/`、`file_links`/`file_tasks` 派生表，以及外置 AI（CLI/MCP）或可选直连 AI 产出的意图标签、语音逐字稿与整理稿、书页 OCR 引文、待办候选、整理提案、回响、双表面 HTML 综述与原则候选 |
| 写入主体 | 用户本地编辑/改名/移动（`VaultFileWriter`）、文件级同步应用他端用户编辑、经用户预览确认执行的 AI 整理提案，以及 M6 纯 Dart 后台 Isolate 确定性文档解析与只增不改伴读轮次 | 派生引擎（`FileDerivationEngine`）与外置 AI 派生仓储（`FileVaultExternalAiRepository`，对用户原文文件与伴读批注零静默修改接口），及用户对原则候选/待办候选/整理提案的确认操作 |
| 可变与删除策略 | 严禁任何 AI 流程静默覆写、润色替换或删除；应用内删除与同步收到的删除移入 `.blink/trash/` 永久保留（不设自动清理期限，仅经用户手动还原、单条彻底删除或二次确认清空回收站后移除，见 [DEC-034](../decisions.md#dec-034)）；所有文本版本写入 `.blink/history/` | 允许随时一键清空并重建 `.blink/index/fts.db`、`.blink/cache/`、`file_links`/`file_tasks` 与 `ai_*`（及 M8 `insights/`）而不损失任何原文正本 |
| 隐私隔离 | 依据正文 `#private`、私密文件夹标记 `.blink-private`、私密笔记引用关系与 `file_privacy` 粘滞状态判定；外置 AI、外部删改、后台处理与多端同步绝不自动降级，仅允许用户界面显式传参 `allowPrivacyDowngrade = true` 主动取消私密状态并产生 `privacy.downgrade` 迁回常规区（[DEC-034](../decisions.md#dec-034)、[文件即正本 §8](file-vault.md#privacy)） | 严格继承源文件/记录密级，配 `v_normal_*` 只读视图与分离 `fts_normal` / `fts_private` 物理阻断跨密级混排召回（`INV-03`） |

### 1.2 文件正本核心元数据与后续伴读结构化实体

跨端业务主键统一采用离线生成的 **RFC 9562 UUIDv7**（存为规范 36 位小写 `TEXT`，天然按毫秒时间序排序且零多端碰撞）；JSON 字段存为带 `CHECK(json_valid(col))` 约束的 `TEXT`，时间戳采用带时区偏移或 UTC ISO-8601：

| 表名 | 核心列与 SQLite 类型契约 | 约束与职责说明 |
| --- | --- | --- |
| `vault_files`（已实现） | `file_id TEXT PK`、`rel_path TEXT`、`local_rel_path TEXT`、`os_rel_path TEXT`、`canonical_key TEXT`、`kind TEXT`、`ext TEXT`、`byte_size INTEGER`、`mtime_ms INTEGER`、`content_sha256 TEXT`、`title TEXT`、`created_at TEXT`、`first_seen_at TEXT`、`deleted_at TEXT NULL` | Format 2 文件身份正本索引（重建 FTS 索引不清空）：维护跨平台路径与 `canonical_key`、文件移动身份跟随、创建时间与媒体/笔记类型元数据（详见[文件即正本 §4](file-vault.md#index)） |
| `file_privacy`（已实现） | `file_id TEXT PK`、`privacy_level TEXT NOT NULL`（`normal` \| `private`）、`sources_json TEXT`、`sticky INTEGER NOT NULL`、`updated_at TEXT`、`hlc_ts TEXT` | 粘滞私密状态表（重建 FTS 不清空，随 `VACUUM INTO` 备份并经同步分发）：记录 `tag` / `folder` / `referenced` / `sticky` 来源，外部改动与同步绝不自动降级 |
| `file_revisions`（已实现） | `id TEXT PK`、`file_id TEXT FK`、`sha256 TEXT`、`byte_size INTEGER`、`seen_at TEXT`、`origin TEXT`（`app` \| `external` \| `sync`）、`device_id TEXT` | 文本文件版本历史元数据（正文去重存于 `.blink/history/<sha256[0:2]>/<sha256>`），支撑差异对比、历史恢复与外部改动一键撤销 |
| `file_tasks` 与 `file_task_plans`（已实现） | `file_tasks`：`file_id`、`line_index`、`status`（`open` \| `done` \| `deferred` \| `dropped`）、`text`、`fingerprint`、`privacy_level`；`file_task_plans`：`file_id`、`fingerprint`、`focus_date` | 从 Markdown 正文 `- [ ]`/`- [x]`/`- [>]`/`- [-]` 派生的柔性待办清单（配 `v_normal_file_tasks` 隔离视图）与跨行号变动稳定保留的聚焦日期规划表；勾选直接原子写回源文件并联动同步 |
| `file_links` 与 `file_drafts`（已实现） | `file_links`：`src_file_id`、`target_kind`、`target_path_or_id`、`anchor`、`display_text`；`file_drafts`：`file_id`、`rel_path`、`draft_md`、`base_sha256`、`updated_at` | `file_links` 支撑双链/相对路径链接解析、反链与改名批量联动；`file_drafts` 承担 `< 16 ms` 零等待崩溃恢复草稿槽（校验 `base_sha256` 防止覆盖外部修改） |
| `raw_sources`（待实现，M6） | `id TEXT PK`、`file_id TEXT NULL`、`source_kind TEXT`（`web_article` \| `epub` \| `pdf` \| `book_record`）、`title TEXT`、`authors_json TEXT`、`origin_url TEXT NULL`、`cover_rel_path TEXT NULL`、`ast_version INTEGER NOT NULL DEFAULT 1`、`ingest_state TEXT`（`queued` \| `parsing` \| `ready` \| `failed`）、`ingest_error TEXT NULL`、`text_layer TEXT NOT NULL DEFAULT 'not_applicable'`（`embedded` \| `missing_ocr` \| `not_applicable`）、`capture_method TEXT`、`captured_at_ms INTEGER NULL`、`raw_share_text TEXT NULL`、`reading_progress_json TEXT`、`privacy_level TEXT NOT NULL`、`revision INTEGER`、`hlc_ts TEXT`、`created_at TEXT`、`updated_at TEXT`、`deleted_at TEXT NULL` | 书库与稍后读文献元数据正本，关联数据文件夹中的真实原书 `.pdf`/`.epub` 或网页文章文件（`file_id`）；扫描无文本层 PDF 标 `missing_ocr`，网页受限标 `ingest_error`（如 `needs_interactive_clip` / `anti_bot_or_paywall`，`INV-11`）；M6 开工前按[文件即正本设计](file-vault.md#goals)核定细部字段 |
| `raw_source_chapters`（待实现，M6） | `source_id TEXT`、`chapter_id TEXT`（联合主键）、`order_index INTEGER`、`chapter_title TEXT`、`ast_json TEXT NOT NULL`、`plain_text_len INTEGER`、`ast_sha256 TEXT` | 存放纯 Dart 后台 Isolate 归一化产出的确定性双轨章节块级 AST（`plain_text` + 经 `packages/blink_sanitizer` 净化的 `html_sanitized`；网页长文为单章 `ch-001`，EPUB 按脊柱分章；配 `v_normal_chapters` 只读隔离视图） |
| `raw_annotations`（待实现，M6） | `id TEXT PK`、`source_id TEXT FK`、`file_id TEXT NULL`、`anchor_kind TEXT`（`ast_range` \| `pdf_bbox` \| `book_page`）、`anchor_json TEXT NOT NULL`、`quoted_excerpt TEXT NOT NULL`、`note_md TEXT NOT NULL`、`style_token TEXT`、`anchor_status TEXT`（`exact` \| `reanchored` \| `orphan`）、`privacy_level TEXT NOT NULL`、`revision INTEGER`、`hlc_ts TEXT`、`created_at TEXT`、`updated_at TEXT`、`deleted_at TEXT NULL` | 阅读划词高亮与上下文边注正本（`note_md` 采用 BFM v1）；一旦所属 `raw_sources` 或文件为 `private`，本表强制继承 `private` |
| `raw_marginalia_turns`（待实现，M6） | `id TEXT PK`、`annotation_id TEXT FK`、`turn_index INTEGER`、`role TEXT`（`user` \| `assistant`）、`content_md TEXT NOT NULL`、`model_id TEXT NULL`、`privacy_level TEXT NOT NULL`、`created_at TEXT` | 永久保存围绕某处高亮摘录展开的就地伴读问答上下文（[DEC-010](../decisions.md#dec-010)），只增不改，绝不修改 `raw_annotations.note_md` |

### 1.3 派生智能层核心实体（`ai_*`）、隔离 `.blink/index/fts.db` 与同步辅助表

| 表名 | 核心列与索引契约 | 派生语义与重建规则 |
| --- | --- | --- |
| `ai_entry_enrichments`（待实现，M7～M8） | `target_file_id TEXT PK`、`intent_tags_json TEXT`、`matched_source_ids_json TEXT`、`verbatim_transcript_text TEXT NULL`、`clean_transcript_md TEXT NULL`、`ocr_extracted_quote TEXT NULL`、`model_id TEXT`、`source_agent TEXT`、`privacy_level TEXT NOT NULL`、`computed_at TEXT` | 承载外置 AI（CLI/MCP）或直连 API 写入的分类标签、书目关联、语音原始逐字稿 `verbatim_transcript_text`、去口头禅整理稿 `clean_transcript_md` 与书页 OCR 识别引文；界面默认展示整理稿并保留一键展开逐字稿与回放原录音 |
| `ai_proposals`（待实现，M7） | `id TEXT PK`、`proposal_kind TEXT`（`move` \| `rename` \| `create_folder` \| `tag` \| `create_note`）、`payload_json TEXT`、`rationale_md TEXT`、`status TEXT`（`pending` \| `applied` \| `dismissed`）、`privacy_scope TEXT NOT NULL`、`model_id TEXT`、`computed_at TEXT` | 承载外置 AI 通过 CLI/MCP 提交的文件整理提案；绝不直接改动用户文件，经用户在应用内预览差异确认后原子执行并记入版本历史，整批可撤销（[文件即正本 §7](file-vault.md#ai)） |
| `ai_task_candidates`（待实现，M7） | `id TEXT PK`、`origin_type TEXT`（`file` \| `annotation`）、`origin_id TEXT`、`title TEXT NOT NULL`、`rationale_md TEXT`、`suggested_focus_date TEXT NULL`、`status TEXT`（`pending` \| `accepted` \| `dismissed`）、`privacy_level TEXT NOT NULL`、`model_id TEXT`、`computed_at TEXT` | 统一承载外置或直连 AI 从小记、笔记与批注中识别出的柔性待办候选，仅在用户确认后写入对应文件或待办清单，绝不静默篡改用户原文 |
| `ai_echo_links`（待实现，M7） | `id TEXT PK`、`subject_type TEXT`、`subject_id TEXT`、`echo_owner_type TEXT`、`echo_owner_id TEXT`、`similarity REAL`、`relation_kind TEXT`（`resonance` \| `contrast` \| `evolution`）、`reason_md TEXT`、`privacy_scope TEXT NOT NULL`、`model_id TEXT`、`computed_at TEXT` | 由外置 AI 写入的“跨时空观点回响”关联边（语义向量检索交由外置 AI 自持；若未来开启离线语义检索，可按需在 `.blink/index/vectors.db` 增加纯 Dart Isolate `Int8List` 量化扫描，不影响本表） |
| `ai_syntheses`（待实现，M7） | `id TEXT PK`、`synth_kind TEXT`（`morning_brief` \| `evening_reconcile` \| `weekly_review` \| `book_synthesis` \| `topic_page` \| `chat_summary`）、`period_key TEXT`、`target_source_id TEXT NULL`、`title TEXT NOT NULL`、`privacy_scope TEXT`（`normal_only` \| `local_with_private`）、`render_surface TEXT NOT NULL`（`surface1_native` \| `surface2_sandbox`）、`summary_md TEXT NOT NULL`、`view_html TEXT NOT NULL`、`artifact_html TEXT NULL`、`citations_json TEXT NOT NULL`、`model_id TEXT`、`source_agent TEXT`、`computed_at TEXT` | 双表面高表现力综述与整页产物：必含可检索 `summary_md` 与 Surface 1 原生回退/预览 `view_html`，当 `render_surface = 'surface2_sandbox'` 时额外携带经 `packages/blink_sanitizer` 净化的整页 `artifact_html`；入库时强制校验全部 `<blink-ref>` 与 `citations_json` 命中当前 `privacy_scope` 真实原文 ID |
| `ai_user_principles`（待实现，M7） | `id TEXT PK`、`topic_slug TEXT`、`statement_md TEXT NOT NULL`、`view_html TEXT NULL`、`status TEXT`（`candidate` \| `confirmed` \| `superseded` \| `rejected`）、`evidence_ids_json TEXT NOT NULL`、`supersedes_id TEXT NULL`、`privacy_level TEXT NOT NULL`、`updated_at TEXT` | 个人认知与原则演进账本；外置/内置 AI 仅允许写入 `status = 'candidate'`，仅用户确认后升格 `confirmed`，演进时经 `supersedes_id` 链接旧条目 |

**隔离全文索引库（`.blink/index/fts.db`）与同步辅助表**：

- **`.blink/index/fts.db`（零扩展 CJK FTS5）**：拆分为 `fts_normal` 与 `fts_private` 两张 FTS5 虚表并配 `fts_doc_map`（按 `rowid` 快速删除更新），采用 SQLite 内置 **`tokenize = 'unicode61 remove_diacritics 2'`** 配合 `packages/blink_core` 确定性 CJK 字符分隔预分词器 `cjkFtsPretokenize(bfmToPlainText(...))`（遍历 `.runes` 在中日韩表意文字与假名/谚文两侧插入空格、保持拉丁字母与数字连续词完整，查询端经 `buildSafeFtsMatchQuery` 对连续汉字转为相邻短语查询如 `"系 统 思 考"`），在五端与 `dart build cli` 零外部扩展支持单字、双字、长词及中英混排 BM25 检索，并使 `.blink/db/blink.db` 保持轻量、`VACUUM INTO` `< 1 s`。
- **同步与按需缓存辅助表**：`sync_oplog`（全局单调 `seq_id INTEGER PRIMARY KEY AUTOINCREMENT` + 因果字段 `device_id`、`client_op_id`、`hlc_ts`、`entity_layer`、`op_origin`、`payload_json`）、`outbox_ops`（端侧离线待推队列）、`sync_devices`（仅存配对设备令牌的 `SHA-256` 哈希）、`sync_state`（直连游标与 WebDAV/S3 `v3/` 分段水位线）、`sync_conflicts`（双本冲突裁定记录）、`sync_notices`（超限跳过等诚实通知）、`file_download_state`（移动端大体积媒体与电子书按需下载与释放状态，`INV-12`）。

<a id="bfm"></a>
## 2. BLINK 扩展 Markdown（BFM v1）内容模型与检索降解

为兼顾日常在 BLINK 内部高效记录与阅读的表达力、移动端 0ms 中文输入法稳定性及十年后脱离软件的纯文本可读性，手写原文层（数据文件夹内 `.md` 小记与笔记文件，以及 M6 `raw_annotations.note_md`）统一采用 **BFM v1**（[DEC-024](../decisions.md#dec-024)、[DEC-037](../decisions.md#dec-037)）。全仓仅由纯 Dart 单一解析包 **`packages/blink_core`**（基于官方 `package:markdown 7.3.1`，BSD-3-Clause，零 Flutter 依赖）统一解析，彻底消除跨语言解析漂移，并由 `packages/blink_core/test/fixtures/bfm_conformance.json` 黄金夹具在 `dart test` 门禁校验。

**语法基线**：CommonMark + GFM（标题、粗斜体、删除线、列表、引用、围栏代码块、管道表格、链接、分隔线），并在 `packages/blink_core` 内补齐 **CJK 友好强调边界规则**（对齐 CommonMark `#650` 提案，修复 `这是**“中文”**测试` 与 `**结论。**下句` 无空格紧邻全角标点时强调不闭合的缺陷）。用户手写原始 HTML 仅放行 `<details>` / `<summary>`，其余尖括号标签均在解析期转义，杜绝输入层注入。

### 2.1 BFM v1 九项克制扩展语法契约

| 类别 | BFM v1 语法 | 编译语义 HTML 目标（进入 `BlinkHtmlWidgetFactory`） | `bfm_to_plain_text()` 索引提取规则 |
| --- | --- | --- | --- |
| **1. 链接与引用** | 文件双链与嵌入：`[[文件名]]`、`[[路径/文件名\|显示名]]`、`![[附件/图.png]]`（相对库根目录，兼容通用 Markdown 工具）<br>结构化伴读/派生引用：`[[entry:<uuidv7>\|显示标题]]`、`[[ann:<uuidv7>\|批注名]]`、`[[book:<uuidv7>\|《书名》]]`、`[[book:<uuidv7>#p42\|P.42]]`、`[[book:<uuidv7>#ch-003/b-0001-9f2a1c04\|§3]]` | `<blink-ref id="<uuid>" kind="entry\|annotation\|source" anchor="...">Label</blink-ref>`（文件双链按相对路径/唯一短名解析，无前缀时 `kind="title_query"`，绝不静默改写原文） | 仅保留显示标题 / 文件名 / `《书名》`，剥离 UUID 与 `#anchor`；关系边写入 `file_links` |
| **2. 层级标签** | `#标签`、`#parent/child`（Unicode 中英文/数字/`_`/`-`） | `<blink-tag name="parent/child">#parent/child</blink-tag>` | 保留语义词 `parent child` 入 FTS5；忽略 URL 片段、十六进制色值与代码内 `#` |
| **3. 隐私边界令牌** | `#private`（大小写不敏感独立词边界） | `<blink-tag name="private" data-privacy="private">🔒 #private</blink-tag>` | **从检索正文剥离**，置 `privacy_level = 'private'`（`INV-03`；同步与 AI 路径绝不自动降级，仅用户界面主动取消私密时一并移除正文独立 `#private` 标签并经 `allowPrivacyDowngrade = true` 迁回常规区） |
| **4. 内生待办** | `- [ ]`（`open`）\| `- [x]`（`done`）\| `- [>]`（`deferred`）\| `- [-]`（`dropped`） | `<li class="task-item" data-task-status="open\|done\|deferred\|dropped">...</li>` | 剥离复选符号，正文入 FTS5，同步映射 `file_tasks` |
| **5. 书目与时间绑定** | `@book:<uuidv7>\|《书名》`（可选 `#p84`/`#ch-003`）<br>`@t[14:25]` 或 `@t[01:12:08]` | `<blink-ref id="<uuid>" kind="source" anchor="..." data-bind="context">《书名》</blink-ref>`<br>`<blink-time sec="865">14:25</blink-time>` | `@book:` 保留书名并写入 `source_ref_id`；`@t[...]` 从语义正文剥离，供语音跳转 |
| **6. 提示块（Callout）** | `> [!note\|insight\|tension\|quote\|warning] 标题`<br>折叠态：`> [!insight]- 标题`（默认收起）/ `> [!insight]+` | `<aside class="callout callout-insight">...</aside>` 或 `<details class="callout callout-insight"><summary>标题</summary>...</details>` | 剥离 `[!insight]` 标记，保留标题与正文 |
| **7. 折叠块** | `:::fold 折叠标题`<br>`内容...`<br>`:::`（兼容 `<details><summary>`） | `<details><summary>折叠标题</summary>...</details>` | 剥离 `:::fold` 围栏，保留标题与内容 |
| **8. 高亮与脚注** | `==重点高亮==`<br>`正文[^1]` + `[^1]: 注释` | `<mark>重点高亮</mark>`<br>`<sup><a href="#fn-1">[1]</a></sup>` + `<section class="footnotes">` | 剥离 `==` 与角标，脚注正文归入末尾可检索段落 |
| **9. 可选数学与只读 AI 嵌入槽** | 数学（v1 保留语法，M6/LOOP 可选原生排版）：`$E=mc^2$`（严格非空白边界，不误触 `$5`）/ `$$...$$`<br>AI 只读嵌入槽：`![[ai:<uuidv7>\|可选说明]]` | `<blink-math display="inline\|block">...</blink-math>`<br>`<blink-embed kind="ai" id="<uuid>">可选说明</blink-embed>` | 数学剥离 `$` 保留表达式；**`![[ai:...]]` 严禁把 AI 生成内容混入原文层 FTS/向量块**，仅登记指针边，防止派生反馈污染与守护 `INV-01`/`INV-09` |

**手写原文与外置/直连 AI 产物的不可逾越边界（`INV-01` & `INV-03`）**：

- 用户点击“将 AI 卡片钉入日记”时，仅由客户端在对应 Markdown 原文文件中写入不可变指针 `![[ai:<uuidv7>|说明]]`（绝不拷贝 AI HTML 正文进原文层）；若派生层清空重建（`INV-09`），原文分毫不损，渲染层显示非破坏占位提示。
- 跨隐私引用保护：当 `normal` 文件引用私密文件或 `![[ai:<private_uuid>]]` 时，`normal_only` MCP/CLI 查询、直连常规模型上下文与常规导出均**绝不解引用**私密目标，统一脱敏为 `[private-ref]` / `[标题 (私密条目)]`。

<a id="document-ast"></a>
## 3. 统一文档块级 AST 与伴读批注锚点

网页剪藏长文与重排式 EPUB 统一在纯 Dart 后台 Isolate 中由 `package:html 0.15.7`（CJK Readability + SSRF 防护）、`package:archive 4.6.0`（Zip-Slip/Zip-Bomb 防护）、`package:xml 7.1.0` 与 `packages/blink_sanitizer` 归一化为 **`ast_version: 1` 双轨文档块级 AST**，交由客户端 `super_sliver_list` + `flutter_widget_from_html_core` + `fwfh_svg` + `SelectableRegion` 五端纯原生渲染（[DEC-023](../decisions.md#dec-023)、[DEC-024](../decisions.md#dec-024)）。

### 3.1 统一章节双轨块级 AST JSON 结构（`plain_text` + `html_sanitized`）

- **双轨字段分工**：每个内容块同时携带归一化纯文本 `plain_text`（按 `html_sanitized` 的 DOM 文本节点先序拼接生成，供确定性 `block_id` 哈希、`ast_range` 码点锚定与 `.blink/index/fts.db` 检索）与经 `packages/blink_sanitizer` 净化的语义 HTML 片段 `html_sanitized`（保留 `rowspan`/`colspan` 跨行列合并表格、提示框 `<aside class="callout">`、折叠块 `<details>`、上下标 `<sub>`/`<sup>`、东亚注音 `<ruby><rt>` 及行内强调）。
- **确定性 `block_id` 生成规则**：对章节内第 `i` 个顶层块（从 `0` 起计），取其归一化 `plain_text`（图像块取 `blob_sha256`）计算 `SHA-256` 前 8 位十六进制，编码为 `b-<4位零填充序号>-<hash8>`（如 `b-0014-9f2a1c04`）。
- **Dart `.runes` Unicode 标量码点统一度量衡（`INV-10`）**：Dart 的 `String.length` 按 UTF-16 代码单元计数（生僻汉字 CJK 扩展 B 区与 Emoji 代理对占 2 单元），因此所有 `offset` 一律定义为块内 `plain_text` 的 **Unicode 标量值索引（`.runes`，从 `0` 起计，左闭右开 `[start, end)`）**。`packages/blink_core` 统一提供经测试验证的 `codePointToUtf16Index()` 与 `utf16ToCodePointIndex()`（结合 `package:characters 1.4.1`），由解析器与 `SelectableRegion` 选区映射共用，彻底消除代理对与内联标签导致的划词漂移。

```json
{
  "ast_version": 1,
  "source_id": "019349c8-7c10-7b22-9a11-4058c2e90101",
  "chapter_id": "ch-003",
  "order_index": 2,
  "chapter_title": "第三章 记忆的外部化与工具边界",
  "blocks": [
    {
      "block_id": "b-0000-3c81e04a",
      "type": "heading",
      "level": 2,
      "plain_text": "第三章 记忆的外部化与工具边界",
      "html_sanitized": "<h2>第三章 记忆的外部化与工具边界</h2>"
    },
    {
      "block_id": "b-0001-9f2a1c04",
      "type": "paragraph",
      "plain_text": "真正持久的笔记系统首先必须尊重原始语境，而不是强迫作者在灵光闪现的那一秒先去发明分类目录。",
      "html_sanitized": "<p>真正持久的笔记系统首先必须尊重<strong>原始语境</strong>，而不是强迫作者在灵光闪现的那一秒先去发明分类目录。</p>"
    },
    {
      "block_id": "b-0002-5e94a110",
      "type": "table",
      "plain_text": "层级\t载体格式\t核心约束\n采集层\tBFM v1\t0ms 录入与原文只读\n阅读与综述层\t双表面受控 HTML\t纯 Dart 白名单净化与主题令牌绑定",
      "html_sanitized": "<table><thead><tr><th>层级</th><th>载体格式</th><th>核心约束</th></tr></thead><tbody><tr><td>采集层</td><td>BFM v1</td><td>0ms 录入与原文只读</td></tr><tr><td>阅读与综述层</td><td>双表面受控 HTML</td><td>纯 Dart 白名单净化与主题令牌绑定</td></tr></tbody></table>"
    },
    {
      "block_id": "b-0003-71d0b512",
      "type": "image",
      "plain_text": "",
      "html_sanitized": "<figure><img src=\"blink-blob://e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855\" alt=\"认知循环示意\"><figcaption>图 3-1 瞬时采集与外置 AI 整合</figcaption></figure>",
      "blob_sha256": "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
      "width": 1280,
      "height": 720,
      "alt": "认知循环示意",
      "caption": "图 3-1 瞬时采集与外置 AI 整合"
    }
  ]
}
```

受支持的顶层 `block.type` 集合为：`heading`（`level: 1..6`）、`paragraph`、`blockquote`、`callout`、`code_block`（`language`、`plain_text`）、`list_item`、`image`（`blob_sha256`、`width`、`height`、`alt`、`caption`）、`table`（完整支持 `thead`/`tbody` 与 `rowspan`/`colspan`）、`footnote_def` 与 `thematic_break`。书内跳转统一归一化为 `blink-anchor://<chapter_id>#<block_id>`，内嵌图片统一重写为 `blink-blob://<sha256>`。

### 3.2 上下文伴读批注锚点契约（`anchor_json`）与重锚保底

1. **长文与 EPUB 块区间锚点（`anchor_kind = "ast_range"`）**：支持单段内与跨连续块划词，携带前后各 32 个 Unicode 标量码点的上下文指纹：

```json
{
  "kind": "ast_range",
  "chapter_id": "ch-003",
  "start": { "block_id": "b-0001-9f2a1c04", "offset": 15 },
  "end": { "block_id": "b-0001-9f2a1c04", "offset": 19 },
  "quote": {
    "exact": "原始语境",
    "prefix": "真正持久的笔记系统首先必须尊重",
    "suffix": "，而不是强迫作者在灵光闪现的那一秒"
  }
}
```

2. **PDF 归一化几何锚点（`anchor_kind = "pdf_bbox"`）**：客户端 `pdfrx` / `pdfrx_engine` 将 PDF 原生左下角原点坐标统一转为**页面左上角 `(0, 0)`、宽高归一化至 `[0.0, 1.0]` 闭区间**的与分辨率无关矩形数组：

```json
{
  "kind": "pdf_bbox",
  "page_index": 41,
  "coord_space": "top_left_normalized_0_1",
  "rects": [
    { "x": 0.1420, "y": 0.3185, "w": 0.7150, "h": 0.0238 },
    { "x": 0.1420, "y": 0.3460, "w": 0.4210, "h": 0.0238 }
  ],
  "page_char_range": [184, 239],
  "quote": {
    "exact": "Externalized memory must outlive the application binary."
  }
}
```

3. **三级确定性重锚与防丢保底（`INV-10`）**：一级精确命中 `chapter_id + block_id + offset` 且子串等于 `quote.exact`（`exact`）；二级按同章 `quote.exact` 与前后 32 码点上下文最长公共子串唯一命中后更新坐标（`reanchored`）；三级无法唯一定位时置 `orphan`，在章节及全书批注栏顶部/末尾显式展示 `quoted_excerpt`、手写批注与伴读轮次，绝不静默丢弃。

<a id="generative-html"></a>
## 4. 双表面高表现力 HTML、纯 Dart 净化器与锁定 `<blink-*>` 标签契约

由纯 Dart 共享包 **`packages/blink_sanitizer`**（基于 `package:html 0.15.7` HTML5 树重建 + ~400 行自研 W3C CSS Syntax L3 词法白名单编译器 + `<blink-ref>` 数据库存在性与密级校验，被 Flutter 应用与 `dart build cli` CLI/MCP 共同调用）与客户端双表面渲染器共同执行 `INV-13`（视觉映射见[界面规范](../ui.md#semantic-html)）：

### 4.1 双表面枚举（`render_surface`）与净化边界

| 渲染表面 | 枚举值与存储列 | 渲染引擎与适用场景 | 净化配置与安全硬红线（`INV-13`、`INV-03`） |
| --- | --- | --- | --- |
| **Surface 1（行内原生卡片与阅读块）** | `surface1_native`<br>存储列：`view_html`（AI 卡片 / Surface 2 降级回退）及 `html_sanitized`（阅读块） | 五端 100% 纯 Flutter 原生组件树：`flutter_widget_from_html_core 0.17.4` + `fwfh_svg 0.16.1` + `fl_chart 1.3.1` + `BlinkHtmlWidgetFactory`；专用于时间流、伴读正文、边注轨与轻综述卡片（60/120fps，零 WebView 内存开销） | HTML5 DOM 重建放行结构语义标签、`rowspan`/`colspan`、`<details>`/`<summary>`、`<mark>`、纯几何内联 `<svg>` 及下表 Surface 1 原生 `<blink-*>` 组件；剥离 `<script>`/`<iframe>`/`<foreignObject>`/SMIL/`on*`/外链与硬编码字面色值 |
| **Surface 2（整页沙盒 HTML 视图）** | `surface2_sandbox`<br>存储列：`artifact_html`（必配 `view_html` 作为预览卡片与回退） | 按需在独立全屏/详页打开的零 JS 离线沙盒视图（Win/macOS/Android/iOS 用 `flutter_inappwebview 6.1.5`；Linux 用 `desktop_webview_window 0.4.3` 动态链接系统 `libwebkit2gtk-4.1-0` + `libsoup-3.0-0`，[DEC-026](../decisions.md#dec-026)，缺库自动降级 Surface 1）；承接复杂 CSS Grid / Flexbox / 渐变 / 完整 SVG 杂志页 | 在 DOM 净化基础上放行受控 `<style>` 块（经 W3C CSS Syntax L3 词法器过滤，彻底阻断 `url(...)` 含大小写与 `\75 rl` 十六进制转义、`@import`、`expression()` 及硬编码前背景色，仅允许 `var(--blink-*)` 宿主主题变量）；叠加浏览器强制离线 CSP `default-src 'none'; script-src 'none'; style-src 'unsafe-inline'; img-src blink-blob: data:; font-src 'self' data:`、无痕模式及外部网络硬拦截 |
| **网页原貌快照（`SanitizeProfile.webSnapshot`，M6/M8）** | `web_snapshot`<br>存储位置：数据文件夹中的离线 HTML 原件（与清晰 AST 共存） | 复用 Surface 2 零 JS 离线沙盒按需查看网页原始排版与视觉快照（独立于 AI 卡片，不强求覆写外部网页字面配色） | 同样 100% 物理剥离 `<script>`/`<iframe>`/`<base>`/`<meta refresh>`/`on*`/外链 `url(http...)`/`@import` 及 `<blink-*>` 自定义标签，图像仅放行本库媒体协议与安全栅格 `data:image/*`（硬拒 `data:image/svg+xml`），允许保留外部网页无害静态布局与配色并强制注入离线 `default-src 'none'` CSP（细则见[网页剪藏净化设计](../research/2026-11-28-web-clipper-and-share.md#data-and-storage)） |

**结构化入库诊断（External-AI 自修复闭环）**：外置 AI 通过 CLI/MCP 调用 `blink_validate_html` 或 `blink_publish_synthesis` 时，`packages/blink_sanitizer` 同步返回结构化错误/告警码（`E_DISALLOWED_TAG`、`E_CSS_URL_BLOCKED`、`E_RAW_COLOR_LITERAL`、`E_BROKEN_BLINK_REF`、`E_PRIVACY_SCOPE_VIOLATION`、`W_SURFACE1_SVG_TEXT`），拒绝不合规 HTML 并指导外置 AI 立即自修。

### 4.2 锁定自定义 `<blink-*>` HTML 标签与生产者契约

本表为 `packages/blink_core`（BFM 编译器）、`packages/blink_sanitizer`、`BlinkHtmlWidgetFactory` 与外置 `blink-html-card-author` 技能共用的唯一权威契约：

| 自定义标签 | 允许属性与校验规则 | 允许生产者 | 子节点约束 | Surface 1 渲染 / Surface 2 与导出映射 |
| --- | --- | --- | --- | --- |
| **`<blink-ref>`** | `id`（除 `title_query` 外必填：小写 UUIDv7）；`kind`（必填枚举：`entry` \| `annotation` \| `source` \| `title_query`）；`anchor`（可选：`^p[1-9][0-9]*$` 或 `^ch-[a-zA-Z0-9_-]+(?:/b-[0-9]{4}-[0-9a-f]{8})?$`）；`data-bind`（可选 BFM 专用：`context`） | **用户 BFM** 与 **AI 派生视图**（共享） | 仅纯文本标签（剥离嵌套 HTML） | Surface 1：`InlineCustomWidget` 溯源胶囊 → 唤起原文预览浮层/半屏抽屉；Surface 2：编译为 `<a class="blink-ref" href="blink-ref://<kind>/<id>?anchor=...">` 由导航拦截原生回跳（零 JS）；导出：标准相对 `.md` 链接 |
| **`<blink-embed>`** | `kind`（必填枚举：`ai`）；`id`（必填小写 UUIDv7，指向 `ai_syntheses` / `ai_user_principles`） | **仅用户 BFM**（**严禁**外置 AI 输出，杜绝递归嵌入循环） | 仅纯文本说明 | Surface 1 目标：行内渲染 `surface.aiDerived` 只读卡；Surface 2 目标：行内渲染紧凑预览横幅 + “打开完整页面”按钮；导出：`> ✦ AI 派生视图：[说明](../../insights/<path>.html)（[纯文本摘要](../../insights/<path>.md)）` |
| **`<blink-tag>`** | `name`（必填 1～64 字符路径，无空白/控制符）；`data-privacy`（仅当 `name == "private"` 时输出 `private`） | **仅用户 BFM** | 仅纯文本 `#<name>` | 原生标签胶囊（私密态采用 `privacy.private` 青绿锁标）；原文直接保留 `#<name>` |
| **`<blink-time>`** | `sec`（必填非负整数 `^[0-9]{1,7}$`） | **仅用户 BFM** | 仅纯文本 `mm:ss`/`hh:mm:ss` | `tabular-nums` 时间胶囊（语音条点击跳转播放进度）；降级导出为行内代码 `` `14:25` `` |
| **`<blink-math>`** | `display`（必填枚举：`inline` \| `block`） | **用户 BFM** 与 **AI 派生视图**（共享） | HTML 转义后的纯 LaTeX 文本 | M3～M6 呈现等宽 `<code class="math">`；可选后续接入纯 Dart 原生公式排版（`val_latex_flutter` / `flutter_math_fork_fork`）；原文保留 `$...$` / `$$...$$` |
| **`<blink-grid>` / `<blink-card>` / `<blink-metric>` / `<blink-timeline>` / `<blink-compare>` / `<blink-chart>`** | 受控布局与数据属性（如 `cols`、`tone`、`label`、`value`、`chart-type`、`data-json` 经严格数值/结构校验） | **仅 AI Surface 1 `view_html`**（不从用户手写 BFM 解析） | 按对应原生组件子结构约束 | 由 `BlinkHtmlWidgetFactory` 直接映射为自适应双栏 Bento 网格、指标卡、演进时间轴、对比卡与原生 `fl_chart` 图表（零 WebView、动态绑定三态主题令牌） |

<a id="sync"></a>
## 5. 全方案文件级多端同步（协议 v3，`SyncTransport`）、冲突保护与 AI 综述导出

### 5.1 统一因果 OpLog 信封与协议 v3 双通道

无论写入来自端侧 UI、外部文件改动监视器、桌面端内嵌同步服务，还是后续外置 CLI/MCP 写入 `ai_*`（桌面在线走 loopback IPC，桌面离线退回 `BEGIN IMMEDIATE` WAL），均落入 `.blink/db/blink.db` 的 `sync_oplog` 表并携带统一的因果操作信封 `(device_id, client_op_id, hlc_ts, base_revision, entity_layer, op_origin, payload_json)`。全端（桌面端、移动端与无头 `blink_cli`）统一采用 **Format 2 文件级同步协议 v3（`X-Blink-Protocol: 3`）**，不再兼容旧协议 v2（[DEC-037](../decisions.md#dec-037)、[DEC-040](../decisions.md#dec-040)，载荷与文件冲突细则见[文件即正本 §9](file-vault.md#sync)）：

- 端侧编辑先在 `< 16 ms` 写入草稿槽并后台原子落盘用户文件，同时写入本地 `outbox_ops`（`INV-04`）；
- 在同一 `SyncTransport` 抽象下提供两种互补通道（[DEC-023](../decisions.md#dec-023)、[DEC-032](../decisions.md#dec-032)），用户可按每个数据文件夹独立配置单选或混用：

```text
[五端本地文件操作 (file.put/move/delete/folder.*/privacy.downgrade) 与结构化表操作]
         │
         ▼
[原子落盘 + .blink/db/blink.db outbox_ops (UUIDv7 client_op_id + hlc_ts)]
         │
         ├──────────────────────────────────────────────┐
         ▼                                              ▼
[通道 A：直连纯 Dart FileDirectShelfServer (协议 v3)]  [通道 B：端到端加密 WebDAV / S3 异步中继 (v3/)]
- 桌面端内嵌 shelf 1.4.3 + shelf_router 1.1.5          - 面向主力电脑休眠时的手机异步同步
- 局域网 mdns_dart (MIT) 自动发现 → Tailscale          - 永不上传活态 .blink/db/blink.db！
- 同源 dart build cli 无头 blink sync serve (协议 v3)    仅按设备前缀追加不可变密文分段：
- X-Blink-Protocol: 3、强幂等 push + 单调 seq_id pull    v3/oplogs/<device_id>/<batch_uuidv7>.enc
- 内容按 sha256 校验 Range 断点续传 + SSE 实时唤醒       v3/blobs/<hmac_id>.enc
                                                       - cryptography 2.9.0 XChaCha20-Poly1305 AEAD + HKDF
                                                       - 纯 Dart WebDAV / S3 SigV4 (dart:io + xml 7.1.0)
                                                       - 按 (hlc_ts, device_id, client_op_id) 确定性因果重放
                                                       - 默认开启“禁止通过 WebDAV/S3 中继 #private”物理过滤开关
```

**端到端加密（E2EE）与 `#private` 边界（通道 B）**：

- 主同步密钥（Vault Sync Master Key）与设备同步令牌、WebDAV/S3 凭据全部仅保存于各设备 OS 原生安全密钥库（Windows DPAPI `<dataRoot>/credentials/*.dpapi`、Android Keystore AES-256-GCM `<noBackupFilesDir>/blink[-dev]/credentials/*.enc`，按 `vault_id` 独立分域，`INV-08`），通过本地配对或可打印恢复码在设备间安全导入，WebDAV/S3 服务商全程见到 `0` 字节明文；
- 默认开启“禁止通过 WebDAV/S3 中继 `#private`”后，所有私密文件（含 `#private`、`.blink-private` 文件夹与被私密笔记引用的媒体）及相关操作被物理排除出 `v3/` 中继上传队列，仅经局域网或 Tailscale 直连通道 A 同步（`INV-03`）；
- **文献升级与章节同步（M6 扩展）**：OpLog 预留覆盖 `raw_sources` 状态升级（`queued`/`failed` → `ready` 单向晋升正文元数据，不被旧端阅读进度回写覆盖）与 `raw_source_chapters` 章节 AST 复制，打通“手机秒存受限链接 → 桌面插件补全 → 自动回传手机离线阅读”闭环。

### 5.2 确定性并发冲突保护策略

当两台设备在同步收敛前离线修改了同一文件或结构化记录时，直连通道 A 与中继通道 B 执行完全一致的确定性合并规则，**严禁以后写覆盖（LWW）静默吞掉用户写下的任何文字（`INV-01`、`INV-05`）**：

| 实体与操作类型 | 离线并发冲突判定 | 确定性合并与保护动作 |
| --- | --- | --- |
| 新建小记、笔记、媒体文件、新批注、新伴读轮次 | 各端独立生成 UUIDv7 `file_id` / 主键 | 零冲突并集落盘；若两端在同一路径新建不同文件，全序落败者自动追加 ` (2)`（各设备结果一致） |
| 同一个用户文件双端同时编辑 | 来件 `base_sha256` ≠ 本端当前哈希且 `sha256` 不同 | **同目录双本保留**：按确定性全序 `(hlc_ts, device_id, client_op_id)` 胜出版本留在原路径，落败版本另存同目录 `<名> (冲突副本 <落败设备名> <落败操作的 YYYY-MM-DD HHmm>).<扩展名>`（冲突副本 `file_id` 由落败 `client_op_id` 确定性派生），登记 `sync_conflicts` 供并排比对裁定 |
| 一端移动、一端编辑 | 同一 `file_id` 并发更新路径与内容 | 两者均生效，按 `file_id` 跟随移动；双端移至不同路径时全序胜出者生效并提示 |
| `privacy_level` 密级变更 | 一端为 `normal`、另一端并发为 `private` | **私密恒胜，同步与 AI 绝不自动降级**：合并结果必为 `private` 并从云中继队列与 `fts_normal` 剔除；仅用户在客户端界面显式取消私密（`allowPrivacyDowngrade = true` 并产生 `privacy.downgrade`）时才降回常规区（[DEC-034](../decisions.md#dec-034)） |
| 待办规划与 M6 阅读进度 | 标量状态并发变更 | 按 `hlc_ts` 取最新状态；阅读器若检测到远端进度领先超过 1 页/5 块，底部弹出非阻塞“跳至另一设备最新位置”提示条 |
| 删除墓碑 vs 正文编辑 | 一端 `file.delete`，另一端离线编辑 | **有新内容则复活保留**：编辑端胜出并从 `.blink/trash/` 恢复至原路径；单方收到的删除也移入 `.blink/trash/` 永久保留，不直接物理删盘 |
| 派生层 `ai_*`（综述、回响、富化）并发写入 | 同业务键并发重算 | 按 `(computed_at, hlc_ts)` 幂等覆盖派生投影，不产生干扰性正文冲突副本 |

### 5.3 开放文件正本与 AI 综述导出（M8 `insights/`）

在 Format 2 文件即正本布局下，用户的小记、笔记、图片、视频、音频与电子书**本身就是数据文件夹根目录及自建子目录中的开放 UTF-8 Markdown 与原件文件**，十年后脱离软件依然可由任何文本编辑器与系统查看器直接打开检索；旧版数据库正本时代的只读 `mirror/markdown/` 镜像与 `MirrorExporter` 已随 [DEC-037](../decisions.md#dec-037) 与 [DEC-040](../decisions.md#dec-040) 退役（见[文件即正本设计](file-vault.md#layout)与[唯一格式策略](file-vault.md#migration)）。

后续 M8 仅针对数据库中的 AI 派生综述与原则账本（`ai_syntheses`、`ai_user_principles`）提供可选的独立只读归档导出（位置在 M8 设计时定案，索引中标记为派生只读、不作为用户原文同步、可随时清空重建）：

- **双形态无锁定归档**：每份综述同时导出纯文本 `.md` 摘要与单文件自包含 `.html`（内嵌 `@media (prefers-color-scheme: dark)` 与 `--blink-*` 变量轻量 `<style>`、经 `packages/blink_sanitizer` 净化的 Surface 1/2 内容及指向原文的相对链接；**零 `<script>`、零外链请求**）；
- **原子落盘与隐私隔离**：每次写出严格遵循同目录临时文件 + `flush()` + 原子改名（`INV-07`）；`local_with_private` 私密综述与常规综述物理隔离（目录权限 `0700`）。
