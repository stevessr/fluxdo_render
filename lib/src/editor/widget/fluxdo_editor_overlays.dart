/// 选区手柄、上下文动作条、放大镜、浮动光标与对象选中/菜单定位。
part of 'fluxdo_editor.dart';

/// 图片原子选中态（帧后计算全局矩形并跟随滚动/重排更新，供宿主工具条锚定）。
@immutable
class ImageAtomSelection {
  const ImageAtomSelection({
    required this.blockId,
    required this.offset,
    required this.image,
    required this.globalRect,
  });

  /// 所在文本块 id。
  final String blockId;

  /// 原子在块内的内容偏移。
  final int offset;

  /// 图片原子数据。
  final ImageRun image;

  /// 图片渲染矩形（全局坐标）。
  final Rect globalRect;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ImageAtomSelection &&
          blockId == other.blockId &&
          offset == other.offset &&
          image == other.image &&
          globalRect == other.globalRect;

  @override
  int get hashCode => Object.hash(blockId, offset, image, globalRect);
}

/// 浮动幽灵光标定位键（用于组件测试定位）。
const Key kFloatingCursorGhostKey = ValueKey('editor-floating-cursor-ghost');

/// 孤岛整选上下文（帧后回报全局矩形并跟随滚动）。
@immutable
class IslandSelection {
  const IslandSelection({required this.island, required this.globalRect});

  final IslandBlock island;
  final Rect globalRect;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is IslandSelection &&
          island == other.island &&
          globalRect == other.globalRect;

  @override
  int get hashCode => Object.hash(island, globalRect);
}

/// 折叠光标落在链接样式内或整选链接原子时的上下文信息（供宿主链接工具条锚定与编辑）。
@immutable
class LinkCaretInfo {
  const LinkCaretInfo({
    required this.blockId,
    required this.start,
    required this.end,
    required this.href,
    required this.text,
    required this.rangeGlobal,
  });

  final String blockId;
  final int start;
  final int end;
  final String? href;

  /// 链接区间纯文本。
  final String text;

  final Rect rangeGlobal;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is LinkCaretInfo &&
          blockId == other.blockId &&
          start == other.start &&
          end == other.end &&
          href == other.href &&
          text == other.text &&
          rangeGlobal == other.rangeGlobal;

  @override
  int get hashCode => Object.hash(blockId, start, end, href, text, rangeGlobal);
}

/// 编程式虚拟指针：复用浮动光标链路（幽灵光标跟手、实光标命中吸附、贴边自动滚）。
///
/// 经 [FluxdoEditor.virtualPointer] 绑定；编辑器未挂载或无有效光标时 [start] 返回 false。
class FluxdoEditorVirtualPointer {
  _FluxdoEditorState? _state;
  Offset _acc = Offset.zero;
  bool _active = false;

  bool get isActive => _active;

  /// 从当前光标处起漂。[extend] 为 true 时开启扩选（固定 base，驱动 extent）。
  bool start({bool extend = false}) {
    final s = _state;
    if (s == null || !s.mounted) return false;
    _acc = Offset.zero;
    _active = s._floatingStart(extend: extend);
    return _active;
  }

  void moveBy(Offset delta) {
    if (!_active) return;
    _acc += delta;
    _state?._floatingUpdate(_acc);
  }

  void end() {
    if (!_active) return;
    _active = false;
    _state?._floatingEnd();
  }
}

extension _FluxdoEditorOverlays on _FluxdoEditorState {
  // -----------------------------------------------------------------
  // 桌面端鼠标拖选格式浮条
  // -----------------------------------------------------------------

  void _clearDesktopSelectionFormatBar({bool notify = true}) {
    _desktopMouseSelectionActive = false;
    _desktopMouseSelectionPendingFromTap = false;
    if (notify && _lastDesktopSelectionFormatBar != null) {
      _lastDesktopSelectionFormatBar = null;
      widget.onDesktopSelectionFormatBarChanged?.call(null);
    }
  }

  /// 桌面端鼠标拖选/双击选词非折叠文本选区的范围上报；
  /// 不满足桌面正文非折叠纯文本选区条件时立即上报 null。
  void _notifyDesktopSelectionFormatBar({
    EditorObjectSelection? objectSelection,
  }) {
    final cb = widget.onDesktopSelectionFormatBarChanged;
    if (cb == null) return;
    ({EditorSelection selection, Rect boundsGlobal})? next;
    final sel = widget.state.selection;
    final docSel = _controller.selection;
    final isPlainTextRange =
        _FluxdoEditorState._isDesktopPlatform &&
        _desktopMouseSelectionActive &&
        _focusNode.hasPrimaryFocus &&
        !widget.state.hasComposing &&
        _dragBase == null &&
        !_longPressing &&
        !_handleDragging &&
        !_floatingCursor &&
        !_tapPending &&
        _explicitObjectTarget == null &&
        _gridImageSel == null &&
        _lastImageAtomSel == null &&
        _lastIslandSel == null &&
        objectSelection == null &&
        sel != null &&
        !sel.isCollapsed &&
        docSel != null;
    if (isPlainTextRange) {
      final data = SelectionExporter(_controller.registry).export(docSel);
      if (data != null &&
          data.globalRects.isNotEmpty &&
          data.globalBounds.isFinite &&
          !data.globalBounds.isEmpty) {
        final viewport = _handleViewportRect();
        final bounds = data.globalBounds;
        if (viewport == null ||
            (!viewport.isEmpty && bounds.overlaps(viewport))) {
          next = (selection: sel, boundsGlobal: bounds);
        }
      }
    } else if (!_focusNode.hasPrimaryFocus ||
        sel == null ||
        sel.isCollapsed ||
        objectSelection != null ||
        _explicitObjectTarget != null ||
        _gridImageSel != null ||
        _lastImageAtomSel != null ||
        _lastIslandSel != null) {
      _desktopMouseSelectionActive = false;
    }
    if (next != _lastDesktopSelectionFormatBar) {
      _lastDesktopSelectionFormatBar = next;
      cb(next);
    }
  }

  // -----------------------------------------------------------------
  // 移动端选区手柄、放大镜与上下文动作条
  // -----------------------------------------------------------------

  /// 手柄拖动期间将 SelectionController 选区反向回写至 EditorState。
  void _onSelectionControllerChanged() {
    if (!_handleDragging) return;
    final sel = _controller.selection;
    if (sel == null) return;
    final base = _toEditorPosition(sel.base);
    final extent = _toEditorPosition(sel.extent);
    if (base == null || extent == null) return;
    widget.state.updateSelection(
      EditorSelection(base: base, extent: extent),
      deferIrReconcile: true,
    );
  }

