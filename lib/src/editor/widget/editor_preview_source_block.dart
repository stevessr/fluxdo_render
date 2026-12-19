/// 复杂孤岛原地「预览 ↔ 高亮源码」双态切换组件。
///
/// 覆盖数学公式块（[MathBlockNode]）、Mermaid 图表块（`CodeBlockNode(language: 'mermaid')`）
/// 与原始 HTML 块（`CodeBlockNode(rawHtml: true)`）：
/// - 展示态：在独立哑选区与 [AbsorbPointer] 保护下渲染原预览视图，单击整选，
///   双击或点击编辑按钮原地展开源码编辑；
/// - 编辑态：在 [kEditorSelfManagedRegion] 自管区内提供等宽语法高亮源码输入框，
///   支持 `Tab`/`Shift+Tab` 2 空格缩进、`Esc` 放弃回预览、`Shift+Enter` 与首/末行
///   `↑`/`↓` 退出建段、`Cmd/Ctrl+Enter` 或「应用」/失焦异步提交 [onCommit]，
///   并上报 [onEditingRectChanged] 接入编辑视口追踪防软键盘遮挡；
/// - 下方保留进入编辑态时锁定的冻结态预览，击键期间不触发预览重建与高度跳动。
library;

import 'dart:async' show unawaited;
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/rendering.dart' show RenderEditable;
import 'package:flutter/scheduler.dart' show SchedulerBinding, SchedulerPhase;
import 'package:flutter/services.dart'
    show HardwareKeyboard, KeyDownEvent, KeyRepeatEvent, LogicalKeyboardKey;
import 'package:material_ui/material_ui.dart';

import '../../config/render_shapes.dart';
import '../../node/node.dart';
import '../../selection/selection_registry.dart';
import '../../selection/selection_scope.dart';
import 'editor_pending_edit_target.dart';
import 'editor_table_grid.dart'
    show kEditorIslandRegion, kEditorSelfManagedRegion;

/// 编辑源码入口按钮定位键（供 widget test 定位）。
const Key kPreviewSourceEditButtonKey = ValueKey(
  'editor-preview-source-edit-button',
);

/// 应用源码修改按钮定位键。
const Key kPreviewSourceApplyButtonKey = ValueKey(
  'editor-preview-source-apply-button',
);

/// 取消源码修改按钮定位键。
const Key kPreviewSourceCancelButtonKey = ValueKey(
  'editor-preview-source-cancel-button',
);

/// 源码多行输入框定位键。
const Key kPreviewSourceTextFieldKey = ValueKey(
  'editor-preview-source-text-field',
);

/// 编辑态下方冻结预览区域定位键。
const Key kPreviewSourceFrozenPreviewKey = ValueKey(
  'editor-preview-source-frozen-preview',
);

const String _kSourceIndent = '  ';

/// 判断块节点是否支持原地「预览 ↔ 源码」双态切换
/// （数学公式块、Mermaid 图表块与原始 HTML 块）。
bool isPreviewSourceIslandNode(BlockNode node) {
  if (node is MathBlockNode) return true;
  if (node is CodeBlockNode) {
    if (node.rawHtml) return true;
    return node.isDiagram;
  }
  return false;
}

/// 判断支持双态切换的节点当前源码是否为空（空块默认自动展开源码编辑）。
bool isEmptyPreviewSourceNode(BlockNode node) {
  if (node is MathBlockNode) return node.latex.trim().isEmpty;
  if (node is CodeBlockNode) return node.code.trim().isEmpty;
  return false;
}

/// 返回双态组件顶栏的默认中文标签。
String previewSourceTitleForNode(BlockNode node) {
  if (node is MathBlockNode) return '公式';
  if (node is CodeBlockNode) {
    if (node.rawHtml) return 'HTML 源码';
    if (node.graphvizEngine != null) return 'Graphviz';
    if (node.isMermaid) return 'Mermaid 图表';
  }
  return '源码块';
}

/// 返回双态组件源码高亮语言提示。
String? previewSourceLanguageForNode(BlockNode node) {
  if (node is MathBlockNode) return 'latex';
  if (node is CodeBlockNode) {
    if (node.rawHtml) return 'html';
    if (node.isMermaid) return 'mermaid';
    return node.language;
  }
  return null;
}

/// 复杂孤岛原地预览↔高亮源码双态组件。
class EditorPreviewSourceBlock extends StatefulWidget {
  const EditorPreviewSourceBlock({
    super.key,
    required this.source,
    required this.onCommit,
    this.previewChild,
    this.draftPreviewBuilder,
    this.interactivePreview = false,
    this.title = '',
    this.language,
    this.selected = false,
    this.autoEdit = false,
    this.editRequestGeneration = 0,
    this.onSelectRequest,
    this.onContextMenu,
    this.onSecondaryMenu,
    this.onExitBefore,
    this.onExitAfter,
    this.onEditingRectChanged,
    this.onUndoExhausted,
    this.highlightBuilder,
  });

  /// 当前块的源码文本（由宿主提取器或默认序列化器提供）。
  final String source;

