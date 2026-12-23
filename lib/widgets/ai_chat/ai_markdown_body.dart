import 'dart:collection';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../theme/app_theme.dart';
import '../app_toast.dart';
import 'ai_rich_block_view.dart';

/// 零依赖轻量 Markdown 渲染器（专为 AI 对话流式输出与速记预览优化）：
/// - 支持标题、列表、复选框、引用块、分隔线、表格、加粗、斜体、行内代码、围栏代码块与实时 Generative UI 组件块 (` ```ui `)；
/// - 所有代码块与行内代码均使用 [AppTypography.monoStyle]（Windows 下 Consolas + 微软雅黑回退，杜绝宋体）；
/// - 静态正则 + 有界 LRU AST 缓存（128 条），已定稿消息重建时 O(1) 命中零重复正则/分段解析。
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

  static const int _maxParseCacheEntries = 128;

  static final RegExp _orderedListRe = RegExp(r'^(\d+)\.\s+(.*)$');
  static final RegExp _headingRe = RegExp(r'^(#{1,4})\s+(.*)$');
  static final RegExp _tableSepRe = RegExp(r'^[-\s]+$');
  static final RegExp _inlinePattern = RegExp(
    r'(\*\*(.+?)\*\*|`([^`]+)`|\*([^*]+?)\*|\[([^\]]+)\]\(([^)]+)\))',
  );

  // 已定稿消息的有界 LRU 块级+行内 AST 缓存（key = rawMarkdown）
  static final LinkedHashMap<String, List<_MdBlock>> _parseCache =
      LinkedHashMap<String, List<_MdBlock>>();

  // 流式单槽缓存，避免流式文本未变时的重复解析且不污染已定稿 LRU 缓存
  static String? _lastStreamingSource;
  static List<_MdBlock>? _lastStreamingBlocks;

  @visibleForTesting
  static int debugParseCount = 0;

  @visibleForTesting
  static int get debugParseCacheSize => _parseCache.length;

  @visibleForTesting
  static void clearParseCacheForTest() {
    _parseCache.clear();
    _lastStreamingSource = null;
    _lastStreamingBlocks = null;
    debugParseCount = 0;
  }

  static List<_MdBlock> _getOrParseBlocks(
    String rawMarkdown, {
    required bool isStreaming,
  }) {
    if (isStreaming) {
      if (_lastStreamingSource == rawMarkdown && _lastStreamingBlocks != null) {
        return _lastStreamingBlocks!;
      }
      final parsed = _parseMarkdownBlocks(rawMarkdown);
      _lastStreamingSource = rawMarkdown;
      _lastStreamingBlocks = parsed;
      return parsed;
    }

    final cached = _parseCache.remove(rawMarkdown);
    if (cached != null) {
      _parseCache[rawMarkdown] = cached;
      return cached;
    }

    final parsed = _parseMarkdownBlocks(rawMarkdown);
    if (_parseCache.length >= _maxParseCacheEntries) {
      _parseCache.remove(_parseCache.keys.first);
    }
    _parseCache[rawMarkdown] = parsed;
    return parsed;
  }

  static List<_MdBlock> _parseMarkdownBlocks(String rawMarkdown) {
    debugParseCount++;
    final lines = rawMarkdown.replaceAll('\r\n', '\n').split('\n');
    final blocks = <_MdBlock>[];

    var inCodeBlock = false;
    var codeLang = '';
    final codeBuffer = <String>[];

    void flushCodeBlock({bool unclosed = false}) {
      if (codeBuffer.isEmpty && !inCodeBlock) return;
      final codeText = codeBuffer.join('\n');
      if (AiRichBlockView.isRichBlockLanguage(codeLang)) {
        blocks.add(
          _MdRichBlock(
            language: codeLang,
            rawJson: codeText,
            unclosed: unclosed,
          ),
        );
      } else {
        blocks.add(_MdCodeBlock(language: codeLang, code: codeText));
      }
      codeBuffer.clear();
      codeLang = '';
    }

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
        final parsedRows = <List<List<_MdInlineNode>>>[
          _splitTableRow(trimmed).map(_parseInlineNodes).toList(growable: false),
        ];
        i += 2; // 跳过表头与分隔行
        while (i < lines.length && lines[i].trim().startsWith('|')) {
          parsedRows.add(
            _splitTableRow(
              lines[i].trim(),
            ).map(_parseInlineNodes).toList(growable: false),
          );
          i++;
        }
        final colCount = parsedRows.fold<int>(
          1,
          (maxC, r) => r.length > maxC ? r.length : maxC,
        );
        blocks.add(
          _MdTableBlock(
            rows: List<List<List<_MdInlineNode>>>.unmodifiable(parsedRows),
            colCount: colCount,
          ),
        );
        continue;
      }

      if (trimmed.isEmpty) {
        if (blocks.isNotEmpty && blocks.last is! _MdSpacerBlock) {
          blocks.add(const _MdSpacerBlock());
        }
        i++;
        continue;
      }

      if (trimmed == '---' || trimmed == '***' || trimmed == '___') {
        blocks.add(const _MdDividerBlock());
        i++;
        continue;
      }

      final headingMatch = _headingRe.firstMatch(trimmed);
      if (headingMatch != null) {
        blocks.add(
          _MdHeadingBlock(
            level: headingMatch.group(1)!.length,
            nodes: _parseInlineNodes(headingMatch.group(2)!),
          ),
        );
        i++;
        continue;
      }

      if (trimmed.startsWith('> ')) {
        blocks.add(_MdQuoteBlock(_parseInlineNodes(trimmed.substring(2))));
        i++;
        continue;
      }

      if (trimmed.startsWith('- [ ] ') ||
          trimmed.startsWith('- [x] ') ||
          trimmed.startsWith('- [X] ')) {
        blocks.add(
          _MdCheckboxBlock(
            checked: trimmed[3].toLowerCase() == 'x',
            nodes: _parseInlineNodes(trimmed.substring(6)),
          ),
        );
        i++;
        continue;
      }

      if (trimmed.startsWith('- ') || trimmed.startsWith('* ')) {
        blocks.add(_MdBulletBlock(_parseInlineNodes(trimmed.substring(2))));
        i++;
        continue;
      }

      final orderedMatch = _orderedListRe.firstMatch(trimmed);
      if (orderedMatch != null) {
        blocks.add(
          _MdOrderedBlock(
            number: orderedMatch.group(1)!,
            nodes: _parseInlineNodes(orderedMatch.group(2)!),
          ),
        );
        i++;
        continue;
      }

      blocks.add(_MdParagraphBlock(_parseInlineNodes(rawLine)));
      i++;
    }

    if (inCodeBlock || codeBuffer.isNotEmpty) {
      flushCodeBlock(unclosed: true);
    }

    return List<_MdBlock>.unmodifiable(blocks);
  }

  static List<_MdInlineNode> _parseInlineNodes(
    String input, {
    bool bold = false,
    bool italic = false,
  }) {
    if (input.isEmpty) return const [];
    final nodes = <_MdInlineNode>[];
    var start = 0;

    for (final match in _inlinePattern.allMatches(input)) {
      if (match.start > start) {
        nodes.add(
          _MdTextNode(
            text: input.substring(start, match.start),
            bold: bold,
            italic: italic,
          ),
        );
      }

      if (match.group(2) != null) {
        nodes.addAll(
          _parseInlineNodes(match.group(2)!, bold: true, italic: italic),
        );
      } else if (match.group(3) != null) {
        nodes.add(_MdInlineCodeNode(code: match.group(3)!, bold: bold));
      } else if (match.group(4) != null) {
        nodes.addAll(
          _parseInlineNodes(match.group(4)!, bold: bold, italic: true),
        );
      } else if (match.group(5) != null) {
        nodes.add(_MdLinkNode(label: match.group(5)!, bold: bold));
      }
      start = match.end;
    }

    if (start < input.length) {
      nodes.add(
        _MdTextNode(
          text: input.substring(start),
          bold: bold,
          italic: italic,
        ),
      );
    }
    return List<_MdInlineNode>.unmodifiable(nodes);
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final ws = WorkspaceColors.of(context);
    final blocks = _getOrParseBlocks(markdown, isStreaming: isStreaming);
    final widgets = <Widget>[];

    for (final block in blocks) {
      switch (block) {
        case _MdRichBlock():
          if (block.unclosed && isStreaming) {
            widgets.add(const AiRichBlockPendingPlaceholder());
          } else if (block.rawJson.trim().isNotEmpty) {
            widgets.add(
              SelectionContainer.disabled(
                child: AiRichBlockView(
                  rawJson: block.rawJson,
                  languageHint: block.language,
                  onOpenSubject: onOpenSubject,
                ),
              ),
            );
          }
        case _MdCodeBlock():
          widgets.add(
            _CodeBlockCard(
              language: block.language,
              code: block.code,
              fontSize: (fontSize - 1.5).clamp(11.5, 14.0),
            ),
          );
        case _MdTableBlock():
          widgets.add(_buildTable(block, cs, ws));
        case _MdSpacerBlock():
          widgets.add(const SizedBox(height: 6));
        case _MdDividerBlock():
          widgets.add(
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Divider(color: ws.subtleBorder),
            ),
          );
        case _MdHeadingBlock():
          final hSize = switch (block.level) {
            1 => fontSize + 4.5,
            2 => fontSize + 2.5,
            3 => fontSize + 1.0,
            _ => fontSize,
          };
          widgets.add(
            Padding(
              padding: EdgeInsets.only(
                top: block.level <= 2 ? 10 : 6,
                bottom: 4,
              ),
              child: _AiRichInlineText(
                nodes: block.nodes,
                baseStyle: AppTypography.uiStyle(
                  fontSize: hSize,
                  fontWeight: FontWeight.w700,
                  color: cs.onSurface,
                  height: 1.4,
                ),
              ),
            ),
          );
        case _MdQuoteBlock():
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
                nodes: block.nodes,
                baseStyle: AppTypography.uiStyle(
                  fontSize: fontSize - 0.5,
                  height: 1.55,
                  color: cs.onSurfaceVariant,
                ),
              ),
            ),
          );
        case _MdCheckboxBlock():
          widgets.add(
            Padding(
              padding: const EdgeInsets.only(left: 4, bottom: 4),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Padding(
                    padding: const EdgeInsets.only(top: 3, right: 7),
                    child: Icon(
                      block.checked
                          ? Icons.check_box_rounded
                          : Icons.check_box_outline_blank_rounded,
                      size: 15,
                      color: block.checked ? ws.done : cs.onSurfaceVariant,
                    ),
                  ),
                  Expanded(
                    child: _AiRichInlineText(
                      nodes: block.nodes,
                      baseStyle: AppTypography.uiStyle(
                        fontSize: fontSize,
                        height: 1.6,
                        decoration: block.checked
                            ? TextDecoration.lineThrough
                            : null,
                        color: block.checked
                            ? cs.onSurfaceVariant
                            : cs.onSurface,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          );
        case _MdBulletBlock():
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
                      nodes: block.nodes,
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
        case _MdOrderedBlock():
          widgets.add(
            Padding(
              padding: const EdgeInsets.only(left: 4, bottom: 4),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Padding(
                    padding: const EdgeInsets.only(right: 6),
                    child: Text(
                      '${block.number}.',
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
                      nodes: block.nodes,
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
        case _MdParagraphBlock():
          widgets.add(
            Padding(
              padding: const EdgeInsets.only(bottom: 5),
              child: _AiRichInlineText(
                nodes: block.nodes,
                baseStyle: AppTypography.uiStyle(
                  fontSize: fontSize,
                  height: 1.65,
                  color: cs.onSurface,
                ),
              ),
            ),
          );
      }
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
    return _tableSepRe.hasMatch(stripped);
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
    _MdTableBlock block,
    ColorScheme cs,
    WorkspaceColors ws,
  ) {
    if (block.rows.isEmpty) return const SizedBox.shrink();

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
              for (var rIdx = 0; rIdx < block.rows.length; rIdx++)
                TableRow(
                  decoration: rIdx == 0
                      ? BoxDecoration(color: cs.surfaceContainerLow)
                      : null,
                  children: [
                    for (var cIdx = 0; cIdx < block.colCount; cIdx++)
                      Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 7,
                        ),
                        child: _AiRichInlineText(
                          nodes: cIdx < block.rows[rIdx].length
                              ? block.rows[rIdx][cIdx]
                              : const [],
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

sealed class _MdBlock {
  const _MdBlock();
}

class _MdSpacerBlock extends _MdBlock {
  const _MdSpacerBlock();
}

class _MdDividerBlock extends _MdBlock {
  const _MdDividerBlock();
}

class _MdRichBlock extends _MdBlock {
  const _MdRichBlock({
    required this.language,
    required this.rawJson,
    required this.unclosed,
  });

  final String language;
  final String rawJson;
  final bool unclosed;
}

class _MdCodeBlock extends _MdBlock {
  const _MdCodeBlock({required this.language, required this.code});

  final String language;
  final String code;
}

class _MdTableBlock extends _MdBlock {
  const _MdTableBlock({required this.rows, required this.colCount});

  final List<List<List<_MdInlineNode>>> rows;
  final int colCount;
}

class _MdHeadingBlock extends _MdBlock {
  const _MdHeadingBlock({required this.level, required this.nodes});

  final int level;
  final List<_MdInlineNode> nodes;
}

class _MdQuoteBlock extends _MdBlock {
  const _MdQuoteBlock(this.nodes);

  final List<_MdInlineNode> nodes;
}

class _MdCheckboxBlock extends _MdBlock {
  const _MdCheckboxBlock({required this.checked, required this.nodes});

  final bool checked;
  final List<_MdInlineNode> nodes;
}

class _MdBulletBlock extends _MdBlock {
  const _MdBulletBlock(this.nodes);

  final List<_MdInlineNode> nodes;
}

class _MdOrderedBlock extends _MdBlock {
  const _MdOrderedBlock({required this.number, required this.nodes});

  final String number;
  final List<_MdInlineNode> nodes;
}

class _MdParagraphBlock extends _MdBlock {
  const _MdParagraphBlock(this.nodes);

  final List<_MdInlineNode> nodes;
}

sealed class _MdInlineNode {
  const _MdInlineNode();
}

class _MdTextNode extends _MdInlineNode {
  const _MdTextNode({
    required this.text,
    required this.bold,
    required this.italic,
  });

  final String text;
  final bool bold;
  final bool italic;
}

class _MdInlineCodeNode extends _MdInlineNode {
  const _MdInlineCodeNode({required this.code, required this.bold});

  final String code;
  final bool bold;
}

class _MdLinkNode extends _MdInlineNode {
  const _MdLinkNode({required this.label, required this.bold});

  final String label;
  final bool bold;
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
  const _AiRichInlineText({required this.nodes, required this.baseStyle});

  final List<_MdInlineNode> nodes;
  final TextStyle baseStyle;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final codeFontSize = ((baseStyle.fontSize ?? 14) - 1.5).clamp(11.0, 14.0);
    final spans = <InlineSpan>[
      for (final node in nodes)
        switch (node) {
          _MdTextNode() => TextSpan(
            text: node.text,
            style: (node.bold || node.italic)
                ? TextStyle(
                    fontWeight: node.bold ? FontWeight.w700 : null,
                    fontStyle: node.italic ? FontStyle.italic : null,
                  )
                : null,
          ),
          _MdInlineCodeNode() => WidgetSpan(
            alignment: PlaceholderAlignment.middle,
            child: Container(
              margin: const EdgeInsets.symmetric(horizontal: 2),
              padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
              decoration: BoxDecoration(
                color: cs.surfaceContainerHigh,
                borderRadius: BorderRadius.circular(4),
              ),
              child: Text(
                node.code,
                style: AppTypography.monoStyle(
                  fontSize: codeFontSize,
                  fontWeight: node.bold ? FontWeight.w700 : FontWeight.w500,
                  color: cs.onSurface,
                  height: 1.25,
                ),
              ),
            ),
          ),
          _MdLinkNode() => TextSpan(
            text: node.label,
            style: TextStyle(
              color: cs.primary,
              decoration: TextDecoration.underline,
              fontWeight: node.bold ? FontWeight.w700 : null,
            ),
          ),
        },
    ];
    return Text.rich(TextSpan(style: baseStyle, children: spans));
  }
}
