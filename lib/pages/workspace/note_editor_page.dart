import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';
import 'package:provider/provider.dart';

import '../../models/workspace/course_note.dart';
import '../../providers/workspace_provider.dart';
import '../../theme/app_theme.dart';
import '../../theme/responsive.dart';
import '../../widgets/ai_chat/ai_markdown_body.dart';
import '../../widgets/app_toast.dart';
import '../../widgets/desktop_window_bar.dart';
import 'ai_quiz_sheet.dart';

/// 课程 Markdown 速记页面（阅读优先 · Reader-First 2.1）：
/// - 打开已有速记默认进入清爽的**沉浸阅读视图**（单栏杂志排版，不再左右重复显示两遍）；
/// - 顶栏提供醒目的「编辑」按钮（桌面端支持 `Ctrl+E`）一键进入**专注单栏编辑模式**；
/// - 新建速记直接进入编辑模式，内置 Markdown 快捷格式栏、4 套学生模板、实时字数统计；
/// - 桌面端编辑模式下支持按需开启「分栏预览」（默认关闭，避免冗余干扰），`Ctrl+S` 保存。
class NoteEditorPage extends StatefulWidget {
  const NoteEditorPage({
    super.key,
    required this.subjectId,
    required this.subjectName,
    this.existing,
    this.onSave,
  });

  final String subjectId;
  final String subjectName;
  final CourseNote? existing;

  /// 若提供 `onSave`，将在保存/关闭前先落库，持久化失败时保留页面和草稿（P2-4.2）。
  final Future<void> Function(CourseNote note)? onSave;

  @override
  State<NoteEditorPage> createState() => _NoteEditorPageState();
}

class _NoteEditorPageState extends State<NoteEditorPage> {
  static const _templates = <({String id, String label, IconData icon})>[
    (id: 'lecture', label: '课堂速记', icon: Icons.edit_note_outlined),
    (id: 'outline', label: '复习提纲', icon: Icons.menu_book_outlined),
    (id: 'wrong_review', label: '错题复盘', icon: Icons.bolt_outlined),
    (id: 'lab', label: '实验报告', icon: Icons.science_outlined),
  ];

  CourseNote? _persistedNote;
  late final TextEditingController _titleController;
  late final TextEditingController _bodyController;
  late final FocusNode _bodyFocus;
  late String _savedTitle;
  late String _savedBody;
  late bool _savedPinned;
  late bool _isPinned;

  /// 新建笔记直接进入编辑模式；打开已有笔记默认进入沉浸阅读模式。
  late bool _isEditing;

  /// 桌面端编辑模式下的可选分栏实时预览（默认关闭，按需开启）。
  bool _splitPreview = false;

  /// 移动端编辑新建笔记时的临时预览开关。
  bool _mobilePreviewInEdit = false;

  bool _allowPop = false;
  bool _saving = false;
  bool _togglingPin = false;

  @override
  void initState() {
    super.initState();
    _persistedNote = widget.existing;
    _titleController = TextEditingController(
      text: widget.existing?.title ?? '',
    );
    _bodyController = TextEditingController(
      text: widget.existing?.markdown ?? '',
    );
    _bodyFocus = FocusNode();
    _isPinned = widget.existing?.isPinned ?? false;
    _savedTitle = _titleController.text;
    _savedBody = _bodyController.text;
    _savedPinned = _isPinned;
    _isEditing = widget.existing == null;
  }

  bool get _isDirty =>
      _titleController.text != _savedTitle ||
      _bodyController.text != _savedBody ||
      _isPinned != _savedPinned;

  bool get _isExistingNote => _persistedNote != null;

  @override
  void dispose() {
    _titleController.dispose();
    _bodyController.dispose();
    _bodyFocus.dispose();
    super.dispose();
  }

  void _enterEditMode() {
    if (_isEditing) return;
    setState(() {
      _isEditing = true;
      _mobilePreviewInEdit = false;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _bodyFocus.requestFocus();
    });
  }

  /// 在光标处包裹或插入 Markdown 片段并恢复合理选区。
  void _wrapSelection(String prefix, String suffix, String placeholder) {
    final text = _bodyController.text;
    final sel = _bodyController.selection;
    final start = sel.isValid ? sel.start.clamp(0, text.length) : text.length;
    final end = sel.isValid ? sel.end.clamp(0, text.length) : text.length;
    final selected = text.substring(start, end);
    final inner = selected.isEmpty ? placeholder : selected;
    final replacement = '$prefix$inner$suffix';
    final nextText = text.replaceRange(start, end, replacement);
    final nextStart = start + prefix.length;
    final nextEnd = nextStart + inner.length;
    _bodyController.value = TextEditingValue(
      text: nextText,
      selection: TextSelection(baseOffset: nextStart, extentOffset: nextEnd),
    );
    _bodyFocus.requestFocus();
    setState(() {});
  }

