/// 编辑器组装件 —— 顶层编辑视图。
///
/// 职责：
/// - 持有编辑器自身的 SelectionController/Registry（独立于只读全局手势层，复用同一套选区几何与高亮基建）；
/// - 坐标桥接：EditorState 的 `(blockId, 编辑文本偏移)` ↔ 选区系统的 `(SelectableBlockId, 渲染偏移)`；
/// - Focus + IME client 生命周期管理与帧后几何回喂；
/// - 按块粒度视图切片更新与长文（超过阈值顶层项）视口级惰性虚拟化；
/// - 其余交互职责通过 `part` 拆解到 gestures / overlays / navigation / clipboard 子模块。
library;

import 'dart:async' show Timer;
import 'dart:math' as math;
import 'dart:ui' as ui show BoxHeightStyle;

import 'package:cupertino_ui/cupertino_ui.dart'
    show cupertinoTextSelectionControls;
import 'package:flutter/foundation.dart'
    show
        debugPrint,
        defaultTargetPlatform,
        kDebugMode,
        kIsWeb,
        listEquals,
        setEquals,
        visibleForTesting;
import 'package:flutter/gestures.dart'
    show
        DeviceGestureSettings,
        DragStartBehavior,
        LongPressGestureRecognizer,
        PointerDeviceKind,
        PointerDownEvent,
        TapDragDownDetails,
        TapDragEndDetails,
        TapDragStartDetails,
        TapDragUpDetails,
        TapDragUpdateDetails,
        TapGestureRecognizer,
        kDoubleTapTimeout;
import 'package:flutter/rendering.dart'
    show BoxHitTestResult, RenderMetaData, RenderParagraph, ScrollDirection;
import 'package:flutter/scheduler.dart'
    show SchedulerBinding, SchedulerPhase, Ticker;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../config/render_shapes.dart';
import '../../config/render_style.dart';
import '../../config/typography_spec.dart';
import '../../node/node.dart'
    show
        ChecklistRun,
        CodeBlockNode,
        ImageGridNode,
        ImageRun,
        InlineNode,
        LinkRun,
        LocalDateRun,
        FootnoteRefRun,
        FootnotesSectionNode,
        MathInlineRun,
        TableNode;
import '../../render/block_text_styles.dart';
import '../../render/node_factory.dart';
import '../../render/selectable_object_block.dart';
import '../../selection/block_text_geometry.dart';
import '../../selection/hit_tester.dart';
import '../../selection/selection_exporter.dart';
import '../../selection/selection_geometry.dart';
import '../../selection/selection_handles.dart';
import '../../selection/selection_highlight_painter.dart'
    show mergeSelectionBoxesByLine;
import '../../selection/selection_magnifier.dart';
import '../../selection/selection_registry.dart';
import '../../selection/selection_scope.dart';
import '../../selection/text_selection_rules.dart';
import '../input/editor_ime_client.dart';
import '../input/editor_key_handler.dart';
import '../input/three_finger_gestures.dart';
import '../model/editable_text_content.dart';
import '../model/editor_image_commands.dart';
import '../model/editor_object.dart';
import '../model/editor_state.dart';
import '../model/inline_spin.dart'
    show InlineSyntaxHit, foldInlineMarksForExport, scanInlineSyntax;
import '../model/markdown_serializer.dart' show serializeIslandNode;
import 'editable_paragraph.dart';
import 'editor_caret.dart';
import 'editor_caret_reveal.dart';
import 'editor_code_block.dart';
import 'editor_collapsed_handle.dart';
import 'editor_container_shell.dart';
import 'editor_context_bar.dart';
import 'editor_image_grid.dart';
import 'editor_island.dart';
import 'editor_object_frame.dart';
import 'editor_pending_edit_target.dart';
import 'editor_preview_source_block.dart';
import 'editor_table_actions.dart';
import 'editor_table_grid.dart';
import 'editor_viewport_lazy_item.dart';

export 'editor_viewport_lazy_item.dart'
    show
        EditorViewportLazyItem,
        kViewportLazyBufferExtent,
        kViewportLazyThreshold;

part 'fluxdo_editor_clipboard.dart';
part 'fluxdo_editor_gestures.dart';
part 'fluxdo_editor_navigation.dart';
part 'fluxdo_editor_overlays.dart';

/// 供单测观测 [FluxdoEditor] 整树 `build` 执行次数。
@visibleForTesting
int debugFluxdoEditorBuildCount = 0;

class FluxdoEditor extends StatefulWidget {
  const FluxdoEditor({
    super.key,
    required this.state,
    this.baseTextStyle,
    this.typographySpec,
    this.autofocus = false,
    this.focusNode,
    this.nodeFactory,
    this.markdownImporter,
    this.richPasteImporter,
    this.semanticMarkdownInserter,
    this.semanticRichPasteInserter,
    this.onCalloutTypeTrigger,
    this.onIslandEditRequest,
    this.onContainerTitleEdit,
    this.onTableEdited,
    this.onTableContextChanged,
    this.onTableCommit,
    this.tableStructureControlsBuilder,
    this.onTableStructureMenuRequested,
    this.onCodeBlockEdited,
    this.excerptLabel = 'Excerpt',
    this.tocLabel = 'Contents',
    this.onPreviewSourceCommit,
    this.previewSourceExtractor,
    this.draftPreviewBuilder,
    this.onDesktopSelectionFormatBarChanged,
    this.onAtomTap,
    this.onImageAtomSelectionChanged,
    this.onImageAtomOpenRequest,
    this.onGridImageSelectionChanged,
    this.onGridImageOpenRequest,
    this.onAddGridImages,
    this.addingImageGrids = const {},
    this.gridPendingUploadsBuilder,
    this.transientBlockBuilder,
    this.gridControlSurfaceBuilder,
    this.onCaretRectChanged,
    this.onEditingActivity,
    this.caretViewportInsets = EdgeInsets.zero,
    this.onLinkCaret,
    this.onIslandSelected,
    this.keyEventInterceptor,
    this.onImeNewline,
    this.onPastePlainText,
    this.onToggleEditorMode,
    this.virtualPointer,
    this.contentActions,
    this.objectToolbarManaged = false,
    this.showIrHeadingPrefix = true,
    this.suppressSelectionHandles = false,
    this.emptyParagraphHint,
    this.emptyParagraphHintKey,
    this.showTrailingParagraph = false,
    this.onObjectContextMenuRequest,
    this.onObjectSelectionChanged,
    this.onObjectMenuRequested,
    this.onTextContextMenuRequested,
    @visibleForTesting this.viewportLazyThreshold = kViewportLazyThreshold,
  });

  final EditorState state;
  final Widget? Function(BuildContext, EditorBlock)? transientBlockBuilder;
  final ValueChanged<String>? onAddGridImages;
  final Set<String> addingImageGrids;
  final List<Widget> Function(BuildContext, String)? gridPendingUploadsBuilder;
  final Widget Function(BuildContext, Widget)? gridControlSurfaceBuilder;

  /// 宿主浮层相对滚动视口的内缩边距，与平台键盘高度合并计算有效可见区。
  final EdgeInsets caretViewportInsets;

  /// 确认的正文交互或平台文本输入活动回调。
  final VoidCallback? onEditingActivity;

  /// 宿主提供统一对象工具栏时隐藏块内重复浮层。
  final bool objectToolbarManaged;

  /// 是否在即时渲染活跃标题左侧悬挂 `#` 前缀。宿主桌面端左栏已放块类型胶囊时传 false 避免叠字。
  final bool showIrHeadingPrefix;

  /// 宿主展开浮层面板时抑制编辑器根 Overlay 的选区拖柄与气泡。
  final bool suppressSelectionHandles;
  final String? emptyParagraphHint;
  final Key? emptyParagraphHintKey;

  /// 允许点击正文下方的留白继续输入。
  final bool showTrailingParagraph;
  final VoidCallback? onObjectContextMenuRequest;
  final ValueChanged<EditorObjectSelection?>? onObjectSelectionChanged;
  final ValueChanged<EditorObjectMenuRequest>? onObjectMenuRequested;

  /// 正文右键菜单的全局锚点。宿主未接管时沿用选区或块菜单。
  final ValueChanged<Offset>? onTextContextMenuRequested;

  /// 顶层渲染项数量超过该阈值时启用长文视口惰性虚拟化（默认 [kViewportLazyThreshold]）。
  @visibleForTesting
  final int viewportLazyThreshold;

  final TextStyle? baseTextStyle;

  /// 与阅读端共用的排版档位，默认按编辑区可用宽度选择。
  final FluxdoTypographySpec? typographySpec;
  final bool autofocus;

  /// 外部焦点节点（null 时内部自建）。
  final FocusNode? focusNode;

  /// 孤岛块渲染工厂（null 时使用子包默认实现）。
  final NodeFactory? nodeFactory;

  /// Markdown 粘贴块导入器（null 或返回 null 时降级纯文本插入）。
  final Future<List<EditorBlock>?> Function(String markdown)? markdownImporter;

  /// 富格式粘贴导入器（优先于纯文本路径执行，返回 null/空时回落）。
  final Future<List<EditorBlock>?> Function()? richPasteImporter;

  /// 语义宿主 Markdown 导入并插入入口；返回 true 表示已消费。
  final Future<bool> Function(String markdown, EditorSelection? selection)?
  semanticMarkdownInserter;

  /// 语义宿主富粘贴原数据入口；返回 true 表示阻断后续粘贴链路。
  final Future<bool> Function(EditorSelection? selection)?
  semanticRichPasteInserter;

  /// 手打 `[!type] ` 命中提示框输入规则时的内容征集回调。
  final Future<String?> Function(String type)? onCalloutTypeTrigger;

  /// 双击孤岛请求编辑源码的回调。
  final void Function(IslandBlock island)? onIslandEditRequest;

  /// 点击容器壳标题请求编辑标题的回调。
  final void Function(ContainerFrame frame)? onContainerTitleEdit;

  /// 表格原位编辑确认后的 Markdown 回写回调。
  final void Function(IslandBlock island, String markdown)? onTableEdited;
  final Widget Function(BuildContext, (int, int)?, void Function(bool, Rect))?
  tableStructureControlsBuilder;
  final Future<void> Function(String tableId, bool row, Rect anchor)?
  onTableStructureMenuRequested;
  final ValueChanged<EditorTableContext?>? onTableContextChanged;
  final Future<bool> Function(IslandBlock island, String markdown)?
  onTableCommit;

  /// 代码块原位编辑提交回调。
  final void Function(IslandBlock island, String code, String? language)?
  onCodeBlockEdited;

  final String excerptLabel;
  final String tocLabel;

  /// 复杂孤岛（公式 / Mermaid / 原始 HTML）原地源码编辑异步提交回调。
  final Future<bool> Function(IslandBlock block, String source)?
  onPreviewSourceCommit;

  /// 复杂孤岛原地源码提取器。
  final String Function(IslandBlock block)? previewSourceExtractor;

  /// 支持实时预览的块可以随源码输入更新预览，其他块沿用上次提交的内容。
  final Widget? Function(IslandBlock block, TextEditingController draft)?
  draftPreviewBuilder;