  /// 帧后统一收敛手柄与动作条显隐状态。
  void _syncHandlesAndContextBar() {
    if (widget.suppressSelectionHandles ||
        _explicitObjectTarget != null ||
        _gridImageSel != null) {
      _handles?.hide();
      _collapsedHandle?.hide();
      _contextBar?.hide();
      return;
    }
    final sel = widget.state.selection;
    final touchReady = _touchSelection && _focusNode.hasPrimaryFocus;
    final viewport = _handleViewportRect();
    final showRange =
        touchReady &&
        sel != null &&
        !sel.isCollapsed &&
        _lastImageAtomSel == null &&
        _controller.selection != null;
    var showBar = false;
    if (showRange) {
      (_handles ??= SelectionHandlesController(
        context: context,
        controller: _controller,
        tapRegionGroupId: EditableText,
        viewportRect: _handleViewportRect,
        onDragStart: () {
          _handleDragging = true;
          _contextBar?.hide();
        },
        onDragMove: _onRangeHandleDragMoved,
        onDragEnd: _onHandleDragFinished,
        onDragCancel: _onHandleDragCanceled,
      )).show();
      if (!_handleDragging &&
          !_longPressing &&
          _dragBase == null &&
          !_touchToolbarSuppressed) {
        showBar = _showContextBarForSelection(viewport: viewport);
      }
    } else {
      _handles?.hide();
    }

    // 折叠单手柄：支持触摸落光标后拖动微调（仅在平台提供折叠手柄时展示）。
    final caretLocal = _caretInfo.value.$1;
    final rootBox = _rootKey.currentContext?.findRenderObject();
    final collapsedReady =
        !showRange &&
        touchReady &&
        sel != null &&
        sel.isCollapsed &&
        caretLocal != null &&
        rootBox is RenderBox &&
        rootBox.attached;
    final caretGlobal = collapsedReady
        ? rootBox.localToGlobal(caretLocal.topLeft) & caretLocal.size
        : null;
    if (caretGlobal != null && _wantCollapsedBar && !_handleDragging) {
      final caretInView =
          viewport == null ||
          (!viewport.isEmpty &&
              caretGlobal.bottom >= viewport.top &&
              caretGlobal.top <= viewport.bottom &&
              caretGlobal.center.dx >= viewport.left &&
              caretGlobal.center.dx <= viewport.right);
      if (caretInView) {
        _showCollapsedContextBar(caretGlobal);
        showBar = true;
      }
    }
    if (!showBar) {
      _contextBar?.hide();
    }
    if (caretGlobal != null &&
        CollapsedHandleController.platformHasHandle(context)) {
      final caretVisible =
          _handleDragging ||
          viewport == null ||
          (!viewport.isEmpty &&
              caretGlobal.bottom >= viewport.top &&
              caretGlobal.bottom <= viewport.bottom &&
              caretGlobal.center.dx >= viewport.left &&
              caretGlobal.center.dx <= viewport.right);
      if (caretVisible) {
        (_collapsedHandle ??= CollapsedHandleController(
          context: context,
          tapRegionGroupId: EditableText,
          onDragStart: () {
            _handleDragging = true;
            _wantCollapsedBar = false;
            _contextBar?.hide();
            widget.state.sealHistory();
          },
          onDragMove: _onCollapsedHandleDragMoved,
          onDragEnd: _onHandleDragFinished,
          onDragCancel: _onHandleDragCanceled,
        )).show(caretGlobal);
      } else {
        _collapsedHandle?.hide();
      }
    } else {
      _collapsedHandle?.hide();
    }
  }

  /// 双手柄拖拽点移动：记录拖拽点并驱动边缘自动滚。
  void _onRangeHandleDragMoved(Offset dragGlobal) {
    _handleDragPoint = dragGlobal;
    _updateAutoScroll(dragGlobal);
  }

  /// 折叠手柄拖拽点移动：半行上移命中行中心，驱动光标移动、放大镜与边缘自动滚。
  void _onCollapsedHandleDragMoved(Offset dragGlobal) {
    _handleDragPoint = dragGlobal;
    final docPos = _hitTester.positionAt(
      dragGlobal - Offset(0, _caretLineHeight / 2),
      hitTestRoot: _rootKey.currentContext?.findRenderObject(),
    );
    if (docPos != null) {
      final editorPos = _toEditorPosition(docPos);
      if (editorPos != null && editorPos != widget.state.selection?.extent) {
        _caretAffinity = docPos.affinity;
        _verticalGoalX = null;
        widget.state.updateSelection(
          EditorSelection.collapsed(editorPos),
          deferIrReconcile: true,
        );
        HapticFeedback.selectionClick();
      }
      final caret = _hitTester.editingCaretRectAt(
        docPos,
        lineHeight: _caretLineHeight,
      );
      if (caret != null) {
        _showEditorMagnifier(
          gestureGlobal: dragGlobal,
          caret: caret,
          docPos: docPos,
        );
      }
    }
    _updateAutoScroll(dragGlobal);
  }

  /// 展示跟随拖拽手势的编辑放大镜。
  void _showEditorMagnifier({
    required Offset gestureGlobal,
    required Rect caret,
    DocumentPosition? docPos,
  }) {
    Rect fieldBounds = caret;
    final rootBox = _rootKey.currentContext?.findRenderObject();
    if (rootBox is RenderBox && rootBox.attached && rootBox.hasSize) {
      final tl = rootBox.localToGlobal(Offset.zero);
      if (tl.dx.isFinite && tl.dy.isFinite) fieldBounds = tl & rootBox.size;
    }
    Rect lineBoundaries = Rect.fromLTRB(
      fieldBounds.left,
      caret.top,
      fieldBounds.right,
      caret.bottom,
    );
    final paragraph = docPos == null
        ? null
        : _controller.registry.byId(docPos.blockId)?.paragraph;
    if (paragraph != null && paragraph.attached && paragraph.hasSize) {
      final tl = paragraph.localToGlobal(Offset.zero);
      if (tl.dx.isFinite && tl.dy.isFinite) {
        lineBoundaries = Rect.fromLTRB(
          tl.dx,
          caret.top,
          tl.dx + paragraph.size.width,
          caret.bottom,
        );
      }
    }
    (_magnifier ??= SelectionMagnifier(context)).show(
      gestureGlobal: gestureGlobal,
      caretRect: caret,
      currentLineBoundaries: lineBoundaries,
      fieldBounds: fieldBounds,
    );
  }

  /// 双手柄或折叠手柄拖动被 hide/dispose 中断时的统一收尾：
  /// 清理拖动状态与自动滚，并交由宿主统一收口延迟 IR 折叠。
  void _onHandleDragCanceled() {
    _handleDragging = false;
    _handleDragPoint = null;
    _stopAutoScroll();
    _magnifier?.hide();
    _scheduleDeferredIrReconcileOnCancel();
  }

  /// 双手柄或折叠手柄拖动结束的统一收尾。
  void _onHandleDragFinished() {
    _handleDragging = false;
    _handleDragPoint = null;
    _stopAutoScroll();
    _magnifier?.hide();
    if (!mounted || _deactivated) return;
    final before = widget.state.docRevision;
    widget.state.commitDeferredIrReconcile();
    _syncImeIfFocused(show: false, force: widget.state.docRevision != before);
    if (!_showContextBarForSelection(viewport: _handleViewportRect())) {
      _contextBar?.hide();
    }
  }

