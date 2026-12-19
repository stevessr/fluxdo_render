/// 编辑器指针点击、拖选、长按选词、三指手势与专用手势识别器。
part of 'fluxdo_editor.dart';

extension _FluxdoEditorGestures on _FluxdoEditorState {
  // -----------------------------------------------------------------
  // 即时渲染点击冻结窗（防连点/双击展开定界符引起坐标漂移）
  // -----------------------------------------------------------------

  void _startIrClickFreeze() {
    _irClickFreezeTimer?.cancel();
    _irClickFrozen = true;
    _irClickFreezeTimer = Timer(const Duration(milliseconds: 100), () {
      _irClickFreezeTimer = null;
      if (!mounted || _deactivated || !_irClickFrozen) return;
      _irClickFrozen = false;
      _scheduleOrSyncBlockSlices();
      if (!_stateAfterFrameScheduled) {
        _stateAfterFrameScheduled = true;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          _stateAfterFrameScheduled = false;
          _afterFrame();
        });
        SchedulerBinding.instance.scheduleFrame();
      }
    });
  }

  void _clearIrClickFreeze({bool sync = false}) {
    final wasFrozen = _irClickFrozen;
    _irClickFreezeTimer?.cancel();
    _irClickFreezeTimer = null;
    _irClickFrozen = false;
    if (sync && wasFrozen && mounted && !_deactivated) {
      _scheduleOrSyncBlockSlices();
    }
  }

  List<(int, int)> _irSyntaxRangesAt(TextBlock displayBlock, int offset) {
    final out = <(int, int)>[];
    for (final m in displayBlock.content.revealableMarksAt(offset)) {
      out.add((m.start, m.end));
    }
    for (final h in scanInlineSyntax(displayBlock.content)) {
      final end = h.start + h.openLen + h.contentLen + h.closeLen;
      if (offset >= h.start && offset <= end) {
        out.add((h.start, end));
      }
    }
    return out;
  }

  bool _shouldFreezeIrExpansionOnTapUp(
    String blockId,
    int? frozenOffset,
    int liveOffset,
  ) {
    final raw = widget.state.textBlockById(blockId);
    if (raw == null) return false;
    final display = widget.state.displayBlockFor(raw);
    final liveRanges = _irSyntaxRangesAt(display, liveOffset);
    if (liveRanges.isEmpty) return false;
    if (frozenOffset == null) return true;
    final frozenRanges = _irSyntaxRangesAt(display, frozenOffset);
    return !listEquals(frozenRanges, liveRanges);
  }

  // -----------------------------------------------------------------
  // 三指手势
  // -----------------------------------------------------------------

  /// 三指手势派发。仅在主编辑器自身持有 primary focus 且不在 IME 组字态时
  /// 响应，避免焦点位于代码块/表格子输入框或页面未聚焦时误操作并抢占 IME。
  void _onThreeFingerGesture(ThreeFingerGesture gesture) {
    if (!_focusNode.hasPrimaryFocus || widget.state.hasComposing) return;
    switch (gesture) {
      case ThreeFingerGesture.undo:
        _commitPendingInlineEdits();
        widget.state.sealHistory();
        widget.state.undo();
        _syncImeIfFocused(show: false);
      case ThreeFingerGesture.redo:
        _commitPendingInlineEdits();
        widget.state.redo();
        _syncImeIfFocused(show: false);
      case ThreeFingerGesture.copy:
        _clipboardCopy();
      case ThreeFingerGesture.cut:
        _clipboardCut();
      case ThreeFingerGesture.paste:
        _clipboardPaste();
    }
    HapticFeedback.selectionClick();
  }

  // -----------------------------------------------------------------
  // 指针点击与连续点选
  // -----------------------------------------------------------------

  /// 命中全局坐标并映射为编辑位置与软换行归属侧。
  (EditorPosition, TextAffinity)? _hitAtGlobal(
    Offset global, {
    EditorPosition? selectionBase,
  }) {
    final pos = _hitTester.positionAt(
      global,
      selectionBase: selectionBase == null
          ? null
          : _toDocumentPosition(selectionBase),
      hitTestRoot: _rootKey.currentContext?.findRenderObject(),
    );
    if (pos == null) return null;
    final editor = _toEditorPosition(pos);
    if (editor == null) return null;
    return (editor, pos.affinity);
  }

  TextSelectionRules get _selectionRules =>
      TextSelectionRules(defaultTargetPlatform, TextSelectionSurface.editable);

  int _effectiveTapCount(int count) => _selectionRules.tapCount(count);

  void _onTapTrackStart() {
    _shiftPressed = shiftModifierHeld();
    _selectionBeforeTap = widget.state.selection;
    _focusedAtDown = _focusNode.hasPrimaryFocus;
  }

  void _onTapTrackReset() {
    _irTapAnchor = null;
    _irTapPoint = null;
  }

  bool _isAfterDocument(Offset global) {
    if (!widget.showTrailingParagraph) return false;
    final end = _documentEndKey.currentContext?.findRenderObject();
    return end is RenderBox &&
        end.attached &&
        end.hasSize &&
        end.globalToLocal(global).dy >= 0;
  }

  void _onTapDown(TapDragDownDetails details) {
    if (_handleDragging) return;
    // Android 单指触摸落在仍在惯性滑行的滚动容器上时，立即刹停惯性滚动，
    // 避免首次轻点落光标被残余惯性吞掉。
    if (defaultTargetPlatform == TargetPlatform.android &&
        details.kind == PointerDeviceKind.touch) {
      final position = Scrollable.maybeOf(context)?.position;
      // Flutter 未公开滚动活动类型查询，仅在此处局部判断惯性滑行态。
      // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
      final activity = position?.activity;
      if (position != null &&
          !position.outOfRange &&
          activity is BallisticScrollActivity) {
        final Object delegate = position;
        if (delegate is ScrollActivityDelegate) {
          delegate.goIdle();
        }
      }
    }
    // 触屏的 tapDown 在竞技场裁决前就会触发。按住片刻再滚动时，
    // 不得提前改选区、抢焦点或弹键盘；确认 tapUp 后再统一落光标。
    // 鼠标点文末留白同样等到抬起，拖选不应新增段落。
    if (_isAfterDocument(details.globalPosition) ||
        ((details.kind != PointerDeviceKind.mouse ||
                defaultTargetPlatform == TargetPlatform.iOS) &&
            _effectiveTapCount(details.consecutiveTapCount) == 1)) {
      _deferredTap = details;
      return;
    }
    _beginTap(details);
  }

  void _beginTap(TapDragDownDetails details) {
    _tapCount = _effectiveTapCount(details.consecutiveTapCount);
    _tapUnit = null;
    _pendingImageTap = null;
    _pendingImageKind = details.kind;
    _tapUpConsumed = false;
    _clearDesktopSelectionFormatBar();
    if (_tapCount > 1) {
      _clearIrClickFreeze();
    }
    // 点在表格网格等自管交互区时让路，避免抢焦点、设选区或弹 IME 导致双光标。
    if (_hitsSelfManagedRegion(details.globalPosition)) {
      _tapUpConsumed = true;
      return;
    }
    // 孤岛的点击与长按由内部控件处理，共享几何仅服务于从正文起手的跨块拖选。
    if (_hitsIslandRegion(details.globalPosition)) {
      _tapUpConsumed = true;
      return;
    }
    _wantCollapsedBar = false;
    var hit = _hitAtGlobal(details.globalPosition);
    _focusNode.requestFocus();
    if (hit == null) {
      _tapUpConsumed = true;
      return;
    }

    // 图片原子探测优先于普通落光标，以支持图片对象整选语义。
    if (_trySelectImageAtomAt(hit.$1, details.globalPosition, select: false)) {
      _pendingImageTap = details.globalPosition;
      _tapUpConsumed = true;
      return;
    }

    if (_tapCount > 1) {
      // 仅当 IR 展开使静止指针下的文本位移时保留首次点击的逻辑位置；普通连点直接重新命中。
      final anchored =
          _irTapAnchor != null &&
          _irTapPoint != null &&
          (details.globalPosition - _irTapPoint!).distance <= 1;
      final target = anchored ? _irTapAnchor! : hit;
      final unit = _selectionUnitAt(target.$1, target.$2, _tapCount);
      if (unit != null) {
        _tapUnit = unit;
        _touchToolbarSuppressed = false;
        _touchSelection = details.kind != PointerDeviceKind.mouse;
        if (_FluxdoEditorState._isDesktopPlatform &&
            details.kind == PointerDeviceKind.mouse) {
          _desktopMouseSelectionPendingFromTap = true;
        }
        widget.state.sealHistory();
        widget.state.updateSelection(unit, deferIrReconcile: true);
        _ime.syncFromState(show: false);
        _tapUpConsumed = true;
        return;
      }
    }

    if (!_shiftPressed &&
        defaultTargetPlatform == TargetPlatform.iOS &&
        (details.kind == PointerDeviceKind.touch ||
            details.kind == PointerDeviceKind.unknown)) {
      final previous = _selectionBeforeTap;
      final position = _linearOffset(hit.$1);
      final low = previous == null
          ? -1
          : math.min(
              _linearOffset(previous.base),
              _linearOffset(previous.extent),
            );
      final high = previous == null
          ? -1
          : math.max(
              _linearOffset(previous.base),
              _linearOffset(previous.extent),
            );
      void toggleSelectionToolbar() {
        final showing = _contextBar?.isShowing ?? false;
        _touchToolbarSuppressed = showing;
        _wantCollapsedBar = !showing;
        if (showing) _contextBar?.hide();
        _touchSelection = true;
        _tapUpConsumed = true;
        _syncHandlesAndContextBar();
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _afterFrame();
        });
        SchedulerBinding.instance.scheduleFrame();
      }

      final onSelection =
          previous != null &&
          (previous.isCollapsed
              ? position == low && hit.$2 == _caretAffinity
              : position > low && position < high);
      if (_focusedAtDown && onSelection) {
        toggleSelectionToolbar();
        return;
      }
      final doc = _toDocumentPosition(hit.$1, affinity: hit.$2);
      final paragraph = doc == null
          ? null
          : _controller.registry.byId(doc.blockId)?.paragraph;
      if (paragraph != null && doc != null) {
        final word = paragraph.getWordBoundary(
          TextPosition(offset: doc.renderOffset, affinity: doc.affinity),
        );
        final trailing = doc.renderOffset > word.start;
        final snappedRenderOffset = trailing ? word.end : word.start;
        final edge = _toEditorPosition(
          DocumentPosition(
            blockId: doc.blockId,
            renderOffset: snappedRenderOffset,
          ),
        );
        if (edge != null) {
          final snappedAffinity = trailing
              ? TextAffinity.upstream
              : TextAffinity.downstream;
          hit = (edge, snappedAffinity);
          // 词吸附后二次比对：前一次落点同样吸附到该词边界（或刚输入完停在词尾），
          // 再次轻点词内/词尾应唤出或切换折叠态「粘贴 | 全选」动作条。
          if (_focusedAtDown &&
              previous != null &&
              previous.isCollapsed &&
              previous.extent == edge) {
            var sameVisualCaret = snappedAffinity == _caretAffinity;
            if (!sameVisualCaret) {
              final prevDy = paragraph
                  .getOffsetForCaret(
                    TextPosition(
                      offset: snappedRenderOffset,
                      affinity: _caretAffinity,
                    ),
                    Rect.zero,
                  )
                  .dy;
              final snappedDy = paragraph
                  .getOffsetForCaret(
                    TextPosition(
                      offset: snappedRenderOffset,
                      affinity: snappedAffinity,
                    ),
                    Rect.zero,
                  )
                  .dy;
              sameVisualCaret = (prevDy - snappedDy).abs() < 1.0;
            }
            if (sameVisualCaret) {
              toggleSelectionToolbar();
              return;
            }
          }
        }
      }
    }
    _touchToolbarSuppressed = false;

    // 单击按下即落光标，但语法物化与定界符显形延迟至松手确认后结算，
    // 防止紧随其后的拖选或滚动导致定界符闪烁与命中漂移。
    _touchSelection =
        details.kind == PointerDeviceKind.touch ||
        details.kind == PointerDeviceKind.stylus;
    _verticalGoalX = null;
    _caretAffinity = hit.$2;
    _tapPending = true;
    widget.state.sealHistory();
    widget.state.updateSelection(
      _shiftPressed && _selectionBeforeTap != null
          ? _shiftSelection(_selectionBeforeTap!, hit.$1)
          : EditorSelection.collapsed(hit.$1),
      deferIrReconcile: true,
    );
    _ime.syncFromState();
  }

  /// 点击确认松手后结算延迟的即时渲染收口与定界符显形，并处理原子轻点。
  void _onTapUp(TapDragUpDetails details) {
    final pending = _deferredTap;
    _deferredTap = null;
    if (pending != null) {
      if (_isAfterDocument(pending.globalPosition)) {
        if (_isAfterDocument(details.globalPosition)) {
          widget.onEditingActivity?.call();
          _continueAfterDocument();
        }
        return;
      }
      _beginTap(pending);
    }
    final imageTap = _pendingImageTap;
    _pendingImageTap = null;
    if (imageTap != null) {
      _tapUpConsumed = false;
      final hit = _hitAtGlobal(details.globalPosition);
      if (hit != null) _trySelectImageAtomAt(hit.$1, details.globalPosition);
      if (_pendingImageKind == PointerDeviceKind.mouse) {
        final selected = _computeImageAtomSelection();
        if (selected != null) {
          final now = DateTime.now();
          final identity = (selected.blockId, selected.offset);
          if (_lastImageClick == identity &&
              _lastImageClickTime != null &&
              now.difference(_lastImageClickTime!) < kDoubleTapTimeout) {
            widget.onImageAtomOpenRequest?.call(selected);
            _lastImageClickTime = null;
          } else {
            _lastImageClick = identity;
            _lastImageClickTime = now;
          }
        }
      }
      return;
    }
    final wasPending = _tapPending;
    if (_desktopMouseSelectionPendingFromTap) {
      _desktopMouseSelectionPendingFromTap = false;
      final curSel = widget.state.selection;
      if (_FluxdoEditorState._isDesktopPlatform &&
          curSel != null &&
          !curSel.isCollapsed) {
        _desktopMouseSelectionActive = true;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _afterFrame();
        });
        SchedulerBinding.instance.scheduleFrame();
      }
    }
    if (_tapUpConsumed) {
      _tapPending = false;
      _tapUpConsumed = false;
      return;
    }
    if (!wasPending) return;
    widget.onEditingActivity?.call();
    final before = widget.state.docRevision;
    // 保持 _tapPending == true 期间调用 commitDeferredIrReconcile，
    // 防止同步通知在 100ms 冻结窗探测前提前以 freeze: false 展开并推进 frozenRevealOffset。
    widget.state.commitDeferredIrReconcile();
    final caretAfterTap = widget.state.selection;
    var frozeIrExpansion = false;
    if (widget.state.mode == EditorMode.ir &&
        _tapCount == 1 &&
        caretAfterTap != null &&
        caretAfterTap.isCollapsed) {
      final blockId = caretAfterTap.extent.blockId;
      final frozenOffset = widget.state.irEffectiveRevealOffsetFor(
        blockId,
        freeze: true,
      );
      final liveOffset = caretAfterTap.extent.offset;
      if (_shouldFreezeIrExpansionOnTapUp(blockId, frozenOffset, liveOffset)) {
        _startIrClickFreeze();
        frozeIrExpansion = true;
      }
    }
    _tapPending = false;
    if (widget.state.docRevision != before) {
      final caret = widget.state.selection;
      if (_tapCount == 1 && caret != null && caret.isCollapsed) {
        _irTapAnchor = (caret.extent, _caretAffinity);
        _irTapPoint = details.globalPosition;
      }
      // 物化改了文本时强制重喂 IME 窗口，防止平台侧 diff 错位。
      _syncImeIfFocused(show: false, force: true);
    } else if (!frozeIrExpansion) {
      // 无文本变化且未进入冻结窗：仅精准刷新受影响块以放开 _tapPending 压住的显形。
      _scheduleOrSyncBlockSlices();
      if (!_stateAfterFrameScheduled) {
        _stateAfterFrameScheduled = true;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          _stateAfterFrameScheduled = false;
          _afterFrame();
        });
        SchedulerBinding.instance.scheduleFrame();
      }
    }

    // 可编辑原子（日期徽标、链接原子）单击命中左右相邻一格边界即可响应。
    final onAtomTap = widget.onAtomTap;
    final sel = widget.state.selection;
    if (sel == null || !sel.isCollapsed) return;
    final block = _displayTextBlockById(sel.extent.blockId);
    if (block == null) return;
    for (final off in [
      // 点击框的右半边时，光标已经越过复选框后的分隔空格。
      if (sel.extent.offset == 2 && block.hasTaskSeparator) 0,
      sel.extent.offset,
      sel.extent.offset - 1,
    ]) {
      if (off < 0) continue;
      final atom = block.content.atoms[off];
      if (atom is ChecklistRun &&
          !atom.permanent &&
          _tapCount == 1 &&
          _tapInsideAtomBox(block.id, off, details.globalPosition)) {
        widget.state.replaceAtomAt(
          block.id,
          off,
          ChecklistRun(checked: !atom.checked),
        );
        return;
      }
      if (atom is LinkRun) {
        widget.state.updateSelection(
          EditorSelection(
            base: EditorPosition(blockId: block.id, offset: off),
            extent: EditorPosition(blockId: block.id, offset: off + 1),
          ),
        );
        return;
      }
      if (atom != null &&
          (atom is LocalDateRun ||
              atom is MathInlineRun ||
              (atom is FootnoteRefRun &&
                  _tapCount == 1 &&
                  _tapInsideAtomBox(block.id, off, details.globalPosition)))) {
        onAtomTap?.call(sel.extent.blockId, off, atom);
        return;
      }
    }
  }

  /// 点击输给竞技场（长按/滚动/拖选接管）时取消延迟展开与挂起态。
  void _onTapCancel() {
    if (_dragBase != null) {
      _magnifier?.hide();
      _dragBase = null;
      _dragUnit = null;
      _dragGlobal = null;
      _stopAutoScroll();
    }
    widget.state.cancelDeferredIrReconcile();
    _deferredTap = null;
    _desktopMouseSelectionPendingFromTap = false;
    _clearIrClickFreeze();
    _onTapTrackReset();
    _pendingImageTap = null;
    _lastImageClickTime = null;
    _tapUpConsumed = false;
    if (_tapPending) {
      _tapPending = false;
      widget.state.cancelDeferredIrReconcile();
      _scheduleOrSyncBlockSlices();
    }
  }

  /// 若 [pos] 附近命中图片原子的渲染盒，则可选中该图片原子并返回 true。
  bool _trySelectImageAtomAt(
    EditorPosition pos,
    Offset global, {
    bool select = true,
  }) {
    final tapBlock = _displayTextBlockById(pos.blockId);
    if (tapBlock == null) return false;
    for (final off in [pos.offset, pos.offset - 1]) {
      if (off < 0) continue;
      final atom = tapBlock.content.atoms[off];
      if (atom is! ImageRun) continue;
      if (!_tapInsideAtomBox(tapBlock.id, off, global)) continue;
      if (!select) return true;
      final already = _imageAtomSelectionAt(tapBlock.id, off) != null;
      if (!already) {
        // IR 展开态选中行内图片原子前先折算 L1 偏移并落盘退出活跃源缓冲，
        // 确保选区与 EditorImageTarget / resolveEditorObject 统一使用 L1 坐标。
        var targetOffset = off;
        if (widget.state.mode == EditorMode.ir) {
          final foldedOffset = widget.state
              .toFoldedPosition(EditorPosition(blockId: tapBlock.id, offset: off))
              .offset;
          widget.state.flushIrActiveBlock();
          final rawAfterFlush = widget.state.textBlockById(tapBlock.id);
          if (rawAfterFlush?.content.atoms[foldedOffset] is ImageRun) {
            targetOffset = foldedOffset;
          }
        }
        widget.state.sealHistory();
        widget.state.updateSelection(
          EditorSelection(
            base: EditorPosition(blockId: tapBlock.id, offset: targetOffset),
            extent: EditorPosition(
              blockId: tapBlock.id,
              offset: targetOffset + 1,
            ),
          ),
        );
        _syncImeIfFocused(show: false);
      }
      return true;
    }
    return false;
  }

  // -----------------------------------------------------------------
  // 长按选词（触摸 / 触控笔）
  // -----------------------------------------------------------------

  void _onLongPressStart(LongPressStartDetails details) {
    _onTapTrackReset();
    _clearIrClickFreeze();
    _clearDesktopSelectionFormatBar();
    final global = details.globalPosition;
    if (_handleDragging ||
        _hitsSelectionHandleBody(global) ||
        _hitsSelfManagedRegion(global) ||
        _hitsIslandRegion(global)) {
      return;
    }
    final docPos = _hitTester.positionAt(
      global,
      hitTestRoot: _rootKey.currentContext?.findRenderObject(),
    );
    if (docPos == null) return;
    // iOS 无论此前是否聚焦，长按正文均直接落精确折叠光标并立即弹出放大镜。
    _longPressMovesCaret =
        defaultTargetPlatform == TargetPlatform.iOS ||
        (_focusNode.hasPrimaryFocus &&
            defaultTargetPlatform == TargetPlatform.macOS);
    _longPressUnit = null;
    _touchToolbarSuppressed = false;
    _focusNode.requestFocus();

    // 图片原子长按整选并唤起对象菜单。
    final editorPos = _toEditorPosition(docPos);
    if (editorPos != null && _trySelectImageAtomAt(editorPos, global)) {
      _touchSelection = true;
      _requestObjectMenu();
      return;
    }

    if (editorPos == null) return;
    widget.state.sealHistory();
    _caretAffinity = docPos.affinity;
    _verticalGoalX = null;
    _longPressUnit = _longPressMovesCaret
        ? null
        : _selectionUnitAt(editorPos, docPos.affinity, 2);
    widget.state.updateSelection(
      _longPressUnit ?? EditorSelection.collapsed(editorPos),
      deferIrReconcile: true,
    );
    if (_longPressUnit?.isCollapsed == false ||
        defaultTargetPlatform == TargetPlatform.iOS) {
      HapticFeedback.selectionClick();
    }
    _touchSelection = true;
    _longPressing = true;
    _longPressPoint = global;
    // iOS 长按即刻弹出放大镜，后续拖动继续实时跟随。
    if (defaultTargetPlatform == TargetPlatform.iOS) {
      final caret = _hitTester.editingCaretRectAt(
        docPos,
        lineHeight: _caretLineHeight,
      );
      if (caret != null) {
        _showEditorMagnifier(
          gestureGlobal: global,
          caret: caret,
          docPos: docPos,
        );
      }
    }
  }

  void _onLongPressMoveUpdate(LongPressMoveUpdateDetails details) {
    if (!_longPressing) return;
    _longPressPoint = details.globalPosition;
    _applyLongPressSelection(details.globalPosition);
    _updateAutoScroll(details.globalPosition);
    final docPos = _hitTester.positionAt(
      details.globalPosition,
      hitTestRoot: _rootKey.currentContext?.findRenderObject(),
    );
    if (docPos == null) return;
    final caret = _hitTester.editingCaretRectAt(
      docPos,
      lineHeight: _caretLineHeight,
    );
    if (caret != null) {
      _showEditorMagnifier(
        gestureGlobal: details.globalPosition,
        caret: caret,
        docPos: docPos,
      );
    }
  }

  void _applyLongPressSelection(Offset global) {
    final hit = _hitAtGlobal(global);
    if (hit == null) return;
    final anchor = _longPressUnit;
    final target = anchor == null
        ? null
        : _selectionUnitAtPoint(hit, global, 2);
    final range = anchor == null || target == null
        ? null
        : TextSelectionRules.extendUnit(
            anchorStart: anchor.base,
            anchorEnd: anchor.extent,
            targetStart: target.base,
            targetEnd: target.extent,
            compare: (EditorPosition a, EditorPosition b) =>
                _linearOffset(a).compareTo(_linearOffset(b)),
          );
    final selection = range == null
        ? EditorSelection.collapsed(hit.$1)
        : EditorSelection(base: range.base, extent: range.extent);
    widget.state.updateSelection(selection, deferIrReconcile: true);
  }

  void _onLongPressEnd(LongPressEndDetails details) => _finishLongPress();

  void _finishLongPress() {
    if (!_longPressing) {
      _magnifier?.hide();
      return;
    }
    _longPressing = false;
    _longPressPoint = null;
    _longPressUnit = null;
    _stopAutoScroll();
    _magnifier?.hide();
    final beforeRev = widget.state.docRevision;
    widget.state.commitDeferredIrReconcile();
    final sel = widget.state.selection;
    _wantCollapsedBar = sel != null && sel.isCollapsed;
    _syncImeIfFocused(
      show: false,
      force: widget.state.docRevision != beforeRev,
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _afterFrame();
    });
  }

  // -----------------------------------------------------------------
  // 命中区域判定与选词/选段边界
  // -----------------------------------------------------------------

  /// [global] 是否落在孤岛区域内（由 EditorIsland 的 MetaData 标记）。
  bool _hitsIslandRegion(Offset global) {
    final rootBox = _rootKey.currentContext?.findRenderObject();
    if (rootBox is! RenderBox || !rootBox.attached) return false;
    final result = BoxHitTestResult();
    rootBox.hitTest(result, position: rootBox.globalToLocal(global));
    for (final entry in result.path) {
      final t = entry.target;
      if (t is RenderMetaData && t.metaData == kEditorIslandRegion) {
        return true;
      }
    }
    return false;
  }

  /// [global] 是否落在自管交互区（表格/代码块等）内。
  bool _hitsSelfManagedRegion(Offset global) {
    final rootBox = _rootKey.currentContext?.findRenderObject();
    if (rootBox is! RenderBox || !rootBox.attached) return false;
    final result = BoxHitTestResult();
    rootBox.hitTest(result, position: rootBox.globalToLocal(global));
    for (final entry in result.path) {
      final t = entry.target;
      if (t is RenderMetaData && t.metaData == kEditorSelfManagedRegion) {
        return true;
      }
    }
    return false;
  }

  int _linearOffset(EditorPosition position) {
    var offset = position.offset;
    for (final block in widget.state.blocks) {
      if (block.id == position.blockId) break;
      offset += _displayBlockSelectionLength(block) + 1;
    }
    return offset;
  }

  EditorSelection _shiftSelection(
    EditorSelection previous,
    EditorPosition target,
  ) {
    final apple =
        defaultTargetPlatform == TargetPlatform.macOS ||
        defaultTargetPlatform == TargetPlatform.iOS;
    final nearBase =
        (_linearOffset(target) - _linearOffset(previous.base)).abs() <
        (_linearOffset(target) - _linearOffset(previous.extent)).abs();
    return EditorSelection(
      base: apple && nearBase ? previous.extent : previous.base,
      extent: target,
    );
  }

  EditorSelection? _selectionUnitAtPoint(
    (EditorPosition, TextAffinity) hit,
    Offset global,
    int count,
  ) {
    final atom = _hitTester.atomicRangeAt(
      global,
      position: _toDocumentPosition(hit.$1),
    );
    if (atom != null) {
      final base = _toEditorPosition(atom.start);
      final extent = _toEditorPosition(atom.end);
      if (base != null && extent != null) {
        return EditorSelection(base: base, extent: extent);
      }
    }
    return _selectionUnitAt(hit.$1, hit.$2, count);
  }

  EditorSelection? _selectionUnitAt(
    EditorPosition position,
    TextAffinity affinity,
    int count,
  ) {
    final blockIndex = widget.state.indexOfBlock(position.blockId);
    if (blockIndex >= 0 && widget.state.blocks[blockIndex] is IslandBlock) {
      return EditorSelection(
        base: EditorPosition(blockId: position.blockId, offset: 0),
        extent: EditorPosition(blockId: position.blockId, offset: 1),
      );
    }
    final block = _displayTextBlockById(position.blockId);
    if (block == null) return null;
    final index = widget.state.indexOfBlock(block.id);
    final hasNext = index + 1 < widget.state.blocks.length;
    EditorPosition local(int offset) => offset > block.content.length && hasNext
        ? EditorPosition(blockId: widget.state.blocks[index + 1].id, offset: 0)
        : EditorPosition(
            blockId: block.id,
            offset: offset.clamp(0, block.content.length),
          );
    if (count == 3 && !_selectionRules.tripleSelectsLine) {
      final text = block.content.text + (hasNext ? '\n' : '');
      final range = _selectionRules.paragraphBoundary(
        text,
        TextPosition(offset: position.offset, affinity: affinity),
      );
      return EditorSelection(
        base: local(range.start),
        extent: local(range.end),
      );
    }
    final doc = _toDocumentPosition(position, affinity: affinity);
    if (doc == null) return null;
    final paragraph = _controller.registry.byId(doc.blockId)?.paragraph;
    if (paragraph == null || !paragraph.attached) return null;
    final geometry = ParagraphGeometry(paragraph);
    final plain = geometry.plainText;
    final at = TextPosition(offset: doc.renderOffset, affinity: affinity);
    if (count == 2 && at.offset >= plain.length && !hasNext) {
      return EditorSelection.collapsed(position);
    }
    if (count == 2 && plain.isEmpty && hasNext) {
      if (defaultTargetPlatform == TargetPlatform.iOS && index > 0) {
        final previous = _adjacentTextWord(index, -1);
        if (previous != null) {
          return EditorSelection(base: previous.base, extent: position);
        }
        final next = _adjacentTextWord(index, 1);
        if (next != null) {
          return EditorSelection(base: position, extent: next.extent);
        }
      }
      return EditorSelection(base: position, extent: local(1));
    }
    var boundary = _selectionRules.wordBoundary(
      geometry,
      at,
      endOfDocument: !hasNext,
    );
    if (count == 3) {
      final caret = paragraph.getOffsetForCaret(
        at,
        const Rect.fromLTWH(0, 0, 2, 20),
      );
      final lineY = caret.dy + _caretLineHeight / 2;
      final left = paragraph
          .getPositionForOffset(Offset(-1000000, lineY))
          .offset;
      final right = paragraph
          .getPositionForOffset(Offset(1000000, lineY))
          .offset;
      boundary = TextRange(
        start: math.min(left, right),
        end: math.max(left, right),
      );
    }
    if (count == 2 && defaultTargetPlatform == TargetPlatform.iOS) {
      final effective = at.offset - (affinity == TextAffinity.upstream ? 1 : 0);
      if ((effective > 0 || index > 0) &&
          effective >= 0 &&
          effective < plain.length &&
          TextLayoutMetrics.isWhitespace(plain.codeUnitAt(effective))) {
        TextRange? previous;
        var cursor = boundary.start;
        while (cursor > 0) {
          final candidate = paragraph.getWordBoundary(
            TextPosition(offset: cursor - 1),
          );
          if (candidate.start >= cursor) break;
          if (plain
              .substring(candidate.start, candidate.end)
              .trim()
              .isNotEmpty) {
            previous = candidate;
            break;
          }
          cursor = candidate.start;
        }
        if (previous != null) {
          boundary = TextRange(start: previous.start, end: at.offset);
        } else {
          final previousBlockWord = _adjacentTextWord(index, -1);
          if (previousBlockWord != null) {
            return EditorSelection(
              base: previousBlockWord.base,
              extent: position,
            );
          }
          var end = boundary.end;
          while (end < plain.length) {
            final next = paragraph.getWordBoundary(TextPosition(offset: end));
            if (next.end <= end) break;
            end = next.end;
            if (plain.substring(next.start, next.end).trim().isNotEmpty) break;
          }
          boundary = TextRange(start: at.offset, end: end);
        }
      }
    }
    final base = _toEditorPosition(
      DocumentPosition(blockId: doc.blockId, renderOffset: boundary.start),
    );
    final extent = _toEditorPosition(
      DocumentPosition(blockId: doc.blockId, renderOffset: boundary.end),
    );
    return base == null || extent == null
        ? null
        : EditorSelection(base: base, extent: extent);
  }

  EditorSelection? _adjacentTextWord(int index, int direction) {
    final blocks = widget.state.blocks;
    for (
      var i = index + direction;
      i >= 0 && i < blocks.length;
      i += direction
    ) {
      final block = blocks[i];
      if (block is! TextBlock) return null;
      final text = widget.state.displayBlockFor(block).content.text;
      if (text.trim().isEmpty) continue;
      final offset = direction < 0
          ? text.trimRight().length - 1
          : text.length - text.trimLeft().length;
      return _selectionUnitAt(
        EditorPosition(blockId: block.id, offset: offset),
        TextAffinity.downstream,
        2,
      );
    }
    return null;
  }

  // -----------------------------------------------------------------
  // 指针拖选与外部轻点失焦
  // -----------------------------------------------------------------

  void _onPanStart(TapDragStartDetails details) {
    if (_handleDragging) return;
    _deferredTap = null;
    _tapPending = false;
    _clearIrClickFreeze();
    _clearDesktopSelectionFormatBar();
    widget.state.cancelDeferredIrReconcile();
    _tapCount = _effectiveTapCount(details.consecutiveTapCount);
    _dragKind = details.kind;
    final precise =
        details.kind == PointerDeviceKind.mouse ||
        details.kind == PointerDeviceKind.stylus ||
        details.kind == PointerDeviceKind.invertedStylus;
    if (!precise &&
        _tapCount == 1 &&
        (!_focusedAtDown || defaultTargetPlatform == TargetPlatform.iOS)) {
      return;
    }
    if (!precise && _tapCount == 3) {
      return;
    }
    _touchSelection = details.kind != PointerDeviceKind.mouse;
    final hit = _hitAtGlobal(details.globalPosition);
    if (hit == null) return;
    if (details.kind != PointerDeviceKind.mouse &&
        _trySelectImageAtomAt(hit.$1, details.globalPosition, select: false)) {
      _pendingImageTap = null;
      return;
    }
    _dragBase = _shiftPressed ? widget.state.selection?.base ?? hit.$1 : hit.$1;
    _dragUnit = _tapCount > 1
        ? _tapUnit ?? _selectionUnitAt(hit.$1, hit.$2, _tapCount)
        : null;
    _dragStartSelection = widget.state.selection;
    _contextBar?.hide();
    _focusNode.requestFocus();
    _dragGlobal = details.globalPosition;
    _applyPointerDrag(details.globalPosition);
  }

  void _applyPointerDrag(Offset global) {
    final base = _dragBase;
    final hit = _hitAtGlobal(global, selectionBase: base);
    if (base == null || hit == null) return;
    final unit = _dragUnit;
    EditorSelection next;
    if (!_shiftPressed && unit != null) {
      final target = _selectionUnitAtPoint(hit, global, _tapCount);
      if (target == null) return;
      final range = TextSelectionRules.extendUnit(
        anchorStart: unit.base,
        anchorEnd: unit.extent,
        targetStart: target.base,
        targetEnd: target.extent,
        compare: (EditorPosition a, EditorPosition b) =>
            _linearOffset(a).compareTo(_linearOffset(b)),
      );
      next = EditorSelection(base: range.base, extent: range.extent);
    } else if (_shiftPressed) {
      final start = _dragStartSelection;
      final current = widget.state.selection;
      final apple =
          defaultTargetPlatform == TargetPlatform.macOS ||
          defaultTargetPlatform == TargetPlatform.iOS;
      var anchor = current?.base ?? base;
      if (apple && start != null && !start.isCollapsed) {
        final forward = _linearOffset(start.base) < _linearOffset(start.extent);
        final inverted = forward
            ? _linearOffset(hit.$1) < _linearOffset(start.base)
            : _linearOffset(hit.$1) > _linearOffset(start.base);
        if (inverted && anchor == start.base) {
          anchor = start.extent;
        } else if (!inverted && hit.$1 != start.base && anchor != start.base) {
          anchor = start.base;
        }
      }
      next = EditorSelection(base: anchor, extent: hit.$1);
    } else if (_dragKind == PointerDeviceKind.touch) {
      next = EditorSelection.collapsed(hit.$1);
    } else {
      next = EditorSelection(base: base, extent: hit.$1);
    }
    _caretAffinity = hit.$2;
    widget.state.updateSelection(next, deferIrReconcile: true);
  }

  void _onPanUpdate(TapDragUpdateDetails details) {
    if (_dragBase == null) return;
    _dragGlobal = details.globalPosition;
    _applyPointerDrag(details.globalPosition);
    _updateAutoScroll(details.globalPosition);
    if (details.kind != PointerDeviceKind.mouse) {
      final doc = _hitTester.positionAt(
        details.globalPosition,
        hitTestRoot: _rootKey.currentContext?.findRenderObject(),
      );
      final caret = doc == null
          ? null
          : _hitTester.editingCaretRectAt(doc, lineHeight: _caretLineHeight);
      if (doc != null && caret != null) {
        _showEditorMagnifier(
          gestureGlobal: details.globalPosition,
          caret: caret,
          docPos: doc,
        );
      }
    }
  }

  void _onPanEnd(TapDragEndDetails details) {
    if (_dragBase == null) return;
    final endedKind = _dragKind;
    _dragBase = null;
    _dragUnit = null;
    _dragGlobal = null;
    _magnifier?.hide();
    _stopAutoScroll();
    widget.state.commitDeferredIrReconcile();
    final sel = widget.state.selection;
    if (_FluxdoEditorState._isDesktopPlatform &&
        endedKind == PointerDeviceKind.mouse &&
        sel != null &&
        !sel.isCollapsed) {
      _desktopMouseSelectionActive = true;
    }
    _syncImeIfFocused(show: false);
    if (mounted) _scheduleOrSyncBlockSlices();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _afterFrame();
    });
    SchedulerBinding.instance.scheduleFrame();
  }

  void _onEditingTapOutside(PointerDownEvent event) {
    if (!_focusNode.hasPrimaryFocus) return;
    final mobile =
        defaultTargetPlatform == TargetPlatform.android ||
        defaultTargetPlatform == TargetPlatform.iOS ||
        defaultTargetPlatform == TargetPlatform.fuchsia;
    if (mobile && event.kind == PointerDeviceKind.touch && !kIsWeb) return;
    _dismissTouchSelection();
    // 离开编辑面时无损落盘并收起 IR 活跃源缓冲，保留精确折叠坐标选区而不清零选区。
    if (widget.state.mode == EditorMode.ir) {
      widget.state.flushIrActiveBlock();
    }
    _focusNode.unfocus();
  }

  /// 构造按输入设备分流的编辑器手势识别器映射。
  Map<Type, GestureRecognizerFactory> _buildEditorGestures(
    DeviceGestureSettings? gestureSettings,
  ) {
    return {
      TapGestureRecognizer:
          GestureRecognizerFactoryWithHandlers<TapGestureRecognizer>(
            () => TapGestureRecognizer(debugOwner: this),
            (r) => r
              ..gestureSettings = gestureSettings
              ..onSecondaryTapUp = _onSecondaryTapUp,
          ),
      RegionTapAndPanGestureRecognizer:
          GestureRecognizerFactoryWithHandlers<
            RegionTapAndPanGestureRecognizer
          >(
            () => RegionTapAndPanGestureRecognizer(
              debugOwner: this,
              supportedDevices: defaultTargetPlatform == TargetPlatform.iOS
                  ? const {}
                  : const {PointerDeviceKind.mouse},
              canStartAt: (point) =>
                  !_hitsSelfManagedRegion(point) && !_hitsIslandRegion(point),
            ),
            (r) => r
              ..gestureSettings = gestureSettings
              ..dragStartBehavior = DragStartBehavior.down
              ..eagerVictoryOnDrag =
                  defaultTargetPlatform != TargetPlatform.iOS
              ..onTapTrackStart = _onTapTrackStart
              ..onTapTrackReset = _onTapTrackReset
              ..onTapDown = _onTapDown
              ..onTapUp = _onTapUp
              ..onCancel = _onTapCancel
              ..onDragStart = _onPanStart
              ..onDragUpdate = _onPanUpdate
              ..onDragEnd = _onPanEnd,
          ),
      _EditorTapAndHorizontalDragGestureRecognizer:
          GestureRecognizerFactoryWithHandlers<
            _EditorTapAndHorizontalDragGestureRecognizer
          >(
            () => _EditorTapAndHorizontalDragGestureRecognizer(
              debugOwner: this,
              isPrimaryFocused: () => _focusNode.hasPrimaryFocus,
              isInHandleDragSlop: _hitsSelectionHandleDragSlop,
              supportedDevices: {
                PointerDeviceKind.touch,
                PointerDeviceKind.stylus,
                PointerDeviceKind.invertedStylus,
                PointerDeviceKind.unknown,
                if (defaultTargetPlatform == TargetPlatform.iOS)
                  PointerDeviceKind.mouse,
              },
              canStartAt: (point) =>
                  !_handleDragging &&
                  !_hitsSelfManagedRegion(point) &&
                  !_hitsIslandRegion(point),
            ),
            (r) => r
              ..gestureSettings = gestureSettings
              ..dragStartBehavior = DragStartBehavior.down
              ..isPrimaryFocused = (() => _focusNode.hasPrimaryFocus)
              ..isInHandleDragSlop = _hitsSelectionHandleDragSlop
              ..eagerVictoryOnDrag =
                  defaultTargetPlatform != TargetPlatform.iOS &&
                  (defaultTargetPlatform != TargetPlatform.android ||
                      _focusNode.hasPrimaryFocus)
              ..onTapTrackStart = _onTapTrackStart
              ..onTapTrackReset = _onTapTrackReset
              ..onTapDown = _onTapDown
              ..onTapUp = _onTapUp
              ..onCancel = _onTapCancel
              ..onDragStart = _onPanStart
              ..onDragUpdate = _onPanUpdate
              ..onDragEnd = _onPanEnd,
          ),
      _EditorLongPressGestureRecognizer:
          GestureRecognizerFactoryWithHandlers<
            _EditorLongPressGestureRecognizer
          >(
            () => _EditorLongPressGestureRecognizer(
              debugOwner: this,
              shouldIgnorePointer: (pos) =>
                  _handleDragging || _hitsSelectionHandleBody(pos),
              supportedDevices: const {
                PointerDeviceKind.touch,
                PointerDeviceKind.stylus,
                PointerDeviceKind.invertedStylus,
              },
            ),
            (r) => r
              ..gestureSettings = gestureSettings
              ..shouldIgnorePointer = ((pos) =>
                  _handleDragging || _hitsSelectionHandleBody(pos))
              ..onLongPressStart = _onLongPressStart
              ..onLongPressMoveUpdate = _onLongPressMoveUpdate
              ..onLongPressEnd = _onLongPressEnd
              ..onLongPressCancel = _finishLongPress,
          ),
      ThreeFingerGestureRecognizer:
          GestureRecognizerFactoryWithHandlers<ThreeFingerGestureRecognizer>(
            () => ThreeFingerGestureRecognizer(
              debugOwner: this,
              onGesture: _onThreeFingerGesture,
            ),
            (r) => r
              ..gestureSettings = gestureSettings
              ..onGesture = _onThreeFingerGesture,
          ),
    };
  }
}