  /// 在当前行首插入块级前缀（如 `## `、`- [ ] `、`> `）。
  void _insertLinePrefix(String prefix) {
    final text = _bodyController.text;
    final sel = _bodyController.selection;
    final cursor = sel.isValid ? sel.start.clamp(0, text.length) : text.length;
    final lineStart = cursor == 0 ? 0 : text.lastIndexOf('\n', cursor - 1) + 1;
    final nextText = text.replaceRange(lineStart, lineStart, prefix);
    final nextOffset = cursor + prefix.length;
    _bodyController.value = TextEditingValue(
      text: nextText,
      selection: TextSelection.collapsed(offset: nextOffset),
    );
    _bodyFocus.requestFocus();
    setState(() {});
  }

  /// 插入多行片段（如代码块、Markdown 表格）。
  void _insertBlockSnippet(String snippet) {
    final text = _bodyController.text;
    final sel = _bodyController.selection;
    final cursor = sel.isValid ? sel.end.clamp(0, text.length) : text.length;
    final leadingNewline =
        cursor > 0 && !text.substring(0, cursor).endsWith('\n') ? '\n' : '';
    final insertText = '$leadingNewline$snippet\n';
    final nextText = text.replaceRange(cursor, cursor, insertText);
    _bodyController.value = TextEditingValue(
      text: nextText,
      selection: TextSelection.collapsed(offset: cursor + insertText.length),
    );
    _bodyFocus.requestFocus();
    setState(() {});
  }

  String _buildTemplateContent(String id) {
    final today = DateFormat('yyyy-MM-dd').format(DateTime.now());
    return switch (id) {
      'lecture' => '''## 课堂信息
- 日期：$today
- 章节 / 主题：

## 核心概念与推导
- 

## 老师划重点
> 

## 课后疑问与待办
- [ ] 整理课后习题
- [ ] 复习关键公式
''',
      'outline' => '''## 章节知识框架
1. 核心定义
2. 定理与性质
3. 典型题型

## 易错概念对比
| 概念 | 核心特征 | 典型考法 |
| --- | --- | --- |
| A |  |  |
| B |  |  |

## 考前冲刺清单
- [ ] 过一遍课后例题
- [ ] 复刷本章节错题
''',
      'wrong_review' => '''## 错题摘要
- 题干要点：
- 我的误选：
- 正确答案：

## 错因定位
> 概念混淆 / 审题遗漏 / 计算失误

## 正确思路与防坑口诀
1. 
2. 
''',
      _ => '''## 实验目的
- 

## 环境与关键步骤
1. 
2. 

## 核心代码片段
```
// 在此记录核心实现
```

## 实验结果与思考
- 
''',
    };
  }

  void _applyTemplate(String id) {
    final content = _buildTemplateContent(id);
    if (_bodyController.text.trim().isEmpty) {
      _bodyController.text = content;
      if (_titleController.text.trim().isEmpty) {
        final label = _templates.firstWhere((t) => t.id == id).label;
        _titleController.text =
            '${widget.subjectName} · $label (${DateFormat('M/d').format(DateTime.now())})';
      }
    } else {
      _insertBlockSnippet('\n$content');
    }
    _isEditing = true;
    _mobilePreviewInEdit = false;
    setState(() {});
  }

  CourseNote _buildDraftNote() {
    final title = _titleController.text.trim();
    final body = _bodyController.text.trimRight();
    final effectiveTitle = title.isNotEmpty
        ? title
        : body.split('\n').first.replaceAll(RegExp(r'^#+\s*'), '').trim();
    final base = _persistedNote;
    if (base != null) {
      // VER-APP-01：保留原始 createdAt、serverUpdatedAt 与单调递增保护，避免覆盖历史时间戳
      return base.copyWith(
        title: effectiveTitle.isEmpty ? '无标题速记' : effectiveTitle,
        markdown: body,
        isPinned: _isPinned,
        sync: base.sync.markDirty(ownerId: base.sync.ownerId),
      );
    }
    return CourseNote(
      subjectId: widget.subjectId,
      title: effectiveTitle.isEmpty ? '无标题速记' : effectiveTitle,
      markdown: body,
      isPinned: _isPinned,
    );
  }