  /// 按当前选区几何弹出动作条（复制/剪切/粘贴/全选）。
  ///
  /// 传入 [viewport] 时校验选区或锚点是否仍在可见视口内；整体滚出视口时返回 false。
  bool _showContextBarForSelection({Offset? anchor, Rect? viewport}) {
    final docSel = _controller.selection;
    if (docSel == null) return false;
    final data = SelectionExporter(_controller.registry).export(docSel);
    if (data == null || data.globalRects.isEmpty) return false;
    Rect bounds = anchor == null
        ? data.globalBounds
        : Rect.fromLTWH(anchor.dx, anchor.dy, 0, 0);
    if (viewport != null) {
      if (viewport.isEmpty) return false;
      if (anchor != null) {
        if (!viewport.contains(anchor)) return false;
      } else {
        if (!bounds.overlaps(viewport)) return false;
        bounds = bounds.intersect(viewport);
      }
    }
    (_contextBar ??= EditorContextBar(
      context: context,
      tapRegionGroupId: EditableText,
    )).show(
      selectionBounds: bounds,
      items: [
        ContextMenuButtonItem(
          type: ContextMenuButtonType.copy,
          onPressed: () {
            _clipboardCopy();
            _dismissTouchSelection();
          },
        ),
        ContextMenuButtonItem(
          type: ContextMenuButtonType.cut,
          onPressed: () {
            _clipboardCut();
            _dismissTouchSelection();
          },
        ),
        ContextMenuButtonItem(
          type: ContextMenuButtonType.paste,
          onPressed: () {
            _clipboardPaste();
            _dismissTouchSelection();
          },
        ),
        ContextMenuButtonItem(
          type: ContextMenuButtonType.selectAll,
          onPressed: () {
            widget.state.selectAll();
          },
        ),
        if (widget.onObjectSelectionChanged != null)
          ContextMenuButtonItem(
            label: '块操作',
            onPressed: () {
              final id = widget.state.selection?.extent.blockId;
              if (id == null) return;
              _selectObject(EditorBlockTarget(id));
              _requestObjectMenu();
            },
          ),
      ],
    );
    return true;
  }

  /// 折叠光标态（无选区）动作条：展示「粘贴 | 全选」并锚定光标矩形。
  void _showCollapsedContextBar(Rect caretGlobal) {
    (_contextBar ??= EditorContextBar(
      context: context,
      tapRegionGroupId: EditableText,
    )).show(
      selectionBounds: caretGlobal,
      items: [
        ContextMenuButtonItem(
          type: ContextMenuButtonType.paste,
          onPressed: () {
            _clipboardPaste();
            _dismissTouchSelection();
          },
        ),
        ContextMenuButtonItem(
          type: ContextMenuButtonType.selectAll,
          onPressed: () {
            widget.state.selectAll();
            _wantCollapsedBar = false;
          },
        ),
        if (widget.onObjectSelectionChanged != null)
          ContextMenuButtonItem(
            label: '块操作',
            onPressed: () {
              final id = widget.state.selection?.extent.blockId;
              if (id == null) return;
              _selectObject(EditorBlockTarget(id));
              _requestObjectMenu();
            },
          ),
      ],
    );
  }

  /// 收起触摸选区手柄与上下文动作条。
  void _dismissTouchSelection() {
    _touchSelection = false;
    _wantCollapsedBar = false;
    _contextBar?.hide();
    _handles?.hide();
    _collapsedHandle?.hide();
  }

  /// 计算当前活跃选区手柄本体或扩展拖拽区的全局矩形集合。
  /// - [forDragSlop] 为 false：紧凑贴合手柄图形本体（微扩 4px），用于长按让路；
  /// - [forDragSlop] 为 true：向手柄下/外侧适度放宽抓取区，让横滑手势优先让路给手柄拖拽。
  List<Rect> _selectionHandleRects({required bool forDragSlop}) {
    final rects = <Rect>[];
    if (_handles?.isShowing ?? false) {
      final docSel = _controller.selection;
      if (docSel != null && !docSel.isCollapsed) {
        final anchors = SelectionExporter(
          _controller.registry,
        ).endpointAnchors(docSel);
        if (anchors != null) {
          final controls = Theme.of(context).platform == TargetPlatform.iOS
              ? cupertinoTextSelectionControls
              : materialTextSelectionControls;
          for (final (type, anchorGlobal, lineHeight) in [
            (
              TextSelectionHandleType.left,
              anchors.start,
              anchors.startLineHeight,
            ),
            (
              TextSelectionHandleType.right,
              anchors.end,
              anchors.endLineHeight,
            ),
          ]) {
            final handleAnchor = controls.getHandleAnchor(type, lineHeight);
            final size = controls.getHandleSize(lineHeight);
            final body = Rect.fromLTWH(
              anchorGlobal.dx - handleAnchor.dx,
              anchorGlobal.dy - handleAnchor.dy,
              size.width,
              size.height,
            );
            rects.add(
              forDragSlop
                  ? Rect.fromLTRB(
                      body.left - 12,
                      body.top,
                      body.right + 12,
                      body.bottom + 14,
                    )
                  : body.inflate(4),
            );
          }
        }
      }
    }
    if (_collapsedHandle?.isShowing ?? false) {
      final caretLocal = _caretInfo.value.$1;
      final rootBox = _rootKey.currentContext?.findRenderObject();
      if (caretLocal != null && rootBox is RenderBox && rootBox.attached) {
        final caretGlobal =
            rootBox.localToGlobal(caretLocal.topLeft) & caretLocal.size;
        final controls = materialTextSelectionControls;
        const type = TextSelectionHandleType.collapsed;
        final lineHeight = caretGlobal.height;
        final handleAnchor = controls.getHandleAnchor(type, lineHeight);
        final size = controls.getHandleSize(lineHeight);
        final anchorGlobal = caretGlobal.bottomCenter;
        final body = Rect.fromLTWH(
          anchorGlobal.dx - handleAnchor.dx,
          anchorGlobal.dy - handleAnchor.dy,
          size.width,
          size.height,
        );
        rects.add(
          forDragSlop
              ? Rect.fromLTRB(
                  body.left - 12,
                  body.top,
                  body.right + 12,
                  body.bottom + 14,
                )
              : body.inflate(4),
        );
      }
    }
    return rects;
  }

  bool _hitsSelectionHandleBody(Offset global) =>
      _selectionHandleRects(forDragSlop: false).any((r) => r.contains(global));

  bool _hitsSelectionHandleDragSlop(Offset global) =>
      _selectionHandleRects(forDragSlop: true).any((r) => r.contains(global));

  // -----------------------------------------------------------------
  // 浮动光标（平台空格拖动 / 编程式虚拟指针）
  // -----------------------------------------------------------------

