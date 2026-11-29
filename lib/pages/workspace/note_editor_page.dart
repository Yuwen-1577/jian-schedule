import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../../models/workspace/course_note.dart';
import '../../providers/workspace_provider.dart';
import '../../theme/app_theme.dart';
import '../../theme/responsive.dart';
import '../../widgets/app_toast.dart';
import '../../widgets/desktop_window_bar.dart';
import 'ai_quiz_sheet.dart';

/// 轻量课程 Markdown 速记编辑器与阅读视图（纯 Flutter 零重依赖）。
class NoteEditorPage extends StatefulWidget {
  const NoteEditorPage({
    super.key,
    required this.subjectId,
    required this.subjectName,
    this.existing,
  });

  final String subjectId;
  final String subjectName;
  final CourseNote? existing;

  @override
  State<NoteEditorPage> createState() => _NoteEditorPageState();
}

class _NoteEditorPageState extends State<NoteEditorPage> {
  late final TextEditingController _titleController;
  late final TextEditingController _bodyController;
  late bool _isPinned;
  late bool _previewMode;

  @override
  void initState() {
    super.initState();
    _titleController = TextEditingController(
      text: widget.existing?.title ?? '',
    );
    _bodyController = TextEditingController(
      text: widget.existing?.markdown ?? '',
    );
    _isPinned = widget.existing?.isPinned ?? false;
    // 打开已有长笔记默认进清爽阅读模式，新建笔记直接进编辑模式
    _previewMode =
        widget.existing != null && widget.existing!.markdown.trim().isNotEmpty;
  }

  @override
  void dispose() {
    _titleController.dispose();
    _bodyController.dispose();
    super.dispose();
  }