  /// 保存速记：
  /// - 若 `closeAfterSave` 为 true（离开前确认「保存并离开」），保存后关闭页面并返回笔记；
  /// - 点击「保存」/ `Ctrl+S`（无论是新建还是编辑已有速记）均平滑切回沉浸阅读视图，避免打断创作节奏。
  Future<bool> _save({required bool closeAfterSave}) async {
    if (_saving) return false;
    final title = _titleController.text.trim();
    final body = _bodyController.text.trimRight();
    if (title.isEmpty && body.isEmpty) {
      if (closeAfterSave) {
        _allowPop = true;
        Navigator.of(context).pop();
      } else {
        AppToast.show(context, '请先输入标题或正文内容', isError: true);
      }
      return false;
    }

    final wasNew = !_isExistingNote;
    final note = _buildDraftNote();
    if (widget.onSave != null) {
      setState(() => _saving = true);
      try {
        await widget.onSave!(note);
      } catch (e) {
        if (!mounted) return false;
        setState(() => _saving = false);
        AppToast.show(context, '保存失败，草稿已保留：$e', isError: true);
        return false;
      }
      if (!mounted) return false;
    }

    _persistedNote = note;
    _titleController.text = note.title;
    _bodyController.text = note.markdown;
    _savedTitle = note.title;
    _savedBody = note.markdown;
    _savedPinned = note.isPinned;

    if (closeAfterSave) {
      setState(() {
        _saving = false;
        _allowPop = true;
      });
      Navigator.of(context).pop(note);
      return true;
    }

    setState(() {
      _saving = false;
      _isEditing = false;
      _splitPreview = false;
      _mobilePreviewInEdit = false;
    });
    AppToast.show(context, wasNew ? '已保存速记' : '已保存修改');
    return true;
  }

  /// 阅读模式下直接切换置顶状态并即时落库，无需进入编辑模式。
  Future<void> _togglePinInReadMode() async {
    if (_togglingPin || _saving) return;
    final nextPinned = !_isPinned;
    setState(() {
      _isPinned = nextPinned;
      _togglingPin = true;
    });
    final updated = _buildDraftNote();
    if (widget.onSave != null) {
      try {
        await widget.onSave!(updated);
      } catch (e) {
        if (!mounted) return;
        setState(() {
          _isPinned = !nextPinned;
          _togglingPin = false;
        });
        AppToast.show(context, '更新置顶状态失败：$e', isError: true);
        return;
      }
    }
    if (!mounted) return;
    setState(() {
      _persistedNote = updated;
      _savedPinned = nextPinned;
      _togglingPin = false;
    });
    AppToast.show(context, nextPinned ? '已置顶到课程顶部' : '已取消置顶');
  }

