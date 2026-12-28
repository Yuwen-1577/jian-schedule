import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../models/workspace/workspace_models.dart';
import 'account_auth_dialog.dart';
import '../../providers/cloud_sync_provider.dart';
import '../../providers/settings_provider.dart';
import '../../providers/workspace_provider.dart';
import '../../services/ai_gateway_service.dart';
import '../../services/ai_quiz_generator.dart';
import '../../services/server_contracts.dart';
import '../../theme/app_theme.dart';
import '../../theme/responsive.dart';
import '../../widgets/ai_consent_dialog.dart';
import '../../widgets/app_toast.dart';

/// 「Markdown 提纲 / 笔记 → AI 一键出题 + 审阅勾选导入」交互面板（桌面居中弹窗 / 手机底部弹窗）。
class AiQuizGenerateSheet extends StatefulWidget {
  const AiQuizGenerateSheet({
    super.key,
    required this.subjectId,
    required this.subjectName,
    required this.notes,
    this.initialNoteId,
    this.initialMarkdown,
    @visibleForTesting this.initialPreviewQuestions,
  });

  final String subjectId;
  final String subjectName;
  final List<CourseNote> notes;
  final String? initialNoteId;
  final String? initialMarkdown;
  final List<QuizQuestion>? initialPreviewQuestions;

  static Future<int?> show(
    BuildContext context, {
    required String subjectId,
    required String subjectName,
    required List<CourseNote> notes,
    String? initialNoteId,
    String? initialMarkdown,
  }) {
    final wide = isDesktopSize(MediaQuery.sizeOf(context));
    final child = AiQuizGenerateSheet(
      subjectId: subjectId,
      subjectName: subjectName,
      notes: notes,
      initialNoteId: initialNoteId,
      initialMarkdown: initialMarkdown,
    );
    if (wide) {
      return showDialog<int>(
        context: context,
        builder: (_) => Dialog(
          clipBehavior: Clip.antiAlias,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 620, maxHeight: 700),
            child: child,
          ),
        ),
      );
    }
    return showModalBottomSheet<int>(
      context: context,
      isScrollControlled: true,
      // UI-08：禁用手势下拉关闭，避免绕过 PopScope 的草稿/已生成题目放弃确认
      enableDrag: false,
      builder: (sheetCtx) => Padding(
        padding: EdgeInsets.only(
          bottom: MediaQuery.viewInsetsOf(sheetCtx).bottom,
        ),
        child: SafeArea(
          top: false,
          child: SizedBox(
            height: MediaQuery.sizeOf(sheetCtx).height * 0.86,
            child: child,
          ),
        ),
      ),
    );
  }

  @override
  State<AiQuizGenerateSheet> createState() => _AiQuizGenerateSheetState();
}

class _AiQuizGenerateSheetState extends State<AiQuizGenerateSheet> {
  final TextEditingController _chapterCtrl = TextEditingController();
  final TextEditingController _materialCtrl = TextEditingController();

  final Set<String> _selectedNoteIds = {};
  final Set<QuizQuestionKind> _selectedKinds = {
    QuizQuestionKind.single,
    QuizQuestionKind.multi,
    QuizQuestionKind.judge,
    QuizQuestionKind.flashcard,
  };
  int _count = 5;

  bool _generating = false;
  bool _importing = false;
  bool _allowPop = false;
  bool _confirmingDiscard = false;
  AiCancelToken? _activeCancelToken;
  String? _error;
  List<QuizQuestion>? _generated;
  final Set<String> _checkedIds = {};

  bool get _hasUnimportedPreview =>
      _generated != null && _generated!.isNotEmpty;

  bool get _hasUnsavedWork =>
      _generating || _importing || _hasUnimportedPreview;

  @override
  void initState() {
    super.initState();
    if (widget.initialPreviewQuestions != null &&
        widget.initialPreviewQuestions!.isNotEmpty) {
      _generated = List<QuizQuestion>.from(widget.initialPreviewQuestions!);
      _checkedIds.addAll(_generated!.map((q) => q.id));
    }
    if (widget.initialMarkdown != null &&
        widget.initialMarkdown!.trim().isNotEmpty) {
      _materialCtrl.text = widget.initialMarkdown!.trim();
    } else if (widget.initialNoteId != null) {
      _selectedNoteIds.add(widget.initialNoteId!);
      _syncNotesToMaterial();
    } else if (widget.notes.isNotEmpty) {
      _selectedNoteIds.add(widget.notes.first.id);
      _syncNotesToMaterial();
    }
  }