/// 编辑器专用的点击/横拖识别器：Android 未聚焦且单指触摸横滑时将
/// [eagerVictoryOnDrag] 置为 `false`，让路外层侧滑返回与分页识别器；
/// 当触点落在活跃选区手柄扩展抓取区内时同样让路给手柄拖拽，
/// 同时保持手柄旁正文文字点击正常响应。
class _EditorTapAndHorizontalDragGestureRecognizer
    extends RegionTapAndHorizontalDragGestureRecognizer {
  _EditorTapAndHorizontalDragGestureRecognizer({
    required this.isPrimaryFocused,
    required this.isInHandleDragSlop,
    super.canStartAt,
    super.debugOwner,
    super.supportedDevices,
  });

  bool Function() isPrimaryFocused;
  bool Function(Offset globalPosition) isInHandleDragSlop;

  @override
  void addAllowedPointer(PointerDownEvent event) {
    if (isInHandleDragSlop(event.position)) {
      eagerVictoryOnDrag = false;
    } else if (defaultTargetPlatform == TargetPlatform.android) {
      final isTouch =
          event.kind == PointerDeviceKind.touch ||
          event.kind == PointerDeviceKind.unknown;
      eagerVictoryOnDrag = !isTouch || isPrimaryFocused();
    } else {
      eagerVictoryOnDrag = defaultTargetPlatform != TargetPlatform.iOS;
    }
    super.addAllowedPointer(event);
  }
}

/// 编辑器长按识别器：落点位于选区手柄本体内或正在拖柄时直接忽略指针，
/// 避免长按手柄时抢占手柄拖拽，同时保证手柄旁正文文字长按正常生效。
class _EditorLongPressGestureRecognizer extends LongPressGestureRecognizer {
  _EditorLongPressGestureRecognizer({
    required this.shouldIgnorePointer,
    super.debugOwner,
    super.supportedDevices,
  });

  bool Function(Offset globalPosition) shouldIgnorePointer;

  @override
  void addAllowedPointer(PointerDownEvent event) {
    if (shouldIgnorePointer(event.position)) return;
    super.addAllowedPointer(event);
  }
}
