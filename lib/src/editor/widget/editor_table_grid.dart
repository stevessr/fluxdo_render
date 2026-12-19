/// 表格岛的编辑态渲染(M5):cell 单击原位编辑 + Notion 式行列操作。
///
/// 替换通用 EditorIsland 的 AbsorbPointer 只读渲染 —— 表格是"结构化
/// 数据",cell 级直改比源码/对话框顺手一个量级:
/// - 自绘轻量表格(边框/表头底色对齐阅读端 table_builder 视觉);
/// - 单击 cell → cell 原位变 TextField(markdown 源码口径,富格式保留),
///   编辑态 primary 描边高亮;非编辑 cell hover 淡底提示可点;
/// - 行列操作(Notion 式):hover 行 → 左缘行柄,hover 列 → 顶缘列柄,
///   点柄弹菜单(前/后插入、删除);表格右缘/下缘 hover 出 [+] 加条;
/// - 提交(回车/失焦)→ 回调宿主重建 markdown → replaceIsland。
///
/// cell 内容口径 = tableCellToMarkdown(单行 markdown 文本;`**粗**`
/// 等富格式以源码显示,cook 后还原 —— 不丢格式)。
library;

import 'dart:async' show unawaited;
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/gestures.dart' show DragStartBehavior;
import 'package:flutter/rendering.dart' show RendererBinding;
import 'package:flutter/scheduler.dart' show SchedulerBinding, SchedulerPhase;
import 'package:flutter/services.dart'
    show
        Clipboard,
        ClipboardData,
        HardwareKeyboard,
        KeyDownEvent,
        KeyRepeatEvent,
        LogicalKeyboardKey;
import 'package:material_ui/material_ui.dart';

import '../../config/render_shapes.dart';
import '../../node/node.dart';
import '../model/markdown_serializer.dart';
import 'editor_pending_edit_target.dart';
import 'editor_table_actions.dart';
import 'editor_table_paste.dart';

/// 编辑器自管交互区的命中标记(MetaData.metaData):FluxdoEditor 的
/// tap/pan 手势命中带此标记的子树时完全让路 —— 区域内的焦点/光标/
/// 输入由子组件(表格 cell TextField)自己管,编辑器不抢焦点、不设
/// 选区、不弹 IME(否则双光标)。
const Object kEditorSelfManagedRegion = _SelfManagedRegionTag();

class _SelfManagedRegionTag {
  const _SelfManagedRegionTag();
}

/// 孤岛区域命中标记(EditorIsland 打标):长按选词让路用 —— 岛不注册
/// RenderParagraph,positionAt 的最近块兜底会把岛上的长按吸到邻段文本
/// 选词。tap/整选不受影响(岛自己的 GestureDetector 处理)。
const Object kEditorIslandRegion = _IslandRegionTag();

class _IslandRegionTag {
  const _IslandRegionTag();
}

/// 单 cell 宽度(整表统一;编辑态同宽防跳动)。
const double _kCellWidth = 132.0;

/// 行柄/列柄的厚度。
const double _kHandleThickness = 14.0;

/// 边缘拖拽单次最大新增列数。
const int _kMaxDragAddCols = 8;

/// 边缘拖拽单次最大新增行数。
const int _kMaxDragAddRows = 12;

/// 无法测量行高时的单行拖拽步长兜底值。
const double _kDefaultRowStep = 36.0;

final RegExp _kCellPasteNewlineRe = RegExp(r'\r?\n');

/// 单次本地 Markdown 表格提交记录，用于按提交代次识别异步回声（不依赖易碎字符串全等）。
class _PendingTableCommit {
  _PendingTableCommit({
    required this.generation,
    required this.viaCommitEditing,
    required this.expectedRows,
    required this.expectedCols,
    required this.changedCells,
  });

  final int generation;
  final bool viaCommitEditing;
  final int expectedRows;
  final int expectedCols;

  /// 本次提交相对提交前有改动的单元格坐标集合（供无返回值 onChanged 模式兜底识别）。
  final Set<(int, int)> changedCells;

  /// `commitEditing` 已返回 `true` 等待对应回声节点抵达 `didUpdateWidget`。
  bool confirmed = false;

  /// 对应回声节点已在 `didUpdateWidget` 中消费（防止早于 Future resolve 时重复挂起）。
  bool echoConsumed = false;
}

/// 表格编辑网格。所有结构变更(改 cell/增删行列/表头开关)统一走
/// [onChanged](完整 markdown 表格文本)—— 宿主经 cook 链路替换岛。
class EditorTableGrid extends StatefulWidget {
  const EditorTableGrid({
    super.key,
    required this.node,
    required this.onChanged,
    this.onNodeChanged,
    this.selected = false,
    this.autoEdit = false,
    this.editRequestGeneration = 0,
    this.onSelectRequest,
    this.onContextMenu,
    this.onEditingRectChanged,
    this.onEditingContextChanged,
    this.commitEditing,
    this.tableId,
    this.structureControlsBuilder,
    this.onStructureMenuRequested,
    this.onExitTable,
    this.onExitTableAfter,
    this.onUndoExhausted,
  });

  final TableNode node;

  /// 变更后的 markdown 表格文本(cook → replaceIsland 由宿主做)。
  final ValueChanged<String> onChanged;

  /// 结构操作直传来源，避免 Markdown 往返丢失行、单元格属性。
  final ValueChanged<TableNode>? onNodeChanged;

  /// 整选态(编辑器选区恰覆盖本表格块):primary 描边。
  final bool selected;
  final bool autoEdit;

  /// 外部显式请求自动进入首格编辑的递增代次，防止重复请求因布尔值未跳变被忽略。
  final int editRequestGeneration;

  /// 左上角选择柄点击 → 编辑器整选本表格块(选中后退格/Delete 删整表;
  /// cell 区自管让路后这是块级选择的唯一入口)。
  final VoidCallback? onSelectRequest;
  final VoidCallback? onContextMenu;

  /// 当前聚焦编辑框的全局矩形。表格只上报几何，不自行判断视口或滚动；
  /// 宿主 FluxdoEditor 复用正文光标同一套 reveal 策略处理。
  final ValueChanged<({(int, int) cell, Rect rect})?>? onEditingRectChanged;

  final String? tableId;
  final Widget Function(BuildContext, (int, int)?, void Function(bool, Rect))?
  structureControlsBuilder;
  final Future<void> Function(bool row, Rect anchor)? onStructureMenuRequested;

  final ValueChanged<EditorTableContext?>? onEditingContextChanged;
  final Future<bool> Function(String markdown)? commitEditing;

  /// 向上退出表格时触发（首行首列 Shift+Tab 或首行按 ↑）。
  final VoidCallback? onExitTable;

  /// 向下退出表格时触发（末行按 ↓）。
  final VoidCallback? onExitTableAfter;

  /// 单元格内编辑按 Cmd/Ctrl+Z 且内容已回到本次进入编辑态的初始快照时触发，
  /// 由宿主接回主编辑器焦点并衔接主撤销栈。
  final VoidCallback? onUndoExhausted;

  @override
  State<EditorTableGrid> createState() => _EditorTableGridState();
}