  void _onFloatingCursor(RawFloatingCursorPoint point) {
    if (!mounted) return;
    switch (point.state) {
      case FloatingCursorDragState.Start:
        _floatingStart(initialOffset: point.offset ?? Offset.zero);
      case FloatingCursorDragState.Update:
        _floatingUpdate(point.offset ?? Offset.zero);
      case FloatingCursorDragState.End:
        _floatingEnd();
    }
  }

  /// 浮动光标或虚拟指针起步，基准取当前可见光标中心或视口中心。
  bool _floatingStart({
    Offset initialOffset = Offset.zero,
    bool extend = false,
  }) {
    var sel = widget.state.selection;
    final vp = _visibleContentRect();
    if (vp == null || vp.isEmpty) return false;

    bool anchorAtViewportCenter() {
      final v = vp;
      if (v.isEmpty) return false;
      final docPos = _hitTester.positionAt(
        v.center,
        hitTestRoot: _rootKey.currentContext?.findRenderObject(),
      );
      if (docPos == null) return false;
      var pos = _toEditorPosition(docPos);
      if (pos == null) return false;
      final index = docPos.blockId.docOrder;
      final blocks = widget.state.blocks;
      if (index >= 0 && index < blocks.length && blocks[index] is IslandBlock) {
        pos = _nearestTextEdgeAroundIsland(
          index,
          after: docPos.renderOffset > 0,
        );
        if (pos == null) return false;
      }
      _caretAffinity = docPos.affinity;
      widget.state.updateSelection(EditorSelection.collapsed(pos));
      return true;
    }

    if (sel == null) {
      if (!anchorAtViewportCenter()) return false;
      sel = widget.state.selection;
      if (sel == null) return false;
    }
    var docPos = _toDocumentPosition(sel.extent, affinity: _caretAffinity);
    Rect? caretRectFor(DocumentPosition? pos) => pos == null
        ? null
        : (_hitTester.editingCaretRectAt(pos, lineHeight: _caretLineHeight) ??
              _hitTester.caretRectAt(pos));
    var rect = caretRectFor(docPos);
    if (!extend && !sel.isCollapsed) {
      final extentHandle = docPos == null
          ? null
          : _hitTester.registry.byId(docPos.blockId);
      if (extentHandle?.paragraph != null) return false;
      widget.state.updateSelection(EditorSelection.collapsed(sel.extent));
      sel = widget.state.selection;
      if (sel == null) return false;
    }
    if (!extend && (rect == null || !vp.contains(rect.center))) {
      if (anchorAtViewportCenter()) {
        sel = widget.state.selection;
        docPos = sel == null
            ? null
            : _toDocumentPosition(sel.extent, affinity: _caretAffinity);
        final r2 = caretRectFor(docPos);
        if (r2 != null) rect = r2;
      }
    }
    if (rect == null) return false;
    if (sel == null) return false;
    _floatingCursor = true;
    _floatingExtendBase = extend ? sel.base : null;
    _floatingLastOffset = initialOffset;
    _floatingPos = _clampFloatingPosition(rect.center + initialOffset, vp);
    widget.state.sealHistory();
    _collapsedHandle?.hide();
    _contextBar?.hide();
    _showFloatingGhost();
    _setState(() {});
    return true;
  }

  /// 浮动位置更新（[accumulated] 为相对起步点的累计位移）。
  void _floatingUpdate(Offset accumulated) {
    if (!_floatingCursor) return;
    final delta = accumulated - _floatingLastOffset;
    _floatingLastOffset = accumulated;
    final visible = _visibleContentRect();
    if (visible == null || visible.isEmpty) {
      _stopAutoScroll();
      return;
    }
    final pos = _clampFloatingPosition(_floatingPos + delta, visible);
    _floatingPos = pos;
    _floatingGhost?.markNeedsBuild();
    _applyFloatingHit(pos);
    _updateAutoScroll(pos);
  }

  /// 预留幽灵本体半宽/半高；可见区域过小时收敛到中心，避免反向 clamp。
  Offset _clampFloatingPosition(Offset pos, Rect bounds) {
    final halfWidth = bounds.width < 2.5 ? bounds.width / 2 : 1.25;
    final halfHeight = bounds.height < _caretLineHeight
        ? bounds.height / 2
        : _caretLineHeight / 2;
    return Offset(
      pos.dx.clamp(bounds.left + halfWidth, bounds.right - halfWidth),
      pos.dy.clamp(bounds.top + halfHeight, bounds.bottom - halfHeight),
    );
  }

  void _floatingEnd() {
    if (!_floatingCursor) return;
    _floatingCursor = false;
    _floatingLastOffset = Offset.zero;
    _floatingExtendBase = null;
    _stopAutoScroll();
    _removeFloatingGhost();
    if (!_focusNode.hasPrimaryFocus) _focusNode.requestFocus();
    final beforeRev = widget.state.docRevision;
    widget.state.commitDeferredIrReconcile();
    _caretReveal.suppressNext(widget.state.caretRevealKey);
    _syncImeIfFocused(
      show: false,
      force: widget.state.docRevision != beforeRev,
    );
    _setState(() {});
  }

  /// 将浮动指针坐标吸附为就近实光标位置。
  void _applyFloatingHit(Offset pos) {
    final docPos = _hitTester.positionAt(
      pos,
      hitTestRoot: _rootKey.currentContext?.findRenderObject(),
    );
    if (docPos == null) return;
    var editorPos = _toEditorPosition(docPos);
    if (editorPos != null) {
      final index = docPos.blockId.docOrder;
      final blocks = widget.state.blocks;
      if (index >= 0 && index < blocks.length && blocks[index] is IslandBlock) {
        editorPos = _nearestTextEdgeAroundIsland(
          index,
          after: docPos.renderOffset > 0,
        );
      }
    }
    if (editorPos != null && editorPos != widget.state.selection?.extent) {
      _caretAffinity = docPos.affinity;
      _verticalGoalX = null;
      final extendBase = _floatingExtendBase;
      widget.state.updateSelection(
        extendBase == null
            ? EditorSelection.collapsed(editorPos)
            : EditorSelection(base: extendBase, extent: editorPos),
        deferIrReconcile: true,
      );
    }
  }

  /// 将孤岛块按命中侧解析至相邻最近文本块的可停靠光标位。
  EditorPosition? _nearestTextEdgeAroundIsland(
    int index, {
    required bool after,
  }) {
    final blocks = widget.state.blocks;
    for (final forward in [after, !after]) {
      if (forward) {
        for (var i = index + 1; i < blocks.length; i++) {
          final block = blocks[i];
          if (block is TextBlock) {
            return EditorPosition(blockId: block.id, offset: 0);
          }
        }
      } else {
        for (var i = index - 1; i >= 0; i--) {
          final block = blocks[i];
          if (block is TextBlock) {
            return EditorPosition(
              blockId: block.id,
              offset: widget.state.displayBlockFor(block).content.length,
            );
          }
        }
      }
    }
    return null;
  }