  /// 桌面端鼠标拖选或双击选词非折叠文本选区上报回调。
  final ValueChanged<({EditorSelection selection, Rect boundsGlobal})?>?
  onDesktopSelectionFormatBarChanged;

  /// 单击可编辑原子（如日期徽标）时的回调。
  final void Function(String blockId, int offset, InlineNode atom)? onAtomTap;

  /// 图片原子选中态变化回调（帧后回报，含全局矩形）。
  final ValueChanged<ImageAtomSelection?>? onImageAtomSelectionChanged;

  /// 已选中图片原子再次触发打开请求时的回调。
  final ValueChanged<ImageAtomSelection>? onImageAtomOpenRequest;

  /// 网格孤岛内图片子选中变化回调。
  final ValueChanged<GridImageSelection?>? onGridImageSelectionChanged;

  /// 已子选中网格图片再次触发打开请求时的回调。
  final ValueChanged<GridImageSelection>? onGridImageOpenRequest;

  /// 光标全局矩形变化回调（帧后回报）。
  final ValueChanged<Rect?>? onCaretRectChanged;

  /// 折叠光标进入/离开链接或整选链接原子时的回调。
  final ValueChanged<LinkCaretInfo?>? onLinkCaret;

  /// 孤岛整选态变化回调（帧后回报，含全局矩形）。
  final ValueChanged<IslandSelection?>? onIslandSelected;

  /// 编辑器处理按键前的拦截器（返回 true 表示已消费）。
  final bool Function(KeyEvent event)? keyEventInterceptor;

  /// 移动端软键盘 IME 回车拦截器（返回 true 表示宿主已接管）。
  final bool Function()? onImeNewline;

  /// 纯文本粘贴快捷键回调。
  final Future<void> Function()? onPastePlainText;

  /// 切换富文本与 Markdown 源码模式回调。
  final VoidCallback? onToggleEditorMode;

  /// 虚拟指针控制器（null 不启用）。
  final FluxdoEditorVirtualPointer? virtualPointer;

  /// 内容操作句柄。
  final FluxdoEditorContentActions? contentActions;

  @override
  State<FluxdoEditor> createState() => _FluxdoEditorState();
}

