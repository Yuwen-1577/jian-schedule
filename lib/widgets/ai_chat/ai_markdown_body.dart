import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../theme/app_theme.dart';
import '../app_toast.dart';
import 'ai_rich_block_view.dart';

/// 零依赖轻量 Markdown 渲染器（专为 AI 对话流式输出与速记预览优化）：
/// - 支持标题、列表、复选框、引用块、分隔线、表格、加粗、斜体、行内代码、围栏代码块与实时 Generative UI 组件块 (` ```ui `)；
/// - 所有代码块与行内代码均使用 [AppTypography.monoStyle]（Windows 下 Consolas + 微软雅黑回退，杜绝宋体）。
class AiMarkdownBody extends StatelessWidget {
  const AiMarkdownBody({
    super.key,
    required this.markdown,
    this.fontSize = 14,
    this.selectable = true,
    this.isStreaming = false,
    this.onOpenSubject,
  });

  final String markdown;
  final double fontSize;
  final bool selectable;
  final bool isStreaming;
  final ValueChanged<String>? onOpenSubject;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final ws = WorkspaceColors.of(context);
    final lines = markdown.replaceAll('\r\n', '\n').split('\n');
    final widgets = <Widget>[];

    var inCodeBlock = false;
    var codeLang = '';
    final codeBuffer = <String>[];

    void flushCodeBlock({bool unclosed = false}) {
      if (codeBuffer.isEmpty && !inCodeBlock) return;
      final codeText = codeBuffer.join('\n');
      if (AiRichBlockView.isRichBlockLanguage(codeLang)) {
        if (unclosed && isStreaming) {
          widgets.add(const AiRichBlockPendingPlaceholder());
        } else if (codeText.trim().isNotEmpty) {
          widgets.add(
            SelectionContainer.disabled(
              child: AiRichBlockView(
                rawJson: codeText,
                languageHint: codeLang,
                onOpenSubject: onOpenSubject,
              ),
            ),
          );
        }
      } else {
        widgets.add(
          _CodeBlockCard(
            language: codeLang,
            code: codeText,
            fontSize: (fontSize - 1.5).clamp(11.5, 14.0),
          ),
        );
      }
      codeBuffer.clear();
      codeLang = '';
    }

    final orderedListRe = RegExp(r'^(\d+)\.\s+(.*)$');
    final headingRe = RegExp(r'^(#{1,4})\s+(.*)$');

    int i = 0;
    while (i < lines.length) {
      final rawLine = lines[i];
      final trimmed = rawLine.trim();

      if (trimmed.startsWith('```')) {
        if (inCodeBlock) {
          flushCodeBlock();
          inCodeBlock = false;
        } else {
          inCodeBlock = true;
          codeLang = trimmed.substring(3).trim();
        }
        i++;
        continue;
      }

      if (inCodeBlock) {
        codeBuffer.add(rawLine);
        i++;
        continue;
      }

      // 表格检测：当前行与下一行均为 | ... | 结构且下一行为分隔行
      if (trimmed.startsWith('|') &&
          trimmed.contains('|') &&
          i + 1 < lines.length &&
          _isTableSeparator(lines[i + 1].trim())) {
        final tableLines = <String>[trimmed];
        i += 2; // 跳过表头与分隔行
        while (i < lines.length && lines[i].trim().startsWith('|')) {
          tableLines.add(lines[i].trim());
          i++;
        }
        widgets.add(_buildTable(context, tableLines, cs, ws));
        continue;
      }

      if (trimmed.isEmpty) {
        if (widgets.isNotEmpty && widgets.last is! SizedBox) {
          widgets.add(const SizedBox(height: 6));
        }
        i++;
        continue;
      }

      if (trimmed == '---' || trimmed == '***' || trimmed == '___') {
        widgets.add(
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Divider(color: ws.subtleBorder),
          ),
        );
        i++;
        continue;
      }

      final headingMatch = headingRe.firstMatch(trimmed);
      if (headingMatch != null) {
        final level = headingMatch.group(1)!.length;
        final text = headingMatch.group(2)!;
        final hSize = switch (level) {
          1 => fontSize + 4.5,
          2 => fontSize + 2.5,
          3 => fontSize + 1.0,
          _ => fontSize,
        };
        widgets.add(
          Padding(
            padding: EdgeInsets.only(top: level <= 2 ? 10 : 6, bottom: 4),
            child: _AiRichInlineText(
              text: text,
              baseStyle: AppTypography.uiStyle(
                fontSize: hSize,
                fontWeight: FontWeight.w700,
                color: cs.onSurface,
                height: 1.4,
              ),
            ),
          ),
        );
        i++;
        continue;
      }