  /// 在顶层 Overlay 绘制跟手移动的浮动幽灵光标。
  void _showFloatingGhost() {
    if (!mounted) return;
    final existing = _floatingGhost;
    if (existing != null) {
      existing.markNeedsBuild();
      return;
    }
    final overlay = Overlay.maybeOf(context);
    if (overlay == null) return;
    final entry = OverlayEntry(
      builder: (ctx) {
        if (!mounted || _floatingGhost == null) return const SizedBox.shrink();
        final overlayBox =
            Overlay.maybeOf(ctx)?.context.findRenderObject() as RenderBox?;
        final local = overlayBox == null
            ? _floatingPos
            : overlayBox.globalToLocal(_floatingPos);
        return Positioned(
          left: local.dx - 1.25,
          top: local.dy - _caretLineHeight / 2,
          child: IgnorePointer(
            child: Container(
              key: kFloatingCursorGhostKey,
              width: 2.5,
              height: _caretLineHeight,
              decoration: ShapeDecoration(
                color: Theme.of(ctx).colorScheme.primary,
                shadows: const [
                  BoxShadow(
                    color: Colors.black26,
                    blurRadius: 3,
                    offset: Offset(0, 1),
                  ),
                ],
                shape: RoundedSuperellipseBorder(
                  borderRadius: context.renderShapes.borderRadius(1.25),
                ),
              ),
            ),
          ),
        );
      },
    );
    _floatingGhost = entry;
    overlay.insert(entry);
  }

  void _removeFloatingGhost() {
    final entry = _floatingGhost;
    _floatingGhost = null;
    if (entry != null) {
      entry.remove();
      entry.dispose();
    }
  }

  // -----------------------------------------------------------------
  // 链接、孤岛、图片原子与对象菜单定位
  // -----------------------------------------------------------------

  /// 在 IR 活跃块源缓冲中解析光标命中的显式链接区间：
  /// 结合源语法扫描与 L1 `linkRangeAt` 双向校准，返回 `(源起, 源止, href, L1 纯文本)`。
  (int, int, String?, String)? _resolveIrActiveLinkAtCaret(
    TextBlock rawBlock,
    TextBlock displayBlock,
    EditorPosition liveCaret,
  ) {
    final srcOffset = liveCaret.offset.clamp(0, displayBlock.content.length);
    final linkHits = [
      for (final h in scanInlineSyntax(displayBlock.content))
        if (h.kind == MarkKind.link) h,
    ];
    if (linkHits.isEmpty) return null;

    int hitEndOf(InlineSyntaxHit h) =>
        h.start + h.openLen + h.contentLen + h.closeLen;

    // 1. 优先命中光标直接位于 `[` 之后至 `)` 末尾闭区间内的源链接语法。
    InlineSyntaxHit? matched;
    for (final h in linkHits) {
      final end = hitEndOf(h);
      if (h.start < srcOffset && srcOffset <= end) {
        matched = h;
        break;
      }
    }

    // 2. 回退将源光标经 toFoldedPosition 折算回 L1 查 linkRangeAt(...)，
    //    覆盖段首偏移 0 等边界落点并将 L1 区间映回对应源语法区间。
    final foldedPos = widget.state.toFoldedPosition(liveCaret);
    final l1Range = rawBlock.content.linkRangeAt(
      foldedPos.offset.clamp(0, rawBlock.content.length),
    );
    if (matched == null && l1Range != null) {
      final (l1Start, l1End, l1Href) = l1Range;
      for (final h in linkHits) {
        final end = hitEndOf(h);
        final mappedStart = widget.state
            .toFoldedPosition(
              EditorPosition(blockId: rawBlock.id, offset: h.start),
            )
            .offset;
        final mappedEnd = widget.state
            .toFoldedPosition(
              EditorPosition(blockId: rawBlock.id, offset: end),
            )
            .offset;
        if (mappedStart == l1Start &&
            mappedEnd == l1End &&
            (h.attr == l1Href || l1Href == null)) {
          matched = h;
          break;
        }
      }
    }

    if (matched == null) return null;
    final srcStart = matched.start;
    final srcEnd = hitEndOf(matched);
    final mappedStart = widget.state
        .toFoldedPosition(
          EditorPosition(blockId: rawBlock.id, offset: srcStart),
        )
        .offset;
    final mappedEnd = widget.state
        .toFoldedPosition(
          EditorPosition(blockId: rawBlock.id, offset: srcEnd),
        )
        .offset;
    final String labelText;
    if (mappedStart >= 0 &&
        mappedEnd <= rawBlock.content.length &&
        mappedStart < mappedEnd &&
        rawBlock.content.linkRangeAt(mappedEnd) != null) {
      labelText = rawBlock.content.text.substring(mappedStart, mappedEnd);
    } else {
      final contentStart = matched.start + matched.openLen;
      final contentEnd = contentStart + matched.contentLen;
      labelText = foldInlineMarksForExport(
        displayBlock.content.slice(contentStart, contentEnd),
      ).content.text;
    }
    return (srcStart, srcEnd, matched.attr, labelText);
  }

  /// 帧后检测折叠光标或原子整选是否进出链接，仅在变化时通知宿主。
  void _notifyLinkCaret() {
    final cb = widget.onLinkCaret;
    if (cb == null) return;
    LinkCaretInfo? info;
    final sel = widget.state.selection;
    if (sel != null &&
        _focusNode.hasPrimaryFocus &&
        !_longPressing &&
        !_handleDragging &&
        !_floatingCursor) {
      final rawBlock = widget.state.textBlockById(sel.extent.blockId);
      final block = rawBlock == null
          ? null
          : widget.state.displayBlockFor(rawBlock);
      final norm = widget.state.normalizedSelection();
      final startOffset = norm?.$1.offset;
      final atom = block?.content.atoms[startOffset];
      final selectedLink =
          atom is LinkRun &&
          norm!.$1.blockId == norm.$2.blockId &&
          norm.$2.offset == startOffset! + 1;
      final directRange = selectedLink
          ? (startOffset, startOffset + 1, atom.origHref ?? atom.href)
          : sel.isCollapsed
          ? block?.content.linkRangeAt(sel.extent.offset)
          : null;
      if (block != null && directRange != null) {
        final (start, end, href) = directRange;
        final rect = _linkRangeGlobalRect(sel.extent.blockId, start, end);
        if (rect != null) {
          info = LinkCaretInfo(
            blockId: sel.extent.blockId,
            start: start,
            end: end,
            href: href,
            text: selectedLink
                ? EditableTextContent.fromInlines(atom.children).text
                : block.content.text.substring(start, end),
            rangeGlobal: rect,
          );
        }
      } else if (rawBlock != null &&
          block != null &&
          sel.isCollapsed &&
          widget.state.mode == EditorMode.ir) {
        final irRange = _resolveIrActiveLinkAtCaret(
          rawBlock,
          block,
          sel.extent,
        );
        if (irRange != null) {
          final (start, end, href, text) = irRange;
          final rect = _linkRangeGlobalRect(sel.extent.blockId, start, end);
          if (rect != null) {
            info = LinkCaretInfo(
              blockId: sel.extent.blockId,
              start: start,
              end: end,
              href: href,
              text: text,
              rangeGlobal: rect,
            );
          }
        }
      }
    }
    if (info != _lastLinkCaret) {
      _lastLinkCaret = info;
      cb(info);
    }
  }

