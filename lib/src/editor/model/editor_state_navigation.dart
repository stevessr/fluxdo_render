part of 'editor_state.dart';

/// 编辑器选区、IME 预编辑、水平导航与行内样式边界逃逸职责域。
mixin _EditorStateNavigationMixin on _EditorStateBase {
  @override
  void updateSelection(
    EditorSelection? selection, {
    bool deferIrReconcile = false,
  }) {
    if (_mode == EditorMode.ir) {
      _updateSelectionInIr(selection, deferIrReconcile: deferIrReconcile);
      return;
    }
    if (_selection == selection) {
      // 选区没变也要让延迟收口挂起(tapDown 同位重点击):否则 tapUp
      // 的结算无事可做,光标所在 mark 永不物化。常规调用(非 defer)维持零开销早退。
      if (deferIrReconcile && selection != null && !_irReconcilePending) {
        _irReconcilePending = true;
        _pendingIrReconcileFrom = selection.extent.blockId;
      }
      return;
    }
    final prevBlockId = _selection?.extent.blockId;
    _selection = selection == null ? null : _clampSelection(selection);
    // 选区跳走 = composition/pending/连续编辑/输入规则回滚窗口 语境失效。
    _composing = TextRange.empty;
    _clearPending();
    _clearInputRuleUndo();
    _lastEditPos = null;
    if (deferIrReconcile) {
      if (!_irReconcilePending) {
        _irReconcilePending = true;
        _pendingIrReconcileFrom = prevBlockId;
      }
    } else {
      _irReconcilePending = false;
      _pendingIrReconcileFrom = null;
      _reconcileLiteralsAfterCaretMove(prevBlockId);
    }
    notifyListeners();
  }

  /// IR 活跃源缓冲非破坏性选区切换：
  /// 纯移动光标绝不调用 `_commit`、不改写 `blocks`、不自增 `docRevision`、
  /// 不产历史；仅维护单点活跃源缓冲 `_irBuffer` 与 `irVisualRevision`。
  void _updateSelectionInIr(
    EditorSelection? selection, {
    required bool deferIrReconcile,
  }) {
    if (_selection == selection) {
      // 若选区已折叠在某文本块但尚未激活缓冲（例如刚 flushIrActiveBlock 失焦后
      // 同位重新点击聚焦），仍需补建活跃源缓冲。
      if (selection != null &&
          selection.isCollapsed &&
          (_irBuffer == null ||
              _irBuffer!.blockId != selection.extent.blockId) &&
          textBlockById(selection.extent.blockId) != null) {
        // 落入下方激活流程
      } else {
        if (deferIrReconcile && selection != null && !_irReconcilePending) {
          _irReconcilePending = true;
          _pendingIrReconcileFrom = selection.extent.blockId;
        }
        return;
      }
    }

    _composing = TextRange.empty;
    _clearPending();
    _clearInputRuleUndo();
    _lastEditPos = null;

    // 1. 失焦 / 清空选区：先落盘并退出活跃缓冲。
    if (selection == null) {
      if (_irBuffer != null) {
        _flushIrActiveBlockInternal(deactivate: true, notify: false);
      }
      _selection = null;
      _irReconcilePending = false;
      _pendingIrReconcileFrom = null;
      _irVisualRevision++;
      notifyListeners();
      return;
    }

    final curBuf = _irBuffer;
    // 2. 新选区停留在当前活跃块内（入参偏移已为当前活跃块源坐标）。
    if (curBuf != null &&
        selection.isSingleBlock &&
        selection.extent.blockId == curBuf.blockId) {
      final clamped = _clampSelection(selection);
      if (clamped.isCollapsed) {
        _selection = clamped;
        if (deferIrReconcile) {
          if (!_irReconcilePending) {
            _irReconcilePending = true;
            _pendingIrReconcileFrom = curBuf.blockId;
          }
          // 保持按下前的 frozenRevealOffset，等待松手定性与 100ms 冻结窗探测。
        } else {
          _irReconcilePending = false;
          _pendingIrReconcileFrom = null;
          curBuf.frozenRevealOffset = clamped.extent.offset;
        }
        _irVisualRevision++;
        notifyListeners();
        return;
      }

      // 同块非折叠选区（如展开态 Shift 扩选、拖选或点击选中单个行内图片原子）：
      // - 选中单个行内图片原子时，统一落盘并退回 L1 坐标，防止对象解析/菜单/缩放/删除坐标撕裂；
      // - 其余场景若进入 range 前确处于展开态，保留活跃源缓冲与源坐标防止布局回跳；
      // - 若仍处于折叠态，无损退回 L1 折叠态，避免双击吞入隐藏定界符或暴露远处定界符。
      final rangeStart = math.min(clamped.base.offset, clamped.extent.offset);
      final rangeEnd = math.max(clamped.base.offset, clamped.extent.offset);
      final isSingleImageAtom =
          rangeEnd == rangeStart + 1 &&
          curBuf.sourceContent.atoms[rangeStart] is ImageRun;
      final probeOffset = curBuf.frozenRevealOffset;
      final wasRevealing =
          !isSingleImageAtom && curBuf.hasRevealedSyntaxAt(probeOffset);
      _irReconcilePending = false;
      _pendingIrReconcileFrom = null;
      if (wasRevealing) {
        curBuf.frozenRevealOffset = probeOffset;
        _selection = clamped;
        _irVisualRevision++;
        notifyListeners();
        return;
      }
      if (curBuf.dirty) {
        _flushIrActiveBlockInternal(deactivate: false, notify: false);
      }
      final mapped = curBuf.mapSourceOffsetsToL1([
        clamped.base.offset,
        clamped.extent.offset,
      ]);
      _irBuffer = null;
      _selection = _clampSelection(
        EditorSelection(
          base: clamped.base.copyWith(offset: mapped[0]),
          extent: clamped.extent.copyWith(offset: mapped[1]),
        ),
      );
      _irVisualRevision++;
      notifyListeners();
      return;
    }

    // 3. 新选区为折叠光标且落在非活跃文本块上：收口旧块并只读派生新活跃源缓冲。
    if (selection.isCollapsed &&
        textBlockById(selection.extent.blockId) != null) {
      if (curBuf != null) {
        _flushIrActiveBlockInternal(deactivate: true, notify: false);
      }
      final targetBlock = textBlockById(selection.extent.blockId)!;
      final derived = IrActiveBlockBuffer.derive(
        targetBlock,
        foldedCarets: [selection.extent.offset],
        boundaryOutside: true,
        freezeInitialReveal: deferIrReconcile,
      );
      _irBuffer = derived.buffer;
      _selection = _clampSelection(
        EditorSelection.collapsed(
          EditorPosition(
            blockId: targetBlock.id,
            offset: derived.sourceCarets.first,
          ),
        ),
      );
      if (deferIrReconcile) {
        _irReconcilePending = true;
        _pendingIrReconcileFrom = targetBlock.id;
      } else {
        _irReconcilePending = false;
        _pendingIrReconcileFrom = null;
      }
      _irVisualRevision++;
      notifyListeners();
      return;
    }

    // 4. 其余形态（跨块选区、非活跃块直接 range 选区、或折叠落入 IslandBlock）：
    //    先将指向旧活跃块的端点折算回 L1 坐标，落盘并退出旧活跃缓冲，绝不展开新块。
    var nextSel = selection;
    if (curBuf != null) {
      final baseInBuf = nextSel.base.blockId == curBuf.blockId;
      final extentInBuf = nextSel.extent.blockId == curBuf.blockId;
      if (baseInBuf || extentInBuf) {
        final mapped = curBuf.mapSourceOffsetsToL1([
          if (baseInBuf) nextSel.base.offset,
          if (extentInBuf) nextSel.extent.offset,
        ]);
        var k = 0;
        nextSel = EditorSelection(
          base: baseInBuf
              ? nextSel.base.copyWith(offset: mapped[k++])
              : nextSel.base,
          extent: extentInBuf
              ? nextSel.extent.copyWith(offset: mapped[k++])
              : nextSel.extent,
        );
      }
      if (curBuf.dirty) {
        _flushIrActiveBlockInternal(deactivate: false, notify: false);
      }
      _irBuffer = null;
    }
    _irReconcilePending = false;
    _pendingIrReconcileFrom = null;
    _selection = _clampSelection(nextSel);
    _irVisualRevision++;
    notifyListeners();
  }

  /// 手势定性为单击后补跑 ir 收口(折叠离开的字面 + 物化光标落点簇)。
  /// 无挂起时 no-op。
  void commitDeferredIrReconcile() {
    if (!_irReconcilePending) return;
    _irReconcilePending = false;
    final from = _pendingIrReconcileFrom;
    _pendingIrReconcileFrom = null;
    if (_mode == EditorMode.ir) {
      // 保留 frozenRevealOffset 供视图层紧接着探测 100ms 冻结窗；绝不改写 blocks。
      _irVisualRevision++;
      notifyListeners();
      return;
    }
    _reconcileLiteralsAfterCaretMove(from);
  }

  /// 手势定性为拖选/长按(不是单击)时放弃延迟收口 —— 选择期间形态不变。
  void cancelDeferredIrReconcile() {
    _irReconcilePending = false;
    _pendingIrReconcileFrom = null;
  }

  /// 即时渲染模式下光标移动后的字面折叠与进入物化收口（语义保持变换，不进 undo）。
  @override
  void _reconcileLiteralsAfterCaretMove(String? prevBlockId) {
    if (_mode != EditorMode.ir) return;
    if (hasComposing) return; // IME 预编辑中不折不物化
    final sel = _selection;
    if (sel != null && !sel.isCollapsed) return;

    // 1. 折叠(离开块 + 当前块;当前光标作守卫)
    var foldedInCaretBlock = false;
    final targets = <String>{
      ?prevBlockId,
      if (sel != null) sel.extent.blockId,
    };
    for (final id in targets) {
      final i = indexOfBlock(id);
      if (i < 0) continue;
      final block = _blocks[i];
      if (block is! TextBlock) continue;
      if (!hasInlineDelimiterChar(block.content.text)) continue; // 快退
      final inBlock = sel != null && sel.extent.blockId == id;
      final spun = spinInlineMarks(
        block.content,
        caret: inBlock ? sel.extent.offset : 0,
        guardAtCaret: inBlock,
        // 移动收口用闭区间守卫:光标贴字面区边界也算驻留，防止振荡。
        guardInclusive: true,
      );
      if (identical(spun.content, block.content)) continue;
      if (inBlock) foldedInCaretBlock = true;
      final newBlocks = [..._blocks];
      newBlocks[i] = block.copyWith(content: spun.content);
      _commit(
        newBlocks,
        inBlock
            ? EditorSelection.collapsed(
                EditorPosition(blockId: id, offset: spun.caret),
              )
            : _selection,
        intent: const EditorStructureIntent('_reconcileLiteralsAfterCaretMove'),
        groupWithPrevious: false,
        recordHistory: false,
      );
    }

    // 2. 进入物化(折叠后按最新选区判定)。
    final cur = _selection;
    if (cur == null || !cur.isCollapsed) return;
    if (foldedInCaretBlock) {
      final b = textBlockById(cur.extent.blockId);
      final off = cur.extent.offset;
      final strictlyInside =
          b != null &&
          b.content.marks.any(
            (m) => m.start < off && off < m.end && isRefoldableMark(b.content, m),
          );
      if (!strictlyInside) return;
    }
    materializeClusterAt(cur.extent.blockId, cur.extent.offset);
  }

  /// 光标落点处的可物化 mark 连通簇整体物化为字面(进入编辑态)。
  ///
  /// 簇从覆盖 [offset](闭区间)的可物化 mark 起步按区间相交做传递闭包，
  /// 通过往返探针校验可无损折回后才展开，不进 undo。返回 true 表示发生了物化。
  bool materializeClusterAt(String blockId, int offset) {
    if (_mode != EditorMode.ir) return false;
    if (hasComposing) return false;
    final i = indexOfBlock(blockId);
    if (i < 0) return false;
    final block = _blocks[i];
    if (block is! TextBlock) return false;
    final content = block.content;

    // 连通簇:从覆盖光标的可物化 mark 起步,区间相交传递闭包。
    final seeds = <MarkSpan>[
      for (final m in content.marks)
        if (m.start <= offset &&
            offset <= m.end &&
            isRefoldableMark(content, m))
          m,
    ];
    if (seeds.isEmpty) return false;
    final cluster = <MarkSpan>{...seeds};
    var grew = true;
    while (grew) {
      grew = false;
      for (final m in content.marks) {
        if (cluster.contains(m) || !isRefoldableMark(content, m)) continue;
        final touches = cluster.any((c) => m.start <= c.end && c.start <= m.end);
        if (touches) {
          cluster.add(m);
          grew = true;
        }
      }
    }

    final materialized = materializeMarksToLiteral(
      content,
      cluster,
      caret: offset,
    );
    // 整簇往返探针:展开后无法无损折回的簇不物化，保持 mark 态。
    final verify = spinInlineMarks(
      materialized.content,
      caret: 0,
      guardAtCaret: false,
    );
    if (verify.content.text != content.text ||
        !_EditorStateBase._sameMarkSet(verify.content.marks, content.marks)) {
      return false;
    }
    final newBlocks = [..._blocks];
    newBlocks[i] = block.copyWith(content: materialized.content);
    _commit(
      newBlocks,
      EditorSelection.collapsed(
        EditorPosition(blockId: blockId, offset: materialized.caret),
      ),
      intent: const EditorStructureIntent('materializeClusterAt'),
      groupWithPrevious: false,
      recordHistory: false,
    );
    return true;
  }

  void updateComposing(TextRange range) {
    final wasComposing = hasComposing;
    final clamped = _clampComposing(range, _selection);
    if (_composing == clamped) return;
    _composing = clamped;
    if (hasComposing) {
      _clearInputRuleUndo();
    } else if (wasComposing && _mode == EditorMode.ir) {
      final buf = _irBuffer;
      if (buf != null && buf.dirty) {
        _flushIrActiveBlockInternal(deactivate: false, notify: false);
      }
      final sel = _selection;
      if (buf != null &&
          sel != null &&
          sel.isCollapsed &&
          sel.extent.blockId == buf.blockId) {
        buf.frozenRevealOffset = sel.extent.offset;
      }
      _irVisualRevision++;
    }
    notifyListeners();
  }

  @override
  void _selectIsland(String islandId) {
    sealHistory();
    updateSelection(
      EditorSelection(
        base: EditorPosition(blockId: islandId, offset: 0),
        extent: EditorPosition(blockId: islandId, offset: 1),
      ),
    );
  }

  /// 全选。
  void selectAll() {
    if (_irBuffer != null) {
      _flushIrActiveBlockInternal(deactivate: true, notify: false);
    }
    final first = _blocks.first;
    final last = _blocks.last;
    updateSelection(
      EditorSelection(
        base: EditorPosition(blockId: first.id, offset: 0),
        extent: EditorPosition(
          blockId: last.id,
          offset: last.selectionLength,
        ),
      ),
    );
  }

  /// 取 [content] 在字符索引 [charIndex] 处的无属性行内样式集；越界或原子处返回空集。
  static Set<MarkKind> _marksAtChar(
    EditableTextContent content,
    int charIndex,
  ) {
    if (charIndex < 0 || charIndex >= content.length) return const {};
    if (content.isAtomAt(charIndex)) return const {};
    return {
      for (final m in content.marks)
        if (!m.kind.requiresAttr && m.start <= charIndex && charIndex < m.end)
          m.kind,
    };
  }

  /// 光标在 [offset] 处是否紧贴正在连续续打延伸的带属性行内样式（颜色/背景色/字号，不含链接）。
  bool _hasActiveAttrMarkAtEnd(TextBlock block, int offset) {
    if (offset <= 0 || !_isContinuousEditAt(block.id, offset)) return false;
    return block.content.marks.any(
      (m) =>
          m.kind.requiresAttr &&
          m.kind != MarkKind.link &&
          m.end == offset,
    );
  }

  /// 在当前折叠光标处原地更新 pending 样式集（用于行内样式边界进出与逃逸）并通知监听方。
  void _setPendingAtCurrentCaret(EditorPosition pos, Set<MarkKind> marks) {
    _clearInputRuleUndo();
    _pendingMarks = Set<MarkKind>.unmodifiable(marks);
    _pendingAnchor = pos;
    _pendingConsumedInComposing = false;
    _pendingClearAttrMarks = false;
    _lastEditPos = null;
    notifyListeners();
  }

  /// WYSIWYG 模式下将折叠光标移动到 [target]，并原子设置落点处的 pending 样式集。
  void _moveCollapsedCaretWithPending(
    EditorPosition target,
    Set<MarkKind> pendingMarks,
  ) {
    final clamped = _clampSelection(EditorSelection.collapsed(target));
    _selection = clamped;
    _composing = TextRange.empty;
    _clearPending();
    _clearInputRuleUndo();
    _lastEditPos = null;
    _irReconcilePending = false;
    _pendingIrReconcileFrom = null;
    _pendingMarks = Set<MarkKind>.unmodifiable(pendingMarks);
    _pendingAnchor = clamped.extent;
    notifyListeners();
  }

  /// 光标水平移动 ±1 grapheme(跨块衔接;岛两段式跳跃;相邻岛逐个导航;
  /// WYSIWYG 下 `inlineCode` 任意位左右边界四态进出，以及全部非链接行内样式段首/段尾逃逸)。
  void moveCaretHorizontal(int direction, {bool extend = false}) {
    final sel = _selection;
    if (sel == null) return;
    // 非扩选且有选中范围:折叠到方向端点。端点若在岛上(整选岛态),
    // 顺移到相邻岛（逐个整选不跳过）或相邻文本块。
    if (!extend && !sel.isCollapsed) {
      final norm = normalizedSelection()!;
      final target = direction < 0 ? norm.$1 : norm.$2;
      final ti = indexOfBlock(target.blockId);
      if (ti >= 0 && _blocks[ti] is IslandBlock) {
        final adjIdx = direction < 0 ? ti - 1 : ti + 1;
        if (adjIdx >= 0 && adjIdx < _blocks.length) {
          final adj = _blocks[adjIdx];
          if (adj is IslandBlock) {
            _selectIsland(adj.id);
            return;
          }
          adj as TextBlock;
          updateSelection(
            EditorSelection.collapsed(
              EditorPosition(
                blockId: adj.id,
                offset: direction < 0 ? adj.content.length : 0,
              ),
            ),
          );
          return;
        }
        // 已在文档首/尾岛：保持整选当前岛（禁止折叠落岛）。
        _selectIsland(_blocks[ti].id);
        return;
      }
      updateSelection(EditorSelection.collapsed(target));
      return;
    }
    final pos = sel.extent;
    final i = indexOfBlock(pos.blockId);
    if (i < 0) return;
    final block = _blocks[i];
    EditorPosition? next;

    if (block is IslandBlock) {
      if (extend) {
        if (direction < 0) {
          if (pos.offset > 0 && sel.base.blockId != block.id) {
            // 正向扩选退回：先排除当前岛
            final prev = i > 0 ? _blocks[i - 1] : null;
            if (prev == null) return;
            next = prev is TextBlock
                ? EditorPosition(blockId: prev.id, offset: prev.content.length)
                : EditorPosition(blockId: prev.id, offset: 1);
          } else if (i > 0) {
            final prev = _blocks[i - 1];
            next = prev is TextBlock
                ? EditorPosition(blockId: prev.id, offset: prev.content.length)
                : EditorPosition(blockId: prev.id, offset: 0);
            final base = sel.base.blockId == block.id && sel.base.offset == 0
                ? EditorPosition(blockId: block.id, offset: 1)
                : sel.base;
            updateSelection(EditorSelection(base: base, extent: next));
            return;
          } else {
            return;
          }
        } else {
          if (pos.offset == 0 && sel.base.blockId != block.id) {
            // 反向扩选向右退回：先排除当前岛
            final nextBlock = i + 1 < _blocks.length ? _blocks[i + 1] : null;
            if (nextBlock == null) return;
            next = EditorPosition(blockId: nextBlock.id, offset: 0);
          } else if (i + 1 < _blocks.length) {
            final nextBlock = _blocks[i + 1];
            next = nextBlock is TextBlock
                ? EditorPosition(blockId: nextBlock.id, offset: 0)
                : EditorPosition(blockId: nextBlock.id, offset: 1);
          } else {
            return;
          }
        }
        updateSelection(EditorSelection(base: sel.base, extent: next));
        return;
      }
      final adjIdx = direction < 0 ? i - 1 : i + 1;
      if (adjIdx < 0 || adjIdx >= _blocks.length) return;
      final adj = _blocks[adjIdx];
      if (adj is IslandBlock) {
        _selectIsland(adj.id);
        return;
      }
      adj as TextBlock;
      updateSelection(
        EditorSelection.collapsed(
          EditorPosition(
            blockId: adj.id,
            offset: direction < 0 ? adj.content.length : 0,
          ),
        ),
      );
      return;
    }
    block as TextBlock;

    final wysiwygCollapsed =
        !extend && _mode == EditorMode.wysiwyg && sel.isCollapsed;
    final display = displayBlockFor(block);
    final content = display.content;
    final offset = pos.offset;
    final len = content.length;
    final prefix = display.taskPrefixLength;

    if (wysiwygCollapsed) {
      final leftMarks = _marksAtChar(content, offset - 1);
      final rightMarks = _marksAtChar(content, offset);
      final codeLeft = leftMarks.contains(MarkKind.inlineCode);
      final codeRight = rightMarks.contains(MarkKind.inlineCode);
      final currentMarks = effectiveMarksAtCaret();
      final inCode = currentMarks.contains(MarkKind.inlineCode);

      if (direction > 0) {
        // 1. inlineCode 左边界外侧按 →：原地切入代码框内侧。
        if (!codeLeft && codeRight && !inCode) {
          _setPendingAtCurrentCaret(pos, rightMarks);
          return;
        }
        // 2. inlineCode 右边界内侧按 →：原地逃出代码框外侧（段尾同时剥离其余行内样式）。
        if (codeLeft && !codeRight && inCode) {
          final escapedMarks = offset == len
              ? const <MarkKind>{}
              : leftMarks.intersection(rightMarks);
          _setPendingAtCurrentCaret(pos, escapedMarks);
          return;
        }
        // 3. 段尾按 →：原地剥离全部非链接行内样式（含连续续打中的颜色/背景色/字号）。
        if (offset == len &&
            len > 0 &&
            (currentMarks.isNotEmpty ||
                _hasActiveAttrMarkAtEnd(block, offset))) {
          _setPendingAtCurrentCaret(pos, const <MarkKind>{});
          return;
        }
      } else {
        // 1. inlineCode 右边界外侧按 ←：原地切入代码框内侧。
        if (codeLeft && !codeRight && !inCode) {
          _setPendingAtCurrentCaret(pos, leftMarks);
          return;
        }
        // 2. inlineCode 左边界内侧按 ←：原地逃出代码框外侧（段首同时剥离其余行内样式）。
        if (!codeLeft && codeRight && inCode) {
          final escapedMarks = offset == 0 ? const <MarkKind>{} : leftMarks;
          _setPendingAtCurrentCaret(pos, escapedMarks);
          return;
        }
        // 3. 段首按 ←：原地剥离全部非链接行内样式，方便在段首格式前输入纯文本。
        if (offset == 0 && len > 0 && currentMarks.isNotEmpty) {
          _setPendingAtCurrentCaret(pos, const <MarkKind>{});
          return;
        }
      }
    }

    // 即时渲染下左右键执行纯坐标移动，由选区收口处理源缓冲显隐。
    if (direction < 0) {
      if (extend && offset > 0 && offset <= prefix) {
        next = pos.copyWith(offset: 0);
      } else if (offset > prefix) {
        final before = content.text.substring(0, offset);
        final step =
            before.characters.isEmpty ? 1 : before.characters.last.length;
        final nextOffset = offset - step;
        next = pos.copyWith(offset: nextOffset);
        if (wysiwygCollapsed) {
          final nextLeft = _marksAtChar(content, nextOffset - 1);
          final nextRight = _marksAtChar(content, nextOffset);
          final nextCodeLeft = nextLeft.contains(MarkKind.inlineCode);
          final nextCodeRight = nextRight.contains(MarkKind.inlineCode);
          if (nextCodeLeft && !nextCodeRight) {
            // 从右侧跨入 inlineCode 右边界：先落代码框外侧，再按 ← 切入内侧。
            _moveCollapsedCaretWithPending(
              next,
              nextLeft.intersection(nextRight),
            );
            return;
          }
          if (!nextCodeLeft && nextCodeRight && nextOffset > 0) {
            // 从代码内部退至段中 inlineCode 左边界：先落代码框内侧，再按 ← 逃出外侧。
            _moveCollapsedCaretWithPending(next, nextRight);
            return;
          }
        }
      } else if (i > 0) {
        final prev = _blocks[i - 1];
        if (prev is IslandBlock && !extend) {
          // 岛两段式:第一步整选,再按一步才落到另一侧。
          _selectIsland(prev.id);
          return;
        }
        if (prev is TextBlock && wysiwygCollapsed) {
          final prevEnd = prev.content.length;
          final prevLeft = _marksAtChar(prev.content, prevEnd - 1);
          if (prevLeft.contains(MarkKind.inlineCode)) {
            // 跨块落入上一段尾 inlineCode 右边界：先落代码框外侧。
            _moveCollapsedCaretWithPending(
              EditorPosition(blockId: prev.id, offset: prevEnd),
              const <MarkKind>{},
            );
            return;
          }
        }
        next = prev is IslandBlock
            ? EditorPosition(blockId: prev.id, offset: 0)
            : EditorPosition(
                blockId: prev.id,
                offset: (prev as TextBlock).content.length,
              );
      }
    } else {
      if (offset < prefix) {
        next = pos.copyWith(offset: prefix);
      } else if (offset < len) {
        final after = content.text.substring(offset);
        final step =
            after.characters.isEmpty ? 1 : after.characters.first.length;
        next = pos.copyWith(offset: math.min(offset + step, len));
      } else {
        if (i + 1 < _blocks.length) {
          final nextBlock = _blocks[i + 1];
          if (nextBlock is IslandBlock && !extend) {
            _selectIsland(nextBlock.id);
            return;
          }
          if (nextBlock is TextBlock && wysiwygCollapsed) {
            final nextRight = _marksAtChar(nextBlock.content, 0);
            if (nextRight.contains(MarkKind.inlineCode)) {
              // 跨块落入下一段首 inlineCode 左边界：先落代码框外侧。
              _moveCollapsedCaretWithPending(
                EditorPosition(blockId: nextBlock.id, offset: 0),
                const <MarkKind>{},
              );
              return;
            }
          }
          next = nextBlock is IslandBlock
              ? EditorPosition(blockId: nextBlock.id, offset: 1)
              : EditorPosition(
                  blockId: nextBlock.id,
                  offset: extend ? 0 : (nextBlock as TextBlock).taskPrefixLength,
                );
        }
      }
    }
    if (next == null) {
      // 走不动(段首/段尾)也要中断连续编辑与输入规则回滚窗口。
      _clearInputRuleUndo();
      if (_lastEditPos != null) {
        _lastEditPos = null;
        notifyListeners();
      }
      return;
    }
    if (extend) {
      updateSelection(EditorSelection(base: sel.base, extent: next));
      return;
    }
    updateSelection(EditorSelection.collapsed(next));
  }
}
