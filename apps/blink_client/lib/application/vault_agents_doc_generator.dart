import 'dart:io';

import 'package:blink_core/blink_core.dart';

import 'package:blink_client/application/path_utils.dart';
import 'package:blink_client/platform/atomic_io.dart';

/// Generates `<BLINK_VAULT_DIR>/AGENTS.md` for external AI tools directly
/// inspecting or organizing the user's file-native vault
/// (`docs/design/file-vault.md` §7, §8; `docs/ui.md` §4.5).
///
/// Privacy & hygiene guarantee (`INV-01`, `INV-03`):
/// - Accepts ONLY [FileVaultFolderSettings] configuration values.
/// - NEVER queries SQLite, reads user notes, enumerates tags, or inspects
///   private filenames/paths.
/// - Only written when the user explicitly confirms the privacy warning dialog.
abstract final class VaultAgentsDocGenerator {
  static const String fileName = 'AGENTS.md';

  /// Mandatory privacy warning surfaced in the confirmation dialog before
  /// writing `AGENTS.md` into the data folder root.
  static const String privacyWarningMessage =
      '该文件及数据文件夹内的私密文件均会被直接读取此目录的外部 AI 看到。'
      '如需对外部 AI 隐藏私密内容，请将私密文件放进私密文件夹，并只将其他子文件夹开放给外部 AI。';

  /// Renders the pure-template `AGENTS.md` contents from the user's active
  /// folder and link preferences.
  static String renderTemplate(FileVaultFolderSettings folders) {
    final blinksDir = folders.normalizedBlinksDir;
    final notesDir = folders.normalizedNotesDir;
    final attachmentsDir = folders.normalizedAttachmentsDir;
    final noteAttachmentsSubdir = folders.normalizedNoteAttachmentsSubdir;

    final attachmentRule = switch (folders.attachmentPlacement) {
      AttachmentPlacement.vaultByMonth =>
        '`$attachmentsDir/<YYYY>/<MM>/<文件名>`（按年月集中存放于根附件目录）',
      AttachmentPlacement.sameAsNote => '与引用该附件的笔记位于同一目录',
      AttachmentPlacement.noteSubfolder =>
        '引用该附件的笔记所在目录下的 `$noteAttachmentsSubdir/` 子目录',
    };

    final preferredLinkStyle = switch (folders.attachmentLinkStyle) {
      MarkdownLinkStyle.wikilink => '默认使用双链 `[[文件名]]` / `[[路径/文件名|显示名]]` 与嵌入 `![[附件名]]`（路径相对数据文件夹根目录，优先写最短唯一形式）',
      MarkdownLinkStyle.standardMarkdown => '默认使用标准 Markdown 相对路径 `[文字](相对路径.md)` 与 `![说明](相对路径.png)`（路径相对当前笔记所在目录）',
    };

    return '''# BLINK 数据文件夹 AI 协作说明（AGENTS.md）

本目录是用户的 **BLINK 文件即正本数据文件夹**。你可以直接在此目录内检索、阅读和协助整理 Markdown 笔记与文件夹，请严格遵守以下约定。

## 1. 目录与文件约定

- **小记（Memos）**：`$blinksDir/<YYYY>/<MM>/<YYYY-MM-DD HHmmss>.md`
  - 每条小记对应一个独立 `.md` 文件，按创建时间自动归档到对应年/月目录；不要随意打乱小记的时间归档目录结构。
- **新笔记默认位置（Notes）**：`$notesDir/`
  - 新建长笔记默认存放在 `$notesDir/`，用户也可在数据文件夹任意位置自建主题子文件夹。
- **文件夹笔记（Folder Notes）**：`<文件夹>/<同名>.md`
  - 非根目录文件夹内与该文件夹同名的直属 `.md` 文件（例如 `读书/读书.md`）会被 BLINK 识别为该文件夹的导航页；重命名文件夹时请注意保持同名，根目录文件以及 `README.md`、`index.md` 均按普通笔记处理。
- **附件存放位置（Attachments）**：$attachmentRule
  - 保留有意义的原文件名；避免在文件名中使用 `<>:"/\\|?*`、结尾点号/空格或 Windows 保留设备名。

## 2. 链接与嵌入写法

- **当前默认链接风格**：$preferredLinkStyle。
- **兼容解析规则**：
  - 双链 `[[...]]` 与嵌入 `![[...]]` 的路径**相对数据文件夹根目录**。
  - 标准 Markdown `[...](...)` 与 `![...](...)` 的路径**相对当前笔记所在文件夹**。
- 移动或重命名被引用的文件时，请同步检查并告知受影响的双向链接或相对路径引用，避免留下失效链接。

## 3. 私密标记（`#private` 与 `.blink-private`）

- 带有独立 `#private` 标签的 Markdown 文件，或位于包含 `.blink-private` 标记文件的文件夹（含其子文件夹）内的全部文件，属于用户的**私密内容**。
- **严禁**：
  - 擅自删除或改写正文中的 `#private` 标签；
  - 擅自删除、修改 `.blink-private` 标记文件，或将私密文件夹内的文件移出私密范围；
  - 将私密文件的内容复制、摘录到非私密笔记或任何外部公开渠道。
- 请注意：直接读取本数据文件夹的外部 AI 工具可以访问磁盘上的明文文件，请在协作时尊重用户对私密目录和 `#private` 内容的边界要求。

## 4. 严禁改动的系统保留项

- **严禁读取修改、移动或删除 `.blink/` 目录**（内含 BLINK 内部数据库、搜索索引、文本版本历史、回收站与缓存）。
- **严禁修改、重命名或删除根目录 `vault.json`**（包含数据格式与通道锁标识）。
- 忽略 BLINK 原子写入期间产生的临时文件 `*.blink-tmp`。

## 5. 协作与批量整理建议

- **尊重原文**：不要静默覆盖、截断或批量删除用户既有笔记；所有文本文件修改都会被 BLINK 自动记入版本历史，并在应用内“外部改动”面板中向用户展示差异与一键撤销入口。
- **批量整理优先走提案**：在执行批量重命名、目录重组、批量补标签或新建多篇整理文档前，请先输出清晰的整理提案（列出计划改动的文件、目标路径与变更摘要），待用户确认后再落盘执行。
''';
  }

  /// Atomically writes `<BLINK_VAULT_DIR>/AGENTS.md` after explicit user
  /// confirmation (`INV-07`).
  ///
  /// When an open format 2 [fileVault] is supplied, writes through
  /// `fileVault.writer.writeString` so atomic rename, echo suppression, index
  /// registration, and version history are all preserved in one step.
  static Future<File> writeAtomically({
    required Directory vaultDir,
    required FileVaultFolderSettings folders,
    FileVault? fileVault,
  }) async {
    final content = renderTemplate(folders);
    if (fileVault != null && fileVault.isOpen) {
      final written = await fileVault.writer.writeString(
        fileName,
        content,
        origin: RevisionOrigin.app,
      );
      if (written.fileId != null) {
        await fileVault.derivations.deriveFile(written.fileId!);
      }
      return fileVault.layout.fileOf(fileName);
    }
    final target = File(pathJoin(vaultDir.path, fileName));
    writeStringAtomicallySync(target, content);
    return target;
  }
}