  void _saveAndClose() {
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
    Navigator.of(context).pop(note);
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

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final ws = WorkspaceColors.of(context);
    final desktop = isDesktopLayout(MediaQuery.sizeOf(context).width);

    // Windows 横屏：左右实时分栏（左编辑 / 右 Markdown 即时预览 + Ctrl+S 快捷键）
    if (desktop) {
      return CallbackShortcuts(
        bindings: {
          const SingleActivator(LogicalKeyboardKey.keyS, control: true):
              _saveAndClose,
        },
        child: Scaffold(
          body: Column(
            children: [
              DesktopHeaderBar(
                leading: [
                  TextButton.icon(
                    onPressed: () => Navigator.of(context).pop(),
                    icon: const Icon(Icons.arrow_back, size: 15),
                    label: Text(widget.subjectName),
                  ),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 6),
                    child: Text(
                      '/',
                      style: TextStyle(
                        color: cs.onSurfaceVariant.withValues(alpha: 0.5),
                      ),
                    ),
                  ),
                  const Text(
                    'Markdown 速记工作台',
                    style: TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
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
                      onPressed: _saveAndClose,
                      child: const Text('保存 (Ctrl+S)'),
                    ),
                  ),
                ],
              ),
              Expanded(
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    // 左栏：源码编辑
                    Expanded(
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(28, 22, 24, 24),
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
                            Divider(color: ws.subtleBorder),
                            const SizedBox(height: Gap.sm),
                            Expanded(
                              child: TextField(
                                controller: _bodyController,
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
                                      '支持 Markdown 语法：\n'
                                      '# 一级标题 / ## 二级标题\n'
                                      '- 要点列表\n'
                                      '> 引用重点\n'
                                      '**加粗重点** 与 `行内代码`',
                                  border: InputBorder.none,
                                  enabledBorder: InputBorder.none,
                                  focusedBorder: InputBorder.none,
                                  filled: false,
                                  contentPadding: EdgeInsets.zero,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                    VerticalDivider(width: 1, color: ws.subtleBorder),
                    // 右栏：实时渲染预览
                    Expanded(
                      child: Container(
                        color: ws.cardBg,
                        padding: const EdgeInsets.fromLTRB(28, 22, 28, 24),
                        child:
                            _titleController.text.trim().isEmpty &&
                                _bodyController.text.trim().isEmpty
                            ? Center(
                                child: Text(
                                  '实时预览区 · 在左侧输入 Markdown 即时渲染',
                                  style: TextStyle(
                                    fontSize: 13,
                                    color: cs.onSurfaceVariant.withValues(
                                      alpha: 0.65,
                                    ),
                                  ),
                                ),
                              )
                            : _MarkdownPreview(
                                title: _titleController.text.trim(),
                                markdown: _bodyController.text,
                              ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      );
    }

    return Scaffold(
      appBar: AppBar(
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              widget.subjectName,
              style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
            ),
            Text(
              _previewMode ? '阅读速记' : '编辑速记',
              style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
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
              onPressed: _saveAndClose,
              child: const Text('保存'),
            ),
          ),
        ],
      ),
      body: ReadableWidth(
        maxWidth: 760,
        padding: const EdgeInsets.fromLTRB(Gap.xl, Gap.lg, Gap.xl, Gap.xxl),
        child: _previewMode
            ? _MarkdownPreview(
                title: _titleController.text.trim(),
                markdown: _bodyController.text,
              )
            : Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  TextField(
                    controller: _titleController,
                    style: const TextStyle(
                      fontSize: 22,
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
                  Divider(color: ws.subtleBorder),
                  const SizedBox(height: Gap.md),
                  Expanded(
                    child: TextField(
                      controller: _bodyController,
                      maxLines: null,
                      expands: true,
                      textAlignVertical: TextAlignVertical.top,
                      style: const TextStyle(fontSize: 15, height: 1.7),
                      decoration: const InputDecoration(
                        hintText:
                            '支持轻量 Markdown（# 标题、- 列表、> 引用、``` 代码块、**加粗**）\n'
                            '随手记下老师划的重点，或把外部整理好的复习提纲粘贴归档于此…',
                        border: InputBorder.none,
                        enabledBorder: InputBorder.none,
                        focusedBorder: InputBorder.none,
                        filled: false,
                        contentPadding: EdgeInsets.zero,
                      ),
                    ),
                  ),
                ],
              ),
      ),
    );
  }
}

/// 零依赖轻量 Markdown 阅读器：覆盖大学笔记高频语法（标题/列表/引用/代码块/加粗/行内代码）。
class _MarkdownPreview extends StatelessWidget {
  const _MarkdownPreview({required this.title, required this.markdown});

  final String title;
  final String markdown;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final ws = WorkspaceColors.of(context);
    final lines = markdown.split('\n');
    final widgets = <Widget>[];

    if (title.isNotEmpty) {
      widgets.add(
        Text(
          title,
          style: const TextStyle(
            fontSize: 24,
            fontWeight: FontWeight.w700,
            letterSpacing: -0.4,
          ),
        ),
      );
      widgets.add(const SizedBox(height: Gap.md));
      widgets.add(Divider(color: ws.subtleBorder));
      widgets.add(const SizedBox(height: Gap.lg));
    }

    var inCodeBlock = false;
    final codeBuffer = <String>[];

    void flushCodeBlock() {
      if (codeBuffer.isEmpty) return;
      widgets.add(
        Container(
          width: double.infinity,
          margin: const EdgeInsets.only(bottom: Gap.md),
          padding: const EdgeInsets.all(Gap.md),
          decoration: BoxDecoration(
            color: cs.surfaceContainerLow,
            borderRadius: BorderRadius.circular(AppRadius.sm),
            border: Border.all(color: ws.subtleBorder),
          ),
          child: SelectableText(
            codeBuffer.join('\n'),
            style: const TextStyle(
              fontFamily: 'monospace',
              fontSize: 13,
              height: 1.55,
            ),
          ),
        ),
      );
      codeBuffer.clear();
    }

    for (final rawLine in lines) {
      final trimmed = rawLine.trim();
      if (trimmed.startsWith('```')) {
        if (inCodeBlock) {
          flushCodeBlock();
        }
        inCodeBlock = !inCodeBlock;
        continue;
      }
      if (inCodeBlock) {
        codeBuffer.add(rawLine);
        continue;
      }
      if (trimmed.isEmpty) {
        widgets.add(const SizedBox(height: Gap.sm));
        continue;
      }
      if (trimmed.startsWith('### ')) {
        widgets.add(
          Padding(
            padding: const EdgeInsets.only(top: Gap.md, bottom: Gap.xs),
            child: Text(
              trimmed.substring(4),
              style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
            ),
          ),
        );
      } else if (trimmed.startsWith('## ')) {
        widgets.add(
          Padding(
            padding: const EdgeInsets.only(top: Gap.lg, bottom: Gap.xs),
            child: Text(
              trimmed.substring(3),
              style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
            ),
          ),
        );
      } else if (trimmed.startsWith('# ')) {
        widgets.add(
          Padding(
            padding: const EdgeInsets.only(top: Gap.lg, bottom: Gap.sm),
            child: Text(
              trimmed.substring(2),
              style: const TextStyle(fontSize: 21, fontWeight: FontWeight.w700),
            ),
          ),
        );
      } else if (trimmed.startsWith('> ')) {
        widgets.add(
          Container(
            margin: const EdgeInsets.only(bottom: Gap.sm),
            padding: const EdgeInsets.fromLTRB(Gap.md, Gap.sm, Gap.md, Gap.sm),
            decoration: BoxDecoration(
              color: cs.surfaceContainerLow,
              border: Border(left: BorderSide(color: cs.primary, width: 3)),
            ),
            child: _RichInlineText(
              text: trimmed.substring(2),
              baseStyle: TextStyle(
                fontSize: 14.5,
                height: 1.6,
                color: cs.onSurfaceVariant,
              ),
            ),
          ),
        );
      } else if (trimmed.startsWith('- ') || trimmed.startsWith('* ')) {
        widgets.add(
          Padding(
            padding: const EdgeInsets.only(left: Gap.sm, bottom: Gap.xs),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '•  ',
                  style: TextStyle(
                    fontSize: 15,
                    color: cs.primary,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                Expanded(
                  child: _RichInlineText(
                    text: trimmed.substring(2),
                    baseStyle: TextStyle(
                      fontSize: 15,
                      height: 1.65,
                      color: cs.onSurface,
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
      } else {
        widgets.add(
          Padding(
            padding: const EdgeInsets.only(bottom: Gap.sm),
            child: _RichInlineText(
              text: rawLine,
              baseStyle: TextStyle(
                fontSize: 15,
                height: 1.7,
                color: cs.onSurface,
              ),
            ),
          ),
        );
      }
    }
    flushCodeBlock();

    if (widgets.isEmpty) {
      return Center(
        child: Text(
          '空白速记，点击右上角编辑图标开始记录',
          style: TextStyle(color: cs.onSurfaceVariant),
        ),
      );
    }
    return ListView(children: widgets);
  }
}

class _RichInlineText extends StatelessWidget {
  const _RichInlineText({required this.text, required this.baseStyle});

  final String text;
  final TextStyle baseStyle;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final spans = <InlineSpan>[];
    final pattern = RegExp(r'(\*\*(.+?)\*\*|`([^`]+)`)');
    var start = 0;

    for (final match in pattern.allMatches(text)) {
      if (match.start > start) {
        spans.add(TextSpan(text: text.substring(start, match.start)));
      }
      if (match.group(2) != null) {
        spans.add(
          TextSpan(
            text: match.group(2),
            style: const TextStyle(fontWeight: FontWeight.w700),
          ),
        );
      } else if (match.group(3) != null) {
        spans.add(
          TextSpan(
            text: ' ${match.group(3)} ',
            style: TextStyle(
              fontFamily: 'monospace',
              fontSize: (baseStyle.fontSize ?? 15) - 1,
              backgroundColor: cs.surfaceContainerHigh,
            ),
          ),
        );
      }
      start = match.end;
    }
    if (start < text.length) {
      spans.add(TextSpan(text: text.substring(start)));
    }
    return SelectableText.rich(TextSpan(style: baseStyle, children: spans));
  }
}