  /// 计算链接区间在全局坐标系中的包围矩形。
  Rect? _linkRangeGlobalRect(String blockId, int start, int end) {
    final from = _toDocumentPosition(
      EditorPosition(blockId: blockId, offset: start),
    );
    final to = _toDocumentPosition(
      EditorPosition(blockId: blockId, offset: end),
      affinity: TextAffinity.upstream,
    );
    if (from == null || to == null) return null;
    final a = _hitTester.editingCaretRectAt(from, lineHeight: _caretLineHeight);
    final b = _hitTester.editingCaretRectAt(to, lineHeight: _caretLineHeight);
    if (a == null || b == null) return null;
    return a.expandToInclude(b);
  }

  /// 当前恰好整选单个孤岛时返回孤岛与全局矩形，否则返回 null。
  IslandSelection? _computeIslandSelection() {
    final norm = widget.state.normalizedSelection();
    if (norm == null) return null;
    final (from, to) = norm;
    if (from.blockId != to.blockId) return null;
    if (from.offset != 0 || to.offset != 1) return null;
    final idx = widget.state.indexOfBlock(from.blockId);
    if (idx < 0) return null;
    final block = widget.state.blocks[idx];
    if (block is! IslandBlock) return null;
    final box = _islandKeys[block.id]?.currentContext?.findRenderObject();
    if (box is! RenderBox || !box.attached || !box.hasSize) return null;
    final tl = box.localToGlobal(Offset.zero);
    if (!tl.dx.isFinite || !tl.dy.isFinite) return null;
    return IslandSelection(island: block, globalRect: tl & box.size);
  }

  /// 孤岛是否处于单岛整选态（选区恰好覆盖该孤岛 0..1）。
  bool _isSingleIslandSelection(String id) {
    final selection = widget.state.selection;
    return selection != null &&
        selection.base.blockId == id &&
        selection.extent.blockId == id &&
        _isIslandSelected(id);
  }

  bool _isIslandSelected(String islandId) {
    final norm = widget.state.normalizedSelection();
    if (norm == null) return false;
    final (from, to) = norm;
    final fi = widget.state.indexOfBlock(from.blockId);
    final ti = widget.state.indexOfBlock(to.blockId);
    final ii = widget.state.indexOfBlock(islandId);
    if (fi < 0 || ti < 0 || ii < 0) return false;
    if (ii < fi || ii > ti) return false;
    if (ii == fi && from.blockId == islandId && from.offset >= 1) return false;
    if (ii == ti && to.blockId == islandId && to.offset <= 0) return false;
    return true;
  }

  /// 当前选区是否恰好整选 [blockId] 块 [offset] 处的图片原子。
  (String, int)? _imageAtomSelectionAt(String blockId, int offset) {
    final norm = widget.state.normalizedSelection();
    if (norm == null) return null;
    final (from, to) = norm;
    if (from.blockId != blockId || to.blockId != blockId) return null;
    if (from.offset != offset || to.offset != offset + 1) return null;
    return (blockId, offset);
  }

  /// 判断全局点击坐标是否落在指定块原子的渲染盒内（带 4px 容差）。
  bool _tapInsideAtomBox(String blockId, int offset, Offset global) =>
      _atomBounds(blockId, offset)?.inflate(4).contains(global) ?? false;

  Rect? _atomBounds(String blockId, int offset) {
    final index = widget.state.indexOfBlock(blockId);
    if (index < 0) return null;
    final id = _renderIdOf(index);
    final proj = _controller.registry.logicalById(id)?.projection;
    final p = _controller.registry.byId(id)?.paragraph;
    if (proj == null || p == null || !p.attached) return null;
    final rs = proj.renderOffsetForContent(offset);
    final re = proj.renderOffsetForContent(offset + 1);
    final boxes = p.getBoxesForSelection(
      TextSelection(baseOffset: rs, extentOffset: re),
      boxHeightStyle: ui.BoxHeightStyle.tight,
    );
    if (boxes.isEmpty) return null;
    final box = boxes.first.toRect();
    return Rect.fromPoints(p.localToGlobal(box.topLeft), p.localToGlobal(box.bottomRight));
  }

  ImageAtomSelection? _computeImageAtomSelection() {
    final norm = widget.state.normalizedSelection();
    if (norm == null) return null;
    final (from, to) = norm;
    if (from.blockId != to.blockId) return null;
    if (to.offset != from.offset + 1) return null;
    final block = _displayTextBlockById(from.blockId);
    if (block == null) return null;
    final atom = block.content.atoms[from.offset];
    if (atom is! ImageRun) return null;

    final index = widget.state.indexOfBlock(from.blockId);
    if (index < 0) return null;
    final id = _renderIdOf(index);
    final proj = _controller.registry.logicalById(id)?.projection;
    final p = _controller.registry.byId(id)?.paragraph;
    if (proj == null || p == null || !p.attached) return null;

    final rs = proj.renderOffsetForContent(from.offset);
    final re = proj.renderOffsetForContent(to.offset);
    final boxes = p.getBoxesForSelection(
      TextSelection(baseOffset: rs, extentOffset: re),
      boxHeightStyle: ui.BoxHeightStyle.tight,
    );
    Rect? rect;
    for (final b in boxes) {
      final tl = p.localToGlobal(Offset(b.left, b.top));
      final br = p.localToGlobal(Offset(b.right, b.bottom));
      if (!tl.dx.isFinite || !br.dx.isFinite) continue;
      final r = Rect.fromPoints(tl, br);
      rect = rect == null ? r : rect.expandToInclude(r);
    }
    if (rect == null) return null;
    final rawBlock = widget.state.textBlockById(from.blockId);
    final l1Offset = widget.state.toFoldedPosition(from).offset;
    final resolvedOffset =
        rawBlock != null && rawBlock.content.atoms[l1Offset] is ImageRun
        ? l1Offset
        : from.offset;
    return ImageAtomSelection(
      blockId: from.blockId,
      offset: resolvedOffset,
      image: atom,
      globalRect: rect,
    );
  }

  void _setGridImageSelection(GridImageSelection? sel) {
    final previous = _gridImageSel;
    if (sel != null) widget.state.updateSelection(null);
    _gridImageSel = sel == null ? null : (sel.islandId, sel.imageIndex);
    _gridSelBaseline = sel == null ? null : widget.state.selection;
    if (sel != _lastGridImageSel) {
      _lastGridImageSel = sel;
      widget.onGridImageSelectionChanged?.call(sel);
    }
    if (previous != _gridImageSel) {
      _syncViewportPinnedState();
      _setState(() {});
    }
  }

