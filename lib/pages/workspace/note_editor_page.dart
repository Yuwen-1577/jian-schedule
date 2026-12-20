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

/// 课程 Markdown 速记编辑器 2.0：
/// - 复用全功能 `AiMarkdownBody`（支持 GFM 表格、斜体、链接、复选框、带复制按钮代码块）；
/// - 内置 Markdown 快捷格式工具栏、4 套高频学生模板与实时字数/阅读时长统计；
/// - 桌面端双栏实时预览 + `Ctrl+S`/`Esc`，移动端编辑/阅读一键切换。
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

  /// 若提供 `onSave`，将在关闭编辑页前先落库，持久化失败时保留页面和草稿（P2-4.2）。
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

  late final TextEditingController _titleController;
  late final TextEditingController _bodyController;
  late final FocusNode _bodyFocus;
  late final String _initialTitle;
  late final String _initialBody;
  late final bool _initialPinned;
  late bool _isPinned;
  late bool _previewMode;
  bool _allowPop = false;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    _titleController = TextEditingController(
      text: widget.existing?.title ?? '',
    );
    _bodyController = TextEditingController(
      text: widget.existing?.markdown ?? '',
    );
    _bodyFocus = FocusNode();
    _isPinned = widget.existing?.isPinned ?? false;
    _initialTitle = _titleController.text;
    _initialBody = _bodyController.text;
    _initialPinned = _isPinned;
    // 打开已有长笔记默认进清爽阅读模式，新建笔记直接进编辑模式
    _previewMode =
        widget.existing != null && widget.existing!.markdown.trim().isNotEmpty;
  }

  bool get _isDirty =>
      _titleController.text != _initialTitle ||
      _bodyController.text != _initialBody ||
      _isPinned != _initialPinned;

  @override
  void dispose() {
    _titleController.dispose();
    _bodyController.dispose();
    _bodyFocus.dispose();
    super.dispose();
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
    if (_previewMode) {
      _previewMode = false;
    }
    setState(() {});
  }

  Future<void> _saveAndClose() async {
    if (_saving) return;
    final title = _titleController.text.trim();
    final body = _bodyController.text.trimRight();
    if (title.isEmpty && body.isEmpty) {
      Navigator.of(context).pop();
      return;
    }
    final effectiveTitle = title.isNotEmpty
        ? title
        : body.split('\n').first.replaceAll(RegExp(r'^#+\s*'), '').trim();
    final existing = widget.existing;
    final note = existing != null
        ? existing.copyWith(
            title: effectiveTitle.isEmpty ? '无标题速记' : effectiveTitle,
            markdown: body,
            isPinned: _isPinned,
          )
        : CourseNote(
            subjectId: widget.subjectId,
            title: effectiveTitle.isEmpty ? '无标题速记' : effectiveTitle,
            markdown: body,
            isPinned: _isPinned,
          );
    if (widget.onSave != null) {
      setState(() => _saving = true);
      try {
        await widget.onSave!(note);
      } catch (e) {
        if (!mounted) return;
        setState(() => _saving = false);
        AppToast.show(context, '保存失败，草稿已保留：$e', isError: true);
        return;
      }
      if (!mounted) return;
    }
    _allowPop = true;
    Navigator.of(context).pop(note);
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
      _saveAndClose();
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

  Widget _buildStatsFooter(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final body = _bodyController.text;
    final charCount = body.replaceAll(RegExp(r'\s+'), '').length;
    final lineCount = body.isEmpty ? 0 : body.split('\n').length;
    final readMin = charCount == 0 ? 0 : (charCount / 320).ceil();
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Row(
        children: [
          Expanded(
            child: Text(
              '$charCount 字 · $lineCount 行'
              '${readMin > 0 ? ' · 约 $readMin 分钟阅读' : ''}',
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

  Widget _buildPreviewBody(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final ws = WorkspaceColors.of(context);
    final title = _titleController.text.trim();
    final markdown = _bodyController.text;
    if (title.isEmpty && markdown.trim().isEmpty) {
      return Center(
        child: Text(
          '空白速记，开始输入 Markdown 即可实时预览',
          style: TextStyle(fontSize: 13.5, color: cs.onSurfaceVariant),
        ),
      );
    }
    return ListView(
      children: [
        if (title.isNotEmpty) ...[
          SelectableText(
            title,
            style: const TextStyle(
              fontSize: 23,
              fontWeight: FontWeight.w700,
              letterSpacing: -0.4,
            ),
          ),
          const SizedBox(height: Gap.md),
          Divider(color: ws.subtleBorder),
          const SizedBox(height: Gap.lg),
        ],
        if (markdown.trim().isNotEmpty)
          AiMarkdownBody(markdown: markdown, fontSize: 15),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final ws = WorkspaceColors.of(context);
    final desktop = isDesktopSize(MediaQuery.sizeOf(context));

    // Windows 横屏：左右实时分栏（左源码+格式工具栏 / 右全功能 AiMarkdownBody 预览 + Ctrl+S / Esc）
    if (desktop) {
      return PopScope(
        canPop: _allowPop || !_isDirty,
        onPopInvokedWithResult: (didPop, result) {
          if (!didPop) _attemptClose();
        },
        child: CallbackShortcuts(
          bindings: {
            const SingleActivator(LogicalKeyboardKey.keyS, control: true):
                _saveAndClose,
            const SingleActivator(LogicalKeyboardKey.escape): _attemptClose,
          },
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
                    const Text(
                      'Markdown 速记工作台',
                      style: TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    if (_isDirty) ...[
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
                    const SizedBox(width: Gap.xs),
                    SizedBox(
                      height: 28,
                      child: FilledButton(
                        onPressed: _saving ? null : _saveAndClose,
                        child: Text(_saving ? '保存中…' : '保存 (Ctrl+S)'),
                      ),
                    ),
                  ],
                ),
                Expanded(
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      // 左栏：标题 + 格式工具栏 + 源码编辑 + 字数统计
                      Expanded(
                        child: Padding(
                          padding: const EdgeInsets.fromLTRB(28, 20, 24, 16),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              TextField(
                                controller: _titleController,
                                onChanged: (_) => setState(() {}),
                                style: const TextStyle(
                                  fontSize: 20,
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
                              const SizedBox(height: 8),
                              _buildMarkdownToolbar(context),
                              const SizedBox(height: Gap.sm),
                              Expanded(
                                child: TextField(
                                  controller: _bodyController,
                                  focusNode: _bodyFocus,
                                  onChanged: (_) => setState(() {}),
                                  maxLines: null,
                                  expands: true,
                                  textAlignVertical: TextAlignVertical.top,
                                  style: const TextStyle(
                                    fontSize: 14,
                                    height: 1.7,
                                  ),
                                  decoration: const InputDecoration(
                                    hintText:
                                        '支持完整 Markdown 语法：\n'
                                        '# 一级标题 / ## 二级标题 / 表格 | A | B |\n'
                                        '- 要点列表 / 1. 有序列表 / - [ ] 待办\n'
                                        '> 引用重点 / **加粗** / *斜体* / `行内代码`',
                                    border: InputBorder.none,
                                    enabledBorder: InputBorder.none,
                                    focusedBorder: InputBorder.none,
                                    filled: false,
                                    contentPadding: EdgeInsets.zero,
                                  ),
                                ),
                              ),
                              Divider(color: ws.subtleBorder),
                              _buildStatsFooter(context),
                            ],
                          ),
                        ),
                      ),
                      VerticalDivider(width: 1, color: ws.subtleBorder),
                      // 右栏：全功能 AiMarkdownBody 实时渲染预览
                      Expanded(
                        child: Container(
                          color: ws.cardBg,
                          padding: const EdgeInsets.fromLTRB(28, 22, 28, 24),
                          child: _buildPreviewBody(context),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }

    return PopScope(
      canPop: _allowPop || !_isDirty,
      onPopInvokedWithResult: (didPop, result) {
        if (!didPop) _attemptClose();
      },
      child: Scaffold(
        appBar: AppBar(
          leading: IconButton(
            icon: const Icon(Icons.arrow_back),
            tooltip: '返回',
            onPressed: _attemptClose,
          ),
          title: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                widget.subjectName,
                style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
              ),
              Text(
                _previewMode ? '阅读速记' : '编辑速记',
                style: const TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
          actions: [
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
              onPressed: () => setState(() => _isPinned = !_isPinned),
            ),
            IconButton(
              tooltip: _previewMode ? '切换到编辑' : '切换到 Markdown 预览',
              icon: Icon(
                _previewMode ? Icons.edit_outlined : Icons.visibility_outlined,
              ),
              onPressed: () => setState(() => _previewMode = !_previewMode),
            ),
            Padding(
              padding: const EdgeInsets.only(right: Gap.md),
              child: FilledButton(
                onPressed: _saving ? null : _saveAndClose,
                child: Text(_saving ? '保存中…' : '保存'),
              ),
            ),
          ],
        ),
        body: SafeArea(
          child: ReadableWidth(
            maxWidth: 760,
            padding: const EdgeInsets.fromLTRB(Gap.lg, Gap.md, Gap.lg, Gap.lg),
            child: _previewMode
                ? _buildPreviewBody(context)
                : Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      TextField(
                        controller: _titleController,
                        onChanged: (_) => setState(() {}),
                        style: const TextStyle(
                          fontSize: 21,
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
                      const SizedBox(height: 8),
                      _buildMarkdownToolbar(context),
                      const SizedBox(height: Gap.sm),
                      Expanded(
                        child: TextField(
                          controller: _bodyController,
                          focusNode: _bodyFocus,
                          onChanged: (_) => setState(() {}),
                          maxLines: null,
                          expands: true,
                          textAlignVertical: TextAlignVertical.top,
                          style: const TextStyle(fontSize: 15, height: 1.7),
                          decoration: const InputDecoration(
                            hintText:
                                '支持完整 Markdown（# 标题、表格、- [ ] 待办、> 引用、``` 代码块、**加粗**）\n'
                                '点击上方「模板」可一键套用课堂速记、复习提纲或错题复盘…',
                            border: InputBorder.none,
                            enabledBorder: InputBorder.none,
                            focusedBorder: InputBorder.none,
                            filled: false,
                            contentPadding: EdgeInsets.zero,
                          ),
                        ),
                      ),
                      Divider(color: ws.subtleBorder),
                      _buildStatsFooter(context),
                    ],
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
    return Tooltip(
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
    );
  }
}