  @override
  void dispose() {
    _activeCancelToken?.cancel();
    _chapterCtrl.dispose();
    _materialCtrl.dispose();
    super.dispose();
  }

  void _syncNotesToMaterial() {
    final chosen = widget.notes
        .where((n) => _selectedNoteIds.contains(n.id))
        .toList();
    if (chosen.isEmpty) return;
    _materialCtrl.text = chosen
        .map((n) => '## ${n.title}\n${n.markdown.trim()}')
        .join('\n\n');
    if (_chapterCtrl.text.trim().isEmpty && chosen.length == 1) {
      _chapterCtrl.text = chosen.first.title;
    }
  }

  Future<void> _generate() async {
    if (_generating) return;
    final material = _materialCtrl.text.trim();
    if (material.length < 15) {
      setState(() => _error = '请先选择一篇速记或粘贴至少 15 字的复习提纲');
      return;
    }

    final settings = context.read<SettingsProvider>();
    CloudSyncProvider? cloud;
    try {
      cloud = context.read<CloudSyncProvider>();
    } on ProviderNotFoundException {
      cloud = null;
    }

    final config = settings.buildAiGatewayConfig(
      userAccessToken: cloud?.session?.accessToken,
    );
    if (!config.isReady) {
      setState(() {
        _error = config.routeMode == AiRouteMode.serverManaged
            ? '当前为「官方托管配额」模式，请先登录账号，或在「设置 → AI 与云同步」切换为自备 API Key'
            : '请先在「设置 → AI 与云同步」配置 DeepSeek / OpenAI API Key';
      });
      return;
    }

    final consented = await AiConsentDialog.ensureConsented(
      context,
      settings: settings,
      routeMode: config.routeMode,
      dataScopeSummary: '当前课程名称、章节提示以及你选中的速记/手动粘贴的复习提纲正文。',
    );
    if (!consented || !mounted) return;

    final cancelToken = AiCancelToken();
    _activeCancelToken?.cancel();
    _activeCancelToken = cancelToken;

    setState(() {
      _generating = true;
      _error = null;
    });

    try {
      final list = await AiQuizGenerator.generateFromMarkdown(
        gateway: UnifiedAiGateway(
          config: config,
          tokenProvider: cloud?.ensureValidAccessToken,
        ),
        subjectId: widget.subjectId,
        subjectName: widget.subjectName,
        markdownSource: material,
        count: _count,
        chapterHint: _chapterCtrl.text.trim(),
        allowedKinds: _selectedKinds,
        cancelToken: cancelToken,
      );
      if (!mounted || cancelToken.isCancelled) return;
      setState(() {
        _generated = list;
        _checkedIds
          ..clear()
          ..addAll(list.map((q) => q.id));
        _generating = false;
      });
    } on AiCancelledException {
      if (mounted) {
        setState(() => _generating = false);
      }
    } catch (e) {
      if (!mounted || cancelToken.isCancelled) return;
      // UI-14：脱敏展示友好错误，禁止暴露原始 Dart 异常
      setState(() {
        _generating = false;
        _error = UnifiedAiGateway.sanitizeUserErrorMessage(
          e,
          fallback: 'AI 出题失败，请检查网络或配置后重试',
        );
      });
    } finally {
      if (_activeCancelToken == cancelToken) {
        _activeCancelToken = null;
      }
    }
  }