class _EditorTableGridState extends State<EditorTableGrid>
    with WidgetsBindingObserver, EditorPendingEditTarget
    implements TextSelectionGestureDetectorBuilderDelegate {
  late List<List<String>> _cells;
  late bool _hasHeader;
  late List<TextAlign?> _alignments;
  bool _deactivated = false;

  /// 正在编辑的 cell(row, col);null = 无。
  (int, int)? _editing;

  /// 本次进入单元格编辑态时的初始文本快照，用于判断内部撤销是否耗尽。
  String _initialCellText = '';

  /// 单元格格内可控撤销/重做栈（解决裸 EditableText 缺失撤销及 UndoHistory 节流竞态）。
  static const int _kMaxCellUndoEntries = 64;
  static const Duration _kCellUndoCoalesceWindow = Duration(milliseconds: 600);
  final List<TextEditingValue> _cellUndoStack = [];
  final List<TextEditingValue> _cellRedoStack = [];
  TextEditingValue _lastCommittedCellValue = TextEditingValue.empty;
  DateTime? _lastCellEditAt;
  bool _applyingCellHistory = false;
  bool _suppressEditingChanged = false;

  /// 外层横向滚动控制器与右侧渐隐提示显隐状态（仅在右侧还有可滚动内容时显示）。
  final ScrollController _horizontalScrollController = ScrollController();
  bool _showRightScrollFade = false;

  /// 用于测量表格行区高度，换算底缘拖拽步长。
  final GlobalKey _rowsAreaKey = GlobalKey();

  /// 边缘 `+` 控制条拖拽批量增删行列的实时状态。
  Axis? _dragResizeAxis;
  int _dragResizeDelta = 0;
  double _dragResizeDistance = 0.0;
  double _dragResizeStep = _kCellWidth;
  int _dragResizeRemovable = 0;

  int _commitGeneration = 0;
  final List<_PendingTableCommit> _pendingCommits = [];
  VoidCallback? _pendingStructure;

  bool get _hasPendingCommits => _pendingCommits.isNotEmpty;

  @override
  bool get isEditingPendingInline => _editing != null;

  @override
  bool commitPendingInlineEdit() => _commitCell();

  @override
  Future<bool> commitPendingInlineEditAsync() async {
    final e = _editing;
    if (e == null) return false;
    final commit = widget.commitEditing;
    if (commit == null) return commitPendingInlineEdit();
    final (r, c) = e;
    final next = _cellController.text;
    _editing = null;
    _resetCellHistory(TextEditingValue.empty);
    widget.onEditingRectChanged?.call(null);
    if (!_structureBusy) _publishContext(clear: true);
    if (r >= _rows || c >= _cols || _cells[r][c] == next) {
      _safeSetState(() {});
      return false;
    }
    _cells[r][c] = next;
    final markdown = tableGridToMarkdown(
      _cells,
      hasHeader: _hasHeader,
      alignments: _alignments,
    );
    final entry = _registerPendingCommit(
      viaCommitEditing: true,
      expectedRows: _rows,
      expectedCols: _cols,
      changedCells: {(r, c)},
    );
    _safeSetState(() {});
    bool accepted;
    try {
      accepted = await commit(markdown);
    } catch (_) {
      accepted = false;
    }
    if (!accepted) {
      _handleCommitFailure(entry);
      return false;
    }
    _markCommitConfirmed(entry);
    return true;
  }

  /// 宿主提交/结构更新失败时复位挂起队列，防止 `_pendingCommits`/`_pendingStructure` 死锁。
  void resetPendingEdits() {
    for (final c in _pendingCommits) {
      c.echoConsumed = true;
    }
    _pendingCommits.clear();
    _pendingStructure = null;
    _syncFromNode();
    _safeSetState(() {});
  }

  _PendingTableCommit _registerPendingCommit({
    required bool viaCommitEditing,
    required int expectedRows,
    required int expectedCols,
    required Set<(int, int)> changedCells,
  }) {
    final entry = _PendingTableCommit(
      generation: ++_commitGeneration,
      viaCommitEditing: viaCommitEditing,
      expectedRows: expectedRows,
      expectedCols: expectedCols,
      changedCells: changedCells,
    );
    _pendingCommits.add(entry);
    return entry;
  }

  void _markCommitConfirmed(_PendingTableCommit entry) {
    if (entry.echoConsumed) {
      _pendingCommits.remove(entry);
      _drainPendingStructureIfIdle();
      return;
    }
    entry.confirmed = true;
    // 若规范化后新旧 TableNode 完全相等而未触发 didUpdateWidget，两帧后自动清理确认令牌，
    // 防止残留标记误吞后续真正的外部撤销/替换。
    unawaited(() async {
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted || _deactivated || entry.echoConsumed) return;
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted || _deactivated || entry.echoConsumed) return;
      if (_pendingCommits.remove(entry)) {
        entry.echoConsumed = true;
        _drainPendingStructureIfIdle();
      }
    }());
  }

  void _handleCommitFailure(_PendingTableCommit entry) {
    final isLatest = entry.generation == _commitGeneration;
    entry.echoConsumed = true;
    _pendingCommits.remove(entry);
    // 连续快速提交时，旧提交被宿主按版本淘汰返回 false，绝不可回滚覆盖更新的在途提交。
    if (!isLatest || _pendingCommits.isNotEmpty) return;
    _pendingStructure = null;
    if (!mounted || _deactivated) return;
    _syncFromNode();
    if (_editing != null && (_editing!.$1 >= _rows || _editing!.$2 >= _cols)) {
      _editing = null;
      _resetCellHistory(TextEditingValue.empty);
      _cellFocus.unfocus();
      widget.onEditingRectChanged?.call(null);
      if (!_structureBusy) _publishContext(clear: true);
    }
    _safeSetState(() {});
  }

  void _drainPendingStructureIfIdle() {
    if (_pendingCommits.isNotEmpty) return;
    final action = _pendingStructure;
    if (action == null) return;
    _pendingStructure = null;
    _syncFromNodePreservingEditing();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && !_deactivated) action();
    });
  }

  static int _nodeColCount(TableNode node) => node.columnCount > 0
      ? node.columnCount
      : (node.rows.isNotEmpty ? node.rows.first.length : 0);

  static bool _nodeMatchesPendingCommit(
    TableNode oldNode,
    TableNode nextNode,
    _PendingTableCommit commit,
  ) {
    final nextRows = nextNode.rows.length;
    final nextCols = _nodeColCount(nextNode);
    if (nextRows != commit.expectedRows || nextCols != commit.expectedCols) {
      return false;
    }
    // 若表格行列维度相对旧节点发生变化（如粘贴扩表或回退链路增删行列）且精准命中预期尺寸，直接匹配。
    final oldRows = oldNode.rows.length;
    final oldCols = _nodeColCount(oldNode);
    if (oldRows != nextRows || oldCols != nextCols) {
      return true;
    }
    // 同维度更新：未修改格内容保持稳定，被修改格允许任意 cook 规范化重写（不比对字符串全等）。
    for (var r = 0; r < nextRows; r++) {
      final oldRow = oldNode.rows[r];
      final nextRow = nextNode.rows[r];
      for (var c = 0; c < nextCols; c++) {
        if (commit.changedCells.contains((r, c))) continue;
        final oldText = c < oldRow.length ? tableCellToMarkdown(oldRow[c]) : '';
        final nextText =
            c < nextRow.length ? tableCellToMarkdown(nextRow[c]) : '';
        if (oldText != nextText) return false;
      }
    }
    return true;
  }

  _PendingTableCommit? _consumeMatchingPendingCommit(
    TableNode oldNode,
    TableNode nextNode,
  ) {
    if (_pendingCommits.isEmpty) return null;
    final nextRows = nextNode.rows.length;
    final nextCols = _nodeColCount(nextNode);

    // 1) 优先匹配 commitEditing 已显式确认（accepted == true）的本地提交，完全免疫任何 cook 规范化。
    for (var i = 0; i < _pendingCommits.length; i++) {
      final c = _pendingCommits[i];
      if (c.confirmed &&
          c.expectedRows == nextRows &&
          c.expectedCols == nextCols) {
        c.echoConsumed = true;
        return _pendingCommits.removeAt(i);
      }
    }
    for (var i = 0; i < _pendingCommits.length; i++) {
      final c = _pendingCommits[i];
      if (c.confirmed) {
        c.echoConsumed = true;
        return _pendingCommits.removeAt(i);
      }
    }

    // 2) 其次匹配尚未 resolve 的 commitEditing（宿主在 return 前已同步 rebuild）或纯 onChanged 提交。
    for (var i = 0; i < _pendingCommits.length; i++) {
      final c = _pendingCommits[i];
      if (_nodeMatchesPendingCommit(oldNode, nextNode, c)) {
        c.echoConsumed = true;
        return _pendingCommits.removeAt(i);
      }
    }
    // 3) 兼容纯 onChanged 模式多笔防抖合并回写：若合并后的新节点覆盖全部挂起修改格与最新尺寸则整批消费。
    if (_pendingCommits.length > 1) {
      final latest = _pendingCommits.last;
      final unionCells = <(int, int)>{
        for (final c in _pendingCommits) ...c.changedCells,
      };
      final merged = _PendingTableCommit(
        generation: latest.generation,
        viaCommitEditing: latest.viaCommitEditing,
        expectedRows: latest.expectedRows,
        expectedCols: latest.expectedCols,
        changedCells: unionCells,
      );
      if (_nodeMatchesPendingCommit(oldNode, nextNode, merged)) {
        for (final c in _pendingCommits) {
          c.echoConsumed = true;
        }
        _pendingCommits.clear();
        return latest;
      }
    }
    return null;
  }

  void _syncFromNodePreservingEditing() {
    final active = _editing;
    _syncFromNode();
    if (active == null) return;
    if (active.$1 >= _rows || active.$2 >= _cols) {
      _editing = null;
      _resetCellHistory(TextEditingValue.empty);
      _cellFocus.unfocus();
      widget.onEditingRectChanged?.call(null);
      if (!_structureBusy) _publishContext(clear: true);
    }
  }

  void _resetCellHistory(TextEditingValue initial) {
    _cellUndoStack.clear();
    _cellRedoStack.clear();
    _lastCommittedCellValue = initial;
    _lastCellEditAt = null;
    _initialCellText = initial.text;
  }

  void _setCellControllerValueSilently(TextEditingValue value) {
    _suppressEditingChanged = true;
    try {
      _cellController.value = value;
    } finally {
      _suppressEditingChanged = false;
    }
  }

  void _recordCellHistoryIfNeeded() {
    if (_editing == null || _applyingCellHistory || _suppressEditingChanged) {
      return;
    }
    if (_hasActiveCellComposing) {
      // 进入输入法组词周期时清掉重做分支，不把半成品拼音快照写入撤销栈。
      _cellRedoStack.clear();
      return;
    }
    final current = _cellController.value;
    if (current.text == _lastCommittedCellValue.text) {
      return;
    }
    _cellRedoStack.clear();
    final now = DateTime.now();
    final prevText = _lastCommittedCellValue.text;
    final deltaLen = (current.text.length - prevText.length).abs();
    final shouldPush =
        _cellUndoStack.isEmpty ||
        _lastCellEditAt == null ||
        now.difference(_lastCellEditAt!) > _kCellUndoCoalesceWindow ||
        deltaLen != 1;
    if (shouldPush) {
      _cellUndoStack.add(_lastCommittedCellValue);
      if (_cellUndoStack.length > _kMaxCellUndoEntries) {
        _cellUndoStack.removeAt(0);
      }
    }
    _lastCommittedCellValue = current;
    _lastCellEditAt = now;
  }

  void _applyCellHistoryValue(TextEditingValue value) {
    _applyingCellHistory = true;
    try {
      _cellController.value = value;
      _lastCommittedCellValue = value;
      _lastCellEditAt = null;
    } finally {
      _applyingCellHistory = false;
    }
    _publishContext();
  }

  /// 执行格内撤销：先逐级撤回本轮格内输入，回到初始快照后再退出并触发 [EditorTableGrid.onUndoExhausted]。
  bool _undoCellEdit() {
    if (_editing == null || _hasActiveCellComposing) return false;
    if (_cellUndoStack.isNotEmpty) {
      _cellRedoStack.add(_cellController.value);
      final prev = _cellUndoStack.removeLast();
      _applyCellHistoryValue(prev);
      return true;
    }
    if (_cellController.text != _initialCellText) {
      _cellRedoStack.add(_cellController.value);
      _applyCellHistoryValue(
        TextEditingValue(
          text: _initialCellText,
          selection: TextSelection.collapsed(offset: _initialCellText.length),
        ),
      );
      return true;
    }
    if (widget.onUndoExhausted != null) {
      _cancelCellEdit(returnFocus: false);
      widget.onUndoExhausted!();
      return true;
    }
    return false;
  }

  /// 执行格内重做。
  bool _redoCellEdit() {
    if (_editing == null || _hasActiveCellComposing || _cellRedoStack.isEmpty) {
      return false;
    }
    _cellUndoStack.add(_cellController.value);
    final next = _cellRedoStack.removeLast();
    _applyCellHistoryValue(next);
    return true;
  }

  /// 向上查找最近的宿主主编辑器可获焦节点（遇 FocusScopeNode 即停，避免掉入路由作用域黑洞）。
  static FocusNode? _findHostEditorFocusNode(FocusNode node) {
    for (final ancestor in node.ancestors) {
      if (ancestor is FocusScopeNode) break;
      if (ancestor.canRequestFocus) return ancestor;
    }
    return null;
  }

  /// 将焦点明确归还给主编辑器（优先整选本表格块，必要时直接聚焦宿主主编辑器节点）。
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
    if (!delegated && _cellFocus.hasFocus) {
      _cellFocus.unfocus();
    }
  }

  void _updateHorizontalScrollFade([ScrollMetrics? metrics]) {
    final ScrollMetrics? m =
        metrics ??
        (_horizontalScrollController.hasClients
            ? _horizontalScrollController.position
            : null);
    final showRight =
        m != null &&
        m.maxScrollExtent > 1.0 &&
        m.pixels < m.maxScrollExtent - 1.0;
    if (showRight != _showRightScrollFade) {
      _safeSetState(() => _showRightScrollFade = showRight);
    }
  }

  void _safeSetState(VoidCallback fn) {
    fn();
    if (!mounted || _deactivated) return;
    final phase = SchedulerBinding.instance.schedulerPhase;
    if (phase != SchedulerPhase.persistentCallbacks &&
        phase != SchedulerPhase.midFrameMicrotasks) {
      setState(() {});
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && !_deactivated) setState(() {});
    });
  }
  final TextEditingController _cellController = TextEditingController();
  final FocusNode _cellFocus = FocusNode();

  /// 编辑框句柄:编辑框随格切换在 cell 槽位间重建(共享
  /// controller/focusNode),新实例挂载时焦点已在 —— 无焦点事件、键盘
  /// 令牌已被上一格消费，不会自动 attach IME 连接(键盘看着在，打字
  /// 全无效果，再点一下编辑框本体触发 requestKeyboard 才恢复)。切格
  /// 后主动 requestKeyboard 补上；用裸 EditableText 才拿得到这个
  /// state(TextField 的内部句柄私有)。
  final GlobalKey<EditableTextState> _cellFieldKey =
      GlobalKey<EditableTextState>();

  /// 编辑框手势装配:裸 EditableText 没有任何手势处理(tap 落光标/
  /// 长按划词+拖选/双击选词/鼠标拖选全无),Flutter 的设计是把这套
  /// 交给 TextSelectionGestureDetectorBuilder 包裹 —— TextField 正是
  /// 这么做的。不接的话编辑态无法划词、双击无效。
  late final _cellGestureBuilder = TextSelectionGestureDetectorBuilder(
    delegate: this,
  );

  @override
  GlobalKey<EditableTextState> get editableTextKey => _cellFieldKey;

  @override
  bool get forcePressEnabled => defaultTargetPlatform == TargetPlatform.iOS;

  @override
  bool get selectionEnabled => true;

  bool _hoverGrid = false;

  /// 当前 hover 的行/列(边缘柄显隐)。
  int? _hoverRow;
  int? _hoverCol;

  /// 触屏(无鼠标)设备:hover 永远不会发生 —— 行/列柄、加条改为
  /// 「cell 编辑态或表格整选态」常显(手机上此前全部隐身,加行加列
  /// 完全没有入口)。有鼠标设备保持 hover 交互不变。
  static bool get _hoverCapable =>
      RendererBinding.instance.mouseTracker.mouseIsConnected;

  /// 外部移动端结构控制条接管判定：仅在无悬停指针且宿主显式提供
  /// [EditorTableGrid.structureControlsBuilder] 时隐藏内部行列把手与加条，
  /// 避免桌面端接入 [EditorTableGrid.onEditingContextChanged] 后误隐藏桌面把手。
  bool get _mobileManaged =>
      !_hoverCapable && widget.structureControlsBuilder != null;
  double get _handleInset => _mobileManaged ? 0 : _kHandleThickness + 2;

  bool get _handlesActive =>
      _hoverGrid ||
      _dragResizeAxis != null ||
      (!_hoverCapable && (_editing != null || widget.selected));

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _syncFromNode();
    // 首次挂载即请求自动编辑时同步建立首格编辑态，消除首帧非编辑态空窗并让主帧后立即聚焦。
    final initialAutoEdit = widget.autoEdit && _rows > 0 && _cols > 0;
    if (initialAutoEdit) {
      _editing = (0, 0);
      final initialValue = TextEditingValue(
        text: _cells[0][0],
        selection: _hoverCapable
            ? TextSelection(baseOffset: 0, extentOffset: _cells[0][0].length)
            : TextSelection.collapsed(offset: _cells[0][0].length),
      );
      _setCellControllerValueSilently(initialValue);
      _resetCellHistory(initialValue);
    }
    _cellFocus.addListener(_onCellFocusChanged);
    _cellController.addListener(_editingChanged);
    _horizontalScrollController.addListener(_updateHorizontalScrollFade);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && !_deactivated) {
        _updateHorizontalScrollFade();
      }
    });
    if (initialAutoEdit) {
      _publishContext();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || _deactivated || _editing != (0, 0)) return;
        _cellFocus.requestFocus();
        _cellFieldKey.currentState?.requestKeyboard();
        _scheduleEditingRectReport();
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

  void _onCellFocusChanged() {
    if (_deactivated) return;
    if (_cellFocus.hasFocus) {
      _scheduleEditingRectReport();
    } else {
      _commitCell();
    }
  }

  @override
  void didUpdateWidget(covariant EditorTableGrid oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 键盘/工具栏动画期间布局逐帧变化，持续向宿主上报新矩形。
    if (_editing != null && _cellFocus.hasFocus) {
      _scheduleEditingRectReport();
    }
    final requestedAutoEdit =
        (widget.autoEdit && !oldWidget.autoEdit) ||
        widget.editRequestGeneration != oldWidget.editRequestGeneration;
    if (requestedAutoEdit) {
      if (_editing == null) {
        _scheduleFirstCell();
      } else if (!_cellFocus.hasFocus) {
        final target = _editing;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted || _deactivated || _editing != target) return;
          _cellFocus.requestFocus();
          _cellFieldKey.currentState?.requestKeyboard();
          _scheduleEditingRectReport();
        });
      }
    }
    if (oldWidget.node != widget.node) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && !_deactivated) {
          _updateHorizontalScrollFade();
        }
      });
      // 显式提交由宿主验证旧节点身份；格式规范化可能改变 Markdown，
      // 不能仅靠字符串相等识别这次已确认的回写。
      if (_awaitingCommitEcho) {
        for (final c in _pendingCommits) {
          c.echoConsumed = true;
        }
        _pendingCommits.clear();
        _syncFromNode();
        return;
      }
      // 本地提交的异步回声按代次/确认标记识别，不清空当前编辑格，更不覆盖下一格未提交文字。
      final matched = _consumeMatchingPendingCommit(oldWidget.node, widget.node);
      if (matched != null) {
        if (_pendingCommits.isEmpty) {
          _syncFromNodePreservingEditing();
          _drainPendingStructureIfIdle();
        }
        return;
      }
      _pendingStructure = null;
      for (final c in _pendingCommits) {
        c.echoConsumed = true;
      }
      _pendingCommits.clear();
      _clearDragResizeState();
      _editing = null;
      _resetCellHistory(TextEditingValue.empty);
      widget.onEditingRectChanged?.call(null);
      if (!_structureBusy) _publishContext(clear: true);
      _revision++;
      _syncFromNode();
    }
  }

  void _scheduleFirstCell() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _editing == null && _rows > 0 && _cols > 0) {
        _startEdit(0, 0);
      }
    });
  }

  void _syncFromNode() {
    final n = widget.node;
    _hasHeader = n.hasHeader;
    final colCount = n.columnCount > 0
        ? n.columnCount
        : (n.rows.isNotEmpty ? n.rows.first.length : 1);
    _alignments = List.generate(
      colCount,
      (c) => n.rows.isNotEmpty && c < n.rows.first.length
          ? n.rows.first[c].alignment
          : null,
    );
    _cells = [
      for (final row in n.rows)
        [
          for (var c = 0; c < colCount; c++)
            c < row.length ? tableCellToMarkdown(row[c]) : '',
        ],
    ];
    if (_cells.isEmpty) {
      _cells = [List.filled(colCount, '')];
    }
  }

  void _scheduleEditingRectReport() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _editing == null || !_cellFocus.hasFocus) return;
      final renderObject = _cellFieldKey.currentContext?.findRenderObject();
      if (renderObject is! RenderBox ||
          !renderObject.attached ||
          !renderObject.hasSize) {
        return;
      }
      _publishContext();
      widget.onEditingRectChanged?.call((
        cell: _editing!,
        rect: renderObject.localToGlobal(Offset.zero) & renderObject.size,
      ));
    });
  }

  @override
  void didChangeMetrics() {
    if (_editing != null && _cellFocus.hasFocus) {
      _scheduleEditingRectReport();
    }
  }

  @override
  void dispose() {
    // 严禁在 dispose 内同步调 widget.onChanged 或 setState()（修补 #9a）；
    // 主动落盘由宿主在卸载前经 EditorPendingEditTarget 统一触发。
    widget.onEditingContextChanged?.call(null);
    widget.onEditingRectChanged?.call(null);
    WidgetsBinding.instance.removeObserver(this);
    _cellFocus.removeListener(_onCellFocusChanged);
    _cellController.removeListener(_editingChanged);
    _horizontalScrollController.removeListener(_updateHorizontalScrollFade);
    _horizontalScrollController.dispose();
    _cellController.dispose();
    _cellFocus.dispose();
    super.dispose();
  }

  int get _rows => _cells.length;
  int get _cols => _cells.isEmpty ? 0 : _cells.first.length;

  void _emit({Set<(int, int)> changedCells = const {}}) {
    final markdown = tableGridToMarkdown(
      _cells,
      hasHeader: _hasHeader,
      alignments: _alignments,
    );
    final commit = widget.commitEditing;
    if (commit != null) {
      final entry = _registerPendingCommit(
        viaCommitEditing: true,
        expectedRows: _rows,
        expectedCols: _cols,
        changedCells: changedCells,
      );
      unawaited(
        commit(markdown).then(
          (accepted) {
            if (!accepted) {
              _handleCommitFailure(entry);
              return;
            }
            _markCommitConfirmed(entry);
          },
          onError: (_) => _handleCommitFailure(entry),
        ),
      );
      return;
    }
    _registerPendingCommit(
      viaCommitEditing: false,
      expectedRows: _rows,
      expectedCols: _cols,
      changedCells: changedCells,
    );
    widget.onChanged(markdown);
  }

  // -----------------------------------------------------------------
  // cell 编辑
  // -----------------------------------------------------------------

  void _startEdit(int r, int c) {
    if (r < 0 || r >= _rows || c < 0 || c >= _cols) return;
    _commitCell(clearContext: false);
    if (r >= _rows || c >= _cols) return;
    final initialValue = TextEditingValue(
      text: _cells[r][c],
      // 触屏:折叠光标落在文末 —— 有光标可见、打字追加而非替换、
      // 长按/双击可选词(程序化全选在移动端既无光标也不带出选择
      // 手柄,还让首字直接覆盖整格)。鼠标:维持点击全选(桌面
      // 覆盖输入快捷路径,选区高亮清晰可见)。
      selection: _hoverCapable
          ? TextSelection(baseOffset: 0, extentOffset: _cells[r][c].length)
          : TextSelection.collapsed(offset: _cells[r][c].length),
    );
    setState(() {
      _editing = (r, c);
      _setCellControllerValueSilently(initialValue);
      _resetCellHistory(initialValue);
    });
    _publishContext();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _deactivated || _editing != (r, c)) return;
      _cellFocus.requestFocus();
      // 补挂 IME 连接:requestKeyboard 已持焦点时直接 attach+show(无需
      // 键盘令牌),未持焦点时走 requestFocus 正常聚焦路径。
      _cellFieldKey.currentState?.requestKeyboard();
      // 向宿主上报编辑框几何，由 FluxdoEditor 复用正文 reveal 策略。
      _scheduleEditingRectReport();
    });
  }

  bool _commitCell({bool clearContext = true}) {
    final e = _editing;
    if (e == null) return false;
    final (r, c) = e;
    final next = _cellController.text;
    _editing = null;
    _resetCellHistory(TextEditingValue.empty);
    widget.onEditingRectChanged?.call(null);
    if (clearContext && !_structureBusy) _publishContext(clear: true);
    if (r < _rows && c < _cols && _cells[r][c] != next) {
      _cells[r][c] = next;
      _emit(changedCells: {(r, c)});
      _safeSetState(() {});
      return true;
    }
    _safeSetState(() {});
    return false;
  }

  void _cancelCellEdit({bool returnFocus = true}) {
    if (_editing == null) return;
    final hostFocus = returnFocus ? _findHostEditorFocusNode(_cellFocus) : null;
    _editing = null;
    _resetCellHistory(TextEditingValue.empty);
    widget.onEditingRectChanged?.call(null);
    if (!_structureBusy) _publishContext(clear: true);
    _safeSetState(() {});
    if (returnFocus) {
      _returnFocusToHost(hostFocus);
    } else if (_cellFocus.hasFocus) {
      _cellFocus.unfocus();
    }
  }

  /// 处理单元格内 Cmd/Ctrl+V 粘贴：
  /// 命中 Markdown 表格或 TSV 时以当前格为原点自动扩容并一次性提交；
  /// 普通文本则降级插入当前光标/选区位置，保持常规编辑无缝体验。
  Future<void> _handleCellPaste((int, int) originCell) async {
    ClipboardData? data;
    try {
      data = await Clipboard.getData(Clipboard.kTextPlain);
    } catch (_) {
      return;
    }
    if (!mounted || _deactivated || _editing != originCell) return;
    final raw = data?.text;
    if (raw == null || raw.isEmpty) return;

    final matrix = parseTabularPaste(raw);
    if (matrix == null) {
      // 普通粘贴独立成一步撤销，不与之前的连续单字输入合并。
      _lastCellEditAt = null;
      final value = _cellController.value;
      final sel = value.selection;
      final start = sel.isValid
          ? sel.start.clamp(0, value.text.length)
          : value.text.length;
      final end = sel.isValid
          ? sel.end.clamp(0, value.text.length)
          : value.text.length;
      final nextText = value.text.replaceRange(start, end, raw);
      _cellController.value = TextEditingValue(
        text: nextText,
        selection: TextSelection.collapsed(offset: start + raw.length),
      );
      return;
    }

    // 单元格内换行统一规整为 `<br>`，与单行单元格 Markdown 协议保持一致。
    final sanitizedMatrix = [
      for (final row in matrix)
        [
          for (final cell in row) cell.replaceAll(_kCellPasteNewlineRe, '<br>'),
        ],
    ];
    final (anchorRow, anchorCol) = originCell;
    final expanded = applyTabularPasteToCells(
      cells: _cells,
      alignments: _alignments,
      anchorRow: anchorRow,
      anchorCol: anchorCol,
      matrix: sanitizedMatrix,
    );
    final changedCells = <(int, int)>{};
    for (var mr = 0; mr < sanitizedMatrix.length; mr++) {
      for (var mc = 0; mc < sanitizedMatrix[mr].length; mc++) {
        changedCells.add((anchorRow + mr, anchorCol + mc));
      }
    }
    final target = expanded.targetCell;
    _cells = expanded.cells;
    _alignments = expanded.alignments;
    if (expanded.addedRows > 0 || expanded.addedCols > 0) {
      _revision++;
    }
    _editing = target;
    final targetText = _cells[target.$1][target.$2];
    final targetValue = TextEditingValue(
      text: targetText,
      selection: TextSelection.collapsed(offset: targetText.length),
    );
    _setCellControllerValueSilently(targetValue);
    _resetCellHistory(targetValue);
    _emit(changedCells: changedCells);
    _publishContext();
    _safeSetState(() {});
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _deactivated || _editing != target) return;
      _cellFocus.requestFocus();
      _cellFieldKey.currentState?.requestKeyboard();
      _scheduleEditingRectReport();
      _updateHorizontalScrollFade();
    });
  }

  bool get _hasActiveCellComposing {
    final composing = _cellController.value.composing;
    return composing.isValid && !composing.isCollapsed;
  }

  void _insertCellBr() {
    final value = _cellController.value;
    final sel = value.selection;
    if (!sel.isValid) return;
    // Shift+Enter 插入 `<br>` 独立成一步撤销点。
    _lastCellEditAt = null;
    const br = '<br>';
    final nextText = value.text.replaceRange(sel.start, sel.end, br);
    _cellController.value = TextEditingValue(
      text: nextText,
      selection: TextSelection.collapsed(offset: sel.start + br.length),
    );
  }

  Future<void> _appendRowAndEditFirstCell() async {
    final editing = _editing;
    if (editing == null || _structureBusy) return;
    final (r, c) = editing;
    final targetRow = _rows;
    final text = _cellController.text;

    if (widget.onNodeChanged != null) {
      _structureBusy = true;
      var shouldFocusNewRow = false;
      try {
        if (_cells[r][c] != text) {
          if (widget.commitEditing != null) {
            final cells = [for (final row in _cells) List<String>.of(row)];
            cells[r][c] = text;
            final markdown = tableGridToMarkdown(
              cells,
              hasHeader: _hasHeader,
              alignments: _alignments,
            );
            final entry = _registerPendingCommit(
              viaCommitEditing: true,
              expectedRows: _rows,
              expectedCols: _cols,
              changedCells: {(r, c)},
            );
            bool accepted;
            try {
              accepted = await widget.commitEditing!(markdown);
            } catch (_) {
              accepted = false;
            }
            if (!mounted) return;
            if (!accepted) {
              entry.echoConsumed = true;
              _pendingCommits.remove(entry);
              _pendingStructure = null;
              return;
            }
            entry.confirmed = true;
            _awaitingCommitEcho = true;
            await WidgetsBinding.instance.endOfFrame;
            _awaitingCommitEcho = false;
            if (!entry.echoConsumed) {
              entry.echoConsumed = true;
              _pendingCommits.remove(entry);
            }
            if (!mounted) return;
            _syncFromNode();
          } else {
            _commitCell();
            if (_hasPendingCommits) {
              _pendingStructure = () {
                _insertRow(_rows);
                WidgetsBinding.instance.addPostFrameCallback((_) {
                  if (mounted && targetRow < _rows && _cols > 0) {
                    _startEdit(targetRow, 0);
                  }
                });
              };
              return;
            }
          }
        }
        _editing = null;
        _resetCellHistory(TextEditingValue.empty);
        _insertRow(_rows);
        await WidgetsBinding.instance.endOfFrame;
        shouldFocusNewRow = mounted && targetRow < _rows && _cols > 0;
      } finally {
        _awaitingCommitEcho = false;
        _structureBusy = false;
      }
      if (shouldFocusNewRow) {
        _startEdit(targetRow, 0);
      } else if (mounted) {
        _publishContext();
      }
      return;
    }

    _commitCell();
    _insertRow(_rows);
    if (mounted && targetRow < _rows && _cols > 0) {
      _startEdit(targetRow, 0);
    }
  }

  bool _isAtCellVerticalBoundary({required bool up}) {
    final value = _cellController.value;
    final text = value.text;
    if (!text.contains('\n')) return true;
    final sel = value.selection;
    if (!sel.isValid) return false;
    final offset = sel.extentOffset.clamp(0, text.length);
    return up
        ? !text.substring(0, offset).contains('\n')
        : !text.substring(offset).contains('\n');
  }

  KeyEventResult _handleCellKeyEvent(FocusNode node, KeyEvent event) {
    final e = _editing;
    final isKeyDown = event is KeyDownEvent;
    final isKeyRepeat = event is KeyRepeatEvent;
    if (e == null || (!isKeyDown && !isKeyRepeat)) {
      return KeyEventResult.ignored;
    }
    final key = event.logicalKey;
    if (_hasActiveCellComposing) {
      // IME 组词期不触发单元格快捷键；同时吞掉 Tab（含长按重复）防止 Flutter
      // FocusTraversal 切走焦点导致失焦提前提交并打断输入法。
      return key == LogicalKeyboardKey.tab
          ? KeyEventResult.handled
          : KeyEventResult.ignored;
    }
    final kb = HardwareKeyboard.instance;
    final hasOtherModifier =
        kb.isControlPressed || kb.isMetaPressed || kb.isAltPressed;

    if (isKeyDown && key == LogicalKeyboardKey.escape) {
      _cancelCellEdit();
      return KeyEventResult.handled;
    }

    final isMac = defaultTargetPlatform == TargetPlatform.macOS;
    final primary = isMac
        ? (kb.isMetaPressed && !kb.isControlPressed)
        : (kb.isControlPressed && !kb.isMetaPressed);

    if (primary && !kb.isAltPressed) {
      if (isKeyDown && key == LogicalKeyboardKey.keyZ) {
        if (kb.isShiftPressed) {
          _redoCellEdit();
          return KeyEventResult.handled;
        }
        // 先逐级撤回本轮格内输入，回到初始快照后再退出并贯通主撤销栈。
        if (_undoCellEdit()) {
          return KeyEventResult.handled;
        }
        return KeyEventResult.ignored;
      }
      if (!isMac &&
          !kb.isShiftPressed &&
          isKeyDown &&
          key == LogicalKeyboardKey.keyY) {
        _redoCellEdit();
        return KeyEventResult.handled;
      }
      if (!kb.isShiftPressed && key == LogicalKeyboardKey.keyV) {
        if (isKeyDown) {
          unawaited(_handleCellPaste(e));
        }
        return KeyEventResult.handled;
      }
    }

    if (hasOtherModifier) return KeyEventResult.ignored;

    if (isKeyDown &&
        (key == LogicalKeyboardKey.enter ||
            key == LogicalKeyboardKey.numpadEnter)) {
      if (kb.isShiftPressed) {
        _insertCellBr();
      } else {
        final hostFocus = _findHostEditorFocusNode(_cellFocus);
        _commitCell();
        _returnFocusToHost(hostFocus);
      }
      return KeyEventResult.handled;
    }

    if (!kb.isShiftPressed &&
        (key == LogicalKeyboardKey.arrowUp ||
            key == LogicalKeyboardKey.arrowDown)) {
      final isUp = key == LogicalKeyboardKey.arrowUp;
      if (!_isAtCellVerticalBoundary(up: isUp)) {
        return KeyEventResult.ignored;
      }
      final (r, c) = e;
      if (isUp) {
        if (r > 0) {
          _startEdit(r - 1, c);
          return KeyEventResult.handled;
        }
        if (isKeyDown && widget.onExitTable != null) {
          _commitCell();
          _cellFocus.unfocus();
          widget.onExitTable!();
          return KeyEventResult.handled;
        }
        return KeyEventResult.ignored;
      } else {
        if (r + 1 < _rows) {
          _startEdit(r + 1, c);
          return KeyEventResult.handled;
        }
        if (isKeyDown && widget.onExitTableAfter != null) {
          _commitCell();
          _cellFocus.unfocus();
          widget.onExitTableAfter!();
          return KeyEventResult.handled;
        }
        return KeyEventResult.ignored;
      }
    }

    if (key == LogicalKeyboardKey.tab) {
      final (r, c) = e;
      if (kb.isShiftPressed) {
        if (c > 0) {
          _startEdit(r, c - 1);
        } else if (r > 0) {
          _startEdit(r - 1, _cols - 1);
        } else {
          // 首行首列按 Shift+Tab 退出表格，不强留原格（对齐 Discourse）。
          _commitCell();
          _cellFocus.unfocus();
          widget.onExitTable?.call();
        }
      } else {
        if (c + 1 < _cols) {
          _startEdit(r, c + 1);
        } else if (r + 1 < _rows) {
          _startEdit(r + 1, 0);
        } else {
          // 末行末列按 Tab 自动新增一行并跳入新行首列。
          unawaited(_appendRowAndEditFirstCell());
        }
      }
      return KeyEventResult.handled;
    }

    return KeyEventResult.ignored;
  }

  int _revision = 0;
  bool _structureBusy = false;
  bool? _highlightRow;
  (int, int)? _highlightCell;

  Future<void> _openStructureMenu(bool row, Rect anchor) async {
    if (_editing == null || _structureBusy || _highlightRow != null) return;
    setState(() {
      _highlightRow = row;
      _highlightCell = _editing;
    });
    try {
      await widget.onStructureMenuRequested?.call(row, anchor);
    } finally {
      if (mounted) {
        setState(() {
          _highlightRow = null;
          _highlightCell = null;
        });
      }
    }
  }

  bool _awaitingCommitEcho = false;
  (int, int)? _operationCell;

  void _editingChanged() {
    if (_suppressEditingChanged) return;
    _recordCellHistoryIfNeeded();
    // 纯格内打字改字不递增结构 revision，避免破坏结构操作面板对 revision 的有效性校验。
    _publishContext();
  }

  void _publishContext({bool clear = false}) {
    if (widget.onEditingContextChanged == null) return;
    final cell = _editing ?? _operationCell;
    final revision = _revision;
    if (clear || cell == null) {
      void deliverClear() {
        if (mounted && !_deactivated && !_structureBusy && _editing == null) {
          widget.onEditingContextChanged?.call(null);
        }
      }

      final phase = SchedulerBinding.instance.schedulerPhase;
      if (phase != SchedulerPhase.persistentCallbacks &&
          phase != SchedulerPhase.midFrameMicrotasks) {
        deliverClear();
        return;
      }
      WidgetsBinding.instance.addPostFrameCallback((_) => deliverClear());
      return;
    }
    final (r, c) = cell;
    if (r >= _rows || c >= _cols) return;
    String value(int row, int col) =>
        _editing == (row, col) ? _cellController.text : _cells[row][col];
    final context = EditorTableContext(
      tableId: widget.tableId ?? widget.node.id,
      cell: cell,
      revision: revision,
      rows: _rows,
      columns: _cols,
      rowHasContent: List.generate(
        _cols,
        (i) => value(r, i),
      ).any((v) => v.trim().isNotEmpty),
      columnHasContent: List.generate(
        _rows,
        (i) => value(i, c),
      ).any((v) => v.trim().isNotEmpty),
      busy: _structureBusy,
      columnAlignment: c < _alignments.length ? _alignments[c] : null,
      execute: (action) => _executeAction(action, cell, revision),
    );
    void deliverContext() {
      if (mounted &&
          !_deactivated &&
          revision == _revision &&
          (_editing ?? _operationCell) == cell) {
        widget.onEditingContextChanged?.call(context);
      }
    }

    final phase = SchedulerBinding.instance.schedulerPhase;
    if (phase != SchedulerPhase.persistentCallbacks &&
        phase != SchedulerPhase.midFrameMicrotasks) {
      deliverContext();
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) => deliverContext());
  }

  Future<EditorTableActionResult> _executeAction(
    EditorTableAction action,
    (int, int) cell,
    int revision,
  ) async {
    if (!mounted || revision != _revision || _editing != cell) {
      return EditorTableActionResult.stale;
    }
    if (_structureBusy ||
        widget.onNodeChanged == null ||
        widget.commitEditing == null) {
      return EditorTableActionResult.unavailable;
    }
    final (r, c) = cell;
    if ((action == EditorTableAction.deleteRow && _rows <= 1) ||
        (action == EditorTableAction.deleteColumn && _cols <= 1)) {
      return EditorTableActionResult.unavailable;
    }
    setState(() => _structureBusy = true);
    _operationCell = cell;
    _publishContext();
    final text = _cellController.text;
    _PendingTableCommit? pendingEntry;
    try {
      if (_cells[r][c] != text) {
        final cells = [for (final row in _cells) List<String>.of(row)];
        cells[r][c] = text;
        final markdown = tableGridToMarkdown(
          cells,
          hasHeader: _hasHeader,
          alignments: _alignments,
        );
        pendingEntry = _registerPendingCommit(
          viaCommitEditing: true,
          expectedRows: _rows,
          expectedCols: _cols,
          changedCells: {(r, c)},
        );
        final accepted = await widget.commitEditing!(markdown);
        if (!mounted) return EditorTableActionResult.stale;
        if (!accepted) {
          pendingEntry.echoConsumed = true;
          _pendingCommits.remove(pendingEntry);
          _pendingStructure = null;
          return EditorTableActionResult.failed;
        }
        pendingEntry.confirmed = true;
        _awaitingCommitEcho = true;
        await WidgetsBinding.instance.endOfFrame;
        _awaitingCommitEcho = false;
        if (!pendingEntry.echoConsumed) {
          pendingEntry.echoConsumed = true;
          _pendingCommits.remove(pendingEntry);
        }
        pendingEntry = null;
        if (!mounted || _editing != cell || _cellController.text != text) {
          return EditorTableActionResult.stale;
        }
        _syncFromNode();
      }
      _editing = null;
      _resetCellHistory(TextEditingValue.empty);
      final target = switch (action) {
        EditorTableAction.rowBefore => (r, c),
        EditorTableAction.rowAfter => (r + 1, c),
        EditorTableAction.columnBefore => (r, c),
        EditorTableAction.columnAfter => (r, c + 1),
        EditorTableAction.deleteRow => (r.clamp(0, _rows - 2), c),
        EditorTableAction.deleteColumn => (r, c.clamp(0, _cols - 2)),
        EditorTableAction.alignLeft ||
        EditorTableAction.alignCenter ||
        EditorTableAction.alignRight => (r, c),
      };
      switch (action) {
        case EditorTableAction.rowBefore:
          _insertRow(r);
        case EditorTableAction.rowAfter:
          _insertRow(r + 1);
        case EditorTableAction.columnBefore:
          _insertCol(c);
        case EditorTableAction.columnAfter:
          _insertCol(c + 1);
        case EditorTableAction.deleteRow:
          _removeRow(r);
        case EditorTableAction.deleteColumn:
          _removeCol(c);
        case EditorTableAction.alignLeft:
          _setColumnAlignment(c, TextAlign.left);
        case EditorTableAction.alignCenter:
          _setColumnAlignment(c, TextAlign.center);
        case EditorTableAction.alignRight:
          _setColumnAlignment(c, TextAlign.right);
      }
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted) return EditorTableActionResult.stale;
      _startEdit(target.$1, target.$2);
      return EditorTableActionResult.success;
    } catch (_) {
      if (pendingEntry != null) {
        pendingEntry.echoConsumed = true;
        _pendingCommits.remove(pendingEntry);
      }
      _pendingStructure = null;
      return EditorTableActionResult.failed;
    } finally {
      _awaitingCommitEcho = false;
      _structureBusy = false;
      _operationCell = null;
      if (mounted) {
        setState(() {});
        _publishContext();
      }
    }
  }

  // -----------------------------------------------------------------
  // 行列结构操作
  // -----------------------------------------------------------------

  bool _hasTableHeader(TableNode node, List<List<TableCellData>> rows) =>
      node.hasHeader ||
      (rows.isNotEmpty &&
          rows.first.isNotEmpty &&
          rows.first.every((c) => c.isHeader));

  int _effectiveColumnCount(List<List<TableCellData>> rows) {
    final fromRows = rows.fold<int>(
      0,
      (n, r) => r.length > n ? r.length : n,
    );
    if (fromRows > 0) return fromRows;
    if (widget.node.columnCount > 0) return widget.node.columnCount;
    return _cols > 0 ? _cols : 1;
  }

  TextAlign? _alignmentForCol(List<List<TableCellData>> rows, int col) {
    for (final row in rows) {
      if (col < row.length && row[col].alignment != null) {
        return row[col].alignment;
      }
    }
    return col < _alignments.length ? _alignments[col] : null;
  }

  TableCellData _copyCellWith(
    TableCellData cell, {
    bool? isHeader,
    TextAlign? alignment,
    bool updateAlignment = false,
  }) => TableCellData(
    sourceId: cell.sourceId,
    isHeader: isHeader ?? cell.isHeader,
    alignment: updateAlignment ? alignment : cell.alignment,
    children: cell.children,
  );

  void _changeStructure(
    void Function(List<List<TableCellData>>, List<String?>) change,
  ) {
    final node = widget.node;
    final rows = [for (final row in node.rows) List<TableCellData>.of(row)];
    final ids = List<String?>.generate(
      rows.length,
      (r) => r < node.rowSourceIds.length ? node.rowSourceIds[r] : null,
    );
    change(rows, ids);
    final nextNode = TableNode(
      id: node.id,
      rows: rows,
      rowSourceIds: ids,
      columnCount: rows.fold<int>(0, (n, r) => r.length > n ? r.length : n),
      hasHeader:
          rows.isNotEmpty &&
          rows.first.isNotEmpty &&
          rows.first.every((c) => c.isHeader),
      textAlign: node.textAlign,
    );
    try {
      _revision++;
      widget.onNodeChanged!(nextNode);
    } catch (_) {
      for (final c in _pendingCommits) {
        c.echoConsumed = true;
      }
      _pendingCommits.clear();
      _pendingStructure = null;
      _syncFromNode();
      _safeSetState(() {});
      rethrow;
    }
  }

  TableCellData _emptyCell({bool header = false, TextAlign? alignment}) =>
      TableCellData(
        isHeader: header,
        alignment: alignment,
        children: [
          ParagraphNode(id: '${widget.node.id}-new', inlines: const []),
        ],
      );

  void _insertRow(int at) {
    _commitCell();
    // 等待行内 Markdown 回写完成，不能让旧尺寸异步回声覆盖结构操作。
    if (widget.onNodeChanged != null && _hasPendingCommits) {
      _pendingStructure = () => _insertRow(at);
      return;
    }
    if (widget.onNodeChanged != null) {
      _changeStructure((rows, ids) {
        final hadHeader = _hasTableHeader(widget.node, rows);
        final colCount = _effectiveColumnCount(rows);
        if (rows.isEmpty) {
          rows.add(
            List.generate(
              colCount,
              (c) => _emptyCell(
                header: hadHeader,
                alignment: _alignmentForCol(rows, c),
              ),
            ),
          );
          ids.add(null);
          return;
        }
        final i = at.clamp(0, rows.length);
        final colAlignments = [
          for (var c = 0; c < colCount; c++) _alignmentForCol(rows, c),
        ];
        if (hadHeader && i == 0) {
          // 有表头表格在表头上方插行：新首行接任表头，原表头降级为普通数据行，
          // 完整保留原行/单元格 sourceId 与列对齐。
          rows[0] = [
            for (final cell in rows[0]) _copyCellWith(cell, isHeader: false),
          ];
          rows.insert(
            0,
            List.generate(
              colCount,
              (c) => _emptyCell(header: true, alignment: colAlignments[c]),
            ),
          );
        } else {
          rows.insert(
            i,
            List.generate(
              colCount,
              (c) => _emptyCell(header: false, alignment: colAlignments[c]),
            ),
          );
        }
        ids.insert(i, null);
      });
      return;
    }
    _cells.insert(at.clamp(0, _rows), List.filled(_cols > 0 ? _cols : 1, ''));
    _revision++;
    _emit();
    _safeSetState(() {});
  }

  void _insertCol(int at) {
    _commitCell();
    // 等待行内 Markdown 回写完成，不能让旧尺寸异步回声覆盖结构操作。
    if (widget.onNodeChanged != null && _hasPendingCommits) {
      _pendingStructure = () => _insertCol(at);
      return;
    }
    if (widget.onNodeChanged != null) {
      _changeStructure((rows, ids) {
        if (rows.isEmpty) {
          final hadHeader = widget.node.hasHeader;
          rows.add([
            _emptyCell(header: hadHeader),
            _emptyCell(header: hadHeader),
          ]);
          ids.add(null);
          return;
        }
        for (final row in rows) {
          row.insert(
            at.clamp(0, row.length),
            _emptyCell(header: row.isNotEmpty && row.every((c) => c.isHeader)),
          );
        }
      });
      return;
    }
    final i = at.clamp(0, _cols);
    _alignments.insert(i, null);
    for (final row in _cells) {
      row.insert(i, '');
    }
    _revision++;
    _emit();
    _safeSetState(() {});
  }

  void _removeRow(int r) {
    if (_rows <= 1 || r < 0 || r >= _rows) return;
    _commitCell();
    // 等待行内 Markdown 回写完成，不能让旧尺寸异步回声覆盖结构操作。
    if (widget.onNodeChanged != null && _hasPendingCommits) {
      _pendingStructure = () => _removeRow(r);
      return;
    }
    if (widget.onNodeChanged != null) {
      _changeStructure((rows, ids) {
        if (rows.length <= 1 || r < 0 || r >= rows.length) return;
        final hadHeader = _hasTableHeader(widget.node, rows);
        rows.removeAt(r);
        ids.removeAt(r);
        // 有表头表格删去表头行后，下一行自动晋升为新表头（保留 sourceId/对齐），
        // 避免 hasHeader 退化为 false 导致二次编辑凭空补空头行撞拒编。
        if (hadHeader && r == 0 && rows.isNotEmpty) {
          rows[0] = [
            for (final cell in rows[0]) _copyCellWith(cell, isHeader: true),
          ];
        }
      });
      return;
    }
    _cells.removeAt(r);
    _revision++;
    _emit();
    _safeSetState(() {});
  }

  void _removeCol(int c) {
    if (_cols <= 1 || c < 0 || c >= _cols) return;
    _commitCell();
    // 等待行内 Markdown 回写完成，不能让旧尺寸异步回声覆盖结构操作。
    if (widget.onNodeChanged != null && _hasPendingCommits) {
      _pendingStructure = () => _removeCol(c);
      return;
    }
    if (widget.onNodeChanged != null) {
      _changeStructure((rows, ids) {
        if (rows.isEmpty) return;
        for (final row in rows) {
          if (row.length > 1 && c >= 0 && c < row.length) {
            row.removeAt(c);
          }
        }
      });
      return;
    }
    if (c < _alignments.length) _alignments.removeAt(c);
    for (final row in _cells) {
      if (c < row.length) row.removeAt(c);
    }
    _revision++;
    _emit();
    _safeSetState(() {});
  }

  // -----------------------------------------------------------------
  // 边缘 `+` 控制条拖拽批量增删行列
  // -----------------------------------------------------------------

  void _clearDragResizeState() {
    _dragResizeAxis = null;
    _dragResizeDelta = 0;
    _dragResizeDistance = 0.0;
    _dragResizeRemovable = 0;
  }

  String _liveCellText(int r, int c) =>
      _editing == (r, c) ? _cellController.text : _cells[r][c];

  bool _isCellDataEmpty(TableCellData cell) =>
      tableCellToMarkdown(cell).trim().isEmpty;

  /// 计算当前表格末尾连续全空列数量（至少保留 1 列，任意格非空即停止）。
  int _maxRemovableTrailingCols() {
    if (_rows <= 0 || _cols <= 1) return 0;
    var count = 0;
    for (var c = _cols - 1; c > 0; c--) {
      var allEmpty = true;
      for (var r = 0; r < _rows; r++) {
        if (_liveCellText(r, c).trim().isNotEmpty) {
          allEmpty = false;
          break;
        }
      }
      if (!allEmpty) break;
      count++;
    }
    return count;
  }

  /// 计算当前表格末尾连续全空数据行数量（表头与首行绝不可删，任意格非空即停止）。
  int _maxRemovableTrailingRows() {
    if (_rows <= 1) return 0;
    var count = 0;
    for (var r = _rows - 1; r > 0; r--) {
      var allEmpty = true;
      for (var c = 0; c < _cols; c++) {
        if (_liveCellText(r, c).trim().isNotEmpty) {
          allEmpty = false;
          break;
        }
      }
      if (!allEmpty) break;
      count++;
    }
    return count;
  }

  int _removableTrailingColsFromRows(List<List<TableCellData>> rows) {
    if (rows.isEmpty) return 0;
    final colCount = _effectiveColumnCount(rows);
    if (colCount <= 1) return 0;
    var count = 0;
    for (var c = colCount - 1; c > 0; c--) {
      final allEmpty = rows.every(
        (row) => c >= row.length || _isCellDataEmpty(row[c]),
      );
      if (!allEmpty) break;
      count++;
    }
    return count;
  }

  int _removableTrailingRowsFromRows(List<List<TableCellData>> rows) {
    if (rows.length <= 1) return 0;
    var count = 0;
    for (var r = rows.length - 1; r > 0; r--) {
      final row = rows[r];
      final isHeaderRow = row.isNotEmpty && row.every((c) => c.isHeader);
      if (isHeaderRow) break;
      if (!row.every(_isCellDataEmpty)) break;
      count++;
    }
    return count;
  }

  double _measureRowStep() {
    final box = _rowsAreaKey.currentContext?.findRenderObject();
    if (box is RenderBox && box.attached && box.hasSize && _rows > 0) {
      final avg = box.size.height / _rows;
      if (avg.isFinite && avg >= 24.0) return avg;
    }
    return _kDefaultRowStep;
  }

  void _startEdgeDrag(Axis axis, DragStartDetails details) {
    if (_structureBusy) return;
    setState(() {
      _dragResizeAxis = axis;
      _dragResizeDelta = 0;
      _dragResizeDistance = 0.0;
      _dragResizeStep =
          axis == Axis.horizontal ? _kCellWidth : _measureRowStep();
      _dragResizeRemovable = axis == Axis.horizontal
          ? _maxRemovableTrailingCols()
          : _maxRemovableTrailingRows();
    });
  }

  void _updateEdgeDrag(Axis axis, DragUpdateDetails details) {
    if (_dragResizeAxis != axis) return;
    final rawDelta = details.primaryDelta ??
        (axis == Axis.horizontal ? details.delta.dx : details.delta.dy);
    final isRtl = axis == Axis.horizontal &&
        Directionality.of(context) == TextDirection.rtl;
    _dragResizeDistance += isRtl ? -rawDelta : rawDelta;

    final rawSteps =
        (_dragResizeDistance.abs() / math.max(_dragResizeStep, 1.0)).round();
    final int nextDelta;
    if (_dragResizeDistance > 0) {
      final maxAdd =
          axis == Axis.horizontal ? _kMaxDragAddCols : _kMaxDragAddRows;
      nextDelta = math.min(rawSteps, maxAdd);
    } else if (_dragResizeDistance < 0) {
      nextDelta = -math.min(rawSteps, _dragResizeRemovable);
    } else {
      nextDelta = 0;
    }
    if (nextDelta != _dragResizeDelta) {
      setState(() => _dragResizeDelta = nextDelta);
    }
  }

  void _endEdgeDrag(Axis axis, DragEndDetails details) {
    if (_dragResizeAxis != axis) return;
    final delta = _dragResizeDelta;
    setState(_clearDragResizeState);
    if (delta == 0) return;
    if (axis == Axis.horizontal) {
      _applyBatchColumnResize(delta);
    } else {
      _applyBatchRowResize(delta);
    }
  }

  void _cancelEdgeDrag(Axis axis) {
    if (_dragResizeAxis != axis) return;
    setState(_clearDragResizeState);
  }

  /// 一次性原子批量增删列（仅产生单步主撤销记录）。
  void _applyBatchColumnResize(int delta) {
    if (delta == 0) return;
    if (delta > 0) {
      final count = delta.clamp(1, _kMaxDragAddCols);
      _commitCell();
      if (widget.onNodeChanged != null && _hasPendingCommits) {
        _pendingStructure = () => _applyBatchColumnResize(count);
        return;
      }
      if (widget.onNodeChanged != null) {
        _changeStructure((rows, ids) {
          if (rows.isEmpty) {
            final hadHeader = widget.node.hasHeader;
            rows.add(
              List.generate(count + 1, (_) => _emptyCell(header: hadHeader)),
            );
            ids.add(null);
            return;
          }
          for (final row in rows) {
            final isHeaderRow = row.isNotEmpty && row.every((c) => c.isHeader);
            for (var i = 0; i < count; i++) {
              row.add(_emptyCell(header: isHeaderRow));
            }
          }
        });
        return;
      }
      for (var i = 0; i < count; i++) {
        _alignments.add(null);
      }
      for (final row in _cells) {
        for (var i = 0; i < count; i++) {
          row.add('');
        }
      }
      _revision++;
      _emit();
      _safeSetState(() {});
      return;
    }

    final removable = _maxRemovableTrailingCols();
    final count = (-delta).clamp(0, removable);
    if (count <= 0) return;
    _commitCell();
    if (widget.onNodeChanged != null && _hasPendingCommits) {
      _pendingStructure = () => _applyBatchColumnResize(-count);
      return;
    }
    if (widget.onNodeChanged != null) {
      _changeStructure((rows, ids) {
        final safeCount = count.clamp(0, _removableTrailingColsFromRows(rows));
        if (safeCount <= 0) return;
        for (final row in rows) {
          if (row.length > 1) {
            final removeLen = math.min(safeCount, row.length - 1);
            row.removeRange(row.length - removeLen, row.length);
          }
        }
      });
      return;
    }
    final safeCount = count.clamp(0, _maxRemovableTrailingCols());
    if (safeCount <= 0) return;
    if (_alignments.length > 1) {
      final removeAlign = math.min(safeCount, _alignments.length - 1);
      _alignments.removeRange(
        _alignments.length - removeAlign,
        _alignments.length,
      );
    }
    for (final row in _cells) {
      if (row.length > 1) {
        final removeLen = math.min(safeCount, row.length - 1);
        row.removeRange(row.length - removeLen, row.length);
      }
    }
    _revision++;
    _emit();
    _safeSetState(() {});
  }

  /// 一次性原子批量增删行（仅产生单步主撤销记录）。
  void _applyBatchRowResize(int delta) {
    if (delta == 0) return;
    if (delta > 0) {
      final count = delta.clamp(1, _kMaxDragAddRows);
      _commitCell();
      if (widget.onNodeChanged != null && _hasPendingCommits) {
        _pendingStructure = () => _applyBatchRowResize(count);
        return;
      }
      if (widget.onNodeChanged != null) {
        _changeStructure((rows, ids) {
          final hadHeader = _hasTableHeader(widget.node, rows);
          final colCount = _effectiveColumnCount(rows);
          final colAlignments = [
            for (var c = 0; c < colCount; c++) _alignmentForCol(rows, c),
          ];
          for (var i = 0; i < count; i++) {
            final makeHeader = rows.isEmpty && hadHeader;
            rows.add(
              List.generate(
                colCount,
                (c) => _emptyCell(
                  header: makeHeader,
                  alignment: colAlignments[c],
                ),
              ),
            );
            ids.add(null);
          }
        });
        return;
      }
      final colCount = _cols > 0 ? _cols : 1;
      for (var i = 0; i < count; i++) {
        _cells.add(List.filled(colCount, ''));
      }
      _revision++;
      _emit();
      _safeSetState(() {});
      return;
    }

    final removable = _maxRemovableTrailingRows();
    final count = (-delta).clamp(0, removable);
    if (count <= 0) return;
    _commitCell();
    if (widget.onNodeChanged != null && _hasPendingCommits) {
      _pendingStructure = () => _applyBatchRowResize(-count);
      return;
    }
    if (widget.onNodeChanged != null) {
      _changeStructure((rows, ids) {
        final safeCount = count.clamp(0, _removableTrailingRowsFromRows(rows));
        if (safeCount <= 0) return;
        rows.removeRange(rows.length - safeCount, rows.length);
        if (ids.length >= safeCount) {
          ids.removeRange(ids.length - safeCount, ids.length);
        }
      });
      return;
    }
    final safeCount = count.clamp(0, _maxRemovableTrailingRows());
    if (safeCount <= 0) return;
    _cells.removeRange(_cells.length - safeCount, _cells.length);
    _revision++;
    _emit();
    _safeSetState(() {});
  }

  void _setColumnAlignment(int c, TextAlign target) {
    if (c < 0 || c >= _cols) return;
    _commitCell();
    if (widget.onNodeChanged != null && _hasPendingCommits) {
      _pendingStructure = () => _setColumnAlignment(c, target);
      return;
    }
    if (widget.onNodeChanged != null) {
      _changeStructure((rows, ids) {
        if (rows.isEmpty) return;
        final current = _alignmentForCol(rows, c);
        final nextAlign = current == target ? null : target;
        for (var r = 0; r < rows.length; r++) {
          if (c < rows[r].length) {
            rows[r][c] = _copyCellWith(
              rows[r][c],
              alignment: nextAlign,
              updateAlignment: true,
            );
          }
        }
      });
      return;
    }
    while (_alignments.length <= c) {
      _alignments.add(null);
    }
    _alignments[c] = _alignments[c] == target ? null : target;
    _revision++;
    _emit();
    _safeSetState(() {});
  }

  /// 行柄菜单。
  Future<void> _showRowMenu(int r, Offset globalPos) async {
    if (r < 0 || r >= _rows) return;
    final action = await _showHandleMenu(globalPos, [
      (Icons.arrow_upward_rounded, '上方插入行', 'above', false),
      (Icons.arrow_downward_rounded, '下方插入行', 'below', false),
      if (_rows > 1) (Icons.delete_outline_rounded, '删除此行', 'delete', false),
    ]);
    if (!mounted || action == null || r < 0 || r >= _rows) return;
    switch (action) {
      case 'above':
        _insertRow(r);
      case 'below':
        _insertRow(r + 1);
      case 'delete':
        if (_rows > 1) _removeRow(r);
    }
  }

  /// 列柄菜单（含左对齐 / 居中 / 右对齐切换，对齐 Discourse）。
  Future<void> _showColMenu(int c, Offset globalPos) async {
    if (c < 0 || c >= _cols) return;
    final currentAlign = c < _alignments.length ? _alignments[c] : null;
    final action = await _showHandleMenu(globalPos, [
      (Icons.arrow_back_rounded, '左侧插入列', 'left', false),
      (Icons.arrow_forward_rounded, '右侧插入列', 'right', false),
      if (_cols > 1) (Icons.delete_outline_rounded, '删除此列', 'delete', false),
      null,
      (
        Icons.format_align_left_rounded,
        '左对齐',
        'align_left',
        currentAlign == TextAlign.left,
      ),
      (
        Icons.format_align_center_rounded,
        '居中',
        'align_center',
        currentAlign == TextAlign.center,
      ),
      (
        Icons.format_align_right_rounded,
        '右对齐',
        'align_right',
        currentAlign == TextAlign.right,
      ),
    ]);
    if (!mounted || action == null || c < 0 || c >= _cols) return;
    switch (action) {
      case 'left':
        _insertCol(c);
      case 'right':
        _insertCol(c + 1);
      case 'delete':
        if (_cols > 1) _removeCol(c);
      case 'align_left':
        _setColumnAlignment(c, TextAlign.left);
      case 'align_center':
        _setColumnAlignment(c, TextAlign.center);
      case 'align_right':
        _setColumnAlignment(c, TextAlign.right);
    }
  }

  Future<String?> _showHandleMenu(
    Offset globalPos,
    List<(IconData, String, String, bool)?> items,
  ) {
    final overlayBox =
        Overlay.of(context).context.findRenderObject() as RenderBox?;
    if (overlayBox == null || !overlayBox.hasSize) {
      return Future.value(null);
    }
    final localPos = overlayBox.globalToLocal(globalPos);
    final position = RelativeRect.fromRect(
      Rect.fromLTWH(localPos.dx, localPos.dy, 1, 1),
      Offset.zero & overlayBox.size,
    );
    final scheme = Theme.of(context).colorScheme;
    return showMenu<String>(
      context: context,
      position: position,
      // 编辑器浮层统一规格:圆角 12 + 细边框 + 浮层底(composer 的
      // 斜杠/插入菜单同款)
      shape: RoundedSuperellipseBorder(
        borderRadius: context.renderShapes.borderRadius(12),
        side: BorderSide(color: scheme.outlineVariant.withValues(alpha: 0.5)),
      ),
      color: scheme.surfaceContainerLow,
      items: [
        for (final entry in items)
          if (entry == null)
            const PopupMenuDivider(height: 8)
          else
            PopupMenuItem<String>(
              value: entry.$3,
              height: 38,
              child: Row(
                children: [
                  Icon(
                    entry.$1,
                    size: 15,
                    color: entry.$4 ? scheme.primary : scheme.onSurfaceVariant,
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      entry.$2,
                      style: TextStyle(
                        fontSize: 13,
                        color: entry.$4 ? scheme.primary : null,
                        fontWeight: entry.$4 ? FontWeight.w600 : null,
                      ),
                    ),
                  ),
                  if (entry.$4)
                    Icon(Icons.check_rounded, size: 15, color: scheme.primary),
                ],
              ),
            ),
      ],
    );
  }

  // -----------------------------------------------------------------
  // build
  // -----------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final textStyle = Theme.of(context).textTheme.bodyMedium;
    final borderColor = scheme.outlineVariant.withValues(alpha: 0.6);
    // cells 区总宽(固定 cell 宽 + 列分隔线),外框覆盖层同宽
    final tableWidth = _cols * _kCellWidth + (_cols - 1);

    final deletingCols =
        _dragResizeAxis == Axis.horizontal && _dragResizeDelta < 0
            ? -_dragResizeDelta
            : 0;
    final addingCols =
        _dragResizeAxis == Axis.horizontal && _dragResizeDelta > 0
            ? _dragResizeDelta
            : 0;
    final addingRows =
        _dragResizeAxis == Axis.vertical && _dragResizeDelta > 0
            ? _dragResizeDelta
            : 0;
    final deleteColsWidth = deletingCols > 0
        ? deletingCols * _kCellWidth + (deletingCols - 1)
        : 0.0;

    // 行区:每行 = 行柄 + cells(cells 只画分隔线;外框与圆角由
    // 覆盖层统一画 —— 逐行画外框会丢圆角)。
    final rowsArea = Stack(
      key: _rowsAreaKey,
      children: [
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            for (var r = 0; r < _rows; r++)
              _buildRow(r, scheme, textStyle, borderColor),
          ],
        ),
        // 圆角外框覆盖层(只描边不拦事件;选中态 primary 加粗)
        Positioned(
          left: _handleInset,
          top: 0,
          bottom: 0,
          width: tableWidth,
          child: IgnorePointer(
            child: DecoratedBox(
              decoration: ShapeDecoration(shape: RoundedSuperellipseBorder(borderRadius: context.renderShapes.borderRadius(8), side: BorderSide(
                  color: widget.selected ? scheme.primary : borderColor,
                  width: widget.selected ? 2 : 1,
                ),),),
            ),
          ),
        ),
        // 反向回拉删除末尾空列时的半透明红色 Ghost 覆盖预览
        if (deletingCols > 0)
          Positioned(
            left: _handleInset + tableWidth - deleteColsWidth,
            top: 0,
            bottom: 0,
            width: deleteColsWidth,
            child: IgnorePointer(
              child: DecoratedBox(
                key: const ValueKey('table-ghost-preview'),
                decoration: ShapeDecoration(
                  color: scheme.error.withValues(alpha: 0.14),
                  shape: RoundedSuperellipseBorder(
                    borderRadius: context.renderShapes.borderRadius(8),
                    side: BorderSide(
                      color: scheme.error.withValues(alpha: 0.65),
                      width: 1.5,
                    ),
                  ),
                ),
              ),
            ),
          ),
      ],
    );

    // 主体 = 列柄条(顶) + [行区 + 增列 Ghost + 右加列条] + 增行 Ghost + 下加行条。
    // 全部在 MetaData 自管区内;块级选择柄单独在区外。
    // 外层横向滚动仅在右侧仍有可滚出内容时叠加柔和渐隐提示（桌面未溢出零遮罩）。
    final body = MetaData(
      metaData: kEditorSelfManagedRegion,
      behavior: HitTestBehavior.opaque,
      child: NotificationListener<ScrollMetricsNotification>(
        onNotification: (notification) {
          if (notification.metrics.axis == Axis.horizontal) {
            _updateHorizontalScrollFade(notification.metrics);
          }
          return false;
        },
        child: Stack(
          children: [
            SingleChildScrollView(
              controller: _horizontalScrollController,
              scrollDirection: Axis.horizontal,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  // 顶部列柄条(hover 表格淡显全部,hover 该列高亮)
                  if (!_mobileManaged)
                    Padding(
                      key: const ValueKey('table-col-handles'),
                      padding: EdgeInsets.only(left: _handleInset),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          for (var c = 0; c < _cols; c++)
                            _ColHandle(
                              opacity: !_handlesActive
                                  ? 0
                                  : (_hoverCol == c ? 1.0 : 0.72),
                              width: _kCellWidth + (c > 0 ? 1 : 0),
                              onTapDown: (pos) => _showColMenu(c, pos),
                              onHover: (h) =>
                                  setState(() => _hoverCol = h ? c : null),
                            ),
                        ],
                      ),
                    ),
                  // IntrinsicHeight:stretch 的右缘加列条随表格高(Column 的
                  // 无界高约束下 stretch 会要求无限高 → 布局崩)
                  IntrinsicHeight(
                    key: const ValueKey('table-main-band'),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        rowsArea,
                        // 正向拖增列时的半透明 Ghost 预览列
                        if (!_mobileManaged && addingCols > 0)
                          _buildAddColumnGhost(addingCols, scheme),
                        // 右缘加列条（单击 +1 列，按住横向拖拽批量增删列；固定 Key 防止插入 Ghost 时中断拖拽手势）
                        if (!_mobileManaged)
                          _EdgeAddBar(
                            key: const ValueKey('table-edge-add-col'),
                            axis: Axis.vertical,
                            visible: _handlesActive,
                            tooltip: '添加列',
                            onTap: () => _insertCol(_cols),
                            dragging: _dragResizeAxis == Axis.horizontal,
                            dragDelta: _dragResizeAxis == Axis.horizontal
                                ? _dragResizeDelta
                                : 0,
                            onDragStart: (d) =>
                                _startEdgeDrag(Axis.horizontal, d),
                            onDragUpdate: (d) =>
                                _updateEdgeDrag(Axis.horizontal, d),
                            onDragEnd: (d) => _endEdgeDrag(Axis.horizontal, d),
                            onDragCancel: () =>
                                _cancelEdgeDrag(Axis.horizontal),
                          ),
                      ],
                    ),
                  ),
                  // 正向拖增行时的半透明 Ghost 预览行
                  if (!_mobileManaged && addingRows > 0)
                    Padding(
                      key: const ValueKey('table-ghost-row-slot'),
                      padding: EdgeInsets.only(left: _handleInset, top: 2),
                      child: _buildAddRowGhost(addingRows, tableWidth, scheme),
                    ),
                  // 下缘加行条（单击 +1 行，按住纵向拖拽批量增删行；固定 Key 防止插入 Ghost 时中断拖拽手势）
                  if (!_mobileManaged)
                    Padding(
                      key: const ValueKey('table-edge-add-row'),
                      padding: EdgeInsets.only(left: _handleInset),
                      child: _EdgeAddBar(
                        axis: Axis.horizontal,
                        visible: _handlesActive,
                        tooltip: '添加行',
                        length: tableWidth,
                        onTap: () => _insertRow(_rows),
                        dragging: _dragResizeAxis == Axis.vertical,
                        dragDelta: _dragResizeAxis == Axis.vertical
                            ? _dragResizeDelta
                            : 0,
                        onDragStart: (d) => _startEdgeDrag(Axis.vertical, d),
                        onDragUpdate: (d) => _updateEdgeDrag(Axis.vertical, d),
                        onDragEnd: (d) => _endEdgeDrag(Axis.vertical, d),
                        onDragCancel: () => _cancelEdgeDrag(Axis.vertical),
                      ),
                    ),
                ],
              ),
            ),
            if (_showRightScrollFade)
              Positioned(
                top: 0,
                right: 0,
                bottom: 0,
                width: 24,
                child: IgnorePointer(
                  child: DecoratedBox(
                    key: const ValueKey('table-horizontal-right-fade'),
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.centerLeft,
                        end: Alignment.centerRight,
                        colors: [
                          scheme.surface.withValues(alpha: 0),
                          scheme.surface.withValues(alpha: 0.92),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );

    return MouseRegion(
      onEnter: (_) => setState(() => _hoverGrid = true),
      onExit: (_) => setState(() {
        _hoverGrid = false;
        _hoverRow = null;
        _hoverCol = null;
      }),
      child: widget.onContextMenu != null
          ? Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (_mobileManaged && widget.structureControlsBuilder != null)
                  MetaData(
                    metaData: kEditorSelfManagedRegion,
                    child: TextFieldTapRegion(
                      child: widget.structureControlsBuilder!(
                        context,
                        _editing,
                        _openStructureMenu,
                      ),
                    ),
                  )
                else
                  MetaData(
                    metaData: kEditorSelfManagedRegion,
                    child: Padding(
                      padding: EdgeInsets.only(left: _handleInset, bottom: 4),
                      child: Align(
                        alignment: Alignment.centerLeft,
                        child: Material(
                          type: MaterialType.transparency,
                          child: InkWell(
                            key: const ValueKey('table-actions-capsule'),
                            onTap: () {
                              widget.onSelectRequest?.call();
                              widget.onContextMenu!();
                            },
                            customBorder: RoundedSuperellipseBorder(
                              borderRadius: context.renderShapes.borderRadius(
                                6,
                              ),
                            ),
                            child: DecoratedBox(
                              decoration: ShapeDecoration(
                                color: scheme.surfaceContainerHighest
                                    .withValues(alpha: 0.55),
                                shape: RoundedSuperellipseBorder(
                                  borderRadius: context.renderShapes
                                      .borderRadius(6),
                                  side: BorderSide(
                                    color: scheme.outlineVariant.withValues(
                                      alpha: 0.45,
                                    ),
                                  ),
                                ),
                              ),
                              child: Padding(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 8,
                                  vertical: 4,
                                ),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Icon(
                                      Icons.more_horiz_rounded,
                                      size: 15,
                                      color: scheme.onSurfaceVariant,
                                    ),
                                    const SizedBox(width: 4),
                                    Text(
                                      '表格操作',
                                      style: TextStyle(
                                        fontSize: 11.5,
                                        fontWeight: FontWeight.w500,
                                        color: scheme.onSurfaceVariant,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                body,
              ],
            )
          : Stack(
              clipBehavior: Clip.none,
              children: [
                Padding(padding: const EdgeInsets.only(top: 4), child: body),
                // 左上角块级选择柄(hover 或已选中显示;在 MetaData 外 ——
                // 点击走编辑器整选,选中后退格删整表)
                if (widget.onSelectRequest != null &&
                    (_handlesActive || widget.selected))
                  Positioned(
                    left: -2,
                    top: -6,
                    child: Material(
                      type: MaterialType.transparency,
                      child: Tooltip(
                        message: '选中表格(选中后退格删除)',
                        child: InkWell(
                          onTap: widget.onSelectRequest,
                          customBorder: RoundedSuperellipseBorder(borderRadius: context.renderShapes.borderRadius(4)),
                          child: Container(
                            padding: const EdgeInsets.all(3),
                            decoration: ShapeDecoration(color: widget.selected
                                  ? scheme.primary
                                  : scheme.surfaceContainerHighest,shape: RoundedSuperellipseBorder(borderRadius: context.renderShapes.borderRadius(4), side: BorderSide(
                                color: widget.selected
                                    ? scheme.primary
                                    : scheme.outlineVariant,
                              ),),),
                            child: Icon(
                              Icons.drag_indicator,
                              size: 12,
                              color: widget.selected
                                  ? scheme.onPrimary
                                  : scheme.onSurfaceVariant,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
    );
  }

  Widget _buildAddColumnGhost(int count, ColorScheme scheme) {
    return IgnorePointer(
      key: const ValueKey('table-ghost-col-slot'),
      child: Container(
        key: const ValueKey('table-ghost-preview'),
        margin: const EdgeInsets.only(left: 2),
        decoration: ShapeDecoration(
          color: scheme.primary.withValues(alpha: 0.08),
          shape: RoundedSuperellipseBorder(
            borderRadius: context.renderShapes.borderRadius(8),
            side: BorderSide(
              color: scheme.primary.withValues(alpha: 0.45),
              width: 1,
            ),
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (var c = 0; c < count; c++)
              Container(
                width: _kCellWidth,
                decoration: c > 0
                    ? BoxDecoration(
                        border: Border(
                          left: BorderSide(
                            color: scheme.primary.withValues(alpha: 0.28),
                          ),
                        ),
                      )
                    : null,
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildAddRowGhost(int count, double tableWidth, ColorScheme scheme) {
    final rowHeight = math.max(24.0, _dragResizeStep);
    return IgnorePointer(
      child: Container(
        key: const ValueKey('table-ghost-preview'),
        width: tableWidth,
        decoration: ShapeDecoration(
          color: scheme.primary.withValues(alpha: 0.08),
          shape: RoundedSuperellipseBorder(
            borderRadius: context.renderShapes.borderRadius(8),
            side: BorderSide(
              color: scheme.primary.withValues(alpha: 0.45),
              width: 1,
            ),
          ),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (var r = 0; r < count; r++)
              Container(
                height: rowHeight,
                decoration: r > 0
                    ? BoxDecoration(
                        border: Border(
                          top: BorderSide(
                            color: scheme.primary.withValues(alpha: 0.28),
                          ),
                        ),
                      )
                    : null,
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (var c = 0; c < _cols; c++)
                      Expanded(
                        child: Container(
                          decoration: c > 0
                              ? BoxDecoration(
                                  border: Border(
                                    left: BorderSide(
                                      color: scheme.primary.withValues(
                                        alpha: 0.22,
                                      ),
                                    ),
                                  ),
                                )
                              : null,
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

  Widget _buildRow(
    int r,
    ColorScheme scheme,
    TextStyle? textStyle,
    Color borderColor,
  ) {
    final isHeader = _hasHeader && r == 0;
    final deletingRows =
        _dragResizeAxis == Axis.vertical && _dragResizeDelta < 0
            ? -_dragResizeDelta
            : 0;
    final firstDeletingRow = _rows - deletingRows;
    final isDeletingRow = deletingRows > 0 && r >= firstDeletingRow;
    // cells 容器只管:表头/选中底色、行间分隔线、首末行内侧圆角裁剪
    // (外框+圆角描边由覆盖层统一画,见 build 的 rowsArea)。
    final radius = BorderRadius.vertical(
      top: r == 0 ? context.renderShapes.radius(8) : Radius.zero,
      bottom: r == _rows - 1 ? context.renderShapes.radius(8) : Radius.zero,
    );
    return MouseRegion(
      onEnter: (_) => setState(() => _hoverRow = r),
      child: IntrinsicHeight(
        child: Row(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (!_mobileManaged)
              _RowHandle(
                opacity: !_handlesActive ? 0 : (_hoverRow == r ? 1.0 : 0.72),
                onTapDown: (pos) => _showRowMenu(r, pos),
                onHover: (h) => setState(() => _hoverRow = h ? r : null),
              ),
            if (!_mobileManaged) const SizedBox(width: 2),
            Stack(
              children: [
                ClipRSuperellipse(
                  borderRadius: radius,
                  child: Container(
                    decoration: BoxDecoration(
                      color: isHeader
                          ? scheme.surfaceContainerHighest.withValues(
                              alpha: 0.55,
                            )
                          : (widget.selected
                                ? scheme.primary.withValues(alpha: 0.06)
                                : null),
                      border: r > 0
                          ? Border(top: BorderSide(color: borderColor))
                          : null,
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        for (var c = 0; c < _cols; c++)
                          Container(
                            decoration: c > 0
                                ? BoxDecoration(
                                    border: Border(
                                      left: BorderSide(color: borderColor),
                                    ),
                                  )
                                : null,
                            child: ColoredBox(
                              color:
                                  _highlightCell != null &&
                                      (_highlightRow == true
                                          ? r == _highlightCell!.$1
                                          : c == _highlightCell!.$2)
                                  ? scheme.primary.withValues(alpha: .16)
                                  : Colors.transparent,
                              child: _buildCell(
                                r,
                                c,
                                isHeader,
                                textStyle,
                                scheme,
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
                // 反向回拉删除末尾空行时的半透明红色 Ghost 覆盖预览
                if (isDeletingRow)
                  Positioned.fill(
                    child: IgnorePointer(
                      child: DecoratedBox(
                        key: r == firstDeletingRow
                            ? const ValueKey('table-ghost-preview')
                            : null,
                        decoration: BoxDecoration(
                          color: scheme.error.withValues(alpha: 0.14),
                          borderRadius: radius,
                          border: Border(
                            top: r == firstDeletingRow
                                ? BorderSide(
                                    color: scheme.error.withValues(alpha: 0.65),
                                    width: 1.5,
                                  )
                                : BorderSide.none,
                            bottom: r == _rows - 1
                                ? BorderSide(
                                    color: scheme.error.withValues(alpha: 0.65),
                                    width: 1.5,
                                  )
                                : BorderSide.none,
                            left: BorderSide(
                              color: scheme.error.withValues(alpha: 0.65),
                              width: 1.5,
                            ),
                            right: BorderSide(
                              color: scheme.error.withValues(alpha: 0.65),
                              width: 1.5,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildCell(
    int r,
    int c,
    bool isHeader,
    TextStyle? textStyle,
    ColorScheme scheme,
  ) {
    final style = (textStyle ?? const TextStyle()).copyWith(
      fontSize: 13,
      fontWeight: isHeader ? FontWeight.w600 : FontWeight.w400,
    );

    if (_editing == (r, c)) {
      // 编辑态:primary 描边框住整个 cell，角落格同步匹配外框圆角防止尖直角戳破表格圆角。
      // 用裸 EditableText 而非 TextField:本格样式无任何 decoration，且需要持有 EditableTextState。
      final cornerRadius = context.renderShapes.radius(8);
      final cellBorderRadius = BorderRadius.only(
        topLeft: (r == 0 && c == 0) ? cornerRadius : Radius.zero,
        topRight: (r == 0 && c == _cols - 1) ? cornerRadius : Radius.zero,
        bottomLeft: (r == _rows - 1 && c == 0) ? cornerRadius : Radius.zero,
        bottomRight: (r == _rows - 1 && c == _cols - 1)
            ? cornerRadius
            : Radius.zero,
      );
      return Container(
        key: const ValueKey('table-editing-cell-box'),
        width: _kCellWidth,
        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 7),
        decoration: ShapeDecoration(
          color: scheme.primaryContainer.withValues(alpha: 0.15),
          shape: RoundedSuperellipseBorder(
            borderRadius: cellBorderRadius,
            side: BorderSide(color: scheme.primary, width: 2),
          ),
        ),
        child: Focus(
          skipTraversal: true,
          canRequestFocus: false,
          onKeyEvent: _handleCellKeyEvent,
          child: Actions(
            actions: <Type, Action<Intent>>{
              UndoTextIntent: CallbackAction<UndoTextIntent>(
                onInvoke: (_) {
                  _undoCellEdit();
                  return true;
                },
              ),
              RedoTextIntent: CallbackAction<RedoTextIntent>(
                onInvoke: (_) {
                  _redoCellEdit();
                  return true;
                },
              ),
            },
            child: _cellGestureBuilder.buildGestureDetector(
              behavior: HitTestBehavior.translucent,
              child: EditableText(
                key: _cellFieldKey,
                controller: _cellController,
                focusNode: _cellFocus,
                // 关键:关掉 RenderEditable 自带的 tap/long-press 识别器,
                // 手势全部让给外层 detector 的 TapAndHorizontalDrag ——
                // 否则自识别器永远赢下 tap 竞技场,连续 tap 计数无法跨
                // tap 累计,双击选词永远无法触发(TextField 同款做法)。
                rendererIgnoresPointer: true,
                style: style,
                cursorHeight: 15,
                cursorColor: scheme.primary,
                backgroundCursorColor: scheme.primary.withValues(alpha: 0.3),
                selectionColor: scheme.primary.withValues(alpha: 0.3),
                textAlign: c < _alignments.length
                    ? _alignments[c] ?? TextAlign.start
                    : TextAlign.start,
                mouseCursor: SystemMouseCursors.text,
                selectionControls: materialTextSelectionControls,
                keyboardType: TextInputType.text,
                textInputAction: TextInputAction.done,
                onSubmitted: (_) {
                  final hostFocus = _findHostEditorFocusNode(_cellFocus);
                  _commitCell();
                  _returnFocusToHost(hostFocus);
                },
              ),
            ),
          ),
        ),
      );
    }

    final text = _cells[r][c];
    return MouseRegion(
      onEnter: (_) => setState(() => _hoverCol = c),
      child: InkWell(
        onTap: () => _startEdit(r, c),
        hoverColor: scheme.primary.withValues(alpha: 0.05),
        child: Container(
          width: _kCellWidth,
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 9),
          child: Text(
            text.isEmpty ? ' ' : text,
            textAlign: c < _alignments.length
                ? _alignments[c] ?? TextAlign.start
                : TextAlign.start,
            style: text.isEmpty
                ? style.copyWith(
                    color: scheme.onSurfaceVariant.withValues(alpha: 0.4),
                  )
                : style,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
      ),
    );
  }
}

/// 顶部列柄:hover 表格淡显、hover 该列高亮的胶囊小条,点击弹列菜单。
class _ColHandle extends StatelessWidget {
  const _ColHandle({
    required this.opacity,
    required this.width,
    required this.onTapDown,
    required this.onHover,
  });

  final double opacity;
  final double width;
  final void Function(Offset globalPos) onTapDown;
  final ValueChanged<bool> onHover;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return MouseRegion(
      onEnter: (_) => onHover(true),
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTapDown: (d) => onTapDown(d.globalPosition),
        child: SizedBox(
          width: width,
          height: _kHandleThickness,
          child: Center(
            child: AnimatedOpacity(
              duration: const Duration(milliseconds: 120),
              opacity: opacity,
              child: Container(
                width: 28,
                height: 5,
                decoration: ShapeDecoration(
                  color: scheme.onSurfaceVariant.withValues(
                    alpha: opacity >= 1 ? 0.85 : 0.76,
                  ),
                  shape: RoundedSuperellipseBorder(
                    borderRadius: context.renderShapes.borderRadius(3),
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

/// 左侧行柄:hover 表格淡显、hover 该行高亮的胶囊小条,点击弹行菜单。
class _RowHandle extends StatelessWidget {
  const _RowHandle({
    required this.opacity,
    required this.onTapDown,
    required this.onHover,
  });

  final double opacity;
  final void Function(Offset globalPos) onTapDown;
  final ValueChanged<bool> onHover;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return MouseRegion(
      onEnter: (_) => onHover(true),
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTapDown: (d) => onTapDown(d.globalPosition),
        child: SizedBox(
          width: _kHandleThickness,
          child: Center(
            child: AnimatedOpacity(
              duration: const Duration(milliseconds: 120),
              opacity: opacity,
              child: Container(
                width: 5,
                height: 22,
                decoration: ShapeDecoration(
                  color: scheme.onSurfaceVariant.withValues(
                    alpha: opacity >= 1 ? 0.85 : 0.76,
                  ),
                  shape: RoundedSuperellipseBorder(
                    borderRadius: context.renderShapes.borderRadius(3),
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

/// 表格边缘的加行/加列条(hover 表格时浮现，单击 +1，按住拖拽批量增删并展示徽标)。
class _EdgeAddBar extends StatefulWidget {
  const _EdgeAddBar({
    super.key,
    required this.axis,
    required this.visible,
    required this.tooltip,
    required this.onTap,
    this.length,
    this.dragging = false,
    this.dragDelta = 0,
    this.onDragStart,
    this.onDragUpdate,
    this.onDragEnd,
    this.onDragCancel,
  });

  final Axis axis;
  final bool visible;
  final String tooltip;
  final VoidCallback onTap;

  /// 水平条的长度(列数 × cell 宽);垂直条随表格高度伸展。
  final double? length;

  /// 是否处于按住拖拽批量增删态。
  final bool dragging;

  /// 拖拽中的目标增删步数（正数为新增、负数为删除、0 为不变）。
  final int dragDelta;

  final GestureDragStartCallback? onDragStart;
  final GestureDragUpdateCallback? onDragUpdate;
  final GestureDragEndCallback? onDragEnd;
  final GestureDragCancelCallback? onDragCancel;

  @override
  State<_EdgeAddBar> createState() => _EdgeAddBarState();
}

class _EdgeAddBarState extends State<_EdgeAddBar> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final horizontal = widget.axis == Axis.horizontal;
    final showBadge = widget.dragging && widget.dragDelta != 0;
    final removing = widget.dragDelta < 0;
    final barColor = widget.dragging
        ? (removing
              ? scheme.error.withValues(alpha: 0.18)
              : scheme.primary.withValues(alpha: 0.18))
        : (_hover
              ? scheme.primary.withValues(alpha: 0.15)
              : scheme.surfaceContainerHighest.withValues(alpha: 0.65));
    final barBorderColor = widget.dragging
        ? (removing
              ? scheme.error.withValues(alpha: 0.5)
              : scheme.primary.withValues(alpha: 0.5))
        : (_hover
              ? scheme.primary.withValues(alpha: 0.45)
              : scheme.outlineVariant.withValues(alpha: 0.35));
    final bar = AnimatedOpacity(
      duration: const Duration(milliseconds: 120),
      opacity: (widget.visible || widget.dragging)
          ? (_hover || widget.dragging ? 1 : 0.78)
          : 0,
      child: Container(
        width: horizontal ? widget.length : (showBadge ? 34 : 12),
        height: horizontal ? (showBadge ? 22 : 12) : null,
        margin: horizontal
            ? const EdgeInsets.only(top: 2)
            : const EdgeInsets.only(left: 2),
        decoration: ShapeDecoration(
          color: barColor,
          shape: RoundedSuperellipseBorder(
            borderRadius: context.renderShapes.borderRadius(6),
            side: BorderSide(color: barBorderColor),
          ),
        ),
        child: Center(
          child: showBadge
              ? Container(
                  key: const ValueKey('table-resize-badge'),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 5,
                    vertical: 1,
                  ),
                  decoration: ShapeDecoration(
                    color: removing ? scheme.error : scheme.primary,
                    shape: RoundedSuperellipseBorder(
                      borderRadius: context.renderShapes.borderRadius(100),
                    ),
                  ),
                  child: Text(
                    widget.dragDelta > 0
                        ? '+${widget.dragDelta}'
                        : '${widget.dragDelta}',
                    maxLines: 1,
                    softWrap: false,
                    style: TextStyle(
                      fontSize: 10,
                      fontWeight: FontWeight.w600,
                      height: 1.2,
                      color: removing ? scheme.onError : scheme.onPrimary,
                    ),
                  ),
                )
              : Icon(
                  Icons.add,
                  size: 11,
                  color: (_hover || widget.dragging)
                      ? scheme.primary
                      : scheme.onSurfaceVariant,
                ),
        ),
      ),
    );
    return MouseRegion(
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      cursor: widget.dragging
          ? (horizontal
                ? SystemMouseCursors.resizeRow
                : SystemMouseCursors.resizeColumn)
          : SystemMouseCursors.click,
      child: Tooltip(
        message: widget.tooltip,
        waitDuration: const Duration(milliseconds: 600),
        child: Listener(
          // DragGestureRecognizer 已 accept 后收到 PointerCancelEvent 会走 onEnd；
          // 先在指针层捕获取消以清空拖拽态，确保拖拽取消严格零副作用。
          onPointerCancel: (_) => widget.onDragCancel?.call(),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            dragStartBehavior: DragStartBehavior.down,
            onTap: widget.onTap,
            onHorizontalDragStart: horizontal ? null : widget.onDragStart,
            onHorizontalDragUpdate: horizontal ? null : widget.onDragUpdate,
            onHorizontalDragEnd: horizontal ? null : widget.onDragEnd,
            onHorizontalDragCancel: horizontal ? null : widget.onDragCancel,
            onVerticalDragStart: horizontal ? widget.onDragStart : null,
            onVerticalDragUpdate: horizontal ? widget.onDragUpdate : null,
            onVerticalDragEnd: horizontal ? widget.onDragEnd : null,
            onVerticalDragCancel: horizontal ? widget.onDragCancel : null,
            child: bar,
          ),
        ),
      ),
    );
  }
}