  /// 退出编辑模式回到阅读视图（仅已有笔记）；若有未保存改动则确认。
  Future<void> _cancelEditToReadMode() async {
    if (!_isExistingNote) {
      await _attemptClose();
      return;
    }
    if (!_isDirty) {
      setState(() {
        _isEditing = false;
        _splitPreview = false;
        _mobilePreviewInEdit = false;
      });
      return;
    }
    final action = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('放弃本次编辑？'),
        content: const Text('当前速记有尚未保存的修改。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, 'cancel'),
            child: const Text('继续编辑'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, 'discard'),
            child: const Text('放弃修改'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, 'save'),
            child: const Text('保存并返回阅读'),
          ),
        ],
      ),
    );
    if (!mounted || action == null || action == 'cancel') return;
    if (action == 'save') {
      await _save(closeAfterSave: false);
    } else if (action == 'discard') {
      setState(() {
        _titleController.text = _savedTitle;
        _bodyController.text = _savedBody;
        _isPinned = _savedPinned;
        _isEditing = false;
        _splitPreview = false;
        _mobilePreviewInEdit = false;
      });
    }
  }

  Future<void> _copyMarkdown() async {
    final title = _titleController.text.trim();
    final body = _bodyController.text.trim();
    final content = [
      if (title.isNotEmpty) '# $title',
      if (body.isNotEmpty) body,
    ].join('\n\n');
    if (content.isEmpty) {
      AppToast.show(context, '当前速记为空', isError: true);
      return;
    }
    await Clipboard.setData(ClipboardData(text: content));
    if (mounted) {
      AppToast.show(context, '已复制 Markdown 全文');
    }
  }

  Future<void> _attemptClose() async {
    if (!_isDirty) {
      if (mounted) {
        setState(() => _allowPop = true);
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) Navigator.of(context).pop();
        });
      }
      return;
    }
    final action = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('放弃未保存的速记？'),
        content: const Text('当前速记有尚未保存的修改。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, 'cancel'),
            child: const Text('继续编辑'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, 'discard'),
            child: const Text('放弃离开'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, 'save'),
            child: const Text('保存并离开'),
          ),
        ],
      ),
    );
    if (!mounted || action == null || action == 'cancel') return;
    if (action == 'save') {
      await _save(closeAfterSave: true);
    } else if (action == 'discard') {
      setState(() => _allowPop = true);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) Navigator.of(context).pop();
      });
    }
  }

  Future<void> _openAiQuizFromDraft() async {
    final title = _titleController.text.trim();
    final body = _bodyController.text.trim();
    final combined = [
      if (title.isNotEmpty) '# $title',
      if (body.isNotEmpty) body,
    ].join('\n\n');
    if (combined.length < 15) {
      AppToast.show(context, '请先写一些速记或提纲内容，再使用 AI 出题', isError: true);
      return;
    }
    List<CourseNote> notes = const [];
    try {
      notes = context.read<WorkspaceProvider>().notesForSubject(
        widget.subjectId,
      );
    } on ProviderNotFoundException {
      notes = const [];
    }
    await AiQuizGenerateSheet.show(
      context,
      subjectId: widget.subjectId,
      subjectName: widget.subjectName,
      notes: notes,
      initialMarkdown: combined,
    );
  }

  Widget _buildMarkdownToolbar(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final ws = WorkspaceColors.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
      decoration: BoxDecoration(
        color: cs.surfaceContainerLow,
        borderRadius: BorderRadius.circular(AppRadius.sm),
        border: Border.all(color: ws.subtleBorder, width: 0.75),
      ),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          children: [
            _ToolbarIconBtn(
              tooltip: '二级标题 (##)',
              label: 'H2',
              onTap: () => _insertLinePrefix('## '),
            ),
            _ToolbarIconBtn(
              tooltip: '加粗',
              icon: Icons.format_bold,
              onTap: () => _wrapSelection('**', '**', '加粗重点'),
            ),
            _ToolbarIconBtn(
              tooltip: '斜体',
              icon: Icons.format_italic,
              onTap: () => _wrapSelection('*', '*', '强调文本'),
            ),
            _ToolbarIconBtn(
              tooltip: '待办复选框',
              icon: Icons.check_box_outlined,
              onTap: () => _insertLinePrefix('- [ ] '),
            ),
            _ToolbarIconBtn(
              tooltip: '无序列表',
              icon: Icons.format_list_bulleted,
              onTap: () => _insertLinePrefix('- '),
            ),
            _ToolbarIconBtn(
              tooltip: '引用重点',
              icon: Icons.format_quote_outlined,
              onTap: () => _insertLinePrefix('> '),
            ),
            _ToolbarIconBtn(
              tooltip: '行内代码',
              icon: Icons.code,
              onTap: () => _wrapSelection('`', '`', 'code'),
            ),
            _ToolbarIconBtn(
              tooltip: '代码块',
              icon: Icons.data_object,
              onTap: () => _insertBlockSnippet('```\n// 代码或推导过程\n```'),
            ),
            _ToolbarIconBtn(
              tooltip: '插入表格',
              icon: Icons.table_chart_outlined,
              onTap: () => _insertBlockSnippet(
                '| 考点 | 要点说明 |\n| --- | --- |\n|  |  |',
              ),
            ),
            Container(
              width: 1,
              height: 16,
              margin: const EdgeInsets.symmetric(horizontal: 4),
              color: ws.subtleBorder,
            ),
            PopupMenuButton<String>(
              tooltip: '套用学生笔记模板',
              onSelected: _applyTemplate,
              itemBuilder: (_) => [
                for (final t in _templates)
                  PopupMenuItem(
                    value: t.id,
                    height: 36,
                    child: Row(
                      children: [
                        Icon(t.icon, size: 16, color: cs.primary),
                        const SizedBox(width: 8),
                        Text(t.label, style: const TextStyle(fontSize: 13)),
                      ],
                    ),
                  ),
              ],
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      Icons.dashboard_customize_outlined,
                      size: 14,
                      color: cs.primary,
                    ),
                    const SizedBox(width: 4),
                    Text(
                      '模板',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: cs.primary,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  String _formatStatsText() {
    final body = _bodyController.text;
    final charCount = body.replaceAll(RegExp(r'\s+'), '').length;
    final lineCount = body.isEmpty ? 0 : body.split('\n').length;
    final readMin = charCount == 0 ? 0 : (charCount / 320).ceil();
    return '$charCount 字 · $lineCount 行'
        '${readMin > 0 ? ' · 约 $readMin 分钟阅读' : ''}';
  }

  Widget _buildStatsFooter(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Row(
        children: [
          Expanded(
            child: Text(
              _formatStatsText(),
              style: TextStyle(
                fontSize: 11.5,
                color: cs.onSurfaceVariant,
                fontFeatures: tabularFigureFeatures,
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// 沉浸阅读视图（用于查看已有笔记，以及按需预览）。
  Widget _buildReadingView(
    BuildContext context, {
    bool showEmptyEditAction = true,
    EdgeInsetsGeometry? padding,
  }) {
    final cs = Theme.of(context).colorScheme;
    final ws = WorkspaceColors.of(context);
    final title = _titleController.text.trim();
    final markdown = _bodyController.text;
    final updatedAt = _persistedNote?.sync.updatedAt.toLocal();

    if (title.isEmpty && markdown.trim().isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(Gap.xl),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.description_outlined,
                size: 40,
                color: cs.onSurfaceVariant.withValues(alpha: 0.55),
              ),
              const SizedBox(height: Gap.sm),
              Text(
                showEmptyEditAction
                    ? '这篇速记暂时没有内容'
                    : '空白速记，开始输入 Markdown 即可实时预览',
                style: TextStyle(fontSize: 13.5, color: cs.onSurfaceVariant),
              ),
              if (showEmptyEditAction && !_isEditing) ...[
                const SizedBox(height: Gap.md),
                FilledButton.tonalIcon(
                  onPressed: _enterEditMode,
                  icon: const Icon(Icons.edit_outlined, size: 16),
                  label: const Text('开始编辑'),
                ),
              ],
            ],
          ),
        ),
      );
    }

    final charCount = markdown.replaceAll(RegExp(r'\s+'), '').length;
    final readMin = charCount == 0 ? 0 : (charCount / 320).ceil();

    return ListView(
      padding: padding ?? EdgeInsets.zero,
      children: [
        if (title.isNotEmpty) ...[
          SelectableText(
            title,
            style: AppTypography.displayStyle(
              fontSize: 26,
              fontWeight: FontWeight.w700,
              letterSpacing: -0.4,
              height: 1.3,
              color: cs.onSurface,
            ),
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 10,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              if (_isPinned)
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 2,
                  ),
                  decoration: BoxDecoration(
                    color: cs.primary.withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(5),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.push_pin, size: 11.5, color: cs.primary),
                      const SizedBox(width: 4),
                      Text(
                        '已置顶',
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w600,
                          color: cs.primary,
                        ),
                      ),
                    ],
                  ),
                ),
              if (updatedAt != null)
                Text(
                  '更新于 ${DateFormat('M月d日 HH:mm').format(updatedAt)}',
                  style: TextStyle(
                    fontSize: 12,
                    color: cs.onSurfaceVariant,
                    fontFeatures: tabularFigureFeatures,
                  ),
                ),
              if (charCount > 0)
                Text(
                  '$charCount 字 · 约 $readMin 分钟阅读',
                  style: TextStyle(
                    fontSize: 12,
                    color: cs.onSurfaceVariant,
                    fontFeatures: tabularFigureFeatures,
                  ),
                ),
            ],
          ),
          const SizedBox(height: Gap.md),
          Divider(color: ws.subtleBorder),
          const SizedBox(height: Gap.lg),
        ],
        if (markdown.trim().isNotEmpty)
          AiMarkdownBody(markdown: markdown, fontSize: 15.5)
        else if (showEmptyEditAction && !_isEditing)
          Padding(
            padding: const EdgeInsets.only(top: Gap.lg),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '这篇速记还没有正文内容。',
                  style: TextStyle(fontSize: 14, color: cs.onSurfaceVariant),
                ),
                const SizedBox(height: Gap.md),
                FilledButton.tonalIcon(
                  onPressed: _enterEditMode,
                  icon: const Icon(Icons.edit_outlined, size: 16),
                  label: const Text('开始补充正文'),
                ),
              ],
            ),
          ),
      ],
    );
  }

  /// 专注单栏编辑列（桌面/移动复用，排版克制清爽）。
  Widget _buildEditorColumn(
    BuildContext context, {
    required double titleFontSize,
    required double bodyFontSize,
  }) {
    final ws = WorkspaceColors.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Semantics(
          label: '速记标题',
          child: TextField(
            controller: _titleController,
            onChanged: (_) => setState(() {}),
            style: TextStyle(
              fontSize: titleFontSize,
              fontWeight: FontWeight.w700,
              letterSpacing: -0.3,
            ),
            decoration: const InputDecoration(
              hintText: '标题（例如：第 3 章重点 / 期末提纲）',
              border: InputBorder.none,
              enabledBorder: InputBorder.none,
              focusedBorder: InputBorder.none,
              filled: false,
              contentPadding: EdgeInsets.zero,
            ),
          ),
        ),
        const SizedBox(height: 8),
        _buildMarkdownToolbar(context),
        const SizedBox(height: Gap.sm),
        Expanded(
          child: Semantics(
            label: '速记 Markdown 正文',
            child: TextField(
              controller: _bodyController,
              focusNode: _bodyFocus,
              onChanged: (_) => setState(() {}),
              maxLines: null,
              expands: true,
              textAlignVertical: TextAlignVertical.top,
              style: TextStyle(fontSize: bodyFontSize, height: 1.72),
              decoration: const InputDecoration(
                hintText:
                    '支持完整 Markdown 语法：\n'
                    '# 一级标题 / ## 二级标题 / 表格 | A | B |\n'
                    '- 要点列表 / 1. 有序列表 / - [ ] 待办\n'
                    '> 引用重点 / **加粗** / *斜体* / `行内代码`\n'
                    '点击上方「模板」可一键套用课堂速记、复习提纲或错题复盘…',
                border: InputBorder.none,
                enabledBorder: InputBorder.none,
                focusedBorder: InputBorder.none,
                filled: false,
                contentPadding: EdgeInsets.zero,
              ),
            ),
          ),
        ),
        Divider(color: ws.subtleBorder),
        _buildStatsFooter(context),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final ws = WorkspaceColors.of(context);
    final desktop = isDesktopSize(MediaQuery.sizeOf(context));
    final switchDuration = AppMotion.duration(
      context,
      AppMotion.defaultEffectsDuration,
    );

    if (desktop) {
      final modeLabel = !_isEditing
          ? '速记阅读'
          : (_isExistingNote ? '编辑速记' : '新建速记');

      return PopScope(
        canPop:
            !_saving &&
            (_allowPop || (!_isDirty && !(_isEditing && _isExistingNote))),
        onPopInvokedWithResult: (didPop, result) {
          if (!didPop && !_saving) {
            if (_isEditing && _isExistingNote) {
              _cancelEditToReadMode();
            } else {
              _attemptClose();
            }
          }
        },
        child: CallbackShortcuts(
          bindings: {
            if (_isEditing)
              const SingleActivator(LogicalKeyboardKey.keyS, control: true):
                  () => _save(closeAfterSave: false),
            if (!_isEditing)
              const SingleActivator(LogicalKeyboardKey.keyE, control: true):
                  _enterEditMode,
            const SingleActivator(LogicalKeyboardKey.escape): () {
              if (_saving) return;
              if (_isEditing && _isExistingNote) {
                _cancelEditToReadMode();
              } else {
                _attemptClose();
              }
            },
          },
          // UI-09：确保阅读态初次进入即持有焦点，Ctrl+E / Esc 快捷键立即可用
          child: Focus(
            autofocus: true,
            child: Scaffold(
            body: Column(
              children: [
                DesktopHeaderBar(
                  leading: [
                    TextButton.icon(
                      onPressed: _attemptClose,
                      icon: const Icon(Icons.arrow_back, size: 15),
                      label: Text(widget.subjectName),
                    ),
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 6),
                      child: Text(
                        '/',
                        style: TextStyle(color: cs.onSurfaceVariant),
                      ),
                    ),
                    Text(
                      modeLabel,
                      style: const TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    if (_isEditing && _isDirty) ...[
                      const SizedBox(width: 8),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 7,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: cs.primary.withValues(alpha: 0.12),
                          borderRadius: BorderRadius.circular(5),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Container(
                              width: 5.5,
                              height: 5.5,
                              decoration: BoxDecoration(
                                color: cs.primary,
                                shape: BoxShape.circle,
                              ),
                            ),
                            const SizedBox(width: 5),
                            Text(
                              '未保存',
                              style: TextStyle(
                                fontSize: 11,
                                fontWeight: FontWeight.w600,
                                color: cs.primary,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ],
                  trailing: [
                    if (!_isEditing) ...[
                      SizedBox(
                        height: 28,
                        child: OutlinedButton.icon(
                          onPressed: _openAiQuizFromDraft,
                          icon: Icon(
                            Icons.auto_awesome,
                            size: 14,
                            color: cs.primary,
                          ),
                          label: const Text('AI 出题'),
                        ),
                      ),
                      const SizedBox(width: Gap.xs),
                      IconButton(
                        tooltip: '复制 Markdown 全文',
                        visualDensity: VisualDensity.compact,
                        iconSize: 17,
                        icon: Icon(
                          Icons.copy_outlined,
                          color: cs.onSurfaceVariant,
                        ),
                        onPressed: _copyMarkdown,
                      ),
                      IconButton(
                        tooltip: _isPinned ? '取消置顶' : '置顶到课程顶部',
                        visualDensity: VisualDensity.compact,
                        iconSize: 18,
                        icon: Icon(
                          _isPinned ? Icons.push_pin : Icons.push_pin_outlined,
                          color: _isPinned ? cs.primary : cs.onSurfaceVariant,
                        ),
                        onPressed: _togglingPin ? null : _togglePinInReadMode,
                      ),
                      const SizedBox(width: Gap.xs),
                      SizedBox(
                        height: 28,
                        child: FilledButton.icon(
                          onPressed: _enterEditMode,
                          icon: const Icon(Icons.edit_outlined, size: 14),
                          label: const Text('编辑 (Ctrl+E)'),
                        ),
                      ),
                    ] else ...[
                      Semantics(
                        toggled: _splitPreview,
                        child: SizedBox(
                          height: 28,
                          child: OutlinedButton.icon(
                            onPressed: () =>
                                setState(() => _splitPreview = !_splitPreview),
                            style: _splitPreview
                                ? OutlinedButton.styleFrom(
                                    backgroundColor: cs.primary.withValues(
                                      alpha: 0.10,
                                    ),
                                    side: BorderSide(
                                      color: cs.primary.withValues(alpha: 0.45),
                                    ),
                                    foregroundColor: cs.primary,
                                  )
                                : null,
                            icon: Icon(
                              _splitPreview
                                  ? Icons.view_sidebar
                                  : Icons.view_sidebar_outlined,
                              size: 14,
                            ),
                            label: Text(_splitPreview ? '关闭分栏' : '分栏预览'),
                          ),
                        ),
                      ),
                      const SizedBox(width: Gap.xs),
                      SizedBox(
                        height: 28,
                        child: OutlinedButton.icon(
                          onPressed: _openAiQuizFromDraft,
                          icon: Icon(
                            Icons.auto_awesome,
                            size: 14,
                            color: cs.primary,
                          ),
                          label: const Text('AI 出题'),
                        ),
                      ),
                      const SizedBox(width: Gap.xs),
                      IconButton(
                        tooltip: _isPinned ? '取消置顶' : '置顶到课程顶部',
                        visualDensity: VisualDensity.compact,
                        iconSize: 18,
                        icon: Icon(
                          _isPinned ? Icons.push_pin : Icons.push_pin_outlined,
                          color: _isPinned ? cs.primary : cs.onSurfaceVariant,
                        ),
                        onPressed: () => setState(() => _isPinned = !_isPinned),
                      ),
                      if (_isExistingNote) ...[
                        const SizedBox(width: Gap.xs),
                        SizedBox(
                          height: 28,
                          child: TextButton(
                            onPressed: _saving ? null : _cancelEditToReadMode,
                            child: const Text('取消'),
                          ),
                        ),
                      ],
                      const SizedBox(width: Gap.xs),
                      SizedBox(
                        height: 28,
                        child: FilledButton(
                          onPressed: _saving
                              ? null
                              : () => _save(closeAfterSave: false),
                          child: Text(_saving ? '保存中…' : '保存 (Ctrl+S)'),
                        ),
                      ),
                    ],
                  ],
                ),
                Expanded(
                  child: AnimatedSwitcher(
                    duration: switchDuration,
                    child: !_isEditing
                        ? KeyedSubtree(
                            key: const ValueKey('desktop-read'),
                            child: Container(
                              color: cs.surface,
                              child: ReadableWidth(
                                maxWidth: 800,
                                child: _buildReadingView(
                                  context,
                                  padding: const EdgeInsets.fromLTRB(
                                    36,
                                    28,
                                    36,
                                    48,
                                  ),
                                ),
                              ),
                            ),
                          )
                        : _splitPreview
                        ? KeyedSubtree(
                            key: const ValueKey('desktop-split'),
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                Expanded(
                                  child: Padding(
                                    padding: const EdgeInsets.fromLTRB(
                                      28,
                                      20,
                                      24,
                                      16,
                                    ),
                                    child: _buildEditorColumn(
                                      context,
                                      titleFontSize: 20,
                                      bodyFontSize: 14.5,
                                    ),
                                  ),
                                ),
                                VerticalDivider(
                                  width: 1,
                                  color: ws.subtleBorder,
                                ),
                                Expanded(
                                  child: Container(
                                    color: ws.cardBg,
                                    padding: const EdgeInsets.fromLTRB(
                                      28,
                                      22,
                                      28,
                                      24,
                                    ),
                                    child: _buildReadingView(
                                      context,
                                      showEmptyEditAction: false,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          )
                        : KeyedSubtree(
                            key: const ValueKey('desktop-focus-edit'),
                            child: ReadableWidth(
                              maxWidth: 800,
                              padding: const EdgeInsets.fromLTRB(
                                36,
                                24,
                                36,
                                18,
                              ),
                              child: _buildEditorColumn(
                                context,
                                titleFontSize: 23,
                                bodyFontSize: 15,
                              ),
                            ),
                          ),
                  ),
                ),
              ],
            ),
            ),
          ),
        ),
      );
    }

    // 移动端：已有笔记默认沉浸阅读，点「编辑」进单栏编辑；新建笔记直接进编辑。
    final mobileTitle = !_isEditing
        ? '速记阅读'
        : (_mobilePreviewInEdit
              ? '预览速记'
              : (_isExistingNote ? '编辑速记' : '新建速记'));

    return PopScope(
      canPop:
          !_saving &&
          (_allowPop || (!_isDirty && !(_isEditing && _isExistingNote))),
      onPopInvokedWithResult: (didPop, result) {
        if (!didPop && !_saving) {
          if (_isEditing && _isExistingNote) {
            _cancelEditToReadMode();
          } else {
            _attemptClose();
          }
        }
      },
      child: Scaffold(
        appBar: AppBar(
          leading: IconButton(
            icon: Icon(_isEditing ? Icons.close : Icons.arrow_back),
            tooltip: !_isEditing
                ? '返回'
                : (_isExistingNote ? '取消编辑' : '放弃新建'),
            onPressed: _saving
                ? null
                : (_isEditing && _isExistingNote
                      ? _cancelEditToReadMode
                      : _attemptClose),
          ),
          title: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                widget.subjectName,
                style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
              ),
              Text(
                mobileTitle,
                style: const TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
          actions: [
            if (!_isEditing) ...[
              IconButton(
                tooltip: '用当前速记 AI 出题',
                icon: Icon(Icons.auto_awesome_outlined, color: cs.primary),
                onPressed: _openAiQuizFromDraft,
              ),
              IconButton(
                tooltip: _isPinned ? '取消置顶' : '置顶到课程顶部',
                icon: Icon(
                  _isPinned ? Icons.push_pin : Icons.push_pin_outlined,
                  color: _isPinned ? cs.primary : cs.onSurfaceVariant,
                ),
                onPressed: _togglingPin ? null : _togglePinInReadMode,
              ),
              Padding(
                padding: const EdgeInsets.only(right: Gap.md),
                child: FilledButton.tonalIcon(
                  onPressed: _enterEditMode,
                  icon: const Icon(Icons.edit_outlined, size: 16),
                  label: const Text('编辑'),
                ),
              ),
            ] else ...[
              IconButton(
                tooltip: _mobilePreviewInEdit ? '返回编辑' : '预览效果',
                icon: Icon(
                  _mobilePreviewInEdit
                      ? Icons.edit_outlined
                      : Icons.visibility_outlined,
                ),
                onPressed: () => setState(
                  () => _mobilePreviewInEdit = !_mobilePreviewInEdit,
                ),
              ),
              IconButton(
                tooltip: _isPinned ? '取消置顶' : '置顶到课程顶部',
                icon: Icon(
                  _isPinned ? Icons.push_pin : Icons.push_pin_outlined,
                  color: _isPinned ? cs.primary : cs.onSurfaceVariant,
                ),
                onPressed: () => setState(() => _isPinned = !_isPinned),
              ),
              Padding(
                padding: const EdgeInsets.only(right: Gap.md),
                child: FilledButton(
                  onPressed: _saving
                      ? null
                      : () => _save(closeAfterSave: false),
                  child: Text(_saving ? '保存中…' : '保存'),
                ),
              ),
            ],
          ],
        ),
        body: SafeArea(
          child: ReadableWidth(
            maxWidth: 760,
            padding: const EdgeInsets.fromLTRB(Gap.lg, Gap.md, Gap.lg, Gap.lg),
            child: (!_isEditing || _mobilePreviewInEdit)
                ? _buildReadingView(
                    context,
                    showEmptyEditAction: !_isEditing,
                  )
                : _buildEditorColumn(
                    context,
                    titleFontSize: 21,
                    bodyFontSize: 15,
                  ),
          ),
        ),
      ),
    );
  }
}

class _ToolbarIconBtn extends StatelessWidget {
  const _ToolbarIconBtn({
    required this.tooltip,
    required this.onTap,
    this.icon,
    this.label,
  });

  final String tooltip;
  final VoidCallback onTap;
  final IconData? icon;
  final String? label;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Semantics(
      button: true,
      label: tooltip,
      child: ExcludeSemantics(
        child: Tooltip(
          message: tooltip,
          child: InkWell(
            borderRadius: BorderRadius.circular(5),
            onTap: onTap,
            child: SizedBox(
              width: 32,
              height: 30,
              child: Center(
                child: icon != null
                    ? Icon(icon, size: 17, color: cs.onSurfaceVariant)
                    : Text(
                        label ?? '',
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w700,
                          color: cs.onSurfaceVariant,
                        ),
                      ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