      if (trimmed.startsWith('> ')) {
        widgets.add(
          Container(
            margin: const EdgeInsets.only(bottom: 6),
            padding: const EdgeInsets.fromLTRB(10, 6, 10, 6),
            decoration: BoxDecoration(
              color: cs.surfaceContainerLow,
              borderRadius: const BorderRadius.only(
                topRight: Radius.circular(6),
                bottomRight: Radius.circular(6),
              ),
              border: Border(left: BorderSide(color: cs.primary, width: 3)),
            ),
            child: _AiRichInlineText(
              text: trimmed.substring(2),
              baseStyle: AppTypography.uiStyle(
                fontSize: fontSize - 0.5,
                height: 1.55,
                color: cs.onSurfaceVariant,
              ),
            ),
          ),
        );
        i++;
        continue;
      }

      if (trimmed.startsWith('- [ ] ') ||
          trimmed.startsWith('- [x] ') ||
          trimmed.startsWith('- [X] ')) {
        final checked = trimmed[3].toLowerCase() == 'x';
        widgets.add(
          Padding(
            padding: const EdgeInsets.only(left: 4, bottom: 4),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.only(top: 3, right: 7),
                  child: Icon(
                    checked
                        ? Icons.check_box_rounded
                        : Icons.check_box_outline_blank_rounded,
                    size: 15,
                    color: checked ? ws.done : cs.onSurfaceVariant,
                  ),
                ),
                Expanded(
                  child: _AiRichInlineText(
                    text: trimmed.substring(6),
                    baseStyle: AppTypography.uiStyle(
                      fontSize: fontSize,
                      height: 1.6,
                      decoration: checked ? TextDecoration.lineThrough : null,
                      color: checked ? cs.onSurfaceVariant : cs.onSurface,
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
        i++;
        continue;
      }

      if (trimmed.startsWith('- ') || trimmed.startsWith('* ')) {
        widgets.add(
          Padding(
            padding: const EdgeInsets.only(left: 4, bottom: 4),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.only(top: 1, right: 6),
                  child: Text(
                    '•',
                    style: AppTypography.uiStyle(
                      fontSize: fontSize,
                      color: cs.primary,
                      fontWeight: FontWeight.w700,
                      height: 1.55,
                    ),
                  ),
                ),
                Expanded(
                  child: _AiRichInlineText(
                    text: trimmed.substring(2),
                    baseStyle: AppTypography.uiStyle(
                      fontSize: fontSize,
                      height: 1.6,
                      color: cs.onSurface,
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
        i++;
        continue;
      }

      final orderedMatch = orderedListRe.firstMatch(trimmed);
      if (orderedMatch != null) {
        widgets.add(
          Padding(
            padding: const EdgeInsets.only(left: 4, bottom: 4),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.only(right: 6),
                  child: Text(
                    '${orderedMatch.group(1)}.',
                    style: AppTypography.uiStyle(
                      fontSize: fontSize - 0.5,
                      color: cs.primary,
                      fontWeight: FontWeight.w600,
                      height: 1.6,
                      fontFeatures: tabularFigureFeatures,
                    ),
                  ),
                ),
                Expanded(
                  child: _AiRichInlineText(
                    text: orderedMatch.group(2)!,
                    baseStyle: AppTypography.uiStyle(
                      fontSize: fontSize,
                      height: 1.6,
                      color: cs.onSurface,
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
        i++;
        continue;
      }

      widgets.add(
        Padding(
          padding: const EdgeInsets.only(bottom: 5),
          child: _AiRichInlineText(
            text: rawLine,
            baseStyle: AppTypography.uiStyle(
              fontSize: fontSize,
              height: 1.65,
              color: cs.onSurface,
            ),
          ),
        ),
      );
      i++;
    }

    if (inCodeBlock || codeBuffer.isNotEmpty) {
      flushCodeBlock(unclosed: true);
    }

    final column = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: widgets,
    );

    if (!selectable) return column;
    return SelectionArea(child: column);
  }

  static bool _isTableSeparator(String line) {
    if (!line.contains('|')) return false;
    final stripped = line.replaceAll('|', '').replaceAll(':', '').trim();
    if (stripped.isEmpty) return false;
    return RegExp(r'^[-\s]+$').hasMatch(stripped);
  }

  static List<String> _splitTableRow(String line) {
    var trimmed = line.trim();
    if (trimmed.startsWith('|')) trimmed = trimmed.substring(1);
    if (trimmed.endsWith('|')) {
      trimmed = trimmed.substring(0, trimmed.length - 1);
    }
    return trimmed.split('|').map((e) => e.trim()).toList();
  }

  Widget _buildTable(
    BuildContext context,
    List<String> rows,
    ColorScheme cs,
    WorkspaceColors ws,
  ) {
    final parsed = rows.map(_splitTableRow).toList();
    if (parsed.isEmpty) return const SizedBox.shrink();
    final colCount = parsed.fold<int>(
      1,
      (maxC, r) => r.length > maxC ? r.length : maxC,
    );

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Container(
          decoration: BoxDecoration(
            border: Border.all(color: ws.subtleBorder, width: 0.75),
            borderRadius: BorderRadius.circular(8),
          ),
          clipBehavior: Clip.antiAlias,
          child: Table(
            defaultColumnWidth: const IntrinsicColumnWidth(),
            border: TableBorder.symmetric(
              inside: BorderSide(color: ws.subtleBorder, width: 0.5),
            ),
            children: [
              for (var rIdx = 0; rIdx < parsed.length; rIdx++)
                TableRow(
                  decoration: rIdx == 0
                      ? BoxDecoration(color: cs.surfaceContainerLow)
                      : null,
                  children: [
                    for (var cIdx = 0; cIdx < colCount; cIdx++)
                      Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 7,
                        ),
                        child: _AiRichInlineText(
                          text: cIdx < parsed[rIdx].length
                              ? parsed[rIdx][cIdx]
                              : '',
                          baseStyle: AppTypography.uiStyle(
                            fontSize: fontSize - 1,
                            fontWeight:
                                rIdx == 0 ? FontWeight.w600 : FontWeight.w400,
                            color: cs.onSurface,
                            height: 1.45,
                          ),
                        ),
                      ),
                  ],
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _CodeBlockCard extends StatelessWidget {
  const _CodeBlockCard({
    required this.language,
    required this.code,
    required this.fontSize,
  });

  final String language;
  final String code;
  final double fontSize;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final ws = WorkspaceColors.of(context);
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(top: 4, bottom: 8),
      decoration: BoxDecoration(
        color: cs.surfaceContainerLow,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: ws.subtleBorder, width: 0.75),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
            decoration: BoxDecoration(
              color: cs.surfaceContainer,
              border: Border(
                bottom: BorderSide(color: ws.subtleBorder, width: 0.75),
              ),
            ),
            child: Row(
              children: [
                Text(
                  language.isNotEmpty ? language : 'code',
                  style: AppTypography.monoStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    color: cs.onSurfaceVariant,
                  ),
                ),
                const Spacer(),
                InkWell(
                  borderRadius: BorderRadius.circular(4),
                  onTap: () {
                    Clipboard.setData(ClipboardData(text: code));
                    AppToast.show(context, '已复制代码片段');
                  },
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 2,
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.copy_rounded,
                          size: 12.5,
                          color: cs.onSurfaceVariant,
                        ),
                        const SizedBox(width: 4),
                        Text(
                          '复制',
                          style: AppTypography.uiStyle(
                            fontSize: 11,
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.all(10),
            child: Text(
              code,
              style: AppTypography.monoStyle(
                fontSize: fontSize,
                height: 1.5,
                color: cs.onSurface,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _AiRichInlineText extends StatelessWidget {
  const _AiRichInlineText({required this.text, required this.baseStyle});

  final String text;
  final TextStyle baseStyle;

  List<InlineSpan> _parseInline(
    String input,
    ColorScheme cs, {
    required bool bold,
    required bool italic,
  }) {
    final spans = <InlineSpan>[];
    final pattern = RegExp(
      r'(\*\*(.+?)\*\*|`([^`]+)`|\*([^*]+?)\*|\[([^\]]+)\]\(([^)]+)\))',
    );
    var start = 0;

    for (final match in pattern.allMatches(input)) {
      if (match.start > start) {
        spans.add(
          TextSpan(
            text: input.substring(start, match.start),
            style: TextStyle(
              fontWeight: bold ? FontWeight.w700 : null,
              fontStyle: italic ? FontStyle.italic : null,
            ),
          ),
        );
      }

      if (match.group(2) != null) {
        spans.addAll(
          _parseInline(match.group(2)!, cs, bold: true, italic: italic),
        );
      } else if (match.group(3) != null) {
        final code = match.group(3)!;
        spans.add(
          WidgetSpan(
            alignment: PlaceholderAlignment.middle,
            child: Container(
              margin: const EdgeInsets.symmetric(horizontal: 2),
              padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
              decoration: BoxDecoration(
                color: cs.surfaceContainerHigh,
                borderRadius: BorderRadius.circular(4),
              ),
              child: Text(
                code,
                style: AppTypography.monoStyle(
                  fontSize: ((baseStyle.fontSize ?? 14) - 1.5).clamp(11.0, 14.0),
                  fontWeight: bold ? FontWeight.w700 : FontWeight.w500,
                  color: cs.onSurface,
                  height: 1.25,
                ),
              ),
            ),
          ),
        );
      } else if (match.group(4) != null) {
        spans.addAll(
          _parseInline(match.group(4)!, cs, bold: bold, italic: true),
        );
      } else if (match.group(5) != null) {
        spans.add(
          TextSpan(
            text: match.group(5),
            style: TextStyle(
              color: cs.primary,
              decoration: TextDecoration.underline,
              fontWeight: bold ? FontWeight.w700 : null,
            ),
          ),
        );
      }
      start = match.end;
    }

    if (start < input.length) {
      spans.add(
        TextSpan(
          text: input.substring(start),
          style: TextStyle(
            fontWeight: bold ? FontWeight.w700 : null,
            fontStyle: italic ? FontStyle.italic : null,
          ),
        ),
      );
    }
    return spans;
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Text.rich(
      TextSpan(
        style: baseStyle,
        children: _parseInline(text, cs, bold: false, italic: false),
      ),
    );
  }
}