class _FluxdoEditorState extends State<FluxdoEditor>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  // -----------------------------------------------------------------
  // 核心服务、焦点、块切片与长文虚拟化状态字段
  // -----------------------------------------------------------------

  late final SelectionController _controller;
  late final SelectionHitTester _hitTester;
  late EditorImeClient _ime;
  late NodeFactory _islandFactory;
  FluxdoTypographySpec _typographySpec = FluxdoTypographySpec.compact;
  late FocusNode _focusNode;
  late bool _ownsFocusNode;
  final GlobalKey _rootKey = GlobalKey();
  final GlobalKey _documentEndKey = GlobalKey();

  /// 块与容器实例的稳定 GlobalKey 映射（按块/容器身份稳定索引）。
  final Map<String, GlobalKey> _islandKeys = {};
  final Map<String, GlobalKey> _blockKeys = {};
  final Map<(String, String), GlobalKey> _containerKeys = {};
  final Map<String, GlobalKey<EditorImageGridState>> _gridKeys = {};

  /// 按 block.id 粒度的视图切片通知器：长文档打字仅刷新脏块，跳过整树 rebuild。
  final Map<String, _BlockSliceNotifier> _blockSlices = {};

  /// 父级 `build` 轮次号：外部重建（上传进度/失败重试/主题或参数变化）时递增；
  /// 编辑器内部走块切片时不递增，供 `_BlockSlot` 复用未变普通块子树。
  int _parentBuildEpoch = 0;

  /// `transientBlockBuilder != null` 且走块切片同步时，通知已挂载槽位轻量复核
  /// transient 命中态（未变普通块通过缓存子 Widget 直接短路，零子树重建）。
  final _TransientCheckNotifier _transientCheckNotifier =
      _TransientCheckNotifier();

  /// `buildViewportTopLevelEntries` 精确元数据缓存：
  /// 以 `(state 身份, state.blocks 不可变快照身份, 有效宽度, fontSize, lineHeight)` 为键。
  EditorState? _cachedEntriesState;
  List<EditorBlock>? _cachedEntriesBlocks;
  double? _cachedEntriesEffectiveWidth;
  double? _cachedEntriesFontSize;
  double? _cachedEntriesLineHeight;
  List<ViewportTopLevelEntry>? _cachedTopLevelEntries;

  /// 即时渲染模式下当前光标活跃块所属的 QuoteFrame groupId 集合。
  final _ActiveIrQuoteGroupsNotifier _activeIrQuoteGroups =
      _ActiveIrQuoteGroupsNotifier();

  /// 长文视口级惰性虚拟化状态控制器（顶层项数超过阈值时激活）。
  final EditorViewportVirtualizer _viewportVirtualizer =
      EditorViewportVirtualizer();
  bool _viewportWindowSyncScheduled = false;
  bool _viewportMeasureCalibrationScheduled = false;
  bool _viewportPinnedSyncScheduled = false;

  /// 点击落入折叠语法区后的 100ms 展开冻结窗，防止连点/双击展开定界符引起文字位移。
  Timer? _irClickFreezeTimer;
  bool _irClickFrozen = false;

  /// 桌面端鼠标拖选/双击选词浮条状态追踪。
  bool _desktopMouseSelectionActive = false;
  bool _desktopMouseSelectionPendingFromTap = false;
  ({EditorSelection selection, Rect boundsGlobal})?
  _lastDesktopSelectionFormatBar;

  final Set<String> _pendingAutoEditBlockIds = {};
  final Map<String, int> _autoEditGenerations = {};
  List<String> _builtBlockIds = const [];
  List<List<ContainerFrame>> _builtBlockContainers = const [];
  bool _builtShowTrailingParagraph = false;
  EditorObjectTarget? _builtExplicitObjectTarget;
  (String, int)? _builtGridImageSel;
  EditorMode? _builtMode;
  bool _hasBuiltOnce = false;
  bool _deferredSliceSyncScheduled = false;
  bool _stateAfterFrameScheduled = false;
  TextStyle? _lastBaseStyle;
  double? _lastViewportWidth;
  EditorSelection? _lastObservedSelection;

  EditorObjectTarget? _explicitObjectTarget;
  EditorObjectSelection? _lastObjectSelection;
  bool _layoutGeometryScheduled = false;

  /// 编辑器局部坐标系的光标矩形与修订号通知器（局部刷新光标，不触发整树重建）。
  final ValueNotifier<(Rect?, int, bool)> _caretInfo = ValueNotifier((
    null,
    0,
    false,
  ));

  bool _deactivated = false;
  bool _deferredRebuildScheduled = false;
  Stopwatch? _editFrameWatch;
  bool _hadPrimaryFocus = false;
  bool _hasHadPrimaryFocus = false;

  // -----------------------------------------------------------------
  // 手柄、动作条、浮动光标与对象选中状态字段（供 overlays part 访问）
  // -----------------------------------------------------------------

  SelectionHandlesController? _handles;
  CollapsedHandleController? _collapsedHandle;
  EditorContextBar? _contextBar;
  bool _handleDragging = false;
  bool _pendingIrReconcileOnActivate = false;
  bool _deferredIrReconcileScheduled = false;
  int _deferredIrCancelGen = 0;
  bool _floatingCursor = false;
  Offset _floatingLastOffset = Offset.zero;
  Offset _floatingPos = Offset.zero;
  OverlayEntry? _floatingGhost;
  EditorPosition? _floatingExtendBase;
  IslandSelection? _lastIslandSel;
  LinkCaretInfo? _lastLinkCaret;
  SelectionMagnifier? _magnifier;
  ImageAtomSelection? _lastImageAtomSel;
  (String, int)? _gridImageSel;
  GridImageSelection? _lastGridImageSel;
  EditorSelection? _gridSelBaseline;

  // -----------------------------------------------------------------
  // 滚动、reveal 追踪、自动滚与导航状态字段（供 navigation part 访问）
  // -----------------------------------------------------------------

  ScrollPosition? _scrollPosition;
  bool _scrollRecomputeQueued = false;
  double _lastScrollPixels = 0;
  String? _contextTableId;
  final _caretReveal = EditorCaretRevealTracker();
  final _tableReveal = EditorRectRevealTracker<(String, (int, int))>();
  final _codeReveal = EditorRectRevealTracker<String>();
  int _revealScrollGeneration = 0;
  (String, (int, int))? _tableEditingKey;
  Rect? _tableEditingRect;
  String? _codeEditingBlockId;
  Rect? _codeEditingRect;
  Offset? _handleDragPoint;
  Ticker? _autoScrollTicker;
  double _autoScrollStep = 0;
  double _caretLineHeight = 16;
  (TextStyle, TextBlockKind, int, FluxdoTypographySpec, FluxdoRenderStyle?)?
  _caretHeightKey;
  TextAffinity _caretAffinity = TextAffinity.downstream;
  double? _verticalGoalX;

  // -----------------------------------------------------------------
  // 剪贴板与手势状态字段（供 clipboard / gestures part 访问）
  // -----------------------------------------------------------------

  int _pasteTicket = 0;
  int _tapCount = 1;
  bool _shiftPressed = false;
  bool _focusedAtDown = false;
  EditorSelection? _selectionBeforeTap;
  (EditorPosition, TextAffinity)? _irTapAnchor;
  Offset? _irTapPoint;
  EditorSelection? _tapUnit;
  bool _tapUpConsumed = false;
  Offset? _pendingImageTap;
  PointerDeviceKind? _pendingImageKind;
  DateTime? _lastImageClickTime;
  (String, int)? _lastImageClick;
  bool _tapPending = false;
  TapDragDownDetails? _deferredTap;
  bool _longPressing = false;
  bool _longPressMovesCaret = false;
  EditorSelection? _longPressUnit;
  Offset? _longPressPoint;
  bool _wantCollapsedBar = false;
  bool _touchSelection = false;
  bool _touchToolbarSuppressed = false;
  EditorPosition? _dragBase;
  EditorSelection? _dragUnit;
  EditorSelection? _dragStartSelection;
  Offset? _dragGlobal;
  PointerDeviceKind? _dragKind;

  static bool get _isDesktopPlatform =>
      defaultTargetPlatform == TargetPlatform.macOS ||
      defaultTargetPlatform == TargetPlatform.windows ||
      defaultTargetPlatform == TargetPlatform.linux;

  /// 供 `part` 扩展安全调用 `setState` 的内部转发入口。
  void _setState(VoidCallback fn) => setState(fn);

  TextBlock? _displayTextBlockById(String id) {
    final raw = widget.state.textBlockById(id);
    return raw == null ? null : widget.state.displayBlockFor(raw);
  }

  int _displayBlockSelectionLength(EditorBlock block) => block is TextBlock
      ? widget.state.displayBlockFor(block).selectionLength
      : block.selectionLength;

  void _syncActiveIrQuoteGroups({required bool notify}) {
    final state = widget.state;
    Set<String> next = const {};
    if (state.mode == EditorMode.ir && _focusNode.hasPrimaryFocus) {
      final sel = state.selection;
      if (sel != null &&
          sel.isCollapsed &&
          state.isIrActiveBlock(sel.extent.blockId)) {
        final idx = state.indexOfBlock(sel.extent.blockId);
        if (idx >= 0) {
          final groups = <String>{
            for (final f in state.blocks[idx].containers)
              if (f is QuoteFrame) f.groupId,
          };
          if (groups.isNotEmpty) next = groups;
        }
      }
    }
    _activeIrQuoteGroups.update(next, notify: notify);
  }

  void _scheduleLayoutGeometry() {
    // 媒体异步加载也会移动文字光标，即使文档和选区都没有变化。
    if ((!_focusNode.hasPrimaryFocus && _lastObjectSelection == null) ||
        _layoutGeometryScheduled) {
      return;
    }
    _layoutGeometryScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _layoutGeometryScheduled = false;
      if (mounted) _afterFrame();
    });
  }

  EditorImeClient _createImeClient(EditorState state) {
    return EditorImeClient(state: state)
      ..onHorizontalRuleRequest = _insertHorizontalRule
      ..onCalloutRequest = _insertCalloutFromTyping
      ..onFloatingCursor = _onFloatingCursor
      ..onSelector = _onImeSelector
      ..onBeforeNewline = () => widget.onImeNewline?.call() ?? false;
  }

  /// 仅在主编辑器自身持有 primary focus 时同步 IME，防止抢夺子输入框平台连接。
  void _syncImeIfFocused({bool show = false, bool force = false}) {
    if (!mounted || !_focusNode.hasPrimaryFocus) return;
    _ime.syncFromState(show: show, force: force);
  }

  /// 孤岛子编辑器（代码块 / 表格）内部撤销耗尽时，归还主焦点并衔接主撤销栈。
  void _handleIslandUndoExhausted() {
    if (!mounted || _deactivated) return;
    _focusNode.requestFocus();
    if (widget.state.canUndo) {
      widget.state.undo();
    }
    _ime.syncFromState(show: false, force: true);
  }

  Iterable<EditorPendingEditTarget> _pendingEditTargets() sync* {
    for (final key in _islandKeys.values) {
      final Object? direct = key.currentState;
      if (direct is EditorPendingEditTarget) {
        yield direct;
        continue;
      }
      final ctx = key.currentContext;
      if (ctx is! Element) continue;
      final nested = <EditorPendingEditTarget>[];
      void visit(Element element) {
        if (element is StatefulElement) {
          final Object state = element.state;
          if (state is EditorPendingEditTarget) {
            nested.add(state);
            return;
          }
        }
        element.visitChildren(visit);
      }

      ctx.visitChildren(visit);
      yield* nested;
    }
  }

  bool _isIslandKeyEditingPendingInline(GlobalKey key) {
    final Object? direct = key.currentState;
    if (direct is EditorPendingEditTarget) {
      return direct.isEditingPendingInline;
    }
    final ctx = key.currentContext;
    if (ctx is! Element) return false;
    var editing = false;
    void visit(Element element) {
      if (editing) return;
      if (element is StatefulElement) {
        final Object state = element.state;
        if (state is EditorPendingEditTarget) {
          if (state.isEditingPendingInline) editing = true;
          return;
        }
      }
      element.visitChildren(visit);
    }

    ctx.visitChildren(visit);
    return editing;
  }

  bool get _hasActivePendingInlineEdit =>
      _pendingEditTargets().any((target) => target.isEditingPendingInline);

  bool _commitPendingInlineEdits() {
    var committed = false;
    for (final target in _pendingEditTargets().toList()) {
      if (target.isEditingPendingInline && target.commitPendingInlineEdit()) {
        committed = true;
      }
    }
    return committed;
  }

  Future<bool> _commitPendingInlineEditsAsync() async {
    var committed = false;
    for (final target in _pendingEditTargets().toList()) {
      if (target.isEditingPendingInline &&
          await target.commitPendingInlineEditAsync()) {
        committed = true;
      }
    }
    return committed;
  }

  // -----------------------------------------------------------------
  // 生命周期
  // -----------------------------------------------------------------

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    attachModifierKeyObserver();
    _controller = SelectionController(SelectionRegistry());
    _hitTester = SelectionHitTester(_controller.registry);
    _ownsFocusNode = widget.focusNode == null;
    _focusNode = widget.focusNode ?? FocusNode(debugLabel: 'FluxdoEditor');
    _hadPrimaryFocus = _focusNode.hasPrimaryFocus;
    _hasHadPrimaryFocus = _hadPrimaryFocus;
    _ime = _createImeClient(widget.state);
    widget.virtualPointer?._state = this;
    widget.contentActions?._state = this;
    _islandFactory =
        widget.nodeFactory ?? NodeFactory(typographySpec: _typographySpec);
    _lastObservedSelection = widget.state.selection;
    widget.state.addListener(_onStateChanged);
    _focusNode.addListener(_onFocusChanged);
    _controller.addListener(_onSelectionControllerChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) => _afterFrame());
  }

  @override
  void didUpdateWidget(covariant FluxdoEditor oldWidget) {
    super.didUpdateWidget(oldWidget);
    var scheduleAfterFrame = false;

    final focusChanged = oldWidget.focusNode != widget.focusNode;
    var focusLost = false;
    var focusGained = false;
    if (focusChanged) {
      final oldFocus = _focusNode;
      final ownedOldFocus = _ownsFocusNode;
      final wasPrimary = oldFocus.hasPrimaryFocus;
      oldFocus.removeListener(_onFocusChanged);
      if (oldFocus.onKeyEvent == _editorOnKeyEvent) {
        oldFocus.onKeyEvent = null;
      }
      if (ownedOldFocus) {
        WidgetsBinding.instance.addPostFrameCallback((_) => oldFocus.dispose());
      }
      _ownsFocusNode = widget.focusNode == null;
      _focusNode = widget.focusNode ?? FocusNode(debugLabel: 'FluxdoEditor');
      _focusNode.addListener(_onFocusChanged);
      final nowPrimary = _focusNode.hasPrimaryFocus;
      focusLost = wasPrimary && !nowPrimary;
      focusGained = !wasPrimary && nowPrimary;
      _hadPrimaryFocus = nowPrimary;
      if (nowPrimary) _hasHadPrimaryFocus = true;
      scheduleAfterFrame = true;
    }

    if (oldWidget.state != widget.state) {
      oldWidget.state.removeListener(_onStateChanged);
      _ime.detach(clearComposing: false);
      _ime = _createImeClient(widget.state)
        ..updateViewId(View.of(context).viewId)
        ..updateKeyboardAppearance(Theme.of(context).brightness);
      widget.state.addListener(_onStateChanged);
      _explicitObjectTarget = null;
      _gridImageSel = null;
      _controller.selection = null;
      _deferredTap = null;
      _pendingImageTap = null;
      _tapPending = false;
      _clearIrClickFreeze();
      _clearDesktopSelectionFormatBar();
      _tapUpConsumed = false;
      _tapUnit = null;
      _dragBase = null;
      _dragUnit = null;
      _dragStartSelection = null;
      _dragGlobal = null;
      _verticalGoalX = null;
      _caretReveal.reset();
      _tableEditingKey = null;
      _tableEditingRect = null;
      _tableReveal.reset();
      _codeEditingBlockId = null;
      _codeEditingRect = null;
      _codeReveal.reset();
      _viewportVirtualizer.reset();
      _clearTopLevelEntriesCache();
      _controller.registry.resetLogical();
      _disposeBlockSlices();
      _lastObservedSelection = widget.state.selection;
      _caretInfo.value = (null, widget.state.docRevision, false);
      final oldNeedsIrReconcile =
          _handleDragging ||
          _pendingIrReconcileOnActivate ||
          _deferredIrReconcileScheduled;
      _deferredIrCancelGen++;
      _handleDragging = false;
      _handleDragPoint = null;
      _pendingIrReconcileOnActivate = false;
      _deferredIrReconcileScheduled = false;
      _handles?.hide();
      _collapsedHandle?.hide();
      _contextBar?.hide();
      _magnifier?.hide();
      // hide() 期间触发的 onDragCancel 可能尝试向新 widget.state 排队，递增代际将其作废。
      _deferredIrCancelGen++;
      _pendingIrReconcileOnActivate = false;
      _deferredIrReconcileScheduled = false;
      if (oldNeedsIrReconcile) {
        oldWidget.state.commitDeferredIrReconcile();
      }
      _removeFloatingGhost();
      _stopAutoScroll();
      _islandKeys.clear();
      _blockKeys.clear();
      _containerKeys.clear();
      _gridKeys.clear();
      if (_focusNode.hasPrimaryFocus) {
        _ime.syncFromState(show: false, force: true);
      }
      scheduleAfterFrame = true;
    } else if (focusChanged) {
      if (focusLost) {
        _clearIrClickFreeze();
        _clearDesktopSelectionFormatBar();
        _ime.detach();
        _caretReveal.reset();
        widget.state.flushIrActiveBlock();
        widget.state.sealHistory();
      } else if (focusGained) {
        _ensureIrActiveBufferOnFocus();
        _ime.syncFromState(show: false, force: true);
      }
    }

    if (oldWidget.virtualPointer != widget.virtualPointer) {
      if (oldWidget.virtualPointer?._state == this) {
        oldWidget.virtualPointer!._active = false;
        oldWidget.virtualPointer!._state = null;
      }
      widget.virtualPointer?._state = this;
    }
    if (oldWidget.contentActions != widget.contentActions) {
      if (oldWidget.contentActions?._state == this) {
        oldWidget.contentActions!._state = null;
      }
      widget.contentActions?._state = this;
    }
    if (oldWidget.nodeFactory != widget.nodeFactory) {
      _islandFactory =
          widget.nodeFactory ?? NodeFactory(typographySpec: _typographySpec);
    }
    if (oldWidget.suppressSelectionHandles != widget.suppressSelectionHandles) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _syncHandlesAndContextBar();
      });
    }
    if (oldWidget.caretViewportInsets != widget.caretViewportInsets ||
        oldWidget.viewportLazyThreshold != widget.viewportLazyThreshold ||
        scheduleAfterFrame) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _afterFrame();
      });
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _ime.updateViewId(View.of(context).viewId);
    _ime.updateKeyboardAppearance(Theme.of(context).brightness);
    _bindScrollPosition();
    MediaQuery.maybeOf(context);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _afterFrame();
    });
  }

  void _safeSetState() {
    if (!mounted || _deactivated) return;
    final phase = SchedulerBinding.instance.schedulerPhase;
    if (phase == SchedulerPhase.persistentCallbacks ||
        phase == SchedulerPhase.midFrameMicrotasks) {
      if (_deferredRebuildScheduled) return;
      _deferredRebuildScheduled = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _deferredRebuildScheduled = false;
        if (mounted && !_deactivated) setState(() {});
      });
      return;
    }
    setState(() {});
  }

  /// 手柄拖动被普通 `hide()` 或 `deactivate()` 中断时的统一延迟 IR 收敛入口：
  /// - 宿主处于停用态时标记 `_pendingIrReconcileOnActivate`，留待 `activate()` 帧后提交；
  /// - 宿主处于活跃挂载态时带代际与目标 `EditorState` 身份合并调度帧后提交，换文档时自动失效。
  void _scheduleDeferredIrReconcileOnCancel() {
    if (_deactivated) {
      _pendingIrReconcileOnActivate = true;
      return;
    }
    if (!mounted || _deferredIrReconcileScheduled) return;
    _deferredIrReconcileScheduled = true;
    final targetState = widget.state;
    final gen = ++_deferredIrCancelGen;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (gen != _deferredIrCancelGen) return;
      _deferredIrReconcileScheduled = false;
      if (!mounted || _deactivated || !identical(widget.state, targetState)) {
        return;
      }
      final before = targetState.docRevision;
      targetState.commitDeferredIrReconcile();
      _syncImeIfFocused(
        show: false,
        force: targetState.docRevision != before,
      );
      _afterFrame();
    });
    SchedulerBinding.instance.scheduleFrame();
  }

  @override
  void deactivate() {
    _deactivated = true;
    final wasHandleDragging = _handleDragging;
    _handleDragging = false;
    _handleDragPoint = null;
    _stopAutoScroll();
    _handles?.hide();
    _collapsedHandle?.hide();
    _contextBar?.hide();
    _magnifier?.hide();
    if (wasHandleDragging) {
      _pendingIrReconcileOnActivate = true;
    }
    super.deactivate();
  }

  @override
  void activate() {
    super.activate();
    _deactivated = false;
    final recoverIr = _pendingIrReconcileOnActivate;
    _pendingIrReconcileOnActivate = false;
    if (recoverIr) {
      _scheduleDeferredIrReconcileOnCancel();
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _deactivated) return;
      _afterFrame();
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) {
      resetModifierKeyTracking();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    detachModifierKeyObserver();
    if (widget.virtualPointer?._state == this) {
      widget.virtualPointer!._active = false;
      widget.virtualPointer!._state = null;
    }
    if (widget.contentActions?._state == this) {
      widget.contentActions!._state = null;
    }
    _deferredIrCancelGen++;
    _handleDragging = false;
    _handleDragPoint = null;
    _pendingIrReconcileOnActivate = false;
    _deferredIrReconcileScheduled = false;
    _handles?.dispose();
    _handles = null;
    _collapsedHandle?.hide();
    _deferredIrCancelGen++;
    _pendingIrReconcileOnActivate = false;
    _deferredIrReconcileScheduled = false;
    _contextBar?.hide();
    _magnifier?.dispose();
    _magnifier = null;
    _removeFloatingGhost();
    _autoScrollTicker?.dispose();
    _scrollPosition?.removeListener(_onScrolled);
    _scrollPosition = null;
    _viewportVirtualizer.dispose();
    _clearTopLevelEntriesCache();
    _clearIrClickFreeze();
    _activeIrQuoteGroups.dispose();
    _transientCheckNotifier.dispose();
    _disposeBlockSlices();
    _caretInfo.dispose();
    widget.state.removeListener(_onStateChanged);
    _controller.removeListener(_onSelectionControllerChanged);
    _ime.detach(clearComposing: false);
    _focusNode.removeListener(_onFocusChanged);
    // 从可能被外部共享的 FocusNode 摘除本编辑器的键盘回调。
    if (_focusNode.onKeyEvent == _editorOnKeyEvent) {
      _focusNode.onKeyEvent = null;
    }
    if (_ownsFocusNode) _focusNode.dispose();
    _controller.dispose();
    super.dispose();
  }

  // -----------------------------------------------------------------
  // 状态联动与按块视图切片
  // -----------------------------------------------------------------

  void _disposeBlockSlices() {
    for (final notifier in _blockSlices.values) {
      notifier.dispose();
    }
    _blockSlices.clear();
    _pendingAutoEditBlockIds.clear();
    _autoEditGenerations.clear();
    _builtBlockIds = const [];
    _builtBlockContainers = const [];
    _builtShowTrailingParagraph = false;
    _builtExplicitObjectTarget = null;
    _builtGridImageSel = null;
    _builtMode = null;
    _hasBuiltOnce = false;
  }

  bool _takeAutoEdit(String blockId) => _pendingAutoEditBlockIds.remove(blockId);

  List<_BlockSlice> _computeBlockSlices() {
    final state = widget.state;
    final blocks = state.blocks;
    final composingBlockId = state.hasComposing
        ? state.selection?.extent.blockId
        : null;

    final gestureDragging =
        _tapPending ||
        _irClickFrozen ||
        _handleDragging ||
        _longPressing ||
        _floatingCursor ||
        _dragBase != null;

    // 计算有序列表序号：连续同 depth 且同 ordered 的列表项顺序递增。
    final ordinals = List<int>.filled(blocks.length, 1);
    final counters = <(bool, int), int>{};
    for (var i = 0; i < blocks.length; i++) {
      final b = blocks[i];
      if (b is! TextBlock || !b.isListItem) {
        counters.clear();
        continue;
      }
      final key = (b.ordered, b.depth);
      final next = counters[key] ?? b.listStart;
      ordinals[i] = next;
      counters[key] = next + 1;
      counters.removeWhere((k, _) => k.$2 > b.depth);
    }

    final isIrMode = state.mode == EditorMode.ir;
    final hasPrimaryFocus = _focusNode.hasPrimaryFocus;
    final hasHint = widget.emptyParagraphHint != null;
    final isEmptyDoc = state.isEmptyDocument;
    final hasFocus = _focusNode.hasFocus;
    final sel = state.selection;
    final collapsedBlockId = (sel != null && sel.isCollapsed)
        ? sel.extent.blockId
        : null;

    final out = <_BlockSlice>[];
    for (var i = 0; i < blocks.length; i++) {
      final block = blocks[i];
      if (block is IslandBlock &&
          widget.state.consumeIslandEditRequest(block.id)) {
        _pendingAutoEditBlockIds.add(block.id);
        _autoEditGenerations[block.id] =
            (_autoEditGenerations[block.id] ?? 0) + 1;
      }
      final isSingleIslandSelected =
          block is IslandBlock && _isSingleIslandSelection(block.id);
      final frameSelected =
          widget.objectToolbarManaged &&
          (_explicitObjectTarget == EditorBlockTarget(block.id) ||
              (_explicitObjectTarget == null && isSingleIslandSelected));
      final EditorBlock displayBlock = block is TextBlock
          ? state.displayBlockFor(block)
          : block;
      final bool isIrActive =
          isIrMode && block is TextBlock && state.isIrActiveBlock(block.id);
      final bool hasIrSourceView =
          isIrMode &&
          block is TextBlock &&
          (isIrActive || !identical(displayBlock, block));
      final bool irActiveBlock = isIrActive && hasPrimaryFocus;
      final int? revealMarkdownAt =
          (isIrMode && hasPrimaryFocus && block is TextBlock)
          ? state.irEffectiveRevealOffsetFor(block.id, freeze: gestureDragging)
          : null;
      final showEmptyHint =
          hasHint &&
          displayBlock is TextBlock &&
          displayBlock.content.length == 0 &&
          (isEmptyDoc || (hasFocus && collapsedBlockId == block.id));
      final int? selectedImageOffset = () {
        if (sel == null ||
            sel.isCollapsed ||
            !sel.isSingleBlock ||
            sel.extent.blockId != block.id ||
            _explicitObjectTarget != null ||
            displayBlock is! TextBlock) {
          return null;
        }
        final start = math.min(sel.base.offset, sel.extent.offset);
        final end = math.max(sel.base.offset, sel.extent.offset);
        if (end != start + 1) return null;
        return displayBlock.content.atoms[start] is ImageRun ? start : null;
      }();
      out.add(
        _BlockSlice(
          block: displayBlock,
          textBlockMargins: editorTextBlockMargins(
            blocks,
            i,
            _lastBaseStyle?.fontSize ?? _typographySpec.baseFontSize,
          ),
          documentOrder: i,
          composing: block.id == composingBlockId
              ? state.composing
              : TextRange.empty,
          revealMarkdownAt: revealMarkdownAt,
          syntaxHighlight: isIrMode,
          irActiveBlock: irActiveBlock,
          hideUnrevealedDelimiters: hasIrSourceView,
          irVisualRevision: hasIrSourceView ? state.irVisualRevision : 0,
          listMarkerOrdinal: ordinals[i],
          frameSelected: frameSelected,
          isSingleIslandSelected: isSingleIslandSelected,
          showEmptyHint: showEmptyHint,
          selectedImageOffset: selectedImageOffset,
          gridSelectedIndex: _gridImageSel?.$1 == block.id
              ? _gridImageSel!.$2
              : null,
          autoEditGen: _autoEditGenerations[block.id] ?? 0,
        ),
      );
    }
    return out;
  }

  void _clearTopLevelEntriesCache() {
    _cachedEntriesState = null;
    _cachedEntriesBlocks = null;
    _cachedEntriesEffectiveWidth = null;
    _cachedEntriesFontSize = null;
    _cachedEntriesLineHeight = null;
    _cachedTopLevelEntries = null;
  }

  List<ViewportTopLevelEntry> _getViewportTopLevelEntries(
    EditorState state, {
    required TextStyle baseStyle,
    required double? viewportWidth,
  }) {
    final blocks = state.blocks;
    final effectiveWidth = effectiveViewportContentWidth(viewportWidth);
    final fontSize = baseStyle.fontSize;
    final lineHeight = baseStyle.height;
    final cached = _cachedTopLevelEntries;
    if (cached != null &&
        identical(_cachedEntriesState, state) &&
        identical(_cachedEntriesBlocks, blocks) &&
        _cachedEntriesEffectiveWidth == effectiveWidth &&
        _cachedEntriesFontSize == fontSize &&
        _cachedEntriesLineHeight == lineHeight) {
      return cached;
    }
    final built = buildViewportTopLevelEntries(
      blocks,
      baseStyle: baseStyle,
      typographySpec: _typographySpec,
      viewportWidth: viewportWidth,
    );
    _cachedEntriesState = state;
    _cachedEntriesBlocks = blocks;
    _cachedEntriesEffectiveWidth = effectiveWidth;
    _cachedEntriesFontSize = fontSize;
    _cachedEntriesLineHeight = lineHeight;
    _cachedTopLevelEntries = built;
    return built;
  }

  Set<String> _syncBlockSlices({required bool notify}) {
    _syncActiveIrQuoteGroups(notify: notify);
    final slices = _computeBlockSlices();
    final liveIds = <String>{};
    final modifiedBlockIds = <String>{};
    for (final slice in slices) {
      final id = slice.block.id;
      liveIds.add(id);
      final existing = _blockSlices[id];
      if (existing != null) {
        if (existing.value.block != slice.block ||
            existing.value.textBlockMargins != slice.textBlockMargins) {
          modifiedBlockIds.add(id);
        }
        existing.update(slice, notify: notify);
      } else {
        _blockSlices[id] = _BlockSliceNotifier(slice);
      }
    }
    if (notify) {
      if (modifiedBlockIds.isNotEmpty &&
          _viewportVirtualizer.isActive &&
          _lastBaseStyle != null) {
        final pinned = _collectPinnedViewportTargets();
        final viewportChanged = _viewportVirtualizer.refreshModifiedBlocks(
          blocks: widget.state.blocks,
          modifiedBlockIds: modifiedBlockIds,
          baseStyle: _lastBaseStyle!,
          typographySpec: _typographySpec,
          viewportWidth: _lastViewportWidth,
          pinnedBlockIds: pinned.blockIds,
          pinnedContainerGroupIds: pinned.containerGroupIds,
          notify: true,
        );
        if (viewportChanged && !_stateAfterFrameScheduled) {
          _stateAfterFrameScheduled = true;
          WidgetsBinding.instance.addPostFrameCallback((_) {
            _stateAfterFrameScheduled = false;
            _afterFrame();
          });
          SchedulerBinding.instance.scheduleFrame();
        }
      }
      if (widget.transientBlockBuilder != null) {
        _transientCheckNotifier.notify();
      }
      return modifiedBlockIds;
    }
    final removed = _blockSlices.keys
        .where((id) => !liveIds.contains(id))
        .toList();
    for (final id in removed) {
      _blockSlices.remove(id)?.dispose();
      _pendingAutoEditBlockIds.remove(id);
      _autoEditGenerations.remove(id);
      _blockKeys.remove(id);
      _islandKeys.remove(id);
      _gridKeys.remove(id);
    }
    final state = widget.state;
    final nextBlocks = state.blocks;
    // 对照旧新稳定 block.id 识别块数缩减与被换占的槽位，同步裁剪编辑器 chunk 0 逻辑块表。
    if (_hasBuiltOnce) {
      final prevIds = _builtBlockIds;
      final minLen = math.min(prevIds.length, nextBlocks.length);
      Set<int>? invalidatedOrders;
      for (var i = 0; i < minLen; i++) {
        if (prevIds[i] != nextBlocks[i].id) {
          (invalidatedOrders ??= <int>{}).add(i);
        }
      }
      if (nextBlocks.length < prevIds.length || invalidatedOrders != null) {
        _controller.registry.pruneChunkLogical(
          0,
          nextBlocks.length,
          invalidatedOrders: invalidatedOrders,
        );
      }
    }
    _builtBlockIds = [for (final b in nextBlocks) b.id];
    _builtBlockContainers = [for (final b in nextBlocks) b.containers];
    _builtShowTrailingParagraph =
        widget.showTrailingParagraph && !state.endsWithBlankLine;
    _builtExplicitObjectTarget = _explicitObjectTarget;
    _builtGridImageSel = _gridImageSel;
    _builtMode = state.mode;
    _hasBuiltOnce = true;
    return modifiedBlockIds;
  }

  bool _needsFullRebuildForStateChange() {
    if (!_hasBuiltOnce) return true;
    final state = widget.state;
    final blocks = state.blocks;
    if (blocks.length != _builtBlockIds.length) return true;
    if (state.mode != _builtMode) return true;
    if (_explicitObjectTarget != _builtExplicitObjectTarget) return true;
    if (_gridImageSel != _builtGridImageSel) return true;
    final showTrailing =
        widget.showTrailingParagraph && !state.endsWithBlankLine;
    if (showTrailing != _builtShowTrailingParagraph) return true;
    for (var i = 0; i < blocks.length; i++) {
      final block = blocks[i];
      if (block.id != _builtBlockIds[i]) return true;
      if (!listEquals(block.containers, _builtBlockContainers[i])) return true;
      if (!_blockSlices.containsKey(block.id)) return true;
    }
    return false;
  }

  void _scheduleOrSyncBlockSlices() {
    if (!mounted || _deactivated) return;
    final phase = SchedulerBinding.instance.schedulerPhase;
    if (phase == SchedulerPhase.persistentCallbacks ||
        phase == SchedulerPhase.midFrameMicrotasks) {
      if (_deferredSliceSyncScheduled) return;
      _deferredSliceSyncScheduled = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _deferredSliceSyncScheduled = false;
        if (!mounted || _deactivated) return;
        if (_needsFullRebuildForStateChange()) {
          _safeSetState();
        } else {
          _syncBlockSlices(notify: true);
        }
      });
      return;
    }
    _syncBlockSlices(notify: true);
  }

  void _onStateChanged() {
    if (!mounted || _deactivated) return;
    // Android 护栏：外部非平台编辑触发选区变更时，主动清理残留的 composing 态。
    final selectionChanged = widget.state.selection != _lastObservedSelection;
    _lastObservedSelection = widget.state.selection;
    if (defaultTargetPlatform == TargetPlatform.android &&
        !_ime.isApplyingPlatformUpdate &&
        selectionChanged &&
        widget.state.hasComposing) {
      widget.state.updateComposing(TextRange.empty);
      return;
    }
    final explicit = _explicitObjectTarget;
    if (explicit != null) {
      final object = resolveEditorObject(widget.state, explicit);
      if (object == null || object.selection != widget.state.selection) {
        _explicitObjectTarget = null;
      }
    }
    final gridSelection = _gridImageSel;
    final selectedImage = _lastGridImageSel?.image;
    if (gridSelection != null && selectedImage != null) {
      final index = widget.state.indexOfBlock(gridSelection.$1);
      final block = index < 0 ? null : widget.state.blocks[index];
      if (block is IslandBlock && block.node is ImageGridNode) {
        final images = (block.node as ImageGridNode).images;
        final moved = images.indexWhere(
          (image) => identical(image, selectedImage),
        );
        if (moved >= 0) {
          _gridImageSel = (gridSelection.$1, moved);
        } else if (gridSelection.$2 >= images.length ||
            images[gridSelection.$2].src != selectedImage.src) {
          _setGridImageSelection(null);
        }
      }
    }
    if (kDebugMode) _editFrameWatch = Stopwatch()..start();
    if (_ime.isApplyingPlatformUpdate) {
      _clearIrClickFreeze();
      _clearDesktopSelectionFormatBar();
      widget.onEditingActivity?.call();
      _dismissTouchSelection();
      _magnifier?.hide();
      _controller.selection = null;
    }
    if (!_ime.isApplyingPlatformUpdate &&
        _dragBase == null &&
        !_longPressing &&
        !_handleDragging &&
        !_floatingCursor &&
        !widget.state.hasPendingIslandEdit &&
        _focusNode.hasPrimaryFocus) {
      _ime.syncFromState(show: false);
    }
    final baseStyle = _lastBaseStyle;
    if (baseStyle != null) {
      _ensureCaretLineHeight(baseStyle);
    }
    if (_needsFullRebuildForStateChange()) {
      _safeSetState();
    } else {
      _scheduleOrSyncBlockSlices();
      // 长文虚拟化下同步强制常驻集，使跳转至离屏块的光标/选区在本帧即刻挂载。
      _syncViewportPinnedState();
    }
    if (!_stateAfterFrameScheduled) {
      _stateAfterFrameScheduled = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _stateAfterFrameScheduled = false;
        _afterFrame();
      });
      SchedulerBinding.instance.scheduleFrame();
    }
  }

  /// 主编辑器获焦且选区折叠在文本块时，确保 IR 模式补建/激活活跃源缓冲。
  void _ensureIrActiveBufferOnFocus() {
    if (widget.state.mode != EditorMode.ir) return;
    if (_pendingImageTap != null ||
        _tapPending ||
        _gridImageSel != null ||
        _explicitObjectTarget != null) {
      return;
    }
    final sel = widget.state.selection;
    if (sel == null || !sel.isCollapsed) return;
    if (widget.state.textBlockById(sel.extent.blockId) == null) return;
    widget.state.updateSelection(sel);
  }

  /// 首次聚焦无选区时的安全初始落点：末块为文本块直接落尾；末块为孤岛时禁止折叠落岛，
  /// 优先落最近邻文本块末尾，无文本块兜底整选该孤岛 `0..1`。
  EditorSelection? _initialFocusSelection() {
    final blocks = widget.state.blocks;
    if (blocks.isEmpty) return null;
    final last = blocks.last;
    if (last is TextBlock) {
      return EditorSelection.collapsed(
        EditorPosition(
          blockId: last.id,
          offset: _displayBlockSelectionLength(last),
        ),
      );
    }
    for (var i = blocks.length - 2; i >= 0; i--) {
      final candidate = blocks[i];
      if (candidate is TextBlock) {
        return EditorSelection.collapsed(
          EditorPosition(
            blockId: candidate.id,
            offset: _displayBlockSelectionLength(candidate),
          ),
        );
      }
    }
    return EditorSelection(
      base: EditorPosition(blockId: last.id, offset: 0),
      extent: EditorPosition(blockId: last.id, offset: 1),
    );
  }

  void _onFocusChanged() {
    final primary = _focusNode.hasPrimaryFocus;
    if (primary) {
      if (!_hasHadPrimaryFocus &&
          widget.state.selection == null &&
          _gridImageSel == null &&
          _explicitObjectTarget == null) {
        final initial = _initialFocusSelection();
        if (initial != null) {
          widget.state.updateSelection(initial);
        }
      } else {
        _ensureIrActiveBufferOnFocus();
      }
      _hasHadPrimaryFocus = true;
      _ime.syncFromState();
    } else if (_hadPrimaryFocus) {
      _clearIrClickFreeze();
      _clearDesktopSelectionFormatBar();
      _ime.detach();
      _caretReveal.reset();
      widget.state.flushIrActiveBlock();
      widget.state.sealHistory();
    }
    _hadPrimaryFocus = primary;
    _safeSetState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _afterFrame());
  }

  /// 帧后：同步视口虚拟化校准、镜像选区给高亮层、重算光标矩形并回喂 IME 几何。
  void _afterFrame() {
    if (!mounted || _deactivated) return;
    final w = _editFrameWatch;
    if (w != null) {
      _editFrameWatch = null;
      w.stop();
      if (w.elapsedMilliseconds > 8) {
        debugPrint(
          '[EditorPerf] edit frame ${w.elapsedMilliseconds}ms '
          '(blocks=${widget.state.blocks.length})',
        );
      }
    }

    // 长文模式下利用本帧真实布局结果校准视口窗口与滚动基准偏移。
    _calibrateViewportFromLayout(notify: true);

    final imageSelection = _computeImageAtomSelection();
    _controller.outlineSelection = imageSelection != null;
    _controller.selection =
        (_focusNode.hasPrimaryFocus || imageSelection != null) &&
            _explicitObjectTarget == null
        ? _toDocumentSelection(widget.state.selection)
        : null;

    final baseStyle = _lastBaseStyle;
    if (baseStyle != null) {
      _ensureCaretLineHeight(baseStyle);
    }
    final newCaret = _computeLocalCaretRect();
    final alwaysVisible = widget.state.hasComposing || _floatingCursor;
    final caretLayoutChanged = newCaret != _caretInfo.value.$1;
    if (caretLayoutChanged || alwaysVisible != _caretInfo.value.$3) {
      _caretInfo.value = (
        newCaret,
        widget.state.docRevision + widget.state.irVisualRevision,
        alwaysVisible,
      );
    }

    final rootBox = _rootKey.currentContext?.findRenderObject();
    if (newCaret != null && rootBox is RenderBox && rootBox.hasSize) {
      final composingRect = _computeLocalComposingRect(rootBox);
      _ime.updateEditableGeometry(
        size: rootBox.size,
        transform: rootBox.getTransformTo(null),
        caretRect: newCaret,
        composingRect: composingRect,
      );
      final caretGlobal =
          rootBox.localToGlobal(newCaret.topLeft) & newCaret.size;
      widget.onCaretRectChanged?.call(caretGlobal);
      _ensureCaretVisible(caretGlobal, layoutChanged: caretLayoutChanged);
      _notifyLinkCaret();
    } else if (newCaret == null) {
      widget.onCaretRectChanged?.call(null);
      _notifyLinkCaret();
    }

    final imgSel = imageSelection;
    if (imgSel != _lastImageAtomSel) {
      _lastImageAtomSel = imgSel;
      widget.onImageAtomSelectionChanged?.call(imgSel);
    }

    if (widget.onIslandSelected != null) {
      final islSel = _computeIslandSelection();
      if (islSel != _lastIslandSel) {
        _lastIslandSel = islSel;
        widget.onIslandSelected!(islSel);
      }
    }

    final gsel = _gridImageSel;
    if (gsel != null) {
      final blockIdx = widget.state.indexOfBlock(gsel.$1);
      final stillIsland =
          blockIdx >= 0 &&
          widget.state.blocks[blockIdx] is IslandBlock &&
          (widget.state.blocks[blockIdx] as IslandBlock).node is ImageGridNode;
      final imagesLen = stillIsland
          ? ((widget.state.blocks[blockIdx] as IslandBlock).node
                    as ImageGridNode)
                .images
                .length
          : 0;
      final selectionMoved = widget.state.selection != _gridSelBaseline;
      if (!stillIsland || gsel.$2 >= imagesLen || selectionMoved) {
        _setGridImageSelection(null);
      }
    }

    final currentGrid = _gridImageSel;
    if (currentGrid != null) {
      final snapshot = _gridKeys[currentGrid.$1]?.currentState?.selectionFor(
        currentGrid.$2,
      );
      if (snapshot != null && snapshot != _lastGridImageSel) {
        _lastGridImageSel = snapshot;
        widget.onGridImageSelectionChanged?.call(snapshot);
      }
    } else if (_lastGridImageSel != null) {
      _lastGridImageSel = null;
      widget.onGridImageSelectionChanged?.call(null);
    }

    final objectSelection = _computeObjectSelection();
    if (objectSelection != _lastObjectSelection) {
      _lastObjectSelection = objectSelection;
      widget.onObjectSelectionChanged?.call(objectSelection);
    }
    _notifyDesktopSelectionFormatBar(objectSelection: objectSelection);
    _syncHandlesAndContextBar();
  }

  /// 编辑器键盘处理器（保持实例成员方法，确保 dispose/didUpdateWidget 精确比对摘除）。
  KeyEventResult _editorOnKeyEvent(FocusNode node, KeyEvent event) =>
      _handleEditorKeyEvent(node, event);

  // -----------------------------------------------------------------
  // 块与编辑器视图构建
  // -----------------------------------------------------------------

  Widget _buildNormalBlockContent(
    BuildContext context,
    _BlockSlice slice,
    TextStyle baseStyle,
  ) {
    final block = slice.block;
    // 支持点编号编辑的宿主已在行内呈现脚注，文末定义仅供语义树回写。
    if (block is IslandBlock &&
        block.node is FootnotesSectionNode &&
        widget.state.onFootnoteInput != null &&
        widget.onAtomTap != null) {
      return const SizedBox.shrink();
    }
    final i = slice.documentOrder;

    Widget buildBlockBody() {
      // 表格孤岛 + 宿主接了 onTableEdited：单元格级原位编辑网格。
      if (block is IslandBlock &&
          block.node is TableNode &&
          widget.onTableEdited != null) {
        return Padding(
          key: ValueKey('blk_${block.id}'),
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: EditorTableGrid(
            key: _islandKeys.putIfAbsent(block.id, GlobalKey.new),
            node: block.node as TableNode,
            tableId: block.id,
            structureControlsBuilder: widget.tableStructureControlsBuilder,
            onStructureMenuRequested:
                widget.onTableStructureMenuRequested == null
                ? null
                : (row, anchor) => widget.onTableStructureMenuRequested!(
                    block.id,
                    row,
                    anchor,
                  ),
            onEditingContextChanged: widget.onTableContextChanged == null
                ? null
                : (value) {
                    if (value != null) {
                      _contextTableId = block.id;
                      _syncViewportPinnedState();
                      widget.onTableContextChanged!(value);
                    } else if (_contextTableId == block.id) {
                      _contextTableId = null;
                      _syncViewportPinnedState();
                      widget.onTableContextChanged!(null);
                    }
                  },
            commitEditing: widget.onTableCommit == null
                ? null
                : (markdown) => widget.onTableCommit!(block, markdown),
            autoEdit: _takeAutoEdit(block.id),
            editRequestGeneration: slice.autoEditGen,
            onEditingRectChanged: (geometry) =>
                _onTableEditingRectChanged(block.id, geometry),
            onExitTable: () => _exitIslandToParagraph(block.id, after: false),
            onExitTableAfter: () =>
                _exitIslandToParagraph(block.id, after: true),
            onUndoExhausted: _handleIslandUndoExhausted,
            onContextMenu: widget.objectToolbarManaged
                ? _requestObjectMenu
                : null,
            onChanged: (md) => widget.onTableEdited!(block, md),
            onNodeChanged: (node) =>
                widget.state.updateIslandNode(block.id, node),
            selected:
                !widget.objectToolbarManaged && slice.isSingleIslandSelected,
            onSelectRequest: () => _selectObject(EditorBlockTarget(block.id)),
          ),
        );
      }
      // 复杂孤岛（公式 / Mermaid / 原始 HTML）：原地预览与高亮源码双态切换。
      if (block is IslandBlock &&
          widget.onPreviewSourceCommit != null &&
          isPreviewSourceIslandNode(block.node)) {
        final source =
            widget.previewSourceExtractor?.call(block) ??
            serializeIslandNode(block.node);
        final autoEdit =
            _takeAutoEdit(block.id) ||
            isEmptyPreviewSourceNode(block.node) ||
            source.trim().isEmpty;
        return Padding(
          key: ValueKey('blk_${block.id}'),
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: EditorPreviewSourceBlock(
            key: _islandKeys.putIfAbsent(block.id, GlobalKey.new),
            source: source,
            title: previewSourceTitleForNode(block.node),
            language: previewSourceLanguageForNode(block.node),
            previewChild: _islandFactory.build(context, block.node),
            interactivePreview:
                block.node is CodeBlockNode &&
                (block.node as CodeBlockNode).isDiagram &&
                _islandFactory.codeBlockBuilder != null,
            draftPreviewBuilder: (draft) =>
                widget.draftPreviewBuilder?.call(block, draft),
            onCommit: (nextSource) =>
                widget.onPreviewSourceCommit!(block, nextSource),
            selected:
                !widget.objectToolbarManaged && slice.isSingleIslandSelected,
            autoEdit: autoEdit,
            editRequestGeneration: slice.autoEditGen,
            onSelectRequest: () => _selectObject(EditorBlockTarget(block.id)),
            onContextMenu:
                (widget.onObjectContextMenuRequest == null &&
                    widget.onObjectMenuRequested == null)
                ? null
                : _requestObjectMenu,
            onSecondaryMenu: (position) =>
                _secondaryObjectMenu(EditorBlockTarget(block.id), position),
            onExitBefore: () => _exitIslandToParagraph(block.id, after: false),
            onExitAfter: () => _exitIslandToParagraph(block.id, after: true),
            onUndoExhausted: _handleIslandUndoExhausted,
            onEditingRectChanged: (rect) =>
                _onCodeEditingRectChanged(block.id, rect),
            highlightBuilder: _islandFactory.codeBlockHighlighter,
          ),
        );
      }
      // 代码块孤岛：原位代码编辑组件（mermaid 保持图表孤岛路径）。
      if (block is IslandBlock &&
          block.node is CodeBlockNode &&
          !isPreviewSourceIslandNode(block.node) &&
          widget.onCodeBlockEdited != null) {
        return Padding(
          key: ValueKey('blk_${block.id}'),
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: EditorCodeBlock(
            key: _islandKeys.putIfAbsent(block.id, GlobalKey.new),
            node: block.node as CodeBlockNode,
            onContextMenu: widget.objectToolbarManaged
                ? _requestObjectMenu
                : null,
            onChanged: (code, lang) =>
                widget.onCodeBlockEdited!(block, code, lang),
            onExitCodeBlockBefore: () =>
                _exitIslandToParagraph(block.id, after: false),
            onExitCodeBlock: () =>
                _exitIslandToParagraph(block.id, after: true),
            onUndoExhausted: _handleIslandUndoExhausted,
            onEditingRectChanged: (rect) =>
                _onCodeEditingRectChanged(block.id, rect),
            selected:
                !widget.objectToolbarManaged && slice.isSingleIslandSelected,
            autoEdit: _takeAutoEdit(block.id),
            editRequestGeneration: slice.autoEditGen,
            highlightBuilder: _islandFactory.codeBlockHighlighter,
            onSelectRequest: () => _selectObject(EditorBlockTarget(block.id)),
          ),
        );
      }
      return Padding(
        key: ValueKey('blk_${block.id}'),
        padding: block is TextBlock && block.isHeading
            ? EdgeInsets.zero
            : slice.textBlockMargins ?? const EdgeInsets.symmetric(vertical: 4),
        child: switch (block) {
          final TextBlock tb => EditableParagraph(
            key: ValueKey(tb.id),
            block: tb,
            documentOrder: i,
            baseStyle: baseStyle,
            typographySpec: _typographySpec,
            headingMargins: slice.textBlockMargins,
            composing: slice.composing,
            revealMarkdownAt: slice.revealMarkdownAt,
            syntaxHighlight: slice.syntaxHighlight,
            irActiveBlock: slice.irActiveBlock,
            showIrHeadingPrefix: widget.showIrHeadingPrefix,
            hideUnrevealedDelimiters: slice.hideUnrevealedDelimiters,
            listMarkerOrdinal: slice.listMarkerOrdinal,
            selectedImageOffset: slice.selectedImageOffset,
            imageContentBuilder: _islandFactory.imageContentBuilder == null
                ? null
                : (ctx, img, total) => MouseRegion(
                    cursor: SystemMouseCursors.click,
                    child: _islandFactory.imageContentBuilder!(ctx, img, total),
                  ),
            emojiImageBuilder: _islandFactory.emojiImageBuilder,
          ),
          final IslandBlock ib => EditorIsland(
            key: _islandKeys.putIfAbsent(ib.id, GlobalKey.new),
            node: ib.node,
            nodeFactory: _islandFactory,
            selected:
                !widget.objectToolbarManaged && slice.isSingleIslandSelected,
            showInsertHandles: !widget.objectToolbarManaged,
            onContextMenu:
                (widget.onObjectContextMenuRequest == null &&
                    widget.onObjectMenuRequested == null)
                ? null
                : _requestObjectMenu,
            onSecondaryMenu: (position) =>
                _secondaryObjectMenu(EditorBlockTarget(ib.id), position),
            onTapSelect: () => _selectObject(EditorBlockTarget(ib.id)),
            onEditRequest: widget.onIslandEditRequest == null
                ? null
                : () => widget.onIslandEditRequest!(ib),
            onInsertParagraph: ({required bool before}) {
              final idx = widget.state.indexOfBlock(ib.id);
              if (idx < 0) return;
              widget.state.placeCaretBesideObject(ib.id, after: !before);
              _focusNode.requestFocus();
              _ime.syncFromState();
            },
            contentOverride: ib.node is ImageGridNode
                ? EditorImageGrid(
                    key: _gridKeys.putIfAbsent(
                      ib.id,
                      () => GlobalKey<EditorImageGridState>(),
                    ),
                    onSecondaryMenu: widget.onObjectMenuRequested == null
                        ? null
                        : (image, position) => _secondaryObjectMenu(
                            EditorGridImageTarget(
                              ib.id,
                              image.imageIndex,
                              image.image.src,
                            ),
                            position,
                          ),
                    node: ib.node as ImageGridNode,
                    onAddImages: widget.onAddGridImages == null
                        ? null
                        : () => widget.onAddGridImages!(ib.id),
                    addingImages: widget.addingImageGrids.contains(ib.id),
                    pendingUploads:
                        widget.gridPendingUploadsBuilder?.call(
                          context,
                          ib.id,
                        ) ??
                        const [],
                    controlSurfaceBuilder: widget.gridControlSurfaceBuilder,
                    onImageMenu: widget.onObjectMenuRequested == null
                        ? null
                        : (image, anchor) {
                            _setGridImageSelection(image);
                            if (widget.onObjectMenuRequested != null) {
                              widget.onObjectMenuRequested!(
                                EditorObjectMenuRequest(
                                  target: EditorGridImageTarget(
                                    ib.id,
                                    image.imageIndex,
                                    image.image.src,
                                  ),
                                  globalAnchorRect: anchor,
                                  transient: true,
                                ),
                              );
                            } else {
                              _requestObjectMenu();
                            }
                          },
                    islandId: ib.id,
                    showSelectionControls: !widget.objectToolbarManaged,
                    onContextMenu:
                        widget.onObjectMenuRequested != null ||
                            widget.onObjectContextMenuRequest != null
                        ? _requestObjectMenu
                        : null,
                    onSelectGrid: widget.objectToolbarManaged
                        ? () {
                            _selectObject(EditorBlockTarget(ib.id));
                            _requestObjectMenu();
                          }
                        : null,
                    nodeFactory: _islandFactory,
                    selectedIndex: slice.gridSelectedIndex,
                    onImageTap: _setGridImageSelection,
                    onImageOpen: (sel) =>
                        widget.onGridImageOpenRequest?.call(sel),
                    onModeChange: (mode) =>
                        setImageGridMode(widget.state, ib.id, mode),
                    onRemoveGrid: () => removeImageGrid(widget.state, ib.id),
                    onRemoveImage: (index) =>
                        removeImageFromGrid(widget.state, ib.id, index),
                    onMoveImageOut: (index) =>
                        moveImageOutsideGrid(widget.state, ib.id, index),
                    onAltChanged: (index, alt) =>
                        _setGridImageAlt(ib.id, index, alt),
                    onReorder: (from, to) => _onGridReorder(ib.id, from, to),
                  )
                : null,
          ),
        },
      );
    }

    final content = buildBlockBody();
    if (block is! IslandBlock) return content;
    return SelectableObjectBlock(
      key: ValueKey('blk_${block.id}'),
      documentOrder: i,
      text: '\uFFFC',
      isolateChildren: true,
      paintSelection: !slice.isSingleIslandSelected,
      child: content,
    );
  }

  Widget _buildBlockFrame(
    BuildContext context,
    _BlockSlice slice,
    TextStyle baseStyle,
    Widget content,
  ) {
    final block = slice.block;
    return EditorObjectFrame(
      onLayout: _scheduleLayoutGeometry,
      key: _blockKeys.putIfAbsent(block.id, GlobalKey.new),
      selected: slice.frameSelected,
      child: Stack(
        fit: StackFit.passthrough,
        clipBehavior: Clip.none,
        children: [
          content,
          if (slice.showEmptyHint && block is TextBlock)
            Positioned.fill(
              child: IgnorePointer(
                child: Padding(
                  padding: EdgeInsets.only(
                    top: slice.textBlockMargins?.top ?? 4,
                    left: block.isListItem
                        ? (baseStyle.fontSize ?? 16) * 1.5 * (block.depth + 1)
                        : 0,
                  ),
                  child: Align(
                    alignment: Alignment.topLeft,
                    child: KeyedSubtree(
                      key: widget.emptyParagraphHintKey,
                      child: Text(
                        widget.emptyParagraphHint!,
                        key: const ValueKey('editor-empty-paragraph-hint'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style:
                            (block.isHeading
                                    ? FluxdoRenderStyle.of(
                                        Theme.of(context),
                                      ).applyHeading(
                                        headingStyleFor(
                                          baseStyle,
                                          block.headingLevel,
                                          typographySpec: _typographySpec,
                                        ),
                                      )
                                    : baseStyle)
                                .copyWith(
                                  color: Theme.of(context).colorScheme.outline,
                                ),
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

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) =>
        _buildEditor(context, constraints.maxWidth),
  );

  Widget _buildEditor(BuildContext context, double width) {
    assert(() {
      debugFluxdoEditorBuildCount++;
      return true;
    }());
    _parentBuildEpoch++;
    final state = widget.state;
    final spec = widget.typographySpec ?? FluxdoTypographySpec.forWidth(width);
    if (_typographySpec != spec) {
      _typographySpec = spec;
      _clearTopLevelEntriesCache();
      if (widget.nodeFactory == null) {
        _islandFactory = NodeFactory(typographySpec: spec);
      }
    }
    final baseStyle = spec.resolveThemedBodyStyle(
      Theme.of(context),
      baseStyle: widget.baseTextStyle,
    );
    _lastBaseStyle = baseStyle;
    _ensureCaretLineHeight(baseStyle);
    final modifiedBlockIds = _syncBlockSlices(notify: false);

    final buildEpoch = _parentBuildEpoch;
    Widget buildBlock(int i) {
      final block = state.blocks[i];
      final notifier = _blockSlices[block.id]!;
      return _BlockSlot(
        key: ValueKey('blk_slot_${block.id}'),
        sliceNotifier: notifier,
        transientCheckNotifier: _transientCheckNotifier,
        transientBlockBuilder: widget.transientBlockBuilder,
        baseStyle: baseStyle,
        parentBuildEpoch: buildEpoch,
        normalContentBuilder: (context, slice) =>
            _buildNormalBlockContent(context, slice, baseStyle),
        frameBuilder: (context, slice, content) =>
            _buildBlockFrame(context, slice, baseStyle, content),
      );
    }

    /// 递归分组构建 `[from, to)` 内容器栈深度 [level] 上的块与容器壳。
    List<Widget> buildLevel(int from, int to, int level) {
      final out = <Widget>[];
      var i = from;
      while (i < to) {
        final b = state.blocks[i];
        final frames = b.containers;
        if (frames.length > level) {
          final frame = frames[level];
          final runStart = i;
          while (i < to) {
            final c = state.blocks[i];
            final cf = c.containers;
            if (cf.length > level && cf[level] == frame) {
              i++;
            } else {
              break;
            }
          }
          final shellChildren = buildLevel(runStart, i, level + 1);
          final target = EditorContainerTarget(
            state.blocks[runStart].id,
            frame.groupId,
          );
          final shellContextMenu = widget.onObjectSelectionChanged == null
              ? null
              : () {
                  _selectObject(target);
                  _requestObjectMenu();
                };
          // 右键已有明确的对象和坐标，无需等待选区工具栏在下一帧挂载。
          final secondaryTap = widget.onObjectMenuRequested == null
              ? null
              : (TapUpDetails details) =>
                    _secondaryObjectMenu(target, details.globalPosition);
          final shellTitleTap =
              widget.onContainerTitleEdit != null &&
                  (frame is DetailsFrame || frame is CalloutFrame)
              ? () => widget.onContainerTitleEdit!(frame)
              : null;
          final shellWidget = frame is QuoteFrame
              ? ListenableBuilder(
                  listenable: _activeIrQuoteGroups,
                  builder: (context, child) => EditorContainerShell(
                    frame: frame,
                    irActiveQuote: _activeIrQuoteGroups.value.contains(
                      frame.groupId,
                    ),
                    onContextMenu: shellContextMenu,
                    onSecondaryTapUp: secondaryTap,
                    onTitleTap: shellTitleTap,
                    children: shellChildren,
                  ),
                )
              : EditorContainerShell(
                  frame: frame,
                  excerptLabel: widget.excerptLabel,
                  tocLabel: widget.tocLabel,
                  onContextMenu: shellContextMenu,
                  onSecondaryTapUp: secondaryTap,
                  onTitleTap: shellTitleTap,
                  children: shellChildren,
                );
          out.add(
            Padding(
              key: ValueKey(
                'shell_${frame.groupId}_${state.blocks[runStart].id}_$level',
              ),
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: EditorObjectFrame(
                onLayout: _scheduleLayoutGeometry,
                key: _containerKeys.putIfAbsent((
                  frame.groupId,
                  state.blocks[runStart].id,
                ), GlobalKey.new),
                selected:
                    _explicitObjectTarget is EditorContainerTarget &&
                    (_explicitObjectTarget as EditorContainerTarget).groupId ==
                        frame.groupId &&
                    resolveEditorObject(state, _explicitObjectTarget!)?.start ==
                        runStart,
                child: shellWidget,
              ),
            ),
          );
          continue;
        }
        out.add(buildBlock(i));
        i++;
      }
      return out;
    }

    // 顶层项数量未超阈值时零开销直通构建；超阈值时启用长文视口级惰性虚拟化。
    final mqSize = MediaQuery.maybeSizeOf(context);
    _lastViewportWidth = width;
    final topLevelEntries = _getViewportTopLevelEntries(
      state,
      baseStyle: baseStyle,
      viewportWidth: width,
    );
    final List<Widget> children;
    if (topLevelEntries.length <= widget.viewportLazyThreshold) {
      _viewportVirtualizer.deactivate();
      children = buildLevel(0, state.blocks.length, 0);
    } else {
      final pos = _scrollPosition;
      final hasVerticalScroll = pos != null && pos.axis == Axis.vertical;
      final fallbackViewportHeight =
          hasVerticalScroll && pos.hasViewportDimension
          ? pos.viewportDimension
          : (mqSize?.height ?? 800.0);
      final currentScrollPixels = hasVerticalScroll && pos.hasPixels
          ? pos.pixels
          : 0.0;
      final pinned = _collectPinnedViewportTargets();
      _viewportVirtualizer.syncEntries(
        entries: topLevelEntries,
        pinnedBlockIds: pinned.blockIds,
        pinnedContainerGroupIds: pinned.containerGroupIds,
        fallbackViewportHeight: fallbackViewportHeight,
        currentScrollPixels: currentScrollPixels,
        invalidatedBlockIds: modifiedBlockIds,
        notify: false,
      );
      children = [
        for (final entry in topLevelEntries)
          EditorViewportLazyItem(
            key: ValueKey('lazy_${entry.itemKey}'),
            itemKey: entry.itemKey,
            mountListenable: _viewportVirtualizer.mountListenableFor(
              entry.itemKey,
            ),
            placeholderHeight: () => _viewportVirtualizer.heightFor(
              entry.itemKey,
              fallback: entry.estimatedHeight,
            ),
            onMeasuredHeight: _onViewportItemMeasured,
            builder: (context) {
              if (entry.endBlockIndex > widget.state.blocks.length) {
                return const SizedBox.shrink();
              }
              return entry.topContainerGroupId == null
                  ? buildBlock(entry.startBlockIndex)
                  : buildLevel(
                      entry.startBlockIndex,
                      entry.endBlockIndex,
                      0,
                    ).single;
            },
          ),
      ];
    }

    if (widget.showTrailingParagraph) {
      // 标记所有段落与容器的实际底边。长文末尾留出一个可点区域，
      // 短文的整片剩余留白都可以续写。已有空行时不额外垫高。
      children.add(
        SizedBox(
          key: _documentEndKey,
          height: _builtShowTrailingParagraph ? kMinInteractiveDimension : 0,
          child: _builtShowTrailingParagraph
              ? Semantics(
                  key: const ValueKey('editor-trailing-paragraph'),
                  button: true,
                  label: '继续输入',
                  onTap: _continueAfterDocument,
                )
              : null,
        ),
      );
    }

    final gestureSettings = MediaQuery.maybeGestureSettingsOf(context);
    final content = Focus(
      focusNode: _focusNode,
      autofocus: widget.autofocus,
      onKeyEvent: _editorOnKeyEvent,
      child: MouseRegion(
        cursor: SystemMouseCursors.text,
        child: RawGestureDetector(
          behavior: HitTestBehavior.opaque,
          gestures: _buildEditorGestures(gestureSettings),
          child: SelectionScope(
            controller: _controller,
            child: Stack(
              key: _rootKey,
              clipBehavior: Clip.none,
              children: [
                Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: children,
                ),
                ValueListenableBuilder<(Rect?, int, bool)>(
                  valueListenable: _caretInfo,
                  builder: (context, info, _) => EditorCaret(
                    caretRect: info.$1,
                    color: _floatingCursor
                        ? Theme.of(context).colorScheme.outline
                        : Theme.of(context).colorScheme.primary,
                    alwaysVisible:
                        info.$3 || _floatingCursor || state.hasComposing,
                    moveGeneration: info.$2,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    return TextFieldTapRegion(
      onTapOutside: _onEditingTapOutside,
      child: content,
    );
  }
}

/// 单个块的渲染切片：覆盖驱动块外观的全部字段，未变时短路零通知。
@immutable
class _BlockSlice {
  const _BlockSlice({
    required this.block,
    required this.textBlockMargins,
    required this.documentOrder,
    required this.composing,
    required this.revealMarkdownAt,
    required this.syntaxHighlight,
    required this.irActiveBlock,
    required this.hideUnrevealedDelimiters,
    required this.irVisualRevision,
    required this.listMarkerOrdinal,
    required this.frameSelected,
    required this.isSingleIslandSelected,
    required this.showEmptyHint,
    required this.selectedImageOffset,
    required this.gridSelectedIndex,
    required this.autoEditGen,
  });

  final EditorBlock block;
  final EdgeInsets? textBlockMargins;
  final int documentOrder;
  final TextRange composing;
  final int? revealMarkdownAt;
  final bool syntaxHighlight;
  final bool irActiveBlock;
  final bool hideUnrevealedDelimiters;
  final int irVisualRevision;
  final int listMarkerOrdinal;
  final bool frameSelected;
  final bool isSingleIslandSelected;
  final bool showEmptyHint;
  final int? selectedImageOffset;
  final int? gridSelectedIndex;
  final int autoEditGen;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is _BlockSlice &&
          block == other.block &&
          textBlockMargins == other.textBlockMargins &&
          documentOrder == other.documentOrder &&
          composing == other.composing &&
          revealMarkdownAt == other.revealMarkdownAt &&
          syntaxHighlight == other.syntaxHighlight &&
          irActiveBlock == other.irActiveBlock &&
          hideUnrevealedDelimiters == other.hideUnrevealedDelimiters &&
          irVisualRevision == other.irVisualRevision &&
          listMarkerOrdinal == other.listMarkerOrdinal &&
          frameSelected == other.frameSelected &&
          isSingleIslandSelected == other.isSingleIslandSelected &&
          showEmptyHint == other.showEmptyHint &&
          selectedImageOffset == other.selectedImageOffset &&
          gridSelectedIndex == other.gridSelectedIndex &&
          autoEditGen == other.autoEditGen;

  @override
  int get hashCode => Object.hash(
    block,
    textBlockMargins,
    documentOrder,
    composing,
    revealMarkdownAt,
    syntaxHighlight,
    irActiveBlock,
    hideUnrevealedDelimiters,
    irVisualRevision,
    listMarkerOrdinal,
    frameSelected,
    isSingleIslandSelected,
    showEmptyHint,
    selectedImageOffset,
    gridSelectedIndex,
    autoEditGen,
  );
}

/// 即时渲染活跃引用壳组 id 通知器：支持父 build 周期静默同步，仅在进出引用块时局部通知。
class _ActiveIrQuoteGroupsNotifier extends ChangeNotifier {
  Set<String> _value = const {};

  Set<String> get value => _value;

  void update(Set<String> next, {required bool notify}) {
    if (setEquals(_value, next)) return;
    _value = next;
    if (notify) notifyListeners();
  }
}

/// 块级精准通知器：支持在父 build 周期内静默同步，不在 build 期间触发通知。
class _BlockSliceNotifier extends ChangeNotifier {
  _BlockSliceNotifier(this._value);

  _BlockSlice _value;

  _BlockSlice get value => _value;

  void update(_BlockSlice next, {required bool notify}) {
    if (_value == next) return;
    _value = next;
    if (notify) notifyListeners();
  }
}

/// 编辑器内部走块切片路径时的 transient 复核通知器。
class _TransientCheckNotifier extends ChangeNotifier {
  void notify() => notifyListeners();
}

/// 单块视图槽位：
/// - `transientBlockBuilder == null` 时仅订阅本块切片通知；
/// - `transientBlockBuilder != null` 时在合法的 `build` 周期复核 transient 状态：
///   - 命中 transient 时直接返回 transient 包装，绝不预建正常岛体或提前消费 `autoEdit`；
///   - 未命中 transient 且切片/样式/父级轮次均未变化时直接返回缓存的正常块 Widget 引用，
///     使未改动普通块零子树重建。
class _BlockSlot extends StatefulWidget {
  const _BlockSlot({
    super.key,
    required this.sliceNotifier,
    required this.transientCheckNotifier,
    required this.transientBlockBuilder,
    required this.baseStyle,
    required this.parentBuildEpoch,
    required this.normalContentBuilder,
    required this.frameBuilder,
  });

  final _BlockSliceNotifier sliceNotifier;
  final _TransientCheckNotifier transientCheckNotifier;
  final Widget? Function(BuildContext, EditorBlock)? transientBlockBuilder;
  final TextStyle baseStyle;
  final int parentBuildEpoch;
  final Widget Function(BuildContext, _BlockSlice) normalContentBuilder;
  final Widget Function(BuildContext, _BlockSlice, Widget) frameBuilder;

  @override
  State<_BlockSlot> createState() => _BlockSlotState();
}

class _BlockSlotState extends State<_BlockSlot> {
  Widget? _cachedNormalChild;
  _BlockSlice? _cachedNormalSlice;
  TextStyle? _cachedNormalBaseStyle;
  int _cachedNormalBuildEpoch = -1;

  void _invalidateNormalCache() {
    _cachedNormalChild = null;
    _cachedNormalSlice = null;
    _cachedNormalBaseStyle = null;
    _cachedNormalBuildEpoch = -1;
  }

  void _onChanged() {
    if (mounted) setState(() {});
  }

  @override
  void initState() {
    super.initState();
    widget.sliceNotifier.addListener(_onChanged);
    if (widget.transientBlockBuilder != null) {
      widget.transientCheckNotifier.addListener(_onChanged);
    }
  }

  @override
  void didUpdateWidget(covariant _BlockSlot oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.sliceNotifier, widget.sliceNotifier)) {
      oldWidget.sliceNotifier.removeListener(_onChanged);
      widget.sliceNotifier.addListener(_onChanged);
      _invalidateNormalCache();
    }
    final hadTransient = oldWidget.transientBlockBuilder != null;
    final hasTransient = widget.transientBlockBuilder != null;
    if (hadTransient &&
        (!hasTransient ||
            !identical(
              oldWidget.transientCheckNotifier,
              widget.transientCheckNotifier,
            ))) {
      oldWidget.transientCheckNotifier.removeListener(_onChanged);
    }
    if (hasTransient &&
        (!hadTransient ||
            !identical(
              oldWidget.transientCheckNotifier,
              widget.transientCheckNotifier,
            ))) {
      widget.transientCheckNotifier.addListener(_onChanged);
    }
    if (hadTransient && !hasTransient) {
      _invalidateNormalCache();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _invalidateNormalCache();
  }

  @override
  void dispose() {
    widget.sliceNotifier.removeListener(_onChanged);
    if (widget.transientBlockBuilder != null) {
      widget.transientCheckNotifier.removeListener(_onChanged);
    }
    _invalidateNormalCache();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final slice = widget.sliceNotifier.value;
    final transientBuilder = widget.transientBlockBuilder;
    if (transientBuilder != null) {
      final transient = transientBuilder(context, slice.block);
      if (transient != null) {
        _invalidateNormalCache();
        return widget.frameBuilder(context, slice, transient);
      }
      final cached = _cachedNormalChild;
      if (cached != null &&
          _cachedNormalSlice == slice &&
          _cachedNormalBaseStyle == widget.baseStyle &&
          _cachedNormalBuildEpoch == widget.parentBuildEpoch) {
        return cached;
      }
      final built = widget.frameBuilder(
        context,
        slice,
        widget.normalContentBuilder(context, slice),
      );
      _cachedNormalChild = built;
      _cachedNormalSlice = slice;
      _cachedNormalBaseStyle = widget.baseStyle;
      _cachedNormalBuildEpoch = widget.parentBuildEpoch;
      return built;
    }
    return widget.frameBuilder(
      context,
      slice,
      widget.normalContentBuilder(context, slice),
    );
  }
}