  /// 展示态与编辑态下方冻结区共用的预览子树；为 null 时回退使用 [highlightBuilder] 或等宽纯文本。
  final Widget? previewChild;
  final Widget? Function(TextEditingController draft)? draftPreviewBuilder;

  /// 展示态图表可自行响应缩放与重试，编辑时保持预览区只读。
  final bool interactivePreview;

  /// 异步提交回调：返回 true 表示宿主已接受并替换，组件切回预览态；
  /// 返回 false 时保留编辑态与当前草稿不丢内容。
  final Future<bool> Function(String source) onCommit;

  /// 顶栏语义标签（如「公式」「Mermaid 图表」「HTML 源码」）。
  final String title;

  /// 源码高亮语言提示（如 `latex` / `mermaid` / `html`）。
  final String? language;

  /// 整选态（编辑器选区恰覆盖本块）：显示主题主色描边。
  final bool selected;

  /// 挂载时自动进入编辑态（空源码块或主动新建时为 true）。
  final bool autoEdit;

  /// 外部显式请求展开编辑的递增代次（每次递增都会打开源码编辑态）。
  final int editRequestGeneration;

  /// 单击预览区请求整选本块。
  final VoidCallback? onSelectRequest;

  /// 长按或点击更多按钮打开块操作菜单。
  final VoidCallback? onContextMenu;

  /// 右键在指针位置打开上下文菜单。
  final ValueChanged<Offset>? onSecondaryMenu;

  /// 首行按 `↑` 向上退出并在块前落光标。
  final VoidCallback? onExitBefore;

  /// `Shift+Enter` 或末行按 `↓` 向下退出并在块后建段/落光标。
  final VoidCallback? onExitAfter;

  /// 当前编辑光标行的全局矩形；退出编辑态或销毁时上报 null，供视口防遮挡追踪。
  final ValueChanged<Rect?>? onEditingRectChanged;

  /// 编辑态按 Cmd/Ctrl+Z 且源码已回到本次进入编辑态时的初始快照时触发，
  /// 由宿主接回主编辑器焦点并衔接主撤销栈。
  final VoidCallback? onUndoExhausted;

  /// 外部源码高亮构建器（用于无预览子树时的源码高亮渲染）。
  final Widget Function(BuildContext context, String code, String? language)?
  highlightBuilder;

  @override
  State<EditorPreviewSourceBlock> createState() =>
      _EditorPreviewSourceBlockState();
}