  /// 更新网格内指定瓦片的替代文本。
  void _setGridImageAlt(String islandId, int index, String alt) {
    final i = widget.state.indexOfBlock(islandId);
    if (i < 0) return;
    final block = widget.state.blocks[i];
    if (block is! IslandBlock || block.node is! ImageGridNode) return;
    final grid = block.node as ImageGridNode;
    if (index < 0 || index >= grid.images.length) return;
    final images = [...grid.images];
    images[index] = images[index].copyWith(alt: alt);
    widget.state.updateIslandNode(
      islandId,
      ImageGridNode(
        id: grid.id,
        images: images,
        columns: grid.columns,
        mode: grid.mode,
      ),
    );
  }

  /// 网格内瓦片拖拽排序落地并同步更新子选中索引。
  void _onGridReorder(String islandId, int from, int to) {
    final sel = _gridImageSel;
    if (!reorderImageInGrid(widget.state, islandId, from, to)) return;
    if (sel == null || sel.$1 != islandId) return;
    var s = sel.$2;
    if (s == from) {
      s = to;
    } else if (from < s && s <= to) {
      s -= 1;
    } else if (to <= s && s < from) {
      s += 1;
    }
    if (s != sel.$2) _gridImageSel = (islandId, s);
  }

  void _selectObject(EditorObjectTarget target) {
    final object = resolveEditorObject(widget.state, target);
    if (object == null) return;
    if (target is EditorGridImageTarget) {
      final image = _gridKeys[target.blockId]?.currentState?.selectionFor(
        target.index,
      );
      if (image != null) {
        _explicitObjectTarget = null;
        _setGridImageSelection(image);
        _afterFrame();
      }
      return;
    }
    _explicitObjectTarget =
        target is EditorBlockTarget || target is EditorContainerTarget
        ? target
        : null;
    _setGridImageSelection(null);
    _syncViewportPinnedState();
    _focusNode.requestFocus();
    widget.state.sealHistory();
    widget.state.updateSelection(object.selection);
    _touchSelection = false;
    _contextBar?.hide();
    _ime.syncFromState(show: false);
    _setState(() {});
    WidgetsBinding.instance.addPostFrameCallback((_) => _afterFrame());
  }

  void _continueAfterDocument() {
    _clearDesktopSelectionFormatBar();
    _contextBar?.hide();
    _touchSelection = false;
    _wantCollapsedBar = false;
    _verticalGoalX = null;
    _caretAffinity = TextAffinity.downstream;
    _explicitObjectTarget = null;
    _setGridImageSelection(null);
    widget.state.continueAfterDocument();
    _focusNode.requestFocus();
    _ime.syncFromState();
  }

  EditorObjectSelection? _computeObjectSelection() {
    final grid = _gridImageSel;
    if (grid != null) {
      final image = _gridKeys[grid.$1]?.currentState?.selectionFor(grid.$2);
      if (image != null) {
        return EditorObjectSelection(
          target: EditorGridImageTarget(grid.$1, grid.$2, image.image.src),
          globalRect: image.globalRect,
          revision: widget.state.docRevision,
        );
      }
    }
    final explicit = _explicitObjectTarget;
    if (explicit != null) {
      final object = resolveEditorObject(widget.state, explicit);
      if (object == null) return null;
      final key = explicit is EditorContainerTarget
          ? _containerKeys[(explicit.groupId, object.blocks.first.id)]
          : _blockKeys[explicit.blockId];
      final rect = _objectRect(key);
      return rect == null
          ? null
          : EditorObjectSelection(
              target: explicit,
              globalRect: rect,
              revision: widget.state.docRevision,
            );
    }
    final image = _computeImageAtomSelection();
    if (image != null) {
      return EditorObjectSelection(
        target: EditorImageTarget(image.blockId, image.offset, image.image.src),
        globalRect: image.globalRect,
        revision: widget.state.docRevision,
      );
    }
    final island = _computeIslandSelection();
    return island == null
        ? null
        : EditorObjectSelection(
            target: EditorBlockTarget(island.island.id),
            globalRect:
                _objectRect(_blockKeys[island.island.id]) ?? island.globalRect,
            revision: widget.state.docRevision,
          );
  }

  Rect? _objectRect(GlobalKey? key) {
    final box = key?.currentContext?.findRenderObject();
    if (box is! RenderBox || !box.attached || !box.hasSize) return null;
    return box.localToGlobal(Offset.zero) & box.size;
  }

  List<Rect> _visiblePaintedRects() {
    final viewport = _visibleViewportRect();
    final result = <Rect>[];
    void add(Rect? rect) {
      if (rect == null || !rect.isFinite || rect.isEmpty) return;
      final visible = viewport == null ? rect : rect.intersect(viewport);
      if (!visible.isEmpty) result.add(visible);
    }

    void addHeader(GlobalKey? key, Rect bounds) {
      final root = key?.currentContext?.findRenderObject();
      if (root == null) return;
      final header = Rect.fromLTRB(
        bounds.left,
        bounds.top,
        bounds.right,
        (bounds.top + 48).clamp(bounds.top, bounds.bottom),
      );
      void visit(RenderObject object) {
        if (object is RenderBox && object.attached && object.hasSize) {
          final rect = object.localToGlobal(Offset.zero) & object.size;
          if (!rect.isFinite || !rect.overlaps(header)) return;
          if (object is RenderParagraph) {
            for (final line in mergeSelectionBoxesByLine(
              object.getBoxesForSelection(
                TextSelection(
                  baseOffset: 0,
                  extentOffset: object.text.toPlainText().length,
                ),
              ),
            )) {
              add(
                line.shift(object.localToGlobal(Offset.zero)).intersect(header),
              );
            }
          }
        }
        object.visitChildren(visit);
      }

      visit(root);
    }

    for (final entry in _blockKeys.entries) {
      final rect = _objectRect(entry.value);
      if (rect == null || (viewport != null && !rect.overlaps(viewport))) {
        continue;
      }
      final index = widget.state.indexOfBlock(entry.key);
      if (index < 0) continue;
      final block = widget.state.blocks[index];
      if (block is TextBlock) {
        final paragraph = _controller.registry
            .byId(_renderIdOf(index))
            ?.paragraph;
        if (paragraph == null || !paragraph.attached || !paragraph.hasSize) {
          add(rect);
          continue;
        }
        final boxes = paragraph.getBoxesForSelection(
          TextSelection(
            baseOffset: 0,
            extentOffset: paragraph.text.toPlainText().length,
          ),
        );
        final origin = paragraph.localToGlobal(Offset.zero);
        for (final line in mergeSelectionBoxesByLine(boxes)) {
          add(line.shift(origin));
        }
      } else if (block is IslandBlock && block.node is ImageGridNode) {
        final grid = _gridKeys[block.id]?.currentState;
        if (grid == null) {
          add(rect);
          continue;
        }
        final node = block.node as ImageGridNode;
        for (var i = 0; i < node.images.length; i++) {
          add(grid.selectionFor(i)?.globalRect.intersect(rect));
        }
        addHeader(entry.value, rect);
      } else {
        add(rect);
      }
    }
    for (final key in _containerKeys.values) {
      final rect = _objectRect(key);
      if (rect != null && (viewport == null || rect.overlaps(viewport))) {
        addHeader(key, rect);
      }
    }
    return result;
  }

