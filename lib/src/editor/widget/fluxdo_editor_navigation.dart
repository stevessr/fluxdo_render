/// 桌面词/行/页/文首尾导航、按词/行删除、滚动监听与编辑目标滚屏 reveal 追踪。
part of 'fluxdo_editor.dart';

extension _FluxdoEditorNavigation on _FluxdoEditorState {
  // -----------------------------------------------------------------
  // 滚动跟随与视口矩形计算
  // -----------------------------------------------------------------

  void _onScrolled() {
    final pixels = _scrollPosition?.pixels ?? 0;
    final delta = pixels - _lastScrollPixels;
    _lastScrollPixels = pixels;
    if (delta != 0) {
      _clearDesktopSelectionFormatBar();
    }
    // 长文视口虚拟化：在浮层早退判定前驱动视口窗口同步，保证纯浏览滚屏也正常挂载/卸载。
    _onViewportScrolled();

    final tableRect = _tableEditingRect;
    if (tableRect != null && delta != 0) {
      _tableEditingRect = tableRect.translate(0, -delta);
    }
    if (_tableEditingRect != null) {
      _revealTableEditingRect(
        userScrolling:
            _scrollPosition?.userScrollDirection != ScrollDirection.idle,
      );
    }
    final codeRect = _codeEditingRect;
    if (codeRect != null && delta != 0) {
      _codeEditingRect = codeRect.translate(0, -delta);
    }
    if (_codeEditingRect != null) {
      _revealCodeEditingRect(
        userScrolling:
            _scrollPosition?.userScrollDirection != ScrollDirection.idle,
      );
    }
    if (_handles?.isShowing ?? false) {
      _handles!.update(yCompensation: delta);
    }
    if (_contextBar?.isShowing ?? false) {
      _contextBar!.reposition(yCompensation: delta);
    }
    if (_collapsedHandle?.isShowing ?? false) {
      _collapsedHandle!.translate(delta);
    }
    if (_lastImageAtomSel == null &&
        _caretInfo.value.$1 == null &&
        _tableEditingRect == null &&
        _codeEditingRect == null &&
        _dragGlobal == null &&
        !_longPressing &&
        !(_handles?.isShowing ?? false) &&
        !(_collapsedHandle?.isShowing ?? false) &&
        !(_contextBar?.isShowing ?? false)) {
      return;
    }
    // 合并同一帧内多次滚动回调，避免单帧重复执行 _afterFrame。
    if (_scrollRecomputeQueued) return;
    _scrollRecomputeQueued = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _scrollRecomputeQueued = false;
      if (mounted) {
        if (_dragGlobal != null) _applyPointerDrag(_dragGlobal!);
        if (_longPressPoint != null) _applyLongPressSelection(_longPressPoint!);
        _afterFrame();
      }
    });
  }

  void _bindScrollPosition() {
    final next = Scrollable.maybeOf(context)?.position;
    if (identical(next, _scrollPosition)) return;
    _scrollPosition?.removeListener(_onScrolled);
    _scrollPosition = next;
    _lastScrollPixels = next?.pixels ?? 0;
    _scrollPosition?.addListener(_onScrolled);
  }

  // -----------------------------------------------------------------
  // 软键盘与编辑目标滚屏 reveal 追踪
  // -----------------------------------------------------------------

  void _onCodeEditingRectChanged(String blockId, Rect? rect) {
    if (rect == null) {
      if (_codeEditingBlockId == blockId) {
        _codeEditingBlockId = null;
        _codeEditingRect = null;
        _codeReveal.reset();
        _syncViewportPinnedState();
      }
      return;
    }
    final changed = _codeEditingBlockId != blockId || _codeEditingRect != rect;
    final idChanged = _codeEditingBlockId != blockId;
    _codeEditingBlockId = blockId;
    _codeEditingRect = rect;
    if (idChanged) _syncViewportPinnedState();
    _revealCodeEditingRect(layoutChanged: changed);
  }

  void _revealCodeEditingRect({
    bool userScrolling = false,
    bool layoutChanged = false,
  }) {
    final key = _codeEditingBlockId;
    final rect = _codeEditingRect;
    final pos = _scrollPosition;
    if (key == null || rect == null || pos == null) return;
    final visible = _visibleViewportRect(forCaret: true);
    if (visible == null) return;
    final scrolling =
        userScrolling || pos.userScrollDirection != ScrollDirection.idle;
    if (!_codeReveal.shouldReveal(
      key: key,
      caret: rect,
      viewport: visible,
      userScrolling: scrolling,
      autoScrolling: pos.isScrollingNotifier.value && !scrolling,
      layoutChanged: layoutChanged,
    )) {
      return;
    }
    _scrollRectIntoVisibleViewport(rect);
  }

  void _exitIslandToParagraph(String blockId, {required bool after}) {
    widget.state.placeCaretBesideObject(blockId, after: after);
    _focusNode.requestFocus();
    _ime.syncFromState();
  }

  void _onTableEditingRectChanged(
    String tableId,
    ({(int, int) cell, Rect rect})? geometry,
  ) {
    if (geometry == null) {
      if (_tableEditingKey?.$1 == tableId) {
        _tableEditingKey = null;
        _tableEditingRect = null;
        _tableReveal.reset();
        _syncViewportPinnedState();
      }
      return;
    }
    final idChanged = _tableEditingKey?.$1 != tableId;
    _tableEditingKey = (tableId, geometry.cell);
    _tableEditingRect = geometry.rect;
    if (idChanged) _syncViewportPinnedState();
    _revealTableEditingRect();
  }

  void _revealTableEditingRect({bool userScrolling = false}) {
    final key = _tableEditingKey;
    final rect = _tableEditingRect;
    final pos = _scrollPosition;
    if (key == null || rect == null || pos == null) return;
    final visible = _visibleViewportRect(forCaret: true);
    if (visible == null) return;
    final scrolling =
        userScrolling || pos.userScrollDirection != ScrollDirection.idle;
    if (!_tableReveal.shouldReveal(
      key: key,
      caret: rect,
      viewport: visible,
      userScrolling: scrolling,
      autoScrolling: pos.isScrollingNotifier.value && !scrolling,
    )) {
      return;
    }
    _scrollRectIntoVisibleViewport(rect);
  }

  /// 将任意编辑目标矩形滚入正文有效视口（正文光标、表格单元格与代码块共用）。
  void _scrollRectIntoVisibleViewport(Rect targetRect) {
    final pos = _scrollPosition;
    if (pos == null || !pos.hasContentDimensions) return;
    if (pos.userScrollDirection != ScrollDirection.idle) return;
    final visible = _visibleViewportRect(forCaret: true);
    if (visible == null) return;
    final pad = math.min(
      24.0,
      math.max(0.0, (visible.height - targetRect.height) / 2),
    );
    final visBottom = visible.bottom - pad;
    final visTop = visible.top + pad;
    if (visBottom <= visTop) return;

    double? delta;
    if (targetRect.bottom > visBottom) {
      delta = targetRect.bottom - visBottom;
    } else if (targetRect.top < visTop) {
      delta = targetRect.top - visTop;
    }
    if (delta == null) return;
    final scrollTarget = (pos.pixels + delta).clamp(
      pos.minScrollExtent,
      pos.maxScrollExtent,
    );
    if ((scrollTarget - pos.pixels).abs() < 1) return;
    final generation = ++_revealScrollGeneration;
    pos
        .animateTo(
          scrollTarget,
          duration: const Duration(milliseconds: 120),
          curve: Curves.easeOut,
        )
        .then((_) {
          if (!mounted ||
              !identical(pos, _scrollPosition) ||
              generation != _revealScrollGeneration ||
              !pos.hasContentDimensions ||
              pos.isScrollingNotifier.value ||
              pos.userScrollDirection != ScrollDirection.idle) {
            return;
          }
          if (pos.outOfRange) {
            pos.jumpTo(
              pos.pixels.clamp(pos.minScrollExtent, pos.maxScrollExtent),
            );
          }
        });
  }

  /// 折叠光标越出有效可视区时平滑滚入视口。
  void _ensureCaretVisible(Rect caretGlobal, {bool layoutChanged = false}) {
    final pos = _scrollPosition;
    if (pos == null || !pos.hasContentDimensions) return;
    if (_handleDragging || _floatingCursor || _dragBase != null) return;
    final sel = widget.state.selection;
    if (sel == null || !sel.isCollapsed) return;
    final visible = _visibleViewportRect(forCaret: true);
    if (visible == null) return;
    final userScrolling = pos.userScrollDirection != ScrollDirection.idle;
    if (!_caretReveal.shouldReveal(
      key: widget.state.caretRevealKey,
      caret: caretGlobal,
      viewport: visible,
      userScrolling: userScrolling,
      autoScrolling: pos.isScrollingNotifier.value && !userScrolling,
      layoutChanged: layoutChanged,
    )) {
      return;
    }
    _scrollRectIntoVisibleViewport(caretGlobal);
  }

  /// 宿主滚动视口的全局矩形（已扣除键盘遮挡区域）。
  Rect? _visibleViewportRect({bool forCaret = false}) {
    final scrollableCtx = Scrollable.maybeOf(context)?.context;
    final vpBox = scrollableCtx?.findRenderObject();
    if (vpBox is! RenderBox || !vpBox.attached || !vpBox.hasSize) return null;
    final bounds = vpBox.localToGlobal(Offset.zero) & vpBox.size;
    final vpRect = forCaret
        ? widget.caretViewportInsets.deflateRect(bounds)
        : bounds;
    final mq = MediaQuery.maybeOf(context);
    final screenH = mq?.size.height ?? vpRect.bottom;
    final kbTop = screenH - (mq?.viewInsets.bottom ?? 0);
    final bottom = vpRect.bottom < kbTop ? vpRect.bottom : kbTop;
    if (bottom <= vpRect.top) return null;
    return Rect.fromLTRB(vpRect.left, vpRect.top, vpRect.right, bottom);
  }

  /// 手柄与上下文动作条的可见视口矩形（全局坐标）。
  Rect? _handleViewportRect() {
    final scrollableCtx = Scrollable.maybeOf(context)?.context;
    final vpBox = scrollableCtx?.findRenderObject();
    if (vpBox is RenderBox && vpBox.attached && vpBox.hasSize) {
      return _visibleViewportRect(forCaret: true) ?? Rect.zero;
    }
    final mq = MediaQuery.maybeOf(context);
    if (mq == null) return null;
    final inset = widget.caretViewportInsets.deflateRect(
      Offset.zero & mq.size,
    );
    final kbTop = mq.size.height - mq.viewInsets.bottom;
    final bottom = inset.bottom < kbTop ? inset.bottom : kbTop;
    if (bottom <= inset.top || inset.right <= inset.left) return Rect.zero;
    return Rect.fromLTRB(inset.left, inset.top, inset.right, bottom);
  }

  /// 正文实际布局与可见视口的交集，排除外侧留白与软键盘遮挡区域。
  Rect? _visibleContentRect() {
    final root = _rootKey.currentContext?.findRenderObject();
    if (root is! RenderBox || !root.attached || !root.hasSize) return null;
    var bounds = root.localToGlobal(Offset.zero) & root.size;
    final viewport = _visibleViewportRect(forCaret: true);
    if (viewport != null) bounds = bounds.intersect(viewport);
    final mq = MediaQuery.maybeOf(context);
    if (mq != null) {
      bounds = bounds.intersect(
        Rect.fromLTRB(
          0,
          0,
          mq.size.width,
          mq.size.height - mq.viewInsets.bottom,
        ),
      );
    }
    return bounds;
  }

  // -----------------------------------------------------------------
  // 拖拽边缘自动滚动
  // -----------------------------------------------------------------

  static const double _kAutoScrollEdge = 56.0;
  static const double _kAutoScrollMaxStep = 15.0;

  void _updateAutoScroll(Offset dragGlobal) {
    final visible = _floatingCursor
        ? _visibleContentRect()
        : _visibleViewportRect();
    if (_scrollPosition == null || visible == null || visible.isEmpty) {
      _stopAutoScroll();
      return;
    }
    final topDist = dragGlobal.dy - visible.top;
    final bottomDist = visible.bottom - dragGlobal.dy;
    double step = 0;
    if (topDist < _kAutoScrollEdge) {
      step =
          -_kAutoScrollMaxStep *
          (1 - topDist / _kAutoScrollEdge).clamp(0.0, 1.0);
    } else if (bottomDist < _kAutoScrollEdge) {
      step =
          _kAutoScrollMaxStep *
          (1 - bottomDist / _kAutoScrollEdge).clamp(0.0, 1.0);
    }
    _autoScrollStep = step;
    if (step != 0) {
      final ticker = _autoScrollTicker ??= createTicker(_onAutoScrollTick);
      if (!ticker.isActive) ticker.start();
    } else {
      _autoScrollTicker?.stop();
    }
  }

  void _onAutoScrollTick(Duration _) {
    final pos = _scrollPosition;
    final drag = _floatingCursor
        ? _floatingPos
        : _dragGlobal ?? _longPressPoint ?? _handleDragPoint;
    final dragging =
        _handleDragging ||
        _floatingCursor ||
        _dragBase != null ||
        _longPressing;
    if (pos == null || drag == null || _autoScrollStep == 0 || !dragging) {
      _stopAutoScroll();
      return;
    }
    final target = (pos.pixels + _autoScrollStep).clamp(
      pos.minScrollExtent,
      pos.maxScrollExtent,
    );
    if (target == pos.pixels) {
      _autoScrollTicker?.stop();
      return;
    }
    pos.jumpTo(target);
    if (_floatingCursor) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !_floatingCursor) return;
        final visible = _visibleContentRect();
        if (visible == null || visible.isEmpty) {
          _stopAutoScroll();
          return;
        }
        _floatingPos = _clampFloatingPosition(_floatingPos, visible);
        _floatingGhost?.markNeedsBuild();
        _applyFloatingHit(_floatingPos);
        _updateAutoScroll(_floatingPos);
      });
    } else if (_dragGlobal != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _dragGlobal != null) _applyPointerDrag(_dragGlobal!);
      });
    } else if (_longPressPoint != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _longPressPoint != null) {
          _applyLongPressSelection(_longPressPoint!);
        }
      });
    } else if (_handles?.isShowing ?? false) {
      _handles!.reapplyDrag();
    } else if (_collapsedHandle?.isShowing ?? false) {
      _onCollapsedHandleDragMoved(drag);
    }
  }

  void _stopAutoScroll() {
    _autoScrollStep = 0;
    _autoScrollTicker?.stop();
  }

  // -----------------------------------------------------------------
  // 桌面端词/行/文首尾/翻页导航、按词/行删除与垂直移动
  // -----------------------------------------------------------------

  EditorSelection _islandSelection(String blockId) => EditorSelection(
    base: EditorPosition(blockId: blockId, offset: 0),
    extent: EditorPosition(blockId: blockId, offset: 1),
  );

  void _moveCaretToDocumentBoundary(int direction, {required bool extend}) {
    final blocks = widget.state.blocks;
    if (blocks.isEmpty) return;
    final sel = widget.state.selection;
    final boundaryBlock = direction < 0 ? blocks.first : blocks.last;
    final target = direction < 0
        ? EditorPosition(blockId: boundaryBlock.id, offset: 0)
        : EditorPosition(
            blockId: boundaryBlock.id,
            offset: _displayBlockSelectionLength(boundaryBlock),
          );
    _caretAffinity = TextAffinity.downstream;
    if (extend && sel != null) {
      final base =
          boundaryBlock is IslandBlock &&
              sel.base == target &&
              sel.extent.blockId == boundaryBlock.id
          ? EditorPosition(
              blockId: boundaryBlock.id,
              offset: direction < 0 ? 1 : 0,
            )
          : sel.base;
      widget.state.updateSelection(
        boundaryBlock is IslandBlock && base == target
            ? _islandSelection(boundaryBlock.id)
            : EditorSelection(base: base, extent: target),
      );
    } else if (boundaryBlock is IslandBlock) {
      // 首/末块为孤岛时禁止折叠落岛，统一整选该孤岛 0..1。
      widget.state.updateSelection(_islandSelection(boundaryBlock.id));
    } else {
      widget.state.updateSelection(EditorSelection.collapsed(target));
    }
    _syncImeIfFocused(show: false);
  }

  void _moveCaretToLineBoundary(int direction, {required bool extend}) {
    final sel = widget.state.selection;
    if (sel == null) return;
    final pos = sel.extent;
    final block = _displayTextBlockById(pos.blockId);
    if (block == null) return;
    EditorPosition? target;
    var nextAffinity = TextAffinity.downstream;
    final doc = _toDocumentPosition(pos, affinity: _caretAffinity);
    final paragraph = doc == null
        ? null
        : _controller.registry.byId(doc.blockId)?.paragraph;
    if (doc != null && paragraph != null && paragraph.attached) {
      final at = TextPosition(offset: doc.renderOffset, affinity: _caretAffinity);
      final caret = paragraph.getOffsetForCaret(
        at,
        const Rect.fromLTWH(0, 0, 2, 20),
      );
      final lineY = caret.dy + _caretLineHeight / 2;
      final hit = paragraph.getPositionForOffset(
        Offset(direction < 0 ? -1000000 : 1000000, lineY),
      );
      target = _toEditorPosition(
        DocumentPosition(blockId: doc.blockId, renderOffset: hit.offset),
      );
      nextAffinity = direction < 0 ? TextAffinity.downstream : hit.affinity;
    }
    if (target == null) {
      final text = block.content.text;
      final off = pos.offset.clamp(0, text.length);
      final int targetOff;
      if (direction < 0) {
        targetOff = off == 0 ? 0 : text.lastIndexOf('\n', off - 1) + 1;
      } else {
        final nl = text.indexOf('\n', off);
        targetOff = nl >= 0 ? nl : text.length;
      }
      target = EditorPosition(blockId: block.id, offset: targetOff);
    }
    if (!extend && target.offset < block.taskPrefixLength) {
      target = target.copyWith(offset: block.taskPrefixLength);
    }
    _caretAffinity = nextAffinity;
    widget.state.updateSelection(
      extend
          ? EditorSelection(base: sel.base, extent: target)
          : EditorSelection.collapsed(target),
    );
    _syncImeIfFocused(show: false);
  }

  void _moveCaretByWord(int direction, {required bool extend}) {
    final sel = widget.state.selection;
    if (sel == null) return;
    final blocks = widget.state.blocks;
    if (!extend && !sel.isCollapsed) {
      final norm = widget.state.normalizedSelection()!;
      final target = direction < 0 ? norm.$1 : norm.$2;
      final ti = widget.state.indexOfBlock(target.blockId);
      _caretAffinity = TextAffinity.downstream;
      if (ti >= 0 && blocks[ti] is IslandBlock) {
        final adjIdx = direction < 0 ? ti - 1 : ti + 1;
        if (adjIdx >= 0 && adjIdx < blocks.length) {
          final adj = blocks[adjIdx];
          if (adj is IslandBlock) {
            widget.state.updateSelection(_islandSelection(adj.id));
          } else {
            widget.state.updateSelection(
              EditorSelection.collapsed(
                EditorPosition(
                  blockId: adj.id,
                  offset: direction < 0 ? _displayBlockSelectionLength(adj) : 0,
                ),
              ),
            );
          }
        } else {
          widget.state.updateSelection(_islandSelection(blocks[ti].id));
        }
        _syncImeIfFocused(show: false);
        return;
      }
      widget.state.updateSelection(EditorSelection.collapsed(target));
      _syncImeIfFocused(show: false);
      return;
    }
    final pos = sel.extent;
    final block = _displayTextBlockById(pos.blockId);
    if (block == null) {
      _caretAffinity = TextAffinity.downstream;
      widget.state.moveCaretHorizontal(direction, extend: extend);
      _syncImeIfFocused(show: false);
      return;
    }
    EditorPosition? target;
    final doc = _toDocumentPosition(pos, affinity: _caretAffinity);
    final paragraph = doc == null
        ? null
        : _controller.registry.byId(doc.blockId)?.paragraph;
    if (doc != null && paragraph != null && paragraph.attached) {
      final geometry = ParagraphGeometry(paragraph);
      final plain = geometry.plainText;
      var cursor = doc.renderOffset.clamp(0, plain.length);
      if (direction < 0) {
        while (cursor > 0 &&
            TextLayoutMetrics.isWhitespace(plain.codeUnitAt(cursor - 1))) {
          cursor--;
        }
        if (cursor > 0) {
          final wb = geometry.getWordBoundary(TextPosition(offset: cursor - 1));
          cursor = wb.start.clamp(0, cursor - 1);
        }
      } else {
        while (cursor < plain.length &&
            TextLayoutMetrics.isWhitespace(plain.codeUnitAt(cursor))) {
          cursor++;
        }
        if (cursor < plain.length) {
          final wb = geometry.getWordBoundary(TextPosition(offset: cursor));
          cursor = wb.end.clamp(cursor + 1, plain.length);
        }
      }
      if (cursor != doc.renderOffset) {
        target = _toEditorPosition(
          DocumentPosition(blockId: doc.blockId, renderOffset: cursor),
        );
      }
    }
    if (target == null || target == pos) {
      final idx = widget.state.indexOfBlock(block.id);
      final neighborIdx = direction < 0 ? idx - 1 : idx + 1;
      if (neighborIdx < 0 || neighborIdx >= blocks.length) return;
      final neighbor = blocks[neighborIdx];
      _caretAffinity = TextAffinity.downstream;
      if (neighbor is IslandBlock) {
        if (extend) {
          final extent = EditorPosition(
            blockId: neighbor.id,
            offset: direction < 0 ? 0 : 1,
          );
          widget.state.updateSelection(
            sel.base == extent
                ? _islandSelection(neighbor.id)
                : EditorSelection(base: sel.base, extent: extent),
          );
        } else {
          // 跨块进入孤岛禁止折叠落岛，统一整选该孤岛 0..1。
          widget.state.updateSelection(_islandSelection(neighbor.id));
        }
        _syncImeIfFocused(show: false);
        return;
      }
      target = EditorPosition(
        blockId: neighbor.id,
        offset: direction < 0 ? _displayBlockSelectionLength(neighbor) : 0,
      );
    }
    _caretAffinity = TextAffinity.downstream;
    widget.state.updateSelection(
      extend
          ? EditorSelection(base: sel.base, extent: target)
          : EditorSelection.collapsed(target),
    );
    _syncImeIfFocused(show: false);
  }

  void _moveCaretByPage(int direction, {required bool extend}) {
    final sel = widget.state.selection;
    if (sel == null) return;
    final blocks = widget.state.blocks;
    if (blocks.isEmpty) return;

    final EditorPosition anchorPos;
    if (!extend && !sel.isCollapsed) {
      final norm = widget.state.normalizedSelection();
      anchorPos = norm == null
          ? sel.extent
          : (direction < 0 ? norm.$1 : norm.$2);
    } else {
      anchorPos = sel.extent;
    }

    final curIdx = widget.state.indexOfBlock(anchorPos.blockId);
    if (curIdx < 0) return;
    final curBlock = blocks[curIdx];
    final extendBase =
        extend &&
            curBlock is IslandBlock &&
            direction < 0 &&
            sel.base.blockId == curBlock.id &&
            sel.base.offset == 0
        ? EditorPosition(blockId: curBlock.id, offset: 1)
        : sel.base;

    void applyTarget(
      EditorBlock targetBlock, {
      EditorPosition? textPos,
      TextAffinity affinity = TextAffinity.downstream,
    }) {
      if (targetBlock is IslandBlock) {
        _caretAffinity = TextAffinity.downstream;
        if (extend) {
          final extent = EditorPosition(
            blockId: targetBlock.id,
            offset: direction > 0 ? 1 : 0,
          );
          widget.state.updateSelection(
            extendBase == extent
                ? _islandSelection(targetBlock.id)
                : EditorSelection(base: extendBase, extent: extent),
          );
        } else {
          // 翻页落点命中孤岛禁止折叠落岛，统一整选该孤岛 0..1。
          widget.state.updateSelection(_islandSelection(targetBlock.id));
        }
        _syncImeIfFocused(show: false);
        return;
      }
      final targetIdx = widget.state.indexOfBlock(targetBlock.id);
      final (pos, nextAffinity) = textPos != null
          ? (textPos, affinity)
          : _verticalEntryPositionForTextBlock(
              targetIdx,
              fromTop: direction > 0,
              goalX: _verticalGoalX,
            );
      _caretAffinity = nextAffinity;
      widget.state.updateSelection(
        extend
            ? EditorSelection(base: extendBase, extent: pos)
            : EditorSelection.collapsed(pos),
      );
      _syncImeIfFocused(show: false);
    }

    Rect? anchorRect;
    if (curBlock is TextBlock) {
      final docPos = _toDocumentPosition(anchorPos, affinity: _caretAffinity);
      if (docPos != null) {
        anchorRect = _hitTester.editingCaretRectAt(
          docPos,
          lineHeight: _caretLineHeight,
        );
      }
    }
    anchorRect ??=
        _objectRect(_blockKeys[curBlock.id]) ??
        _objectRect(_islandKeys[curBlock.id]);

    if (anchorRect == null) {
      final stepIdx = curIdx + direction;
      if (stepIdx >= 0 && stepIdx < blocks.length) {
        applyTarget(blocks[stepIdx]);
      } else {
        _moveCaretToDocumentBoundary(direction, extend: extend);
      }
      return;
    }

    final viewport = _visibleViewportRect(forCaret: true);
    final pageStep = math.max(
      _caretLineHeight * 3,
      (viewport?.height ?? 400.0) * 0.85,
    );
    final probeX = curBlock is TextBlock
        ? (_verticalGoalX ??= anchorRect.center.dx)
        : (_verticalGoalX ?? anchorRect.left);
    final originY = curBlock is IslandBlock
        ? (direction > 0 ? anchorRect.bottom : anchorRect.top)
        : anchorRect.center.dy;
    final hit = _hitTester.positionAt(
      Offset(probeX, originY + direction * pageStep),
      hitTestRoot: _rootKey.currentContext?.findRenderObject(),
    );
    final next = hit == null ? null : _toEditorPosition(hit);

    // 当前单选孤岛且翻页未离开该孤岛（如超高孤岛或下块未挂载）：按逻辑块序迈出，
    // 禁止直接跳飞文首/文末，也禁止退化为折叠落岛。
    if (curBlock is IslandBlock &&
        (next == null || next.blockId == curBlock.id)) {
      final stepIdx = curIdx + direction;
      if (stepIdx >= 0 && stepIdx < blocks.length) {
        applyTarget(blocks[stepIdx]);
      }
      return;
    }

    if (next == null || next == anchorPos) {
      _moveCaretToDocumentBoundary(direction, extend: extend);
      return;
    }

    final targetIdx = widget.state.indexOfBlock(next.blockId);
    if (targetIdx < 0) {
      _moveCaretToDocumentBoundary(direction, extend: extend);
      return;
    }
    final targetBlock = blocks[targetIdx];
    if (targetBlock is IslandBlock) {
      applyTarget(targetBlock);
      return;
    }
    applyTarget(targetBlock, textPos: next, affinity: hit!.affinity);
  }

  void _deleteWord(int direction) {
    final sel = widget.state.selection;
    if (sel == null) return;
    if (!sel.isCollapsed) {
      widget.state.deleteSelection();
      return;
    }
    widget.state.runAtomicEdit(() {
      _moveCaretByWord(direction, extend: true);
      if (widget.state.selection != null &&
          !widget.state.selection!.isCollapsed) {
        widget.state.deleteSelection();
      } else if (direction < 0) {
        widget.state.backspace();
      } else {
        widget.state.deleteForward();
      }
    });
  }

  void _deleteToLineBoundary(int direction) {
    final sel = widget.state.selection;
    if (sel == null) return;
    if (!sel.isCollapsed) {
      widget.state.deleteSelection();
      return;
    }
    widget.state.runAtomicEdit(() {
      _moveCaretToLineBoundary(direction, extend: true);
      if (widget.state.selection != null &&
          !widget.state.selection!.isCollapsed) {
        widget.state.deleteSelection();
      } else if (direction < 0) {
        widget.state.backspace();
      }
    });
  }

  /// 按列对齐目标 [goalX] 在指定文本块 [blockIndex] 的首行或末行解析落点；
  /// 当块未挂载渲染对象（如长文虚拟化离屏）时回退至逻辑段首/段尾。
  (EditorPosition, TextAffinity) _verticalEntryPositionForTextBlock(
    int blockIndex, {
    required bool fromTop,
    double? goalX,
  }) {
    final block = widget.state.blocks[blockIndex] as TextBlock;
    final renderId = _renderIdOf(blockIndex);
    final paragraph = _controller.registry.byId(renderId)?.paragraph;
    if (paragraph != null && paragraph.attached && paragraph.hasSize) {
      final lineHeight = _caretLineHeight;
      final localX = goalX != null
          ? paragraph.globalToLocal(Offset(goalX, 0)).dx
          : 0.0;
      final localY = fromTop
          ? math.min(lineHeight / 2, paragraph.size.height / 2)
          : math.max(paragraph.size.height - lineHeight / 2, 0.0);
      final tp = paragraph.getPositionForOffset(Offset(localX, localY));
      final mapped = _toEditorPosition(
        DocumentPosition(
          blockId: renderId,
          renderOffset: tp.offset,
          affinity: tp.affinity,
        ),
      );
      if (mapped != null && mapped.blockId == block.id) {
        return (mapped, tp.affinity);
      }
    }
    return (
      EditorPosition(
        blockId: block.id,
        offset: fromTop ? 0 : _displayBlockSelectionLength(block),
      ),
      TextAffinity.downstream,
    );
  }

  void _moveCaretVertical(int direction, {required bool extend}) {
    final sel = widget.state.selection;
    if (sel == null) return;
    final blocks = widget.state.blocks;
    if (blocks.isEmpty) return;

    // 非扩选且存在非折叠选区时，按移动方向从选区首/尾端起步。
    final EditorPosition anchorPos;
    if (!extend && !sel.isCollapsed) {
      final norm = widget.state.normalizedSelection();
      anchorPos = norm == null
          ? sel.extent
          : (direction < 0 ? norm.$1 : norm.$2);
    } else {
      anchorPos = sel.extent;
    }

    final curIdx = widget.state.indexOfBlock(anchorPos.blockId);
    if (curIdx < 0) return;
    final curBlock = blocks[curIdx];

    // 1. 当前位于 TextBlock 时，优先在块内相邻视觉行间垂直移动并保持列对齐。
    if (curBlock is TextBlock) {
      final docPos = _toDocumentPosition(anchorPos, affinity: _caretAffinity);
      final paragraph = docPos == null
          ? null
          : _controller.registry.byId(docPos.blockId)?.paragraph;
      final caret = docPos == null
          ? null
          : _hitTester.editingCaretRectAt(docPos, lineHeight: _caretLineHeight);
      if (docPos != null &&
          caret != null &&
          paragraph != null &&
          paragraph.attached &&
          paragraph.hasSize) {
        final goalX = _verticalGoalX ??= caret.center.dx;
        final localTop = paragraph.globalToLocal(caret.topLeft).dy;
        final localBottom = paragraph.globalToLocal(caret.bottomLeft).dy;
        final localX = paragraph.globalToLocal(Offset(goalX, 0)).dx;

        DocumentPosition? tryProbeInParagraph(double probeY) {
          if (probeY < 0 || probeY > paragraph.size.height) return null;
          final tp = paragraph.getPositionForOffset(Offset(localX, probeY));
          final candidate = DocumentPosition(
            blockId: docPos.blockId,
            renderOffset: tp.offset,
            affinity: tp.affinity,
          );
          final nextCaret = _hitTester.editingCaretRectAt(
            candidate,
            lineHeight: _caretLineHeight,
          );
          if (nextCaret == null) return null;
          final movedVisually = direction < 0
              ? nextCaret.top < caret.top - 1.0
              : nextCaret.top > caret.top + 1.0;
          return movedVisually ? candidate : null;
        }

        final primaryY = direction < 0
            ? localTop - caret.height / 2
            : localBottom + caret.height / 2;
        var inBlockHit = tryProbeInParagraph(primaryY);

        // 行内大图撑高当前行盒时，caret 贴行底，向上探测可能仍落在本行图内；
        // 按渲染偏移所在整行盒外沿补探一次。
        if (inBlockHit == null && direction < 0 && localTop > 1.0) {
          final plainLen = paragraph.text
              .toPlainText(includeSemanticsLabels: false, includePlaceholders: true)
              .length;
          final probeStart = docPos.renderOffset > 0
              ? docPos.renderOffset - 1
              : 0;
          final probeEnd = math.min(probeStart + 1, plainLen);
          if (probeEnd > probeStart) {
            final boxes = paragraph.getBoxesForSelection(
              TextSelection(baseOffset: probeStart, extentOffset: probeEnd),
              boxHeightStyle: ui.BoxHeightStyle.max,
            );
            if (boxes.isNotEmpty) {
              var minTop = boxes.first.top;
              for (final b in boxes.skip(1)) {
                if (b.top < minTop) minTop = b.top;
              }
              if (minTop < localTop - 1.0) {
                inBlockHit = tryProbeInParagraph(minTop - caret.height / 2);
              }
            }
          }
        }

        if (inBlockHit != null) {
          final nextPos = _toEditorPosition(inBlockHit);
          if (nextPos != null && nextPos != anchorPos) {
            _caretAffinity = inBlockHit.affinity;
            widget.state.updateSelection(
              extend
                  ? EditorSelection(base: sel.base, extent: nextPos)
                  : EditorSelection.collapsed(nextPos),
            );
            _syncImeIfFocused(show: false);
            return;
          }
        }
      }
    }

    // 2. 已在当前块首/末视觉行（或当前位于 IslandBlock）：按逻辑块序步进，
    //    避免被表格/代码块等孤岛或容器标题行阻断，且绝不生成非法折叠落岛选区。
    final targetIdx = curIdx + direction;
    if (targetIdx < 0 || targetIdx >= blocks.length) {
      if (curBlock is IslandBlock) return;
      final endpoint = EditorPosition(
        blockId: curBlock.id,
        offset: direction < 0 ? 0 : _displayBlockSelectionLength(curBlock),
      );
      if (endpoint == sel.extent && (extend || sel.isCollapsed)) return;
      _caretAffinity = TextAffinity.downstream;
      widget.state.updateSelection(
        extend
            ? EditorSelection(base: sel.base, extent: endpoint)
            : EditorSelection.collapsed(endpoint),
      );
      _syncImeIfFocused(show: false);
      return;
    }

    final extendBase =
        extend &&
            curBlock is IslandBlock &&
            direction < 0 &&
            sel.base.blockId == curBlock.id &&
            sel.base.offset == 0
        ? EditorPosition(blockId: curBlock.id, offset: 1)
        : sel.base;

    final nextBlock = blocks[targetIdx];
    if (nextBlock is IslandBlock) {
      _caretAffinity = TextAffinity.downstream;
      if (extend) {
        widget.state.updateSelection(
          EditorSelection(
            base: extendBase,
            extent: EditorPosition(
              blockId: nextBlock.id,
              offset: direction > 0 ? 1 : 0,
            ),
          ),
        );
      } else {
        widget.state.updateSelection(
          EditorSelection(
            base: EditorPosition(blockId: nextBlock.id, offset: 0),
            extent: EditorPosition(blockId: nextBlock.id, offset: 1),
          ),
        );
      }
      _syncImeIfFocused(show: false);
      return;
    }

    final (nextPos, nextAffinity) = _verticalEntryPositionForTextBlock(
      targetIdx,
      fromTop: direction > 0,
      goalX: _verticalGoalX,
    );
    _caretAffinity = nextAffinity;
    widget.state.updateSelection(
      extend
          ? EditorSelection(base: extendBase, extent: nextPos)
          : EditorSelection.collapsed(nextPos),
    );
    _syncImeIfFocused(show: false);
  }

  // -----------------------------------------------------------------
  // 坐标桥接与光标几何计算
  // -----------------------------------------------------------------

  SelectableBlockId _renderIdOf(int index) => SelectableBlockId(index);

  DocumentPosition? _toDocumentPosition(
    EditorPosition pos, {
    TextAffinity affinity = TextAffinity.downstream,
  }) {
    final index = widget.state.indexOfBlock(pos.blockId);
    if (index < 0) return null;
    final id = _renderIdOf(index);
    final proj = _controller.registry.logicalById(id)?.projection;
    final atEditPos = widget.state.lastEditPos == pos;
    final renderOffset = proj == null
        ? pos.offset
        : atEditPos
        ? proj.renderEndForContent(pos.offset)
        : proj.renderOffsetForContent(pos.offset);
    return DocumentPosition(
      blockId: id,
      renderOffset: renderOffset,
      affinity: affinity,
    );
  }

  DocumentSelection? _toDocumentSelection(EditorSelection? sel) {
    if (sel == null || sel.isCollapsed) return null;
    final base = _toDocumentPosition(sel.base);
    final extent = _toDocumentPosition(sel.extent);
    if (base == null || extent == null) return null;
    return DocumentSelection(base: base, extent: extent);
  }

  EditorPosition? _toEditorPosition(DocumentPosition pos) {
    final index = pos.blockId.docOrder;
    final blocks = widget.state.blocks;
    if (index < 0 || index >= blocks.length) return null;
    final proj = _controller.registry.logicalById(pos.blockId)?.projection;
    final offset =
        proj?.contentOffsetForRender(pos.renderOffset) ?? pos.renderOffset;
    return EditorPosition(blockId: blocks[index].id, offset: offset);
  }

  void _ensureCaretLineHeight(TextStyle base) {
    final sel = widget.state.selection;
    final block = sel == null
        ? null
        : widget.state.textBlockById(sel.extent.blockId);
    final kind = block?.kind ?? TextBlockKind.paragraph;
    final level = block?.headingLevel ?? 1;
    final headingTheme = kind == TextBlockKind.heading
        ? FluxdoRenderStyle.of(Theme.of(context))
        : null;
    final key = (base, kind, level, _typographySpec, headingTheme);
    if (_caretHeightKey == key) return;
    _caretHeightKey = key;
    final style = headingTheme != null
        ? headingTheme.applyHeading(
            headingStyleFor(base, level, typographySpec: _typographySpec),
          )
        : base;
    final painter = TextPainter(
      text: TextSpan(text: ' ', style: style),
      textDirection: TextDirection.ltr,
    )..layout();
    _caretLineHeight = painter.preferredLineHeight;
    painter.dispose();
  }

  /// 计算当前 composing 文本在编辑器局部坐标系中的包围盒，不可用时返回 null。
  Rect? _computeLocalComposingRect(RenderBox rootBox) {
    if (!widget.state.hasComposing) return null;
    final sel = widget.state.selection;
    if (sel == null || !sel.isSingleBlock) return null;
    final blockIndex = widget.state.indexOfBlock(sel.extent.blockId);
    if (blockIndex < 0) return null;
    final block = widget.state.blocks[blockIndex];
    if (block is! TextBlock) return null;
    final displayBlock = widget.state.displayBlockFor(block);
    final id = _renderIdOf(blockIndex);
    final geometry = _controller.registry.byId(id)?.geometry;
    final proj = _controller.registry.logicalById(id)?.projection;
    if (geometry == null || !geometry.isLive || proj == null) return null;
    final composing = widget.state.composing;
    final maxLen = displayBlock.content.length;
    final start = composing.start.clamp(0, maxLen);
    final end = composing.end.clamp(start, maxLen);
    if (start >= end) return null;
    final rs = proj.renderOffsetForContent(start);
    var re = proj.renderEndForContent(end);
    if (re <= rs) re = proj.renderOffsetForContent(end);
    if (rs >= re) return null;
    final boxes = geometry.getBoxesForSelection(
      TextSelection(baseOffset: rs, extentOffset: re),
    );
    Rect? unionInParagraph;
    for (final box in boxes) {
      final rect = box.toRect();
      if (rect.isEmpty) continue;
      unionInParagraph = unionInParagraph == null
          ? rect
          : unionInParagraph.expandToInclude(rect);
    }
    if (unionInParagraph == null) return null;
    final paraBox = geometry.renderBox;
    final topLeft = rootBox.globalToLocal(
      paraBox.localToGlobal(unionInParagraph.topLeft),
    );
    final bottomRight = rootBox.globalToLocal(
      paraBox.localToGlobal(unionInParagraph.bottomRight),
    );
    final localRect = Rect.fromPoints(topLeft, bottomRight);
    return localRect.isEmpty ? null : localRect;
  }

  bool _hasInlineCodeAtChar(EditableTextContent content, int index) {
    if (index < 0 || index >= content.length) return false;
    for (final mark in content.marks) {
      if (mark.kind == MarkKind.inlineCode &&
          index >= mark.start &&
          index < mark.end) {
        return true;
      }
    }
    return false;
  }

  /// WYSIWYG 模式下折叠光标位于行内代码左/右边界时，按当前归属施加 2px 内/外侧偏置。
  double _inlineCodeBoundaryCaretBias(EditorSelection sel) {
    if (widget.state.mode != EditorMode.wysiwyg || !sel.isCollapsed) {
      return 0.0;
    }
    final block = widget.state.textBlockById(sel.extent.blockId);
    if (block == null) return 0.0;
    final content = block.content;
    final offset = sel.extent.offset.clamp(0, content.length);
    final leftHasCode = offset > 0 && _hasInlineCodeAtChar(content, offset - 1);
    final rightHasCode =
        offset < content.length && _hasInlineCodeAtChar(content, offset);
    if (leftHasCode == rightHasCode) return 0.0;
    final inCode = widget.state.effectiveMarksAtCaret().contains(
      MarkKind.inlineCode,
    );
    final dir = Directionality.maybeOf(context) == TextDirection.rtl
        ? -1.0
        : 1.0;
    if (leftHasCode) {
      return (inCode ? -2.0 : 2.0) * dir;
    }
    return (inCode ? 2.0 : -2.0) * dir;
  }

  Rect? _computeLocalCaretRect() {
    if (_explicitObjectTarget != null) return null;
    final sel = widget.state.selection;
    if (sel == null ||
        !sel.isCollapsed ||
        (!_focusNode.hasPrimaryFocus && !_floatingCursor)) {
      return null;
    }
    final docPos = _toDocumentPosition(sel.extent, affinity: _caretAffinity);
    if (docPos == null) return null;
    final globalRect =
        _hitTester.editingCaretRectAt(docPos, lineHeight: _caretLineHeight) ??
        _hitTester.caretRectAt(docPos);
    if (globalRect == null) return null;
    final rootBox = _rootKey.currentContext?.findRenderObject();
    if (rootBox is! RenderBox || !rootBox.attached) return null;
    final topLeft = rootBox.globalToLocal(globalRect.topLeft);
    final bias = _inlineCodeBoundaryCaretBias(sel);
    final dx = bias == 0.0
        ? topLeft.dx
        : (topLeft.dx + bias).clamp(
            0.0,
            rootBox.hasSize ? rootBox.size.width : double.infinity,
          );
    return Offset(dx, topLeft.dy) & globalRect.size;
  }

  // -----------------------------------------------------------------
  // 长文视口级惰性虚拟化协同（动态强制常驻、滚动节流与高度校准）
  // -----------------------------------------------------------------

  /// 基于当前运行态动态推导必须强制常驻（不可卸载）的块 id 与顶层容器组 id。
  ({Set<String> blockIds, Set<String> containerGroupIds})
  _collectPinnedViewportTargets() {
    final state = widget.state;
    final blockIds = <String>{};
    final containerGroupIds = <String>{};

    // 1. 当前选区端点（base / extent）及 IME composing 所在块。
    final sel = state.selection;
    if (sel != null) {
      blockIds.add(sel.base.blockId);
      blockIds.add(sel.extent.blockId);
    }

    // 2. 即时渲染活跃块与尚未折叠的源码视图块。
    if (state.mode == EditorMode.ir) {
      for (final block in state.blocks) {
        if (block is TextBlock &&
            (state.isIrActiveBlock(block.id) ||
                !identical(state.displayBlockFor(block), block))) {
          blockIds.add(block.id);
        }
      }
    }

    // 3. 处于编辑态或待自动进入编辑态的孤岛块（表格 / 代码块 / 预览源码块）。
    if (_contextTableId != null) blockIds.add(_contextTableId!);
    if (_tableEditingKey != null) blockIds.add(_tableEditingKey!.$1);
    if (_codeEditingBlockId != null) blockIds.add(_codeEditingBlockId!);
    if (_pendingAutoEditBlockIds.isNotEmpty) {
      blockIds.addAll(_pendingAutoEditBlockIds);
    }
    for (final entry in _islandKeys.entries) {
      if (_isIslandKeyEditingPendingInline(entry.value)) {
        blockIds.add(entry.key);
      }
    }

    // 4. 当前选中对象与网格图片子选中。
    final explicit = _explicitObjectTarget;
    if (explicit != null) {
      blockIds.add(explicit.blockId);
      if (explicit is EditorContainerTarget) {
        containerGroupIds.add(explicit.groupId);
      }
    }
    if (_gridImageSel != null) blockIds.add(_gridImageSel!.$1);
    if (_lastImageAtomSel != null) blockIds.add(_lastImageAtomSel!.blockId);
    if (_lastIslandSel != null) blockIds.add(_lastIslandSel!.island.id);

    // 5. 手势拖选/长按/浮动光标期间的固定锚点块，避免滚屏扩选途中丢失锚点。
    if (_dragBase != null) blockIds.add(_dragBase!.blockId);
    if (_dragUnit != null) {
      blockIds.add(_dragUnit!.base.blockId);
      blockIds.add(_dragUnit!.extent.blockId);
    }
    if (_longPressUnit != null) {
      blockIds.add(_longPressUnit!.base.blockId);
      blockIds.add(_longPressUnit!.extent.blockId);
    }
    if (_floatingExtendBase != null) {
      blockIds.add(_floatingExtendBase!.blockId);
    }

    return (blockIds: blockIds, containerGroupIds: containerGroupIds);
  }

  /// 同步长文虚拟化强制常驻集合，帧构建期间自动延迟至帧后以防异常。
  void _syncViewportPinnedState() {
    if (!mounted || _deactivated || !_viewportVirtualizer.isActive) return;
    final phase = SchedulerBinding.instance.schedulerPhase;
    if (phase == SchedulerPhase.persistentCallbacks ||
        phase == SchedulerPhase.midFrameMicrotasks) {
      if (_viewportPinnedSyncScheduled) return;
      _viewportPinnedSyncScheduled = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _viewportPinnedSyncScheduled = false;
        if (!mounted || _deactivated || !_viewportVirtualizer.isActive) return;
        final pinned = _collectPinnedViewportTargets();
        final changed = _viewportVirtualizer.updatePinned(
          pinnedBlockIds: pinned.blockIds,
          pinnedContainerGroupIds: pinned.containerGroupIds,
          notify: true,
        );
        if (changed && !_stateAfterFrameScheduled) {
          _stateAfterFrameScheduled = true;
          WidgetsBinding.instance.addPostFrameCallback((_) {
            _stateAfterFrameScheduled = false;
            _afterFrame();
          });
          SchedulerBinding.instance.scheduleFrame();
        }
      });
      return;
    }
    final pinned = _collectPinnedViewportTargets();
    _viewportVirtualizer.updatePinned(
      pinnedBlockIds: pinned.blockIds,
      pinnedContainerGroupIds: pinned.containerGroupIds,
      notify: true,
    );
  }

  /// 响应外层滚动通知驱动视口缓冲窗口更新（含位移节流与帧合并校准）。
  void _onViewportScrolled() {
    if (!mounted || _deactivated || !_viewportVirtualizer.isActive) return;
    final pos = _scrollPosition;
    if (pos == null ||
        pos.axis != Axis.vertical ||
        !pos.hasPixels ||
        !pos.hasViewportDimension) {
      return;
    }
    final phase = SchedulerBinding.instance.schedulerPhase;
    final canNotifyNow =
        phase != SchedulerPhase.persistentCallbacks &&
        phase != SchedulerPhase.midFrameMicrotasks;
    if (canNotifyNow) {
      _viewportVirtualizer.updateFromScroll(
        pixels: pos.pixels,
        viewportDimension: pos.viewportDimension,
        notify: true,
      );
    }
    if (!_viewportWindowSyncScheduled) {
      _viewportWindowSyncScheduled = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _viewportWindowSyncScheduled = false;
        if (!mounted || _deactivated || !_viewportVirtualizer.isActive) return;
        _calibrateViewportFromLayout(notify: true);
      });
    }
  }

  /// 帧后根据真实布局几何校准编辑器局部可视区与滚动基准偏移。
  void _calibrateViewportFromLayout({bool notify = true}) {
    if (!mounted || _deactivated || !_viewportVirtualizer.isActive) return;
    final rootBox = _rootKey.currentContext?.findRenderObject();
    if (rootBox is! RenderBox || !rootBox.attached || !rootBox.hasSize) return;
    final rootTop = rootBox.localToGlobal(Offset.zero).dy;
    if (!rootTop.isFinite) return;

    final scrollableCtx = Scrollable.maybeOf(context)?.context;
    final vpBox = scrollableCtx?.findRenderObject();
    final pos = _scrollPosition;
    final hasVerticalScroll =
        pos != null &&
        pos.axis == Axis.vertical &&
        pos.hasPixels &&
        pos.hasViewportDimension;

    double? visibleTop;
    double? visibleBottom;
    double? currentPixels;

    if (vpBox is RenderBox && vpBox.attached && vpBox.hasSize) {
      final vpTop = vpBox.localToGlobal(Offset.zero).dy;
      if (vpTop.isFinite) {
        visibleTop = vpTop - rootTop;
        visibleBottom = visibleTop + vpBox.size.height;
        if (hasVerticalScroll) {
          currentPixels = pos.pixels;
        }
      }
    } else {
      final mq = MediaQuery.maybeOf(context);
      if (mq != null && mq.size.height.isFinite && mq.size.height > 0) {
        visibleTop = -rootTop;
        visibleBottom = mq.size.height - rootTop;
      }
    }

    if (visibleTop == null || visibleBottom == null) return;
    final changed = _viewportVirtualizer.calibrateFromLayout(
      visibleTopInEditor: visibleTop,
      visibleBottomInEditor: visibleBottom,
      currentScrollPixels: currentPixels,
      notify: notify,
    );
    if (changed && !_stateAfterFrameScheduled) {
      _stateAfterFrameScheduled = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _stateAfterFrameScheduled = false;
        _afterFrame();
      });
      SchedulerBinding.instance.scheduleFrame();
    }
  }

  /// 顶层项布局测量回调：写入高度缓存并在累计偏差足够大时帧后合并校准窗口。
  void _onViewportItemMeasured(String itemKey, double height) {
    if (!mounted || _deactivated || !_viewportVirtualizer.isActive) return;
    final needCalibrate = _viewportVirtualizer.recordMeasuredHeight(
      itemKey,
      height,
    );
    if (!needCalibrate || _viewportMeasureCalibrationScheduled) return;
    _viewportMeasureCalibrationScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _viewportMeasureCalibrationScheduled = false;
      if (!mounted || _deactivated || !_viewportVirtualizer.isActive) return;
      _calibrateViewportFromLayout(notify: true);
    });
  }

  // -----------------------------------------------------------------
  // 键盘事件分发实现
  // -----------------------------------------------------------------

  bool _isModifierOnlyKey(LogicalKeyboardKey key) =>
      key == LogicalKeyboardKey.shift ||
      key == LogicalKeyboardKey.shiftLeft ||
      key == LogicalKeyboardKey.shiftRight ||
      key == LogicalKeyboardKey.control ||
      key == LogicalKeyboardKey.controlLeft ||
      key == LogicalKeyboardKey.controlRight ||
      key == LogicalKeyboardKey.meta ||
      key == LogicalKeyboardKey.metaLeft ||
      key == LogicalKeyboardKey.metaRight ||
      key == LogicalKeyboardKey.alt ||
      key == LogicalKeyboardKey.altLeft ||
      key == LogicalKeyboardKey.altRight ||
      key == LogicalKeyboardKey.capsLock;

  KeyEventResult _handleEditorKeyEvent(FocusNode node, KeyEvent event) {
    if (!node.hasPrimaryFocus) return KeyEventResult.ignored;
    observeModifierKeyEvent(event);
    final isNonModifierDown =
        event is KeyDownEvent && !_isModifierOnlyKey(event.logicalKey);
    if (isNonModifierDown) {
      _clearIrClickFreeze(sync: true);
      _clearDesktopSelectionFormatBar();
    }
    if (widget.keyEventInterceptor?.call(event) ?? false) {
      if (isNonModifierDown) {
        _verticalGoalX = null;
        _touchSelection = false;
      }
      return KeyEventResult.handled;
    }
    if (isNonModifierDown &&
        event.logicalKey != LogicalKeyboardKey.arrowUp &&
        event.logicalKey != LogicalKeyboardKey.arrowDown &&
        event.logicalKey != LogicalKeyboardKey.pageUp &&
        event.logicalKey != LogicalKeyboardKey.pageDown) {
      _verticalGoalX = null;
    }
    if (isNonModifierDown) {
      _touchSelection = false;
    }
    // 撤销/重做快捷键前先落盘活跃内联子编辑，防止旧历史覆盖未提交草稿。
    if ((event is KeyDownEvent || event is KeyRepeatEvent) &&
        !widget.state.hasComposing &&
        _hasActivePendingInlineEdit &&
        (event.logicalKey == LogicalKeyboardKey.keyZ ||
            event.logicalKey == LogicalKeyboardKey.keyY) &&
        primaryModifierHeldForReversibleAction(event)) {
      _commitPendingInlineEdits();
    }
    // 由行/词/垂直/翻页导航自行读写并更新 _caretAffinity，其余非修饰键在派发后重置，
    // 避免 Shift 等纯修饰键或 Shift+Home 提前冲掉软折行尾的 upstream 归属。
    var handledAffinityByNav = false;
    final result = handleEditorKeyEvent(
      widget.state,
      event,
      onEdited: () => _syncImeIfFocused(show: false),
      onMoveVertical: (direction, {required extend}) {
        handledAffinityByNav = true;
        _moveCaretVertical(direction, extend: extend);
      },
      onMoveByWord: (direction, {required extend}) {
        handledAffinityByNav = true;
        _moveCaretByWord(direction, extend: extend);
      },
      onMoveToLineBoundary: (direction, {required extend}) {
        handledAffinityByNav = true;
        _moveCaretToLineBoundary(direction, extend: extend);
      },
      onMoveToDocumentBoundary: (direction, {required extend}) {
        handledAffinityByNav = true;
        _moveCaretToDocumentBoundary(direction, extend: extend);
      },
      onMoveByPage: (direction, {required extend}) {
        handledAffinityByNav = true;
        _moveCaretByPage(direction, extend: extend);
      },
      onDeleteWord: (direction) {
        handledAffinityByNav = true;
        _deleteWord(direction);
      },
      onDeleteToLineBoundary: (direction) {
        handledAffinityByNav = true;
        _deleteToLineBoundary(direction);
      },
      onFormatCode: _formatCodeFromShortcut,
      onInsertHorizontalRule:
          widget.semanticMarkdownInserter != null ||
              widget.markdownImporter != null
          ? _insertHorizontalRuleFromShortcut
          : null,
      onToggleEditorMode: widget.onToggleEditorMode,
      onClipboardCopy: _clipboardCopy,
      onClipboardCut: _clipboardCut,
      onClipboardPaste: _clipboardPaste,
      onClipboardPastePlainText: _clipboardPastePlainText,
    );
    if (isNonModifierDown && !handledAffinityByNav) {
      _caretAffinity = TextAffinity.downstream;
    }
    return result;
  }
}