class _EditorPreviewSourceBlockState extends State<EditorPreviewSourceBlock>
    with WidgetsBindingObserver, EditorPendingEditTarget {
  bool _editing = false;
  bool _committing = false;
  Future<bool>? _inFlightCommit;
  bool _hover = false;
  bool _deactivated = false;
  bool _rectReportScheduled = false;
  bool _ignoreNextBlurCommit = false;
  bool _pendingReturnFocus = false;
  int _commitGeneration = 0;

  /// 本次进入源码编辑态时的初始快照，用于判断内部撤销是否已耗尽。
  String _initialSource = '';

  /// 进入编辑态时锁定的冻结预览子树，避免打字期间触发预览重建或高度跳动。
  Widget? _frozenPreview;

  final GlobalKey _fieldKey = GlobalKey();
  late final _SourceCodeEditingController _controller =
      _SourceCodeEditingController(language: widget.language);
  final FocusNode _focusNode = FocusNode(debugLabel: 'preview-source-code');

  /// 独立哑选区控制器：隔离预览子树内的 SelectableTextBox，不污染主编辑器选区。
  late final SelectionController _inertController = SelectionController(
    SelectionRegistry(),
  );

  @override
  bool get isEditingPendingInline => _editing || _inFlightCommit != null;

  @override
  bool commitPendingInlineEdit() {
    if (_inFlightCommit != null) return true;
    if (!_editing) return false;
    final next = _controller.text;
    if (next == widget.source) {
      _exitWithoutCommit();
      return false;
    }
    unawaited(_commitAsync());
    return true;
  }

  @override
  Future<bool> commitPendingInlineEditAsync() => _commitAsync();

  void _safeSetState(VoidCallback fn, {bool allowSync = true}) {
    fn();
    if (!mounted || _deactivated) return;
    final phase = SchedulerBinding.instance.schedulerPhase;
    if (allowSync &&
        phase != SchedulerPhase.persistentCallbacks &&
        phase != SchedulerPhase.midFrameMicrotasks) {
      setState(() {});
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && !_deactivated) setState(() {});
    });
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _controller.text = widget.source;
    if (widget.autoEdit) {
      _editing = true;
      _initialSource = widget.source;
      _frozenPreview = widget.previewChild;
      _controller.selection = TextSelection.collapsed(
        offset: _controller.text.length,
      );
    }
    _focusNode.addListener(_onFocusChange);
    _controller.addListener(_onFieldValueChanged);
    if (widget.autoEdit) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && !_deactivated && _editing) {
          _focusNode.requestFocus();
          _scheduleEditingRectReport();
        }
      });
    }
  }

  @override
  void activate() {
    super.activate();
    _deactivated = false;
  }

  @override
  void deactivate() {
    _deactivated = true;
    super.deactivate();
  }

  @override
  void didUpdateWidget(covariant EditorPreviewSourceBlock oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.language != widget.language) {
      _controller.language = widget.language;
    }
    if (_editing && _focusNode.hasFocus) {
      _scheduleEditingRectReport();
    }
    final requestedEdit =
        (widget.autoEdit && !oldWidget.autoEdit) ||
        widget.editRequestGeneration != oldWidget.editRequestGeneration;
    if (requestedEdit) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && !_deactivated) _startEdit();
      });
    }
    if (oldWidget.source != widget.source) {
      // 外部变更（如提交成功回流或撤销/重做）同步最新源码并收口编辑态。
      if (_editing && !_committing) {
        _ignoreNextBlurCommit = true;
        _editing = false;
        _frozenPreview = null;
        widget.onEditingRectChanged?.call(null);
        _focusNode.unfocus();
      }
      _controller.text = widget.source;
    }
  }

  @override
  void didChangeMetrics() {
    if (_editing && _focusNode.hasFocus) {
      _scheduleEditingRectReport();
    }
  }

  @override
  void dispose() {
    // 严禁在 dispose 内调用异步提交或父级 setState；主动落盘走 EditorPendingEditTarget。
    widget.onEditingRectChanged?.call(null);
    WidgetsBinding.instance.removeObserver(this);
    _focusNode.removeListener(_onFocusChange);
    _controller.removeListener(_onFieldValueChanged);
    _controller.dispose();
    _focusNode.dispose();
    _inertController.dispose();
    super.dispose();
  }

  void _onFieldValueChanged() {
    if (_editing && _focusNode.hasFocus) {
      _scheduleEditingRectReport();
    }
  }

  static RenderEditable? _findRenderEditable(RenderObject? root) {
    if (root == null) return null;
    if (root is RenderEditable) return root;
    RenderEditable? found;
    root.visitChildren((child) {
      found ??= _findRenderEditable(child);
    });
    return found;
  }

  Rect? _resolveEditingGlobalRect() {
    if (!_focusNode.hasFocus) return null;
    final root = _fieldKey.currentContext?.findRenderObject();
    final editable = _findRenderEditable(root);
    if (editable != null && editable.attached && editable.hasSize) {
      final sel = _controller.selection;
      if (sel.isValid) {
        final offset = sel.extentOffset.clamp(0, _controller.text.length);
        final localCaret = editable.getLocalRectForCaret(
          TextPosition(offset: offset),
        );
        final topLeft = editable.localToGlobal(localCaret.topLeft);
        return topLeft &
            Size(
              math.max(2.0, localCaret.width),
              math.max(16.0, localCaret.height),
            );
      }
    }
    if (root is RenderBox && root.attached && root.hasSize) {
      return root.localToGlobal(Offset.zero) & root.size;
    }
    return null;
  }

  void _scheduleEditingRectReport() {
    if (widget.onEditingRectChanged == null || _rectReportScheduled) return;
    _rectReportScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _rectReportScheduled = false;
      if (!mounted || _deactivated || !_editing || !_focusNode.hasFocus) return;
      final rect = _resolveEditingGlobalRect();
      if (rect != null) {
        widget.onEditingRectChanged?.call(rect);
      }
    });
  }

  void _onFocusChange() {
    if (!_editing || _deactivated) return;
    if (_focusNode.hasFocus) {
      _ignoreNextBlurCommit = false;
      _scheduleEditingRectReport();
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _deactivated || !_editing || _committing) return;
      if (_focusNode.hasFocus) {
        _scheduleEditingRectReport();
        return;
      }
      if (_ignoreNextBlurCommit) {
        _ignoreNextBlurCommit = false;
        return;
      }
      unawaited(_commitAsync());
    });
  }

  /// 向上查找最近的宿主主编辑器可获焦节点（遇 FocusScopeNode 即停，避免落入路由作用域黑洞）。
  static FocusNode? _findHostEditorFocusNode(FocusNode node) {
    for (final ancestor in node.ancestors) {
      if (ancestor is FocusScopeNode) break;
      if (ancestor.canRequestFocus) return ancestor;
    }
    return null;
  }

  /// 将焦点明确归还给主编辑器（优先选中当前岛，必要时直接聚焦宿主主编辑器节点）。
  void _returnFocusToHost(FocusNode? hostFocus) {
    var delegated = false;
    if (mounted && !_deactivated && widget.onSelectRequest != null) {
      widget.onSelectRequest!();
      delegated = true;
    }
    if (hostFocus != null &&
        hostFocus.canRequestFocus &&
        hostFocus.context != null) {
      hostFocus.requestFocus();
      delegated = true;
    }
    if (!delegated && _focusNode.hasFocus) {
      _focusNode.unfocus();
    }
  }

  void _startEdit() {
    if (_deactivated) return;
    if (_editing) {
      if (!_focusNode.hasFocus) {
        _focusNode.requestFocus();
        _scheduleEditingRectReport();
      }
      return;
    }
    _ignoreNextBlurCommit = false;
    _initialSource = widget.source;
    _controller.text = widget.source;
    _controller.selection = TextSelection.collapsed(
      offset: _controller.text.length,
    );
    _safeSetState(() {
      _editing = true;
      _frozenPreview = widget.previewChild;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && !_deactivated && _editing) {
        _focusNode.requestFocus();
        _scheduleEditingRectReport();
      }
    });
  }

  void _exitWithoutCommit({bool returnFocus = false}) {
    final hostFocus = returnFocus ? _findHostEditorFocusNode(_focusNode) : null;
    _ignoreNextBlurCommit = true;
    widget.onEditingRectChanged?.call(null);
    _safeSetState(() {
      _editing = false;
      _committing = false;
      _frozenPreview = null;
    });
    if (returnFocus) {
      _returnFocusToHost(hostFocus);
    } else if (_focusNode.hasFocus) {
      _focusNode.unfocus();
    }
  }

  /// `Esc` 或点击「取消」：放弃当前修改并切回预览态；[returnFocus] 为 true 时归还主编辑器焦点。
  void _cancel({bool returnFocus = true}) {
    if (!_editing) return;
    final hostFocus = returnFocus ? _findHostEditorFocusNode(_focusNode) : null;
    _commitGeneration++;
    _pendingReturnFocus = false;
    _ignoreNextBlurCommit = true;
    widget.onEditingRectChanged?.call(null);
    _controller.text = widget.source;
    _safeSetState(() {
      _editing = false;
      _committing = false;
      _frozenPreview = null;
    });
    if (returnFocus) {
      _returnFocusToHost(hostFocus);
    } else if (_focusNode.hasFocus) {
      _focusNode.unfocus();
    }
  }

  /// 异步提交当前源码：未改动直接回预览态；若已有在途提交则直接复等同一 Future
  /// 避免失焦提交与主动落盘并发时提前返回导致丢稿；仅在返回 true 时切回预览态。
  Future<bool> _commitAsync({bool returnFocus = false}) {
    final inFlight = _inFlightCommit;
    if (inFlight != null) {
      if (returnFocus) _pendingReturnFocus = true;
      return inFlight;
    }
    if (!_editing) return Future<bool>.value(false);
    final next = _controller.text;
    if (next == widget.source) {
      _exitWithoutCommit(returnFocus: returnFocus);
      return Future<bool>.value(true);
    }
    final gen = ++_commitGeneration;
    final hostFocus = _findHostEditorFocusNode(_focusNode);
    _pendingReturnFocus = returnFocus;
    _ignoreNextBlurCommit = true;
    _safeSetState(() => _committing = true);
    late final Future<bool> future;
    future = _executeCommit(next, gen, hostFocus).whenComplete(() {
      if (identical(_inFlightCommit, future)) {
        _inFlightCommit = null;
      }
    });
    _inFlightCommit = future;
    return future;
  }

  Future<bool> _executeCommit(
    String next,
    int gen,
    FocusNode? hostFocus,
  ) async {
    bool accepted = false;
    try {
      // 使用 Future.sync 包装，免疫非 async 回调同步抛异常绕过首个 await 的时序风险。
      accepted = await Future<bool>.sync(() => widget.onCommit(next));
    } catch (_) {
      accepted = false;
    }
    final shouldReturnFocus = _pendingReturnFocus;
    if (gen == _commitGeneration) {
      _pendingReturnFocus = false;
    }
    if (!mounted || _deactivated || gen != _commitGeneration) {
      // 空源码提交触发原子删块卸载组件时，若焦点掉入路由 FocusScope，立刻归还宿主主编辑器。
      if (accepted &&
          shouldReturnFocus &&
          gen == _commitGeneration &&
          hostFocus != null &&
          hostFocus.canRequestFocus &&
          hostFocus.context != null) {
        final primary = FocusManager.instance.primaryFocus;
        if (primary == null ||
            primary is FocusScopeNode ||
            primary == _focusNode) {
          hostFocus.requestFocus();
        }
      }
      return accepted;
    }
    if (accepted) {
      widget.onEditingRectChanged?.call(null);
      _safeSetState(() {
        _editing = false;
        _committing = false;
        _frozenPreview = null;
      });
      if (shouldReturnFocus) {
        _returnFocusToHost(hostFocus);
      } else if (_focusNode.hasFocus) {
        _focusNode.unfocus();
      }
    } else {
      _ignoreNextBlurCommit = false;
      _safeSetState(() => _committing = false);
    }
    return accepted;
  }

  void _commitAndExit({required bool after}) {
    final exitCb = after ? widget.onExitAfter : widget.onExitBefore;
    if (!_editing) {
      exitCb?.call();
      return;
    }
    if (_controller.text == widget.source) {
      _exitWithoutCommit();
      exitCb?.call();
      return;
    }
    unawaited(() async {
      final ok = await _commitAsync();
      if (ok && mounted && !_deactivated) {
        exitCb?.call();
      }
    }());
  }

  bool get _hasActiveComposing {
    final c = _controller.value.composing;
    return c.isValid && !c.isCollapsed;
  }

  /// 源码框内 `Tab` / `Shift+Tab` 2 空格缩进与反缩进。
  void _applyIndent({required bool outdent}) {
    final value = _controller.value;
    final sel = value.selection;
    if (!sel.isValid) return;
    final text = value.text;
    final from = sel.start;
    final to = sel.end;
    final reversed = sel.baseOffset > sel.extentOffset;

    if (!outdent && sel.isCollapsed) {
      final nextText = text.replaceRange(from, to, _kSourceIndent);
      _controller.value = TextEditingValue(
        text: nextText,
        selection: TextSelection.collapsed(
          offset: from + _kSourceIndent.length,
        ),
      );
      return;
    }

    final firstLineStart = from == 0 ? 0 : text.lastIndexOf('\n', from - 1) + 1;
    final effectiveTo = (to > from && text[to - 1] == '\n') ? to - 1 : to;
    final lineStarts = <int>[firstLineStart];
    var nextLineStart = text.indexOf('\n', firstLineStart) + 1;
    while (nextLineStart > 0 && nextLineStart <= effectiveTo) {
      lineStarts.add(nextLineStart);
      nextLineStart = text.indexOf('\n', nextLineStart) + 1;
    }

    var newText = text;
    var newFrom = from;
    var newTo = to;

    for (final lineStart in lineStarts.reversed) {
      if (outdent) {
        final tail = newText.substring(lineStart);
        final removeCount = tail.startsWith(_kSourceIndent)
            ? _kSourceIndent.length
            : (tail.startsWith(' ') ? 1 : 0);
        if (removeCount == 0) continue;
        newText = newText.replaceRange(lineStart, lineStart + removeCount, '');
        if (newFrom > lineStart) {
          newFrom -= math.min(removeCount, newFrom - lineStart);
        }
        if (newTo > lineStart) {
          newTo -= math.min(removeCount, newTo - lineStart);
        }
      } else {
        newText = newText.replaceRange(lineStart, lineStart, _kSourceIndent);
        if (lineStart <= newFrom) {
          newFrom += _kSourceIndent.length;
        }
        newTo += _kSourceIndent.length;
      }
    }

    if (newText == text) return;
    _controller.value = TextEditingValue(
      text: newText,
      selection: reversed
          ? TextSelection(baseOffset: newTo, extentOffset: newFrom)
          : TextSelection(baseOffset: newFrom, extentOffset: newTo),
    );
  }

  /// 判断折叠光标是否位于源码框首视觉行或末视觉行。
  bool _isAtLineBoundary({required bool firstLine}) {
    final value = _controller.value;
    final sel = value.selection;
    if (!sel.isValid || !sel.isCollapsed) return false;
    final text = value.text;
    final offset = sel.extentOffset.clamp(0, text.length);
    final editable = _findRenderEditable(
      _fieldKey.currentContext?.findRenderObject(),
    );
    if (editable != null && editable.attached && editable.hasSize) {
      final current = editable.getLocalRectForCaret(
        TextPosition(offset: offset),
      );
      final boundary = editable.getLocalRectForCaret(
        TextPosition(offset: firstLine ? 0 : text.length),
      );
      final tolerance = math.max(
        1.0,
        math.min(current.height, boundary.height) * 0.5,
      );
      return (current.top - boundary.top).abs() < tolerance;
    }
    return firstLine
        ? !text.substring(0, offset).contains('\n')
        : !text.substring(offset).contains('\n');
  }

  /// 检查是否命中内部撤销已耗尽时的 Cmd/Ctrl+Z：
  /// 若源码与本次进入编辑态时的初始快照一致，干净退出编辑态并回调 [EditorPreviewSourceBlock.onUndoExhausted]；
  /// 若仍有本轮未撤回改动，则放行给内部 TextField 原生撤销栈。
  bool _tryHandleUndoExhausted(KeyEvent event) {
    if (event is! KeyDownEvent ||
        event.logicalKey != LogicalKeyboardKey.keyZ ||
        widget.onUndoExhausted == null) {
      return false;
    }
    final kb = HardwareKeyboard.instance;
    final isMac = defaultTargetPlatform == TargetPlatform.macOS;
    final primary = isMac
        ? (kb.isMetaPressed && !kb.isControlPressed)
        : (kb.isControlPressed && !kb.isMetaPressed);
    if (!primary || kb.isShiftPressed || kb.isAltPressed) {
      return false;
    }
    if (_controller.text != _initialSource) {
      return false;
    }
    _cancel(returnFocus: false);
    widget.onUndoExhausted!();
    return true;
  }

  KeyEventResult _handleContainerKeyEvent(FocusNode node, KeyEvent event) {
    if (!_editing || _hasActiveComposing) return KeyEventResult.ignored;
    if (event is KeyDownEvent &&
        event.logicalKey == LogicalKeyboardKey.escape) {
      _cancel();
      return KeyEventResult.handled;
    }
    if (_tryHandleUndoExhausted(event)) {
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  KeyEventResult _handleSourceKeyEvent(FocusNode node, KeyEvent event) {
    if (!_editing) return KeyEventResult.ignored;
    if (_hasActiveComposing) {
      return (event is KeyDownEvent || event is KeyRepeatEvent) &&
              event.logicalKey == LogicalKeyboardKey.tab
          ? KeyEventResult.handled
          : KeyEventResult.ignored;
    }
    if (_tryHandleUndoExhausted(event)) {
      return KeyEventResult.handled;
    }
    final kb = HardwareKeyboard.instance;
    final isEnter =
        event.logicalKey == LogicalKeyboardKey.enter ||
        event.logicalKey == LogicalKeyboardKey.numpadEnter;

    // Cmd/Ctrl + Enter 立即提交并切回预览态，同时归还主编辑器焦点。
    final primaryHeld = defaultTargetPlatform == TargetPlatform.macOS
        ? kb.isMetaPressed
        : kb.isControlPressed;
    if (event is KeyDownEvent &&
        isEnter &&
        primaryHeld &&
        !kb.isAltPressed &&
        !kb.isShiftPressed) {
      unawaited(_commitAsync(returnFocus: true));
      return KeyEventResult.handled;
    }

    if (kb.isControlPressed || kb.isMetaPressed || kb.isAltPressed) {
      return KeyEventResult.ignored;
    }

    // Shift+Enter：提交并向下退出建段。
    if (event is KeyDownEvent && isEnter && kb.isShiftPressed) {
      _commitAndExit(after: true);
      return KeyEventResult.handled;
    }

    // 首行按 ↑ 向上退出，末行按 ↓ 向下退出。
    if (event is KeyDownEvent && !kb.isShiftPressed) {
      if (event.logicalKey == LogicalKeyboardKey.arrowUp &&
          widget.onExitBefore != null &&
          _isAtLineBoundary(firstLine: true)) {
        _commitAndExit(after: false);
        return KeyEventResult.handled;
      }
      if (event.logicalKey == LogicalKeyboardKey.arrowDown &&
          widget.onExitAfter != null &&
          _isAtLineBoundary(firstLine: false)) {
        _commitAndExit(after: true);
        return KeyEventResult.handled;
      }
    }

    // Tab / Shift+Tab 2 空格缩进与反缩进。
    if ((event is KeyDownEvent || event is KeyRepeatEvent) &&
        event.logicalKey == LogicalKeyboardKey.tab) {
      _applyIndent(outdent: kb.isShiftPressed);
      return KeyEventResult.handled;
    }

    return KeyEventResult.ignored;
  }

  Widget _buildIsolatedPreview(
    BuildContext context,
    Widget? preview,
    TextStyle codeStyle,
  ) {
    final content =
        preview ??
        widget.highlightBuilder?.call(context, widget.source, widget.language) ??
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          child: Text(widget.source, style: codeStyle),
        );
    return SelectionScope(
      controller: _inertController,
      child: AbsorbPointer(
        absorbing: _editing || !widget.interactivePreview,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 28),
          child: Align(alignment: Alignment.centerLeft, child: content),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final codeStyle = TextStyle(
      fontFamily: 'monospace',
      fontFamilyFallback: const ['Menlo', 'Consolas', 'monospace'],
      fontSize: 13,
      height: 1.5,
      color: scheme.onSurface,
    );
    final label = widget.title.isEmpty
        ? (widget.language?.toUpperCase() ?? '源码')
        : widget.title;

    if (!_editing) {
      final preview = _buildIsolatedPreview(
        context,
        widget.previewChild,
        codeStyle,
      );
      return MouseRegion(
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: DecoratedBox(
          decoration: ShapeDecoration(
            color: widget.selected
                ? scheme.primary.withValues(alpha: 0.08)
                : scheme.surfaceContainerHighest.withValues(alpha: 0.28),
            shape: RoundedSuperellipseBorder(
              borderRadius: context.renderShapes.borderRadius(8),
              side: BorderSide(
                color: widget.selected
                    ? scheme.primary
                    : _hover
                    ? scheme.outlineVariant
                    : scheme.outlineVariant.withValues(alpha: 0.5),
                width: widget.selected ? 1.5 : 1,
              ),
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              // 顶栏：标签 + 原地编辑源码入口（位于自管区，点击直接开源码不抢主选区）
              Padding(
                padding: const EdgeInsets.fromLTRB(10, 4, 6, 4),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w500,
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                    MetaData(
                      metaData: kEditorSelfManagedRegion,
                      behavior: HitTestBehavior.opaque,
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          InkWell(
                            key: kPreviewSourceEditButtonKey,
                            onTap: _startEdit,
                            customBorder: RoundedSuperellipseBorder(
                              borderRadius: context.renderShapes.borderRadius(4),
                            ),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 6,
                                vertical: 3,
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(
                                    Icons.code_rounded,
                                    size: 13,
                                    color: scheme.onSurfaceVariant,
                                  ),
                                  const SizedBox(width: 3),
                                  Text(
                                    '编辑源码',
                                    style: TextStyle(
                                      fontSize: 11,
                                      color: scheme.onSurfaceVariant,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                          if (widget.onContextMenu != null)
                            IconButton(
                              tooltip: '块操作',
                              visualDensity: VisualDensity.compact,
                              constraints: const BoxConstraints.tightFor(
                                width: 32,
                                height: 28,
                              ),
                              padding: EdgeInsets.zero,
                              onPressed: () {
                                widget.onSelectRequest?.call();
                                widget.onContextMenu!();
                              },
                              icon: Icon(
                                Icons.more_horiz_rounded,
                                size: 16,
                                color: scheme.onSurfaceVariant,
                              ),
                            ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              Container(
                height: 1,
                color: scheme.outlineVariant.withValues(alpha: 0.3),
              ),
              // 展示态预览区：单击整选、双击原地进编辑态、长按/右键唤菜单
              GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: widget.onSelectRequest,
                onDoubleTap: _startEdit,
                onLongPress: () {
                  widget.onSelectRequest?.call();
                  widget.onContextMenu?.call();
                },
                onSecondaryTapUp: (details) {
                  if (widget.onSecondaryMenu != null) {
                    widget.onSecondaryMenu!(details.globalPosition);
                  } else {
                    widget.onSelectRequest?.call();
                    widget.onContextMenu?.call();
                  }
                },
                child: MetaData(
                  metaData: kEditorIslandRegion,
                  behavior: HitTestBehavior.translucent,
                  child: Padding(
                    padding: const EdgeInsets.all(6),
                    child: preview,
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    }

    // 编辑态只更新支持实时预览的块，避免其他内容每次按键都重新排版。
    final live = widget.draftPreviewBuilder?.call(_controller);
    final frozen = _buildIsolatedPreview(
      context,
      _frozenPreview ?? widget.previewChild,
      codeStyle,
    );
    return MetaData(
      metaData: kEditorSelfManagedRegion,
      behavior: HitTestBehavior.opaque,
      child: Focus(
        skipTraversal: true,
        canRequestFocus: false,
        onKeyEvent: _handleContainerKeyEvent,
        child: DecoratedBox(
          key: const ValueKey('preview-source-editing-card'),
          position: DecorationPosition.foreground,
          decoration: ShapeDecoration(
            shape: RoundedSuperellipseBorder(
              borderRadius: context.renderShapes.borderRadius(8),
              side: BorderSide(
                color: scheme.primary.withValues(alpha: 0.75),
                width: 1.5,
              ),
            ),
          ),
          child: DecoratedBox(
            decoration: ShapeDecoration(
              color: scheme.surfaceContainerHighest.withValues(alpha: 0.5),
              shape: RoundedSuperellipseBorder(
                borderRadius: context.renderShapes.borderRadius(8),
              ),
            ),
            child: ClipRSuperellipse(
              borderRadius: context.renderShapes.borderRadius(8),
              child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                // 编辑态顶栏：语义标签 + 取消/应用按钮
                Padding(
                  padding: const EdgeInsets.fromLTRB(10, 4, 6, 4),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          '$label · 源码',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                            color: scheme.primary,
                          ),
                        ),
                      ),
                      Listener(
                        onPointerDown: (_) => _ignoreNextBlurCommit = true,
                        child: TextButton(
                          key: kPreviewSourceCancelButtonKey,
                          onPressed: _committing ? null : _cancel,
                          style: TextButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 4,
                            ),
                            minimumSize: Size.zero,
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          ),
                          child: const Text('取消', style: TextStyle(fontSize: 12)),
                        ),
                      ),
                      const SizedBox(width: 4),
                      Listener(
                        onPointerDown: (_) => _ignoreNextBlurCommit = true,
                        child: FilledButton(
                          key: kPreviewSourceApplyButtonKey,
                          onPressed: _committing
                              ? null
                              : () => unawaited(_commitAsync(returnFocus: true)),
                          style: FilledButton.styleFrom(
                            backgroundColor: scheme.primary,
                            foregroundColor: scheme.onPrimary,
                            visualDensity: VisualDensity.compact,
                            padding: const EdgeInsets.symmetric(
                              horizontal: 10,
                              vertical: 4,
                            ),
                            minimumSize: Size.zero,
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                            shape: RoundedSuperellipseBorder(
                              borderRadius: context.renderShapes.borderRadius(6),
                            ),
                          ),
                          child: Text(
                            _committing ? '应用中…' : '应用',
                            style: const TextStyle(fontSize: 12),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                Container(
                  height: 1,
                  color: scheme.outlineVariant.withValues(alpha: 0.35),
                ),
                // 源码输入框（柔和圆角底面融入卡片，禁用主题默认直角填充）
                Padding(
                  padding: const EdgeInsets.all(8),
                  child: DecoratedBox(
                    key: const ValueKey('preview-source-input-surface'),
                    decoration: ShapeDecoration(
                      color: scheme.surfaceContainerLow.withValues(alpha: 0.65),
                      shape: RoundedSuperellipseBorder(
                        borderRadius: context.renderShapes.borderRadius(6),
                        side: BorderSide(
                          color: scheme.outlineVariant.withValues(alpha: 0.3),
                        ),
                      ),
                    ),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 8,
                      ),
                      child: Focus(
                        skipTraversal: true,
                        canRequestFocus: false,
                        onKeyEvent: _handleSourceKeyEvent,
                        child: KeyedSubtree(
                          key: kPreviewSourceTextFieldKey,
                          child: TextField(
                            key: _fieldKey,
                            controller: _controller,
                            focusNode: _focusNode,
                            enabled: !_committing,
                            style: codeStyle,
                            // 图表上方的源码框在换行时保持稳定，长源码内部滚动。
                            maxLines: live == null ? null : 5,
                            minLines: live == null ? 3 : 5,
                            decoration: const InputDecoration(
                              filled: false,
                              isDense: true,
                              isCollapsed: true,
                              border: InputBorder.none,
                              enabledBorder: InputBorder.none,
                              focusedBorder: InputBorder.none,
                              errorBorder: InputBorder.none,
                              focusedErrorBorder: InputBorder.none,
                              disabledBorder: InputBorder.none,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
                // 预览与正文的选区、手势隔离。
                Container(
                  key: kPreviewSourceFrozenPreviewKey,
                  decoration: BoxDecoration(
                    color: scheme.surfaceContainerLow.withValues(alpha: 0.75),
                    border: Border(
                      top: BorderSide(
                        color: scheme.outlineVariant.withValues(alpha: 0.35),
                      ),
                    ),
                  ),
                  padding: const EdgeInsets.fromLTRB(10, 6, 10, 8),
                  child: live != null
                      ? _buildIsolatedPreview(context, live, codeStyle)
                      : Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        '当前预览（应用后更新）',
                        style: TextStyle(
                          fontSize: 11,
                          color: scheme.onSurfaceVariant.withValues(
                            alpha: 0.85,
                          ),
                        ),
                      ),
                      const SizedBox(height: 4),
                      RepaintBoundary(
                        child: Opacity(opacity: 0.78, child: frozen),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
        ),
      ),
    );
  }
}

/// 等宽源码轻量语法着色控制器：同步分词着色，零字符偏移与零字体度量变化，
/// 保证输入框光标与选区几何 100% 精确，且兼容 IME composing 下划线。
class _SourceCodeEditingController extends TextEditingController {
  _SourceCodeEditingController({this.language});

  String? language;

  static final RegExp _latexTokenRe = RegExp(
    r'(\$\$|\\[A-Za-z]+|\\.|[{}[\]^_&]|%[^\n]*)',
  );
  static final RegExp _htmlTokenRe = RegExp(
    r'(<!--[\s\S]*?-->|</?[A-Za-z][\w:-]*|/?>|"[^"]*"|\x27[^\x27]*\x27|\b[A-Za-z_:][\w:.-]*(?=\s*=))',
  );
  static final RegExp _mermaidTokenRe = RegExp(
    r'(%%[^\n]*|```[A-Za-z0-9_-]*|```|\b(?:graph|flowchart|sequenceDiagram|classDiagram|stateDiagram|stateDiagram-v2|erDiagram|gantt|pie|mindmap|timeline|subgraph|end|participant|actor|loop|alt|else|opt|note)\b|-->|-.->|==>|--|---)',
  );

  @override
  TextSpan buildTextSpan({
    required BuildContext context,
    TextStyle? style,
    required bool withComposing,
  }) {
    final base = style ?? const TextStyle();
    final scheme = Theme.of(context).colorScheme;
    final composing = value.composing;
    final hasComposing =
        withComposing && composing.isValid && !composing.isCollapsed;
    if (hasComposing) {
      // IME 组词期退回标准分段下划线，确保输入法预编辑区间清晰稳定。
      return super.buildTextSpan(
        context: context,
        style: base,
        withComposing: withComposing,
      );
    }

    final lang = language?.trim().toLowerCase() ?? '';
    final pattern = switch (lang) {
      'latex' || 'math' || 'tex' => _latexTokenRe,
      'html' || 'xml' => _htmlTokenRe,
      'mermaid' => _mermaidTokenRe,
      _ => null,
    };
    if (pattern == null || text.isEmpty) {
      return TextSpan(style: base, text: text);
    }

    final spans = <InlineSpan>[];
    var cursor = 0;
    for (final match in pattern.allMatches(text)) {
      if (match.start > cursor) {
        spans.add(TextSpan(text: text.substring(cursor, match.start)));
      }
      final token = match.group(0)!;
      spans.add(
        TextSpan(
          text: token,
          style: _styleForToken(token, lang, scheme),
        ),
      );
      cursor = match.end;
    }
    if (cursor < text.length) {
      spans.add(TextSpan(text: text.substring(cursor)));
    }
    return TextSpan(style: base, children: spans);
  }

  TextStyle _styleForToken(String token, String lang, ColorScheme scheme) {
    if ((lang == 'latex' && token.startsWith('%')) ||
        (lang == 'mermaid' && token.startsWith('%%')) ||
        (lang == 'html' && token.startsWith('<!--'))) {
      return TextStyle(color: scheme.outline);
    }
    if (token.startsWith('"') || token.startsWith("'")) {
      return TextStyle(color: scheme.tertiary);
    }
    if (token == r'$$' ||
        token.startsWith('```') ||
        token == '{' ||
        token == '}' ||
        token == '[' ||
        token == ']' ||
        token == '>' ||
        token == '/>') {
      return TextStyle(color: scheme.secondary);
    }
    if (token.startsWith(r'\') ||
        token.startsWith('<') ||
        token.startsWith('-') ||
        token.startsWith('=')) {
      return TextStyle(color: scheme.primary);
    }
    return TextStyle(color: scheme.primary);
  }
}