  EditorObjectSelection? _blockAt(Offset position, {double leadingSlop = 0}) {
    final viewport = _visibleViewportRect();
    if (viewport != null && !viewport.contains(position)) return null;
    EditorObjectSelection snapshot(EditorObjectTarget target, Rect rect) =>
        EditorObjectSelection(
          target: target,
          globalRect: rect,
          revision: widget.state.docRevision,
        );
    final blocks = <(String, Rect)>[];
    for (final entry in _blockKeys.entries) {
      final rect = _objectRect(entry.value);
      if (rect == null || !rect.isFinite || rect.isEmpty) continue;
      if (rect.contains(position)) {
        return snapshot(EditorBlockTarget(entry.key), rect);
      }
      if (leadingSlop > 0 &&
          Rect.fromLTRB(
            rect.left - leadingSlop,
            rect.top,
            rect.right,
            rect.bottom,
          ).contains(position)) {
        blocks.add((entry.key, rect));
      }
    }
    EditorObjectSelection? containerAt(double slop) {
      EditorObjectSelection? closest;
      var area = double.infinity;
      for (final entry in _containerKeys.entries) {
        final rect = _objectRect(entry.value);
        if (rect == null || !rect.isFinite || rect.isEmpty) continue;
        if (!Rect.fromLTRB(
          rect.left - slop,
          rect.top,
          rect.right,
          rect.bottom,
        ).contains(position)) {
          continue;
        }
        if (rect.width * rect.height < area) {
          closest = snapshot(
            EditorContainerTarget(entry.key.$2, entry.key.$1),
            rect,
          );
          area = rect.width * rect.height;
        }
      }
      return closest;
    }

    final container =
        containerAt(0) ?? (leadingSlop > 0 ? containerAt(leadingSlop) : null);
    if (container != null) return container;
    if (blocks.isEmpty) return null;
    final block = blocks.first;
    return snapshot(EditorBlockTarget(block.$1), block.$2);
  }

  void _requestObjectMenu() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _afterFrame();
      final object = _lastObjectSelection;
      if (object != null && widget.onObjectMenuRequested != null) {
        widget.onObjectMenuRequested!(
          EditorObjectMenuRequest(target: object.target),
        );
      } else {
        widget.onObjectContextMenuRequest?.call();
      }
    });
  }

  void _secondaryObjectMenu(EditorObjectTarget target, Offset global) {
    final object = resolveEditorObject(widget.state, target);
    if (object == null) return;
    if (target is! EditorGridImageTarget) _selectObject(target);
    if (widget.onObjectMenuRequested != null) {
      widget.onObjectMenuRequested!(
        EditorObjectMenuRequest(
          target: target,
          globalPosition: global,
          transient: true,
        ),
      );
    } else {
      _requestObjectMenu();
    }
  }

  void _prepareTextMenuSelection(
    EditorPosition position,
    TextAffinity affinity, {
    bool preserveSelection = true,
  }) {
    _clearDesktopSelectionFormatBar();
    _contextBar?.hide();
    _touchSelection = false;
    _focusNode.requestFocus();
    // 选区内右键保留方向和跨段范围，选区外则定位到鼠标处。
    final range = widget.state.normalizedSelection();
    final offset = _linearOffset(position);
    if (!preserveSelection ||
        _explicitObjectTarget != null ||
        range == null ||
        range.$1 == range.$2 ||
        offset < _linearOffset(range.$1) ||
        offset > _linearOffset(range.$2)) {
      _explicitObjectTarget = null;
      _setGridImageSelection(null);
      _verticalGoalX = null;
      _caretAffinity = affinity;
      widget.state.sealHistory();
      widget.state.updateSelection(EditorSelection.collapsed(position));
      _syncImeIfFocused(show: false);
    }
  }

  void _onSecondaryTapUp(TapUpDetails details, {bool objectsOnly = false}) {
    final global = details.globalPosition;
    final hit = _hitAtGlobal(global);
    if (hit != null && _trySelectImageAtomAt(hit.$1, global, select: false)) {
      _trySelectImageAtomAt(hit.$1, global);
      final norm = widget.state.normalizedSelection();
      EditorImageTarget? target;
      if (norm != null &&
          norm.$1.blockId == norm.$2.blockId &&
          norm.$2.offset == norm.$1.offset + 1) {
        final rawBlock = widget.state.textBlockById(norm.$1.blockId);
        final l1Offset = widget.state.toFoldedPosition(norm.$1).offset;
        final atom = rawBlock?.content.atoms[l1Offset];
        if (atom is ImageRun) {
          target = EditorImageTarget(norm.$1.blockId, l1Offset, atom.src);
        }
      }
      if (target == null) {
        final image = _computeImageAtomSelection();
        if (image != null) {
          target = EditorImageTarget(
            image.blockId,
            image.offset,
            image.image.src,
          );
        }
      }
      if (target != null) {
        _secondaryObjectMenu(target, global);
      }
      return;
    }
    final textMenu = objectsOnly ? null : widget.onTextContextMenuRequested;
    if (textMenu == null && widget.onObjectMenuRequested == null) return;
    for (final entry in _blockKeys.entries) {
      if (_objectRect(entry.value)?.contains(global) != true) continue;
      if (textMenu != null &&
          hit != null &&
          hit.$1.blockId == entry.key &&
          widget.state.textBlockById(entry.key) != null &&
          _explicitObjectTarget != EditorBlockTarget(entry.key)) {
        _prepareTextMenuSelection(hit.$1, hit.$2);
        textMenu(global);
        return;
      }
      if (widget.onObjectMenuRequested == null) return;
      if (_explicitObjectTarget == null &&
          widget.state.selection?.isCollapsed == false &&
          widget.state.textBlockById(entry.key) != null) {
        _showContextBarForSelection(anchor: global);
      } else {
        _secondaryObjectMenu(EditorBlockTarget(entry.key), global);
      }
      return;
    }
    // 标题/边框没有文本命中时，选择覆盖指针的最内层容器。
    (EditorContainerTarget, double)? closest;
    for (final entry in _containerKeys.entries) {
      final rect = _objectRect(entry.value);
      if (rect == null || !rect.contains(global)) continue;
      final area = rect.width * rect.height;
      if (closest == null || area < closest.$2) {
        closest = (EditorContainerTarget(entry.key.$2, entry.key.$1), area);
      }
    }
    if (closest != null) {
      if (widget.onObjectMenuRequested != null) {
        _secondaryObjectMenu(closest.$1, global);
      }
      return;
    }

    // 文末留白也允许粘贴，仅移动光标，打开菜单本身不能新增段落。
    if (textMenu == null || !_isAfterDocument(global)) return;
    final last = widget.state.blocks.last;
    _prepareTextMenuSelection(
      EditorPosition(blockId: last.id, offset: _displayBlockSelectionLength(last)),
      TextAffinity.upstream,
      preserveSelection: false,
    );
    textMenu(global);
  }
}