  Future<void> _importSelected() async {
    if (_importing) return;
    final list = _generated;
    if (list == null) return;
    final selected = list.where((q) => _checkedIds.contains(q.id)).toList();
    if (selected.isEmpty) return;

    final nav = Navigator.of(context);
    final rootContext = nav.context;
    final overlay = Overlay.maybeOf(context, rootOverlay: true);
    setState(() {
      _importing = true;
      _error = null;
    });
    try {
      await context.read<WorkspaceProvider>().addQuizQuestions(
        widget.subjectId,
        selected,
      );
      if (!mounted) return;
      _allowPop = true;
      nav.pop(selected.length);
      if (rootContext.mounted) {
        AppToast.show(
          rootContext,
          '已将 ${selected.length} 道 AI 生成题目收入「${widget.subjectName}」题库',
          overlay: overlay,
        );
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _importing = false;
        _error = '导入题目失败：$e';
      });
    }
  }

  Future<void> _confirmClose() async {
    if (_importing || _confirmingDiscard) return;
    if (!_generating && !_hasUnimportedPreview) {
      setState(() => _allowPop = true);
      Navigator.of(context).pop();
      return;
    }

    _confirmingDiscard = true;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(
          _generating ? '中止正在进行的 AI 出题？' : '放弃尚未导入的 AI 题目？',
        ),
        content: Text(
          _generating
              ? 'AI 正在生成题目，现在关闭将中止请求并可能消耗本次配额。'
              : '当前有 ${_generated!.length} 道尚未导入的 AI 题目，关闭后将丢失本次生成结果。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(_generating ? '继续等待' : '继续审阅'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(_generating ? '中止并关闭' : '放弃并关闭'),
          ),
        ],
      ),
    );
    _confirmingDiscard = false;
    if (confirmed == true && mounted) {
      _activeCancelToken?.cancel();
      setState(() => _allowPop = true);
      Navigator.of(context).pop();
    }
  }

  Future<void> _confirmReconfigure() async {
    if (_importing || _confirmingDiscard) return;
    if (!_hasUnimportedPreview) {
      setState(() => _generated = null);
      return;
    }

    _confirmingDiscard = true;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('放弃尚未导入的 AI 题目？'),
        content: Text(
          '当前有 ${_generated!.length} 道尚未导入的 AI 题目，重新配置将清空本次生成结果。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('继续审阅'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('放弃并重新配置'),
          ),
        ],
      ),
    );
    _confirmingDiscard = false;
    if (confirmed == true && mounted) {
      setState(() {
        _generated = null;
        _checkedIds.clear();
        _error = null;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final ws = WorkspaceColors.of(context);
    final settings = context.watch<SettingsProvider>();
    CloudSyncProvider? cloud;
    try {
      cloud = context.watch<CloudSyncProvider>();
    } on ProviderNotFoundException {
      cloud = null;
    }
    final canQuickLogin =
        settings.aiRouteMode == AiRouteMode.serverManaged &&
        settings.hasCloudServerConfig &&
        !(cloud?.isLoggedIn ?? false);
    final inPreview = _generated != null;

    return PopScope(
      canPop: _allowPop || !_hasUnsavedWork,
      onPopInvokedWithResult: (didPop, result) {
        if (!didPop) _confirmClose();
      },
      child: Container(
        color: ws.cardBg,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // 顶部标题栏
            Padding(
              padding: const EdgeInsets.fromLTRB(Gap.lg, Gap.md, Gap.sm, Gap.sm),
              child: Row(
                children: [
                  Icon(Icons.auto_awesome, size: 18, color: cs.primary),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          inPreview
                              ? '审阅 AI 生成题目 (${_checkedIds.length}/${_generated!.length})'
                              : 'AI 提纲一键出题',
                          style: const TextStyle(
                            fontSize: 15.5,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        Text(
                          '${widget.subjectName} · '
                          '${settings.aiRouteMode == AiRouteMode.serverManaged ? '官方托管额度' : settings.ocrModelName}',
                          style: TextStyle(
                            fontSize: 11.5,
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (inPreview)
                    TextButton(
                      onPressed: _importing ? null : _confirmReconfigure,
                      child: const Text('重新配置'),
                    ),
                  IconButton(
                    tooltip: '关闭',
                    visualDensity: VisualDensity.compact,
                    icon: const Icon(Icons.close, size: 18),
                    onPressed: _importing ? null : _confirmClose,
                  ),
                ],
              ),
            ),
            Divider(color: ws.subtleBorder),

            Expanded(
              child: inPreview
                  ? _buildPreviewList(context, cs, ws)
                  : _buildConfigForm(context, cs, ws),
            ),

            Divider(color: ws.subtleBorder),
            Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: Gap.lg,
                vertical: Gap.md,
              ),
              child: Row(
                children: [
                  if (_error != null)
                    Expanded(
                      child: Semantics(
                        liveRegion: true,
                        child: Text(
                          _error!,
                          style: TextStyle(fontSize: 12, color: ws.urgent),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    )
                  else if (canQuickLogin && !inPreview)
                    Expanded(
                      child: Text(
                        '当前已就绪官方免费 AI，登录后即可一键命题（保留当前草稿）',
                        style: TextStyle(
                          fontSize: 12,
                          color: cs.primary,
                        ),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                    )
                  else
                    Expanded(
                      child: Text(
                        inPreview
                            ? '可取消勾选不满意的题目后再入库'
                            : '支持单选、多选、判断与问答闪卡混合生成',
                        style: TextStyle(
                          fontSize: 12,
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    ),
                  const SizedBox(width: Gap.sm),
                  Flexible(
                    flex: 0,
                    child: Wrap(
                      spacing: Gap.sm,
                      runSpacing: Gap.xs,
                      alignment: WrapAlignment.end,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        if (!inPreview && canQuickLogin)
                          FilledButton.tonalIcon(
                            onPressed: _generating
                                ? null
                                : () async {
                                    final ok = await AccountAuthDialog.show(
                                      context,
                                    );
                                    if (ok == true && mounted) {
                                      setState(() => _error = null);
                                    }
                                  },
                            icon: const Icon(Icons.login_rounded, size: 16),
                            label: const Text('登录 / 注册'),
                          ),
                        if (inPreview)
                          FilledButton.icon(
                            onPressed: (_checkedIds.isEmpty || _importing)
                                ? null
                                : _importSelected,
                            icon: _importing
                                ? SizedBox(
                                    width: 14,
                                    height: 14,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2,
                                      color: cs.onPrimary,
                                    ),
                                  )
                                : const Icon(Icons.check, size: 16),
                            label: Text(
                              _importing
                                  ? '导入中…'
                                  : '导入 ${_checkedIds.length} 道题',
                            ),
                          )
                        else
                          FilledButton.icon(
                            onPressed: _generating ? null : _generate,
                            icon: _generating
                                ? SizedBox(
                                    width: 14,
                                    height: 14,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2,
                                      color: cs.onPrimary,
                                    ),
                                  )
                                : const Icon(Icons.auto_awesome, size: 16),
                            label: Text(_generating ? '正在命题…' : '生成题目'),
                          ),
                      ],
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

  Widget _buildConfigForm(
    BuildContext context,
    ColorScheme cs,
    WorkspaceColors ws,
  ) {
    return ListView(
      padding: const EdgeInsets.all(Gap.lg),
      children: [
        if (widget.notes.isNotEmpty) ...[
          Text(
            '从本课程 Markdown 速记中选取材料',
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w600,
              color: cs.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final note in widget.notes)
                FilterChip(
                  label: Text(
                    note.title,
                    style: const TextStyle(fontSize: 12),
                  ),
                  selected: _selectedNoteIds.contains(note.id),
                  onSelected: (checked) {
                    setState(() {
                      if (checked) {
                        _selectedNoteIds.add(note.id);
                      } else {
                        _selectedNoteIds.remove(note.id);
                      }
                      _syncNotesToMaterial();
                    });
                  },
                ),
            ],
          ),
          const SizedBox(height: Gap.md),
        ],

        Row(
          children: [
            Expanded(
              child: TextField(
                controller: _chapterCtrl,
                decoration: const InputDecoration(
                  labelText: '章节标签（可选）',
                  hintText: '例如：第 4 章 树与二叉树',
                  isDense: true,
                ),
              ),
            ),
            const SizedBox(width: Gap.md),
            SegmentedButton<int>(
              showSelectedIcon: false,
              segments: const [
                ButtonSegment(value: 5, label: Text('5 题')),
                ButtonSegment(value: 8, label: Text('8 题')),
                ButtonSegment(value: 12, label: Text('12 题')),
              ],
              selected: {_count},
              onSelectionChanged: (v) => setState(() => _count = v.first),
            ),
          ],
        ),
        const SizedBox(height: Gap.md),

        Text(
          '包含题型',
          style: TextStyle(
            fontSize: 12,
            fontWeight: FontWeight.w600,
            color: cs.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: 6),
        Wrap(
          spacing: 6,
          runSpacing: 6,
          children: [
            for (final entry in const [
              (QuizQuestionKind.single, '单选题'),
              (QuizQuestionKind.multi, '多选题'),
              (QuizQuestionKind.judge, '判断题'),
              (QuizQuestionKind.flashcard, '问答闪卡'),
            ])
              FilterChip(
                label: Text(entry.$2, style: const TextStyle(fontSize: 12)),
                selected: _selectedKinds.contains(entry.$1),
                onSelected: (v) {
                  setState(() {
                    if (v) {
                      _selectedKinds.add(entry.$1);
                    } else if (_selectedKinds.length > 1) {
                      _selectedKinds.remove(entry.$1);
                    }
                  });
                },
              ),
          ],
        ),
        const SizedBox(height: Gap.md),

        TextField(
          controller: _materialCtrl,
          minLines: 11,
          maxLines: 14,
          style: const TextStyle(fontSize: 13, height: 1.55),
          decoration: const InputDecoration(
            labelText: '学习提纲 / Markdown 笔记内容 *',
            hintText: '粘贴课程重点、NotebookLM 提纲或上方勾选已保存的速记…',
            alignLabelWithHint: true,
          ),
        ),
      ],
    );
  }

  Widget _buildPreviewList(
    BuildContext context,
    ColorScheme cs,
    WorkspaceColors ws,
  ) {
    final items = _generated!;
    return ListView.separated(
      padding: const EdgeInsets.all(Gap.lg),
      itemCount: items.length,
      separatorBuilder: (_, _) => const SizedBox(height: Gap.sm),
      itemBuilder: (context, index) {
        final q = items[index];
        final checked = _checkedIds.contains(q.id);
        final kindLabel = switch (q.kind) {
          QuizQuestionKind.single => '单选',
          QuizQuestionKind.multi => '多选',
          QuizQuestionKind.judge => '判断',
          QuizQuestionKind.flashcard => '闪卡',
        };
        return Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: checked ? cs.surface : ws.sidebarBg.withValues(alpha: 0.4),
            borderRadius: BorderRadius.circular(9),
            border: Border.all(
              color: checked
                  ? cs.primary.withValues(alpha: 0.45)
                  : ws.subtleBorder,
              width: 0.75,
            ),
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Semantics(
                label: '选择导入题目：${q.stem}',
                child: Checkbox(
                  value: checked,
                  visualDensity: VisualDensity.compact,
                  onChanged: (v) {
                    setState(() {
                      if (v == true) {
                        _checkedIds.add(q.id);
                      } else {
                        _checkedIds.remove(q.id);
                      }
                    });
                  },
                ),
              ),
              const SizedBox(width: 4),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 1.5,
                          ),
                          decoration: BoxDecoration(
                            color: cs.primary.withValues(alpha: 0.12),
                            borderRadius: BorderRadius.circular(4),
                          ),
                          child: Text(
                            kindLabel,
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w600,
                              color: cs.primary,
                            ),
                          ),
                        ),
                        const SizedBox(width: 6),
                        Text(
                          q.chapter,
                          style: TextStyle(
                            fontSize: 11.5,
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    Text(
                      q.stem,
                      style: const TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w600,
                        height: 1.4,
                      ),
                    ),
                    if (q.options.isNotEmpty) ...[
                      const SizedBox(height: 4),
                      for (final opt in q.options.entries)
                        Text(
                          '${opt.key}. ${opt.value}',
                          style: TextStyle(
                            fontSize: 12,
                            color: cs.onSurfaceVariant,
                            height: 1.4,
                          ),
                        ),
                    ],
                    const SizedBox(height: 5),
                    Text(
                      '答案：${q.answer}',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: ws.done,
                      ),
                    ),
                    if (q.explanation.isNotEmpty)
                      Text(
                        '解析：${q.explanation}',
                        style: TextStyle(
                          fontSize: 11.5,
                          color: cs.onSurfaceVariant,
                          height: 1.4,
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}
