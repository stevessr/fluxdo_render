part of 'editor_state.dart';

/// 编辑器文本/跨块编辑、拆块合并、块转换、容器帧与块级重排职责域。
mixin _EditorStateStructureMixin on _EditorStateBase {
  // -----------------------------------------------------------------
  // 文本与跨块编辑事务
  // -----------------------------------------------------------------

  /// 选区从分隔空格开始且没有选中复选框时，只替换正文。
  /// 保留原始选区供复制、撤销和输入法同步使用。
  (EditorPosition, EditorPosition)? _textEditRange() {
    final range = normalizedSelection();
    if (range == null || range.$1.offset != 1 || range.$1 == range.$2) {
      return range;
    }
    final block = textBlockById(range.$1.blockId);
    if (block == null || !displayBlockFor(block).hasTaskSeparator) return range;
    return (range.$1.copyWith(offset: 2), range.$2);
  }

  /// 折叠光标处插入文本(打字主路径;选区非折叠时原子替换并延续样式)。
  @override
  void insertText(String inserted) {
    if (!_atomicEditActive) {
      return runAtomicEdit(() => insertText(inserted));
    }
    var sanitized = EditableTextContent.sanitizeText(inserted);
    if (sanitized.isEmpty) return;
    final norm = normalizedSelection();
    if (norm == null) return;
    // 跨块替换在单次事务中完成，保证单步撤销即可完整恢复对象端点。
    if (replaceCrossBlockSelection(sanitized, caretOffset: sanitized.length)) {
      return;
    }
    // 选中单张行内图片直接打字：改为将光标移至图片旁插文，仅 Backspace/Delete 删图。
    if (_isSingleImageAtomSelection(_selection)) {
      final afterImage = norm.$2;
      _selection = EditorSelection.collapsed(afterImage);
    }
    final currentSel = _selection!;
    final currentNorm = _textEditRange()!;
    final (from, to) = currentNorm;
    final i = indexOfBlock(from.blockId);
    if (i < 0) return;
    final block = _blocks[i];
    if (block is! TextBlock) {
      // 整选单个 IslandBlock 时先删岛再插文，不静默丢弃用户输入
      if (!currentSel.isCollapsed) {
        deleteSelection();
        final nextPos = _selection?.extent;
        if (nextPos != null && textBlockById(nextPos.blockId) != null) {
          insertText(sanitized);
        }
      }
      return;
    }
    if (from.offset == 1 && displayBlockFor(block).needsTaskSeparatorBefore(sanitized)) {
      sanitized = ' $sanitized';
    }
    final hasNewline = sanitized.contains('\n');
    final isCollapsed = currentSel.isCollapsed;
    final pos = from;
    final pendingHit =
        isCollapsed &&
        !hasNewline &&
        _pendingMarks != null &&
        _pendingAnchor == pos;
    final continuousEdit = _isContinuousEditAt(pos.blockId, pos.offset);

    // IR 活跃块路径：直接在活跃块源坐标下自由编辑，同步将折叠结果原子提交回 L1。
    final irBuf = _irBuffer;
    if (_mode == EditorMode.ir && irBuf != null && irBuf.blockId == block.id) {
      final source = irBuf.sourceContent;
      var nextSource = isCollapsed
          ? source.insert(
              pos.offset,
              sanitized,
              extendMarksAtEnd:
                  !hasNewline &&
                  !_suppressEndExtension(
                    source,
                    pos.blockId,
                    pos.offset,
                    sanitized,
                  ) &&
                  (_pendingMarks == null || _pendingAnchor != pos),
              extendAttrMarksAtEnd: continuousEdit,
            )
          : source.replace(
              from.offset,
              to.offset,
              sanitized,
              extendMarksAtEnd:
                  !hasNewline &&
                  !_suppressEndExtension(
                    source,
                    pos.blockId,
                    pos.offset,
                    sanitized,
                  ),
              extendAttrMarksAtEnd: continuousEdit,
            );
      if (pendingHit) {
        nextSource = nextSource.applyExactMarks(
          pos.offset,
          pos.offset + sanitized.length,
          _pendingMarks!,
        );
        if (_pendingClearAttrMarks) {
          nextSource = _stripNonLinkAttrMarks(
            nextSource,
            pos.offset,
            pos.offset + sanitized.length,
          );
        }
      }
      _commitIrSourceEdit(
        buf: irBuf,
        blockIndex: i,
        rawBlock: block,
        nextSource: nextSource,
        nextSourceCaret: pos.offset + sanitized.length,
        intentCommand: 'insertText',
        sealBeforeCommit: !isCollapsed,
        groupWithPrevious: isCollapsed,
        rederiveFromFolded: pendingHit,
      );
      return;
    }

    var content = isCollapsed
        ? block.content.insert(
            pos.offset,
            sanitized,
            extendMarksAtEnd:
                !hasNewline &&
                !_suppressEndExtension(
                  block.content,
                  pos.blockId,
                  pos.offset,
                  sanitized,
                ) &&
                (_pendingMarks == null || _pendingAnchor != pos),
            extendAttrMarksAtEnd: continuousEdit,
          )
        : block.content.replace(
            from.offset,
            to.offset,
            sanitized,
            extendMarksAtEnd:
                !hasNewline &&
                !_suppressEndExtension(
                  block.content,
                  pos.blockId,
                  pos.offset,
                  sanitized,
                ),
            extendAttrMarksAtEnd: continuousEdit,
          );
    if (pendingHit) {
      content = content.applyExactMarks(
        pos.offset,
        pos.offset + sanitized.length,
        _pendingMarks!,
      );
      if (_pendingClearAttrMarks) {
        content = _stripNonLinkAttrMarks(
          content,
          pos.offset,
          pos.offset + sanitized.length,
        );
      }
    }
    var caret = pos.offset + sanitized.length;
    final spun = _maybeSpin(content, caret);
    content = spun.content;
    caret = spun.caret;
    final newBlocks = [..._blocks];
    newBlocks[i] = block.copyWith(content: content);
    _commit(
      newBlocks,
      EditorSelection.collapsed(pos.copyWith(offset: caret)),
      sealBeforeCommit: !isCollapsed,
      intent: const EditorStructureIntent('insertText'),
      groupWithPrevious: isCollapsed,
    );
  }

  /// 将落在原始插入串 [raw]（从 [baseStart] 起插入）坐标系下的偏移 [pos]
  /// 映射到经 [EditableTextContent.sanitizeText] 清洗后的坐标系。
  static int _mapOffsetAfterSanitize(
    String raw,
    String sanitized,
    int baseStart,
    int pos,
  ) {
    if (identical(raw, sanitized) || pos <= baseStart) return pos;
    final rawEnd = baseStart + raw.length;
    if (pos >= rawEnd) return pos - (raw.length - sanitized.length);
    final rel = pos - baseStart;
    var mappedRel = 0;
    for (var k = 0; k < rel; k++) {
      final cu = raw.codeUnitAt(k);
      if (cu == 0xFFFC) continue;
      if (cu == 0x0D && k + 1 < raw.length && raw.codeUnitAt(k + 1) == 0x0A) {
        continue;
      }
      mappedRel++;
    }
    return baseStart + mappedRel;
  }

  /// IME 主路径:替换 [blockId] 块内 `[start, end)` 为 [replacement],
  /// 光标置于 [caretOffset],composing 透传。
  ///
  /// `start == end && replacement.isEmpty` = 纯选区/composing 更新，不记历史。
  /// 入口统一调用 [EditableTextContent.sanitizeText] 兜底清洗裸哨兵与 CRLF，
  /// 并同步修正 [caretOffset] 与 [composing] 偏移。
  void imeReplace(
    String blockId,
    int start,
    int end,
    String replacement, {
    required int caretOffset,
    TextRange composing = TextRange.empty,
  }) {
    final i = indexOfBlock(blockId);
    if (i < 0) return;
    final block = _blocks[i];
    if (block is! TextBlock) return;

    // 输入法传来的是原选区坐标。正文起点退格仍由任务前缀规则处理。
    if (start == 1 && (replacement.isNotEmpty || start < end)) {
      final display = displayBlockFor(block);
      final preserve = display.hasTaskSeparator &&
          (replacement.isNotEmpty || _selection?.isCollapsed == false);
      final prepend = display.needsTaskSeparatorBefore(replacement);
      if (preserve || prepend) {
        if (preserve) {
          start = 2;
          end = math.max(end, start);
        } else {
          replacement = ' $replacement';
        }
        caretOffset++;
        if (composing.isValid) {
          composing = TextRange(start: composing.start + 1, end: composing.end + 1);
        }
      }
    }

    if (replacement.isEmpty &&
        start < end &&
        caretOffset == start &&
        composing.isCollapsed &&
        !hasComposing) {
      if (start == 0 &&
          _blocks.length == 1 &&
          end == displayBlockFor(block).selectionLength &&
          _tryClearSelectedList(normalizedSelection())) {
        return;
      }
      if (_tryDeleteTaskPrefix(
        i,
        start,
        end,
        backward: _selection?.isCollapsed == true &&
            _selection!.extent.blockId == blockId &&
            _selection!.extent.offset == end,
      )) {
        return;
      }
    }

    // IR 活跃块路径：在恒定源坐标系上处理 IME 纯移动、composing 冻结局部脏缓冲与上屏回写。
    final irBuf = _irBuffer;
    if (_mode == EditorMode.ir && irBuf != null && irBuf.blockId == blockId) {
      _imeReplaceInIrActiveBlock(
        irBuf,
        i,
        block,
        start,
        end,
        replacement,
        caretOffset: caretOffset,
        composing: composing,
      );
      return;
    }

    final safeStart = start.clamp(0, block.content.length);
    final safeEnd = end.clamp(safeStart, block.content.length);
    final sanitized = EditableTextContent.sanitizeText(replacement);
    final sanitizedCaret = _mapOffsetAfterSanitize(
      replacement,
      sanitized,
      safeStart,
      caretOffset,
    );
    final sanitizedComposing = composing.isValid
        ? TextRange(
            start: _mapOffsetAfterSanitize(
              replacement,
              sanitized,
              safeStart,
              composing.start,
            ),
            end: _mapOffsetAfterSanitize(
              replacement,
              sanitized,
              safeStart,
              composing.end,
            ),
          )
        : TextRange.empty;
    final isTextChange = safeStart != safeEnd || sanitized.isNotEmpty;

    if (!isTextChange) {
      final prevBlockId = _selection?.extent.blockId;
      final prevSel = _selection;
      _selection = _clampSelection(
        EditorSelection.collapsed(
          EditorPosition(blockId: blockId, offset: sanitizedCaret),
        ),
      );
      if (_selection != prevSel) {
        _lastEditPos = null;
        _clearInputRuleUndo();
      }
      _composing = _clampComposing(sanitizedComposing, _selection);
      if (hasComposing) _clearInputRuleUndo();
      if (!hasComposing &&
          (_selection != prevSel || _pendingConsumedInComposing)) {
        _clearPending();
      }
      _reconcileLiteralsAfterCaretMove(prevBlockId);
      notifyListeners();
      return;
    }

    // 软键盘单步退格紧跟输入规则触发时，命中即时回滚恢复原始字面文本。
    if (sanitized.isEmpty &&
        (!sanitizedComposing.isValid || sanitizedComposing.isCollapsed) &&
        _lastInputRuleUndo != null &&
        _selection != null &&
        _selection!.isCollapsed &&
        blockId == _lastInputRuleUndo!.appliedSelection.blockId &&
        safeEnd == _lastInputRuleUndo!.appliedSelection.offset &&
        sanitizedCaret == safeStart &&
        safeStart < safeEnd) {
      final beforeText = block.content.text.substring(0, safeEnd);
      final lastCluster =
          beforeText.characters.isEmpty ? '' : beforeText.characters.last;
      if (lastCluster.isNotEmpty &&
          safeStart == safeEnd - lastCluster.length &&
          _tryUndoInputRule()) {
        return;
      }
    }

    // 选中单张行内图片原子时直接输入文本：改为在图片右侧插入，不覆写删图；
    // 仅空串删除（Backspace/Delete）才移除图片。
    var effStart = safeStart;
    var effEnd = safeEnd;
    var effCaret = sanitizedCaret;
    var effComposing = sanitizedComposing;
    if (sanitized.isNotEmpty &&
        safeEnd == safeStart + 1 &&
        block.content.atoms[safeStart] is ImageRun) {
      effStart = safeEnd;
      effEnd = safeEnd;
      effCaret = sanitizedCaret + 1;
      if (sanitizedComposing.isValid && !sanitizedComposing.isCollapsed) {
        effComposing = TextRange(
          start: sanitizedComposing.start + 1,
          end: sanitizedComposing.end + 1,
        );
      }
    }

    final pendingHit =
        _pendingMarks != null &&
        _pendingAnchor != null &&
        _pendingAnchor!.blockId == blockId &&
        _pendingAnchor!.offset == effStart;
    final continuousEdit = _isContinuousEditAt(blockId, effStart);
    var content = block.content.replace(
      effStart,
      effEnd,
      sanitized,
      extendMarksAtEnd:
          !pendingHit &&
          !_suppressEndExtension(block.content, blockId, effStart, sanitized),
      extendAttrMarksAtEnd: continuousEdit,
    );
    final appliedPending = pendingHit && sanitized.isNotEmpty;
    if (appliedPending) {
      content = content.applyExactMarks(
        effStart,
        effStart + sanitized.length,
        _pendingMarks!,
      );
      if (_pendingClearAttrMarks) {
        content = _stripNonLinkAttrMarks(
          content,
          effStart,
          effStart + sanitized.length,
        );
      }
    }
    final newBlocks = [..._blocks];
    final composingActive =
        effComposing.isValid && !effComposing.isCollapsed;
    var caret = effCaret;
    if (!composingActive) {
      final spun = _maybeSpin(content, effCaret.clamp(0, content.length));
      content = spun.content;
      caret = spun.caret;
    }
    final keepPendingForComposing =
        composingActive && (appliedPending || _pendingConsumedInComposing);
    newBlocks[i] = block.copyWith(content: content);
    _commit(
      newBlocks,
      EditorSelection.collapsed(
        EditorPosition(blockId: blockId, offset: caret),
      ),
      intent: const EditorStructureIntent('imeReplace'),
      groupWithPrevious: true,
      composing: effComposing,
      clearPendingOnCommit: !keepPendingForComposing,
    );
    if (keepPendingForComposing && appliedPending) {
      _pendingConsumedInComposing = true;
    }
  }

  /// IR 活跃块内的 `imeReplace` 专用路径。
  void _imeReplaceInIrActiveBlock(
    IrActiveBlockBuffer buf,
    int blockIndex,
    TextBlock rawBlock,
    int start,
    int end,
    String replacement, {
    required int caretOffset,
    TextRange composing = TextRange.empty,
  }) {
    final source = buf.sourceContent;
    final safeStart = start.clamp(0, source.length);
    final safeEnd = end.clamp(safeStart, source.length);
    final sanitized = EditableTextContent.sanitizeText(replacement);
    final sanitizedCaret = _mapOffsetAfterSanitize(
      replacement,
      sanitized,
      safeStart,
      caretOffset,
    );
    final sanitizedComposing = composing.isValid
        ? TextRange(
            start: _mapOffsetAfterSanitize(
              replacement,
              sanitized,
              safeStart,
              composing.start,
            ),
            end: _mapOffsetAfterSanitize(
              replacement,
              sanitized,
              safeStart,
              composing.end,
            ),
          )
        : TextRange.empty;
    final isTextChange = safeStart != safeEnd || sanitized.isNotEmpty;
    final composingActive =
        sanitizedComposing.isValid && !sanitizedComposing.isCollapsed;

    if (!isTextChange) {
      final prevSel = _selection;
      final wasComposing = hasComposing;
      _selection = _clampSelection(
        EditorSelection.collapsed(
          EditorPosition(blockId: rawBlock.id, offset: sanitizedCaret),
        ),
      );
      if (_selection != prevSel) {
        _lastEditPos = null;
        _clearInputRuleUndo();
      }
      _composing = _clampComposing(sanitizedComposing, _selection);
      if (hasComposing) {
        _clearInputRuleUndo();
      } else {
        if (wasComposing && buf.dirty) {
          // 组合态收尾（无文本变化，如输入法清空 composing）：落盘脏缓冲。
          _flushIrActiveBlockInternal(deactivate: false, notify: false);
        }
        if (_selection != prevSel || _pendingConsumedInComposing) {
          _clearPending();
        }
        buf.frozenRevealOffset = _selection!.extent.offset;
      }
      _irReconcilePending = false;
      _pendingIrReconcileFrom = null;
      _irVisualRevision++;
      notifyListeners();
      return;
    }

    // 软键盘单步退格紧跟输入规则触发时，命中即时回滚恢复原始字面文本。
    if (sanitized.isEmpty &&
        !composingActive &&
        _lastInputRuleUndo != null &&
        _selection != null &&
        _selection!.isCollapsed &&
        rawBlock.id == _lastInputRuleUndo!.appliedSelection.blockId &&
        safeEnd == _lastInputRuleUndo!.appliedSelection.offset &&
        sanitizedCaret == safeStart &&
        safeStart < safeEnd) {
      final beforeText = source.text.substring(0, safeEnd);
      final lastCluster =
          beforeText.characters.isEmpty ? '' : beforeText.characters.last;
      if (lastCluster.isNotEmpty &&
          safeStart == safeEnd - lastCluster.length &&
          _tryUndoInputRule()) {
        return;
      }
    }

    var effStart = safeStart;
    var effEnd = safeEnd;
    var effCaret = sanitizedCaret;
    var effComposing = sanitizedComposing;
    if (sanitized.isNotEmpty &&
        safeEnd == safeStart + 1 &&
        source.atoms[safeStart] is ImageRun) {
      effStart = safeEnd;
      effEnd = safeEnd;
      effCaret = sanitizedCaret + 1;
      if (composingActive) {
        effComposing = TextRange(
          start: sanitizedComposing.start + 1,
          end: sanitizedComposing.end + 1,
        );
      }
    }

    final pendingHit =
        _pendingMarks != null &&
        _pendingAnchor != null &&
        _pendingAnchor!.blockId == rawBlock.id &&
        _pendingAnchor!.offset == effStart;
    final continuousEdit = _isContinuousEditAt(rawBlock.id, effStart);
    var nextSource = source.replace(
      effStart,
      effEnd,
      sanitized,
      extendMarksAtEnd:
          !pendingHit &&
          !_suppressEndExtension(source, rawBlock.id, effStart, sanitized),
      extendAttrMarksAtEnd: continuousEdit,
    );
    final appliedPending = pendingHit && sanitized.isNotEmpty;
    if (appliedPending) {
      nextSource = nextSource.applyExactMarks(
        effStart,
        effStart + sanitized.length,
        _pendingMarks!,
      );
      if (_pendingClearAttrMarks) {
        nextSource = _stripNonLinkAttrMarks(
          nextSource,
          effStart,
          effStart + sanitized.length,
        );
      }
    }

    if (composingActive) {
      // IME 组词进行中：仅更新活跃块源缓冲并冻结展开集（仅平移冻结偏移），
      // 不中途提交或切换展开态打断拼字。
      final keepPending = appliedPending || _pendingConsumedInComposing;
      if (!keepPending) _clearPending();
      _clearInputRuleUndo();
      buf.updateSource(nextSource, isDirty: true);
      buf.shiftFrozenRevealForEdit(effStart, effEnd, sanitized.length);
      _selection = _clampSelection(
        EditorSelection.collapsed(
          EditorPosition(blockId: rawBlock.id, offset: effCaret),
        ),
      );
      _composing = _clampComposing(effComposing, _selection);
      if (keepPending && appliedPending) {
        _pendingConsumedInComposing = true;
      }
      _irReconcilePending = false;
      _pendingIrReconcileFrom = null;
      _irVisualRevision++;
      notifyListeners();
      return;
    }

    _commitIrSourceEdit(
      buf: buf,
      blockIndex: blockIndex,
      rawBlock: rawBlock,
      nextSource: nextSource,
      nextSourceCaret: effCaret.clamp(0, nextSource.length),
      intentCommand: 'imeReplace',
      groupWithPrevious: true,
      rederiveFromFolded: appliedPending,
    );
  }

  /// 将跨块选区按单次输入事务替换；[caretOffset] 相对于本次插入字符串 [inserted]。
  @override
  bool replaceCrossBlockSelection(
    String inserted, {
    required int caretOffset,
    TextRange composing = TextRange.empty,
  }) {
    final selection = _selection;
    final normalized = normalizedSelection();
    if (selection == null || selection.isSingleBlock || normalized == null) {
      return false;
    }
    if (inserted.isEmpty &&
        composing.isCollapsed &&
        _tryClearSelectedList(normalized)) {
      return true;
    }
    if (!_atomicEditActive) {
      return runAtomicEdit(
        () => replaceCrossBlockSelection(
          inserted,
          caretOffset: caretOffset,
          composing: composing,
        ),
      );
    }
    _flushIrActiveBlockInternal(deactivate: true, notify: false);
    var (from, to) = _textEditRange()!;
    var first = indexOfBlock(from.blockId);
    var last = indexOfBlock(to.blockId);
    final text = EditableTextContent.sanitizeText(inserted);
    final mappedCaret = _mapOffsetAfterSanitize(inserted, text, 0, caretOffset);
    final mappedComposing = composing.isValid
        ? TextRange(
            start: _mapOffsetAfterSanitize(
              inserted,
              text,
              0,
              composing.start,
            ).clamp(0, text.length),
            end: _mapOffsetAfterSanitize(
              inserted,
              text,
              0,
              composing.end,
            ).clamp(0, text.length),
          )
        : TextRange.empty;
    if (_blocks[first] is IslandBlock && from.offset >= 1) {
      first++;
      if (first > last) {
        // 零内容跨岛选区（如 islandA@1 -> islandB@0）：在缝隙新建段落插入文本，打破死锁。
        final newId = _nextId();
        final insAt = first.clamp(0, _blocks.length);
        var content = EditableTextContent(text: text);
        var caret = mappedCaret.clamp(0, text.length);
        final composingActive =
            mappedComposing.isValid && !mappedComposing.isCollapsed;
        if (!composingActive) {
          final spun = _maybeSpin(content, caret);
          content = spun.content;
          caret = spun.caret;
        }
        if (documentBinding == null) sealHistory();
        _commit(
          [
            ..._blocks.sublist(0, insAt),
            TextBlock(id: newId, content: content),
            ..._blocks.sublist(insAt),
          ],
          EditorSelection.collapsed(
            EditorPosition(blockId: newId, offset: caret),
          ),
          sealBeforeCommit: true,
          intent: const EditorStructureIntent('replaceCrossBlockSelection'),
          groupWithPrevious: true,
          composing: mappedComposing,
        );
        if (_mode == EditorMode.ir) {
          _activateIrBufferForCurrentCollapsedSelection(notify: false);
        }
        return true;
      }
      from = EditorPosition(blockId: _blocks[first].id, offset: 0);
    }
    if (_blocks[last] is IslandBlock && to.offset <= 0) {
      last--;
      if (last < first) {
        final newId = _nextId();
        final insAt = first.clamp(0, _blocks.length);
        var content = EditableTextContent(text: text);
        var caret = mappedCaret.clamp(0, text.length);
        final composingActive =
            mappedComposing.isValid && !mappedComposing.isCollapsed;
        if (!composingActive) {
          final spun = _maybeSpin(content, caret);
          content = spun.content;
          caret = spun.caret;
        }
        if (documentBinding == null) sealHistory();
        _commit(
          [
            ..._blocks.sublist(0, insAt),
            TextBlock(id: newId, content: content),
            ..._blocks.sublist(insAt),
          ],
          EditorSelection.collapsed(
            EditorPosition(blockId: newId, offset: caret),
          ),
          sealBeforeCommit: true,
          intent: const EditorStructureIntent('replaceCrossBlockSelection'),
          groupWithPrevious: true,
          composing: mappedComposing,
        );
        if (_mode == EditorMode.ir) {
          _activateIrBufferForCurrentCollapsedSelection(notify: false);
        }
        return true;
      }
      to = EditorPosition(
        blockId: _blocks[last].id,
        offset: _blocks[last].selectionLength,
      );
    }
    final head = _blocks[first];
    final tail = _blocks[last];
    final prefix = head is TextBlock
        ? head.content.slice(0, from.offset)
        : EditableTextContent.empty;
    final suffix = tail is TextBlock
        ? tail.content.slice(to.offset, tail.content.length)
        : EditableTextContent.empty;
    var merged = prefix.concat(suffix).insert(prefix.length, text);
    var caret = prefix.length + mappedCaret.clamp(0, text.length);
    final composingActive =
        mappedComposing.isValid && !mappedComposing.isCollapsed;
    if (!composingActive) {
      final spun = _maybeSpin(merged, caret);
      merged = spun.content;
      caret = spun.caret;
    }
    final block = head is TextBlock
        ? head
        : tail is TextBlock
        ? tail
        : TextBlock(id: _nextId(), content: EditableTextContent.empty);
    if (documentBinding == null) sealHistory();
    _commit(
      [
        ..._blocks.sublist(0, first),
        block.copyWith(content: merged),
        ..._blocks.sublist(last + 1),
      ],
      EditorSelection.collapsed(
        EditorPosition(blockId: block.id, offset: caret),
      ),
      sealBeforeCommit: true,
      intent: const EditorStructureIntent('replaceCrossBlockSelection'),
      groupWithPrevious: true,
      composing: mappedComposing.isValid
          ? TextRange(
              start: prefix.length + mappedComposing.start,
              end: prefix.length + mappedComposing.end,
            )
          : TextRange.empty,
    );
    if (_mode == EditorMode.ir) {
      _activateIrBufferForCurrentCollapsedSelection(notify: false);
    }
    return true;
  }

  /// 全选清空时连同首项的列表结构一起移除。逐字退格和局部选区沿用原有块格式。
  bool _tryClearSelectedList((EditorPosition, EditorPosition)? range) {
    if (range == null || range.$1 == range.$2) return false;
    final first = _blocks.first;
    final last = _blocks.last;
    if (first is! TextBlock ||
        !first.isListItem ||
        range.$1.blockId != first.id ||
        range.$1.offset != 0 ||
        range.$2.blockId != last.id ||
        range.$2.offset !=
            (last is TextBlock ? displayBlockFor(last) : last).selectionLength) {
      return false;
    }
    return runAtomicEdit(() {
      _flushIrActiveBlockInternal(deactivate: true, notify: false);
      _commit(
        [TextBlock(id: first.id, content: EditableTextContent.empty)],
        EditorSelection.collapsed(EditorPosition(blockId: first.id, offset: 0)),
        sealBeforeCommit: true,
        intent: const EditorStructureIntent('deleteSelection'),
        groupWithPrevious: false,
      );
      if (_mode == EditorMode.ir) {
        _activateIrBufferForCurrentCollapsedSelection(notify: false);
      }
      sealHistory();
      return true;
    });
  }

  /// 删除当前选区(跨块支持;孤岛按端点四象限归一)。
  @override
  void deleteSelection() {
    if (!_atomicEditActive) {
      return runAtomicEdit(deleteSelection);
    }
    final initialNorm = _textEditRange();
    if (initialNorm == null || _selection!.isCollapsed) return;
    if (initialNorm.$1 == initialNorm.$2) {
      updateSelection(EditorSelection.collapsed(initialNorm.$1));
      return;
    }
    if (_tryClearSelectedList(initialNorm)) return;
    if (initialNorm.$1.blockId == initialNorm.$2.blockId &&
        _tryDeleteTaskPrefix(
          indexOfBlock(initialNorm.$1.blockId),
          initialNorm.$1.offset,
          initialNorm.$2.offset,
        )) {
      return;
    }

    // IR 活跃块内的单块选区删除（含删除展开态定界符片段）：直接在源缓冲执行并折叠回 L1。
    final irBuf = _irBuffer;
    if (initialNorm.$1.blockId == initialNorm.$2.blockId &&
        _mode == EditorMode.ir &&
        irBuf != null &&
        irBuf.blockId == initialNorm.$1.blockId) {
      final blockIdx = indexOfBlock(initialNorm.$1.blockId);
      if (blockIdx >= 0 && _blocks[blockIdx] is TextBlock) {
        final rawBlock = _blocks[blockIdx] as TextBlock;
        if (documentBinding == null) sealHistory();
        final nextSource = irBuf.sourceContent.delete(
          initialNorm.$1.offset,
          initialNorm.$2.offset,
        );
        _commitIrSourceEdit(
          buf: irBuf,
          blockIndex: blockIdx,
          rawBlock: rawBlock,
          nextSource: nextSource,
          nextSourceCaret: initialNorm.$1.offset,
          intentCommand: 'deleteSelection',
          sealBeforeCommit: true,
          groupWithPrevious: false,
        );
        sealHistory();
        return;
      }
    }

    // 其余形态先将活跃 IR 缓冲落盘回 L1，再做孤岛四象限归一，避免 flush 覆写归一结果。
    if (irBuf != null) {
      if (irBuf.dirty && documentBinding == null) sealHistory();
      _flushIrActiveBlockInternal(deactivate: true, notify: false);
    }

    final norm = _textEditRange();
    if (norm == null || _selection!.isCollapsed) return;
    var (from, to) = norm;
    if (documentBinding == null) sealHistory();

    var fi = indexOfBlock(from.blockId);
    var ti = indexOfBlock(to.blockId);
    if (fi < 0 || ti < 0) return;

    // 端点四象限归一:岛端点按 offset 决定计入/保留。
    if (_blocks[fi] is IslandBlock) {
      if (from.offset >= 1) {
        // 起于岛后 → 岛保留,起点顺移到下一块头
        fi += 1;
        if (fi > ti) {
          // 零内容跨岛选区（如 islandA@1 -> islandB@0）：折叠到最近可编辑块打破死锁。
          updateSelection(_selectionAfterBlockRemoval(_blocks, fi));
          return;
        }
        from = EditorPosition(blockId: _blocks[fi].id, offset: 0);
      } else {
        from = EditorPosition(blockId: _blocks[fi].id, offset: 0);
      }
    }
    if (_blocks[ti] is IslandBlock) {
      if (to.offset <= 0) {
        // 止于岛前 → 岛保留,终点回移到上一块尾
        ti -= 1;
        if (ti < fi) {
          updateSelection(_selectionAfterBlockRemoval(_blocks, fi));
          return;
        }
        to = EditorPosition(
          blockId: _blocks[ti].id,
          offset: _blocks[ti].selectionLength,
        );
      } else {
        to = EditorPosition(blockId: _blocks[ti].id, offset: 1);
      }
    }

    final refreshedFromBlock = _blocks[fi];
    final refreshedToBlock = _blocks[ti];
    final newBlocks = <EditorBlock>[..._blocks.sublist(0, fi)];
    EditorPosition? caret;
    ({
      String blockId,
      EditableTextContent baseContent,
      EditableTextContent sourceContent,
      int sourceCaret,
    })?
    pendingIrSource;

    if (fi == ti) {
      if (refreshedFromBlock is TextBlock) {
        final nextRaw = refreshedFromBlock.content.delete(
          from.offset,
          to.offset,
        );
        if (_mode == EditorMode.ir) {
          final folded = foldInlineMarksForExport(
            nextRaw,
            carets: [from.offset],
          );
          newBlocks.add(refreshedFromBlock.copyWith(content: folded.content));
          caret = EditorPosition(
            blockId: refreshedFromBlock.id,
            offset: folded.carets.first,
          );
          if (!identical(folded.content, nextRaw)) {
            pendingIrSource = (
              blockId: refreshedFromBlock.id,
              baseContent: folded.content,
              sourceContent: nextRaw,
              sourceCaret: from.offset.clamp(0, nextRaw.length),
            );
          }
        } else {
          final spun = _maybeSpin(nextRaw, from.offset);
          newBlocks.add(refreshedFromBlock.copyWith(content: spun.content));
          caret = EditorPosition(
            blockId: refreshedFromBlock.id,
            offset: spun.caret,
          );
        }
      }
      // 单岛整选:直接不加(删除),光标由 _selectionAfterBlockRemoval 落到最近邻文本块
    } else {
      // 首块残余
      EditableTextContent? headContent;
      TextBlock? headBlock;
      if (refreshedFromBlock is TextBlock) {
        headBlock = refreshedFromBlock;
        headContent = refreshedFromBlock.content.delete(
          from.offset,
          refreshedFromBlock.content.length,
        );
      }
      // 尾块残余
      EditableTextContent? tailContent;
      TextBlock? tailBlock;
      if (refreshedToBlock is TextBlock) {
        tailBlock = refreshedToBlock;
        tailContent = refreshedToBlock.content.delete(0, to.offset);
      }

      if (headBlock != null && tailContent != null) {
        // 文-文:合并(首块 kind 胜出)。
        final mergedRaw = headContent!.concat(tailContent);
        if (_mode == EditorMode.ir) {
          final folded = foldInlineMarksForExport(
            mergedRaw,
            carets: [from.offset],
          );
          newBlocks.add(headBlock.copyWith(content: folded.content));
          caret = EditorPosition(
            blockId: headBlock.id,
            offset: folded.carets.first,
          );
          if (!identical(folded.content, mergedRaw)) {
            pendingIrSource = (
              blockId: headBlock.id,
              baseContent: folded.content,
              sourceContent: mergedRaw,
              sourceCaret: from.offset.clamp(0, mergedRaw.length),
            );
          }
        } else {
          final spun = _maybeSpin(mergedRaw, from.offset);
          newBlocks.add(headBlock.copyWith(content: spun.content));
          caret = EditorPosition(blockId: headBlock.id, offset: spun.caret);
        }
      } else if (headBlock != null) {
        // 文-岛:首块残余保留,岛删除
        newBlocks.add(headBlock.copyWith(content: headContent!));
        caret = EditorPosition(blockId: headBlock.id, offset: from.offset);
      } else if (tailBlock != null) {
        // 岛-文:尾块残余保留
        newBlocks.add(tailBlock.copyWith(content: tailContent!));
        caret = EditorPosition(blockId: tailBlock.id, offset: 0);
      }
      // 岛-岛:两端都删,光标由 _selectionAfterBlockRemoval 落到最近邻文本块
    }

    newBlocks.addAll(_blocks.sublist(ti + 1));
    final ensured = _ensureTextBlock(newBlocks);
    final nextSelection = caret != null
        ? EditorSelection.collapsed(caret)
        : _selectionAfterBlockRemoval(ensured, fi);
    _commit(
      ensured,
      nextSelection,
      sealBeforeCommit: true,
      intent: const EditorStructureIntent('deleteSelection'),
      groupWithPrevious: false,
    );
    if (pendingIrSource != null) {
      _irBuffer = IrActiveBlockBuffer.fromPair(
        blockId: pendingIrSource.blockId,
        baseContent: pendingIrSource.baseContent,
        sourceContent: pendingIrSource.sourceContent,
        revealOffset: pendingIrSource.sourceCaret,
      );
      _selection = _clampSelection(
        EditorSelection.collapsed(
          EditorPosition(
            blockId: pendingIrSource.blockId,
            offset: pendingIrSource.sourceCaret,
          ),
        ),
      );
      _irVisualRevision++;
      notifyListeners();
    } else if (_mode == EditorMode.ir) {
      _activateIrBufferForCurrentCollapsedSelection(notify: false);
    }
    sealHistory();
  }

  /// 无序任务首项退格只去掉复选框和分隔空格，再退格由普通列表处理。
  /// 后续同级项退格直接接回前项。显式选区和向前删除仍能整体移除前缀。
  bool _tryDeleteTaskPrefix(int index, int start, int end, {bool backward = false}) {
    if (index < 0 || start < 0 || start > 1) return false;
    final block = _blocks[index];
    if (block is! TextBlock || !block.isListItem) return false;
    final display = displayBlockFor(block);
    final prefix = display.taskPrefixLength;
    if (start >= prefix) return false;

    return runAtomicEdit(() {
      final caret = EditorPosition(blockId: block.id, offset: 0);
      final through = toFoldedPosition(
        caret.copyWith(offset: end.clamp(prefix, display.content.length)),
      ).offset;
      if (_irBuffer != null) {
        _flushIrActiveBlockInternal(deactivate: true, notify: false);
      }
      final current = _blocks[index] as TextBlock;
      final keepList = backward && end <= prefix && !current.ordered;
      final previousIndex = keepList
          ? _computeBlockMovePlan(_blocks, index, -1)?.adjStart
          : null;
      final previous = previousIndex == null ? null : _blocks[previousIndex];
      final join = previousIndex != null &&
          previous is TextBlock &&
          previous.isListItem &&
          !previous.ordered &&
          previous.depth == current.depth &&
          listEquals(previous.containers, current.containers);
      final next = [..._blocks];
      next[index] = (keepList ? current : current.asParagraph()).copyWith(
        content: current.content.delete(0, through),
      );
      if (join && previousIndex + 1 < index) {
        // 在同一事务中把待合并的正文放在前一项与其子树之间，避免并到末级子项。
        next.insert(previousIndex + 1, next.removeAt(index));
      }
      if (!keepList) _normalizeAfterListExit(next, index, current.containers);
      _commit(
        next,
        EditorSelection.collapsed(caret),
        intent: const EditorStructureIntent('toggleChecklist'),
        sealBeforeCommit: true,
        groupWithPrevious: false,
      );
      if (join) {
        // 复用段落合并，保留双方的行内样式和扩展属性。外层事务统一撤销。
        mergeWithPrevious(current.id);
      } else if (_mode == EditorMode.ir) {
        _activateIrBufferForCurrentCollapsedSelection(notify: false);
      }
      sealHistory();
      return true;
    });
  }

  /// 光标前删一个 grapheme(折叠态 Backspace)。
  void backspace() {
    if (!_atomicEditActive) {
      return runAtomicEdit(backspace);
    }
    final sel = _selection;
    if (sel == null) return;
    if (!sel.isCollapsed) {
      deleteSelection();
      return;
    }
    if (_tryUndoInputRule()) return;
    final pos = sel.extent;
    final i = indexOfBlock(pos.blockId);
    if (i < 0) return;
    final block = _blocks[i];

    if (block is IslandBlock) {
      _selectIsland(block.id);
      return;
    }
    block as TextBlock;

    final irBuf = _irBuffer;
    final activeInIr =
        _mode == EditorMode.ir && irBuf != null && irBuf.blockId == block.id;
    final activeContent = activeInIr ? irBuf.sourceContent : block.content;

    if (_tryDeleteTaskPrefix(
      i,
      math.max(0, pos.offset - 1),
      pos.offset,
      backward: true,
    )) {
      return;
    }
    if (pos.offset == 0) {
      // 列表项/标题/容器块首退格:先降级，不直接合并。
      if (block.isListItem) {
        _demoteListItemWithSubtree(i);
        return;
      }
      if (block.isHeading) {
        _updateBlockAttrs(i, block.asParagraph());
        return;
      }
      if (block.containers.isNotEmpty) {
        // 仅最内层容器首段（前一块不存在或容器栈不包含当前栈前缀）按 Backspace 弹出最内层容器；
        // 非首段（含嵌套容器 [Q1,Q2] 后的外层 [Q1] 续行）绝不误踢出当前容器。
        if (i == 0 ||
            !_hasContainerPrefix(_blocks[i - 1].containers, block.containers)) {
          _updateBlockAttrs(
            i,
            block.copyWith(
              containers: block.containers.sublist(
                0,
                block.containers.length - 1,
              ),
            ),
          );
          return;
        }
        final prev = _blocks[i - 1];
        if (prev is IslandBlock) {
          _selectIsland(prev.id);
          return;
        }
        if (listEquals(prev.containers, block.containers)) {
          mergeWithPrevious(pos.blockId);
          return;
        }
        // 前一块位于更深子容器内：空段删段回落 prev 尾，有内容正文守住子容器边界不吸进也不踢出。
        if (activeContent.length == 0) {
          mergeWithPrevious(pos.blockId);
        }
        return;
      }
      if (i == 0) return;
      final prev = _blocks[i - 1];
      if (prev is IslandBlock) {
        _selectIsland(prev.id);
        return;
      }
      if (prev.containers.isNotEmpty && activeContent.length > 0) {
        // 容器外有内容普通段段首 Backspace 禁止把正文吸进前邻容器。
        return;
      }
      mergeWithPrevious(pos.blockId);
      return;
    }

    // IR 活跃块块内退格：直接在源缓冲按 grapheme 删除。
    if (activeInIr) {
      final source = irBuf.sourceContent;
      final before = source.text.substring(
        0,
        pos.offset.clamp(0, source.length),
      );
      final lastCluster =
          before.characters.isEmpty ? '' : before.characters.last;
      if (lastCluster.isEmpty) return;
      final delStart = before.length - lastCluster.length;
      final nextSource = source.delete(delStart, before.length);
      _commitIrSourceEdit(
        buf: irBuf,
        blockIndex: i,
        rawBlock: block,
        nextSource: nextSource,
        nextSourceCaret: delStart,
        intentCommand: 'backspace',
        groupWithPrevious: true,
      );
      return;
    }

    // 找光标前一个 grapheme 的起点(原子 FFFC 恒 1)
    final before = block.content.text.substring(0, pos.offset);
    final lastCluster =
        before.characters.isEmpty ? '' : before.characters.last;
    final delStart = pos.offset - lastCluster.length;
    final spun = _maybeSpin(
      block.content.delete(delStart, pos.offset),
      delStart,
    );
    final newBlocks = [..._blocks];
    newBlocks[i] = block.copyWith(content: spun.content);
    _commit(
      newBlocks,
      EditorSelection.collapsed(pos.copyWith(offset: spun.caret)),
      intent: const EditorStructureIntent('backspace'),
      groupWithPrevious: true,
    );
  }

  /// 光标后删一个 grapheme(Forward Delete;段尾对岛同样两段式)。
  void deleteForward() {
    if (!_atomicEditActive) {
      return runAtomicEdit(deleteForward);
    }
    final sel = _selection;
    if (sel == null) return;
    if (!sel.isCollapsed) {
      deleteSelection();
      return;
    }
    _clearInputRuleUndo();
    final pos = sel.extent;
    final i = indexOfBlock(pos.blockId);
    if (i < 0) return;
    final block = _blocks[i];

    if (block is IslandBlock) {
      _selectIsland(block.id);
      return;
    }
    block as TextBlock;

    final irBuf = _irBuffer;
    final activeInIr =
        _mode == EditorMode.ir && irBuf != null && irBuf.blockId == block.id;
    final activeContent = activeInIr ? irBuf.sourceContent : block.content;

    if (_tryDeleteTaskPrefix(i, pos.offset, pos.offset + 1)) return;
    if (pos.offset >= activeContent.length) {
      if (i + 1 >= _blocks.length) return;
      final next = _blocks[i + 1];
      if (next is IslandBlock) {
        if (activeInIr) {
          _flushIrActiveBlockInternal(deactivate: true, notify: false);
        }
        _selectIsland(next.id);
        return;
      }
      next as TextBlock;
      if (!listEquals(block.containers, next.containers)) {
        // 跨容器边界保护：
        // 1) 容器前的外层空普通段按 Delete 仅移除该空段并落入后邻容器首段，保留容器完整；
        if (block.isParagraph &&
            activeContent.length == 0 &&
            _hasContainerPrefix(next.containers, block.containers)) {
          if (activeInIr) {
            _flushIrActiveBlockInternal(deactivate: true, notify: false);
          }
          if (documentBinding == null) sealHistory();
          final newBlocks = [..._blocks]..removeAt(i);
          _commit(
            newBlocks,
            EditorSelection.collapsed(
              EditorPosition(blockId: next.id, offset: 0),
            ),
            sealBeforeCommit: true,
            intent: const EditorStructureIntent('deleteForward'),
            groupWithPrevious: false,
          );
          if (_mode == EditorMode.ir) {
            _activateIrBufferForCurrentCollapsedSelection(notify: false);
          }
          sealHistory();
          return;
        }
        // 2) 容器末段尾后紧邻外层空普通段：仅移除该空段，不吸进外部正文；
        if (next.isParagraph &&
            next.content.length == 0 &&
            _hasContainerPrefix(block.containers, next.containers)) {
          mergeWithPrevious(next.id);
          return;
        }
        // 3) 其余跨容器边界禁止合并（既不把外部正文吸进容器，也不抽出/抹掉容器首段）。
        return;
      }
      mergeWithPrevious(next.id);
      return;
    }
    if (activeInIr) {
      final after = activeContent.text.substring(pos.offset);
      final step = after.characters.isEmpty ? 0 : after.characters.first.length;
      if (step == 0) return;
      final nextSource = activeContent.delete(pos.offset, pos.offset + step);
      _commitIrSourceEdit(
        buf: irBuf,
        blockIndex: i,
        rawBlock: block,
        nextSource: nextSource,
        nextSourceCaret: pos.offset,
        intentCommand: 'deleteForward',
        groupWithPrevious: true,
      );
      return;
    }
    final after = block.content.text.substring(pos.offset);
    final step = after.characters.isEmpty ? 0 : after.characters.first.length;
    if (step == 0) return;
    final spun = _maybeSpin(
      block.content.delete(pos.offset, pos.offset + step),
      pos.offset,
    );
    final newBlocks = [..._blocks];
    newBlocks[i] = block.copyWith(content: spun.content);
    _commit(
      newBlocks,
      EditorSelection.collapsed(pos.copyWith(offset: spun.caret)),
      intent: const EditorStructureIntent('deleteForward'),
      groupWithPrevious: true,
    );
  }

  // -----------------------------------------------------------------
  // 换行、拆块与合并
  // -----------------------------------------------------------------

  /// 显式插入块内软换行 `\n`（专供 `Shift+Enter` 等显式软换行调用）：
  /// - 在普通段落、列表项、引用、任意容器及标题内直接插入 `\n`，不拆块、
  ///   不因连续两次软换行误转为硬分段；
  /// - 仅当选区单落孤岛块无法承载文本换行时，沿用 `splitBlock()` 在岛旁建段而不删岛。
  void insertSoftBreak() {
    final sel = _selection;
    final norm = normalizedSelection();
    if (sel == null || norm == null) return;
    if (sel.isSingleBlock && textBlockById(norm.$1.blockId) == null) {
      splitBlock();
      return;
    }
    if (sel.isCollapsed && !hasComposing) {
      final block = textBlockById(sel.extent.blockId);
      if (block != null) {
        runAtomicEdit(() {
          if (_irBuffer == null) {
            applyAutoLinkifyBeforeOffset(block.id, sel.extent.offset);
          } else {
            final foldedOffset = _irBuffer!.mapSourceOffsetToFolded(
              sel.extent.offset,
            );
            _flushIrActiveBlockInternal(deactivate: true, notify: false);
            applyAutoLinkifyBeforeOffset(block.id, foldedOffset);
            _activateIrBufferForCurrentCollapsedSelection(notify: false);
          }
          insertText('\n');
        });
        return;
      }
    }
    insertText('\n');
  }

  /// 回车的统一入口:按 [enterInsertsSoftBreak] 决定软换行还是分块。
  void insertNewline() {
    if (!enterInsertsSoftBreak) {
      splitBlock();
      return;
    }
    final sel = _selection;
    final norm = normalizedSelection();
    if (sel == null || norm == null) {
      splitBlock();
      return;
    }
    // 判定最终承载换行的目标块：跨块选区按归一化首/尾归约（避免反向选区误判）。
    TextBlock? block;
    if (sel.isSingleBlock) {
      block = textBlockById(norm.$1.blockId);
    } else {
      final (from, to) = norm;
      var fi = indexOfBlock(from.blockId);
      var ti = indexOfBlock(to.blockId);
      if (fi >= 0 && ti >= 0) {
        if (_blocks[fi] is IslandBlock && from.offset >= 1) fi++;
        if (_blocks[ti] is IslandBlock && to.offset <= 0) ti--;
        if (fi <= ti) {
          final head = _blocks[fi];
          final tail = _blocks[ti];
          block = head is TextBlock ? head : (tail is TextBlock ? tail : null);
        }
      }
    }
    if (block == null ||
        block.isListItem ||
        block.isHeading ||
        block.containers.isNotEmpty) {
      splitBlock();
      return;
    }
    // 软换行模式下，若光标停在软换行产生的空行（紧跟 '\n' 且当前行无字符），
    // 再次回车转为真正分段：交由 splitBlock 统一剥离该分隔 '\n' 后拆块。
    if (sel.isCollapsed) {
      final activeBlock = displayBlockFor(block);
      final offset = sel.extent.offset;
      final text = activeBlock.content.text;
      if (offset > 0 &&
          offset <= text.length &&
          text[offset - 1] == '\n' &&
          (offset == text.length || text[offset] == '\n')) {
        splitBlock();
        return;
      }
    }
    if (sel.isCollapsed && !hasComposing) {
      runAtomicEdit(() {
        if (_irBuffer == null) {
          applyAutoLinkifyBeforeOffset(block!.id, sel.extent.offset);
        } else {
          final foldedOffset = _irBuffer!.mapSourceOffsetToFolded(
            sel.extent.offset,
          );
          _flushIrActiveBlockInternal(deactivate: true, notify: false);
          applyAutoLinkifyBeforeOffset(block!.id, foldedOffset);
          _activateIrBufferForCurrentCollapsedSelection(notify: false);
        }
        insertText('\n');
      });
      return;
    }
    insertText('\n');
  }

  /// 光标处回车分块(属性感知)。
  @override
  void splitBlock() {
    if (!_atomicEditActive) {
      return runAtomicEdit(() => splitBlock());
    }
    if (_irBuffer != null) {
      _flushIrActiveBlockInternal(deactivate: true, notify: false);
    }
    final sel = _selection;
    if (sel == null) return;
    // 岛整选态回车:不删岛,岛后建空段。
    if (!sel.isCollapsed && sel.isSingleBlock) {
      final b = blockById(sel.extent.blockId);
      if (b is IslandBlock) {
        _insertParagraphNear(
          indexOfBlock(b.id),
          after: true,
          containers: b.containers,
        );
        return;
      }
    }
    if (!sel.isCollapsed) deleteSelection();
    final pos = _selection!.extent;
    final i = indexOfBlock(pos.blockId);
    if (i < 0) return;
    final rawBlock = _blocks[i];

    // 岛上折叠光标回车:offset 0 → 岛前建段;1 → 岛后建段。
    if (rawBlock is IslandBlock) {
      _insertParagraphNear(
        i,
        after: pos.offset > 0,
        containers: rawBlock.containers,
      );
      return;
    }
    var block = rawBlock as TextBlock;

    final checklist =
        block.isListItem && block.content.atoms[0] is ChecklistRun;
    if (checklist &&
        block.content.text.trimRight().length == 1 &&
        pos.offset >= 1) {
      toggleChecklist();
      _demoteListItemWithSubtree(i);
      return;
    }
    // 空列表项回车:原地降级并同步提升紧随子项(逐级退出),不分裂。
    if (block.isListItem && block.content.length == 0) {
      _demoteListItemWithSubtree(i);
      return;
    }
    // 容器内空段回车:弹出最内层容器(逐级退出 quote/spoiler/…)。
    // 带头卡片容器（QuoteCard/Details/Callout）在中间空行（后方仍有同容器块）
    // 不弹出，改为在卡片内正常分段，避免把同一张带头卡片一劈为二变成两个同标题卡片。
    if (block.containers.isNotEmpty &&
        block.isParagraph &&
        block.content.length == 0) {
      final innermost = block.containers.last;
      final isTitledCard =
          innermost is QuoteCardFrame ||
          innermost is DetailsFrame ||
          innermost is CalloutFrame;
      final hasFollowingInSameContainer =
          i + 1 < _blocks.length &&
          _hasContainerPrefix(_blocks[i + 1].containers, block.containers);
      if (!isTitledCard || !hasFollowingInSameContainer) {
        _updateBlockAttrs(
          i,
          block.copyWith(
            containers: block.containers.sublist(
              0,
              block.containers.length - 1,
            ),
          ),
        );
        return;
      }
    }

    // 空软行（紧跟 '\n' 且当前软行无后续字符）按普通 Enter 分段时，
    // 先剥离该分隔 '\n' 再拆块，防止前段尾部残留多余 '\n' 造成视觉隔两行。
    var splitOffset = pos.offset;
    final blockText = block.content.text;
    if (splitOffset > 0 &&
        splitOffset <= blockText.length &&
        blockText[splitOffset - 1] == '\n' &&
        (splitOffset == blockText.length || blockText[splitOffset] == '\n')) {
      if (documentBinding == null) sealHistory();
      final trimmedBlocks = [..._blocks];
      trimmedBlocks[i] = block.copyWith(
        content: block.content.delete(splitOffset - 1, splitOffset),
      );
      _commit(
        trimmedBlocks,
        EditorSelection.collapsed(
          EditorPosition(blockId: block.id, offset: splitOffset - 1),
        ),
        sealBeforeCommit: true,
        intent: const EditorStructureIntent('backspace'),
        groupWithPrevious: false,
      );
      block = _blocks[i] as TextBlock;
      splitOffset -= 1;
    }

    // 非 composing 态回车前，对光标前的裸 URL / 邮箱执行实时自动链接化。
    if (!hasComposing && splitOffset > 0) {
      if (applyAutoLinkifyBeforeOffset(block.id, splitOffset)) {
        block = _blocks[i] as TextBlock;
      }
    }

    if (documentBinding == null) sealHistory();
    final (before, tail) = block.content.split(splitOffset);
    final continueTask = checklist && splitOffset >= 1;
    final after = continueTask ? _prependTask(tail) : tail;
    final newId = _nextId();

    // 新块属性:heading 尾回车 → 段落;其余继承(heading 中部两半同级,
    // listItem 同 kind/depth,容器同栈)。
    final atTail = splitOffset >= block.content.length;
    final TextBlock newBlock;
    if (block.isHeading && atTail) {
      newBlock = TextBlock(
        id: newId,
        content: after,
        containers: block.containers,
      );
    } else {
      newBlock = block
          .copyWith(content: after)
          .let(
            (b) => TextBlock(
              id: newId,
              content: b.content,
              kind: b.kind,
              headingLevel: b.headingLevel,
              ordered: b.ordered,
              listLoose: b.listLoose,
              depth: b.depth,
              // listStart 只属于 run 首项,分裂出的新项不带
              containers: b.containers,
            ),
          );
    }

    final newBlocks = [..._blocks];
    newBlocks[i] = block.copyWith(content: before);
    newBlocks.insert(i + 1, newBlock);
    _commit(
      newBlocks,
      EditorSelection.collapsed(
        EditorPosition(blockId: newId, offset: continueTask ? 2 : 0),
      ),
      sealBeforeCommit: true,
      intent: const EditorStructureIntent('splitBlock'),
      groupWithPrevious: false,
    );
    if (_mode == EditorMode.ir) {
      _activateIrBufferForCurrentCollapsedSelection(notify: false);
    }
    sealHistory();
  }

  /// 纯按偏移拆分文本块：不触发空列表项降级、空容器退壳或标题尾转段，
  /// 供软行隔离与块级输入规则复用；返回新块 id。
  String? _splitTextBlockRaw(String blockId, int offset) {
    final i = indexOfBlock(blockId);
    if (i < 0) return null;
    final block = _blocks[i];
    if (block is! TextBlock) return null;
    final safeOffset = offset.clamp(0, block.content.length);
    final (before, after) = block.content.split(safeOffset);
    final newId = _nextId();
    final newBlock = TextBlock(
      id: newId,
      content: after,
      kind: block.kind,
      headingLevel: block.headingLevel,
      ordered: block.ordered,
      listLoose: block.listLoose,
      depth: block.depth,
      containers: block.containers,
    );
    final newBlocks = [..._blocks];
    newBlocks[i] = block.copyWith(content: before);
    newBlocks.insert(i + 1, newBlock);
    _commit(
      newBlocks,
      EditorSelection.collapsed(EditorPosition(blockId: newId, offset: 0)),
      sealBeforeCommit: true,
      intent: const EditorStructureIntent('splitBlock'),
      groupWithPrevious: false,
    );
    return newId;
  }

  /// 在岛前/后插入空段并落光标。
  void insertParagraphNearIsland(String islandId, {required bool after}) {
    final i = indexOfBlock(islandId);
    if (i < 0 || _blocks[i] is! IslandBlock) return;
    _insertParagraphNear(
      i,
      after: after,
      containers: _blocks[i].containers,
    );
  }

  // 行内脚注的定义区不是续写位置，新增正文必须在它之前。
  int get _lastBodyIndex {
    final last = _blocks.last;
    if (onFootnoteInput != null &&
        _blocks.length > 1 &&
        last is IslandBlock &&
        last.node is FootnotesSectionNode) {
      return _blocks.length - 2;
    }
    return _blocks.length - 1;
  }

  /// 仅当文档末块为顶层普通段落且以空行结尾时返回 true；
  /// 标题/列表项/容器内空块需要由 [continueAfterDocument] 在文末新建顶层空段逃出。
  bool get endsWithBlankLine {
    final last = _blocks[_lastBodyIndex];
    if (last is! TextBlock) return false;
    if (!last.isParagraph || last.containers.isNotEmpty) return false;
    final text = last.content.text;
    final contentEnd = text.trimRight().length;
    return contentEnd == 0 || text.indexOf('\n', contentEnd) >= 0;
  }

  /// 已有空行时只放置光标，否则在文末新增一个可撤销的顶层段落。
  void continueAfterDocument() {
    if (endsWithBlankLine) {
      final last = _blocks[_lastBodyIndex];
      updateSelection(
        EditorSelection.collapsed(
          EditorPosition(blockId: last.id, offset: last.selectionLength),
        ),
      );
      return;
    }
    _insertParagraphNear(_lastBodyIndex, after: true);
  }

  /// 从对象回到输入：优先使用同行文字或同容器邻段，边界或跨容器边界时创建空段。
  void placeCaretBesideObject(
    String blockId, {
    int? atomOffset,
    required bool after,
  }) {
    if (atomOffset != null &&
        _irBuffer != null &&
        _irBuffer!.blockId == blockId) {
      _flushIrActiveBlockInternal(deactivate: true, notify: false);
    }
    final index = indexOfBlock(blockId);
    if (index < 0) return;
    final block = _blocks[index];
    final offset = (atomOffset ?? 0) + (after ? 1 : 0);
    if (block is TextBlock &&
        atomOffset != null &&
        (after ? offset < block.content.length : offset > 0)) {
      updateSelection(
        EditorSelection.collapsed(
          EditorPosition(blockId: blockId, offset: offset),
        ),
      );
      return;
    }
    final neighborIndex = index + (after ? 1 : -1);
    if (neighborIndex >= 0 &&
        neighborIndex < _blocks.length &&
        _blocks[neighborIndex] is TextBlock &&
        listEquals(_blocks[neighborIndex].containers, block.containers)) {
      final neighbor = _blocks[neighborIndex] as TextBlock;
      updateSelection(
        EditorSelection.collapsed(
          EditorPosition(
            blockId: neighbor.id,
            offset: after ? 0 : neighbor.content.length,
          ),
        ),
      );
      return;
    }
    if (block is IslandBlock) {
      _insertParagraphNear(
        index,
        after: after,
        containers: block.containers,
      );
    } else if (block is TextBlock && atomOffset != null) {
      updateSelection(
        EditorSelection.collapsed(
          EditorPosition(blockId: blockId, offset: offset),
        ),
      );
      splitBlock();
      if (!after) {
        updateSelection(
          EditorSelection.collapsed(
            EditorPosition(blockId: blockId, offset: 0),
          ),
        );
      }
    }
  }

  void _insertParagraphNear(
    int index, {
    required bool after,
    List<ContainerFrame> containers = const [],
  }) {
    if (index < 0) return;
    if (!_atomicEditActive) {
      return runAtomicEdit(
        () => _insertParagraphNear(index, after: after, containers: containers),
      );
    }
    if (_irBuffer != null) {
      _flushIrActiveBlockInternal(deactivate: true, notify: false);
    }
    if (documentBinding == null) sealHistory();
    final newId = _nextId();
    final newBlocks = [..._blocks];
    newBlocks.insert(
      after ? index + 1 : index,
      TextBlock(
        id: newId,
        content: EditableTextContent.empty,
        containers: containers,
      ),
    );
    _commit(
      newBlocks,
      EditorSelection.collapsed(EditorPosition(blockId: newId, offset: 0)),
      sealBeforeCommit: true,
      intent: const EditorStructureIntent('_insertParagraphNear'),
      groupWithPrevious: false,
    );
    if (_mode == EditorMode.ir) {
      _activateIrBufferForCurrentCollapsedSelection(notify: false);
    }
    sealHistory();
  }

  /// [blockId] 与上一块合并(块首退格;前块 kind 胜出)。
  /// 首块/前块是岛时无操作(岛路径由 backspace 处理)；
  /// 若被并入的列表父项后紧随缩进子项，同步提升子项深度防止悬空跳级。
  @override
  void mergeWithPrevious(String blockId) {
    if (!_atomicEditActive) {
      return runAtomicEdit(() => mergeWithPrevious(blockId));
    }
    final preIdx = indexOfBlock(blockId);
    if (preIdx <= 0) return;
    if (_blocks[preIdx - 1] is! TextBlock || _blocks[preIdx] is! TextBlock) {
      return;
    }
    if (_irBuffer != null) {
      _flushIrActiveBlockInternal(deactivate: true, notify: false);
    }
    final i = indexOfBlock(blockId);
    if (i <= 0) return;
    final prev = _blocks[i - 1];
    final cur = _blocks[i];
    if (prev is! TextBlock || cur is! TextBlock) return;
    if (documentBinding == null) sealHistory();
    final joinOffset = prev.content.length;
    final newBlocks = [..._blocks];
    newBlocks[i - 1] = prev.copyWith(content: prev.content.concat(cur.content));
    newBlocks.removeAt(i);
    if (cur.isListItem && i < newBlocks.length) {
      final maxFirstDepth =
          prev.isListItem && listEquals(prev.containers, cur.containers)
          ? prev.depth + 1
          : 0;
      final firstAfter = newBlocks[i];
      if (firstAfter is TextBlock &&
          firstAfter.isListItem &&
          listEquals(firstAfter.containers, cur.containers) &&
          firstAfter.depth > cur.depth &&
          firstAfter.depth > maxFirstDepth) {
        final shift = firstAfter.depth - maxFirstDepth;
        var prevDepth = -1;
        for (var k = i; k < newBlocks.length; k++) {
          final b = newBlocks[k];
          if (b is! TextBlock ||
              !b.isListItem ||
              !listEquals(b.containers, cur.containers) ||
              b.depth <= cur.depth) {
            break;
          }
          var nextDepth = math.max(maxFirstDepth, b.depth - shift);
          if (prevDepth >= 0 && nextDepth > prevDepth + 1) {
            nextDepth = prevDepth + 1;
          }
          if (nextDepth != b.depth) {
            newBlocks[k] = b.copyWith(depth: nextDepth);
          }
          prevDepth = nextDepth;
        }
      }
    }
    _commit(
      newBlocks,
      EditorSelection.collapsed(
        EditorPosition(blockId: prev.id, offset: joinOffset),
      ),
      sealBeforeCommit: true,
      intent: const EditorStructureIntent('mergeWithPrevious'),
      groupWithPrevious: false,
    );
    if (_mode == EditorMode.ir) {
      _activateIrBufferForCurrentCollapsedSelection(notify: false);
    }
    sealHistory();
  }

  // -----------------------------------------------------------------
  // 块转换与容器命令
  // -----------------------------------------------------------------

  /// 选区(或光标)覆盖的 TextBlock 下标区间;无选区返回 null。
  (int, int)? _selectedTextBlockRange() {
    final norm = normalizedSelection();
    if (norm == null) return null;
    final fi = indexOfBlock(norm.$1.blockId);
    final ti = indexOfBlock(norm.$2.blockId);
    if (fi < 0 || ti < 0) return null;
    return (fi, ti);
  }

  void _updateBlockAttrs(int index, TextBlock updated) {
    if (!_atomicEditActive) {
      return runAtomicEdit(() => _updateBlockAttrs(index, updated));
    }
    if (_irBuffer != null) {
      _flushIrActiveBlockInternal(deactivate: true, notify: false);
    }
    if (documentBinding == null) sealHistory();
    final newBlocks = [..._blocks];
    newBlocks[index] = updated;
    _commit(
      newBlocks,
      _selection,
      sealBeforeCommit: true,
      intent: const EditorStructureIntent('_updateBlockAttrs'),
      groupWithPrevious: false,
    );
    if (_mode == EditorMode.ir) {
      _activateIrBufferForCurrentCollapsedSelection(notify: false);
    }
    sealHistory();
  }

  /// 将 [index] 处列表项降级一层（`depth == 0` 时退回段落），
  /// 并同步将其下方紧随的同容器连续子项（`depth > origDepth`）整体提升一层，
  /// 防止父项降级/退出后子项悬空或跳级。
  void _demoteListItemWithSubtree(int index) {
    if (!_atomicEditActive) {
      return runAtomicEdit(() => _demoteListItemWithSubtree(index));
    }
    if (index < 0 || index >= _blocks.length) return;
    if (_blocks[index] is! TextBlock || !(_blocks[index] as TextBlock).isListItem) {
      return;
    }
    if (_irBuffer != null) {
      _flushIrActiveBlockInternal(deactivate: true, notify: false);
    }
    if (index < 0 || index >= _blocks.length) return;
    final raw = _blocks[index];
    if (raw is! TextBlock || !raw.isListItem) return;
    if (documentBinding == null) sealHistory();
    final origDepth = raw.depth;
    final newBlocks = [..._blocks];
    newBlocks[index] = origDepth > 0
        ? raw.copyWith(depth: origDepth - 1)
        : raw.asParagraph();
    for (var k = index + 1; k < newBlocks.length; k++) {
      final b = newBlocks[k];
      if (b is! TextBlock ||
          !b.isListItem ||
          !listEquals(b.containers, raw.containers) ||
          b.depth <= origDepth) {
        break;
      }
      newBlocks[k] = b.copyWith(depth: b.depth - 1);
    }
    _commit(
      newBlocks,
      _selection,
      sealBeforeCommit: true,
      intent: const EditorStructureIntent('_updateBlockAttrs'),
      groupWithPrevious: false,
    );
    if (_mode == EditorMode.ir) {
      _activateIrBufferForCurrentCollapsedSelection(notify: false);
    }
    sealHistory();
  }

  /// 批量改写选区覆盖的文本块(结构命令共用)。
  void _mapSelectedTextBlocks(TextBlock Function(TextBlock) f) {
    if (!_atomicEditActive) {
      return runAtomicEdit(() => _mapSelectedTextBlocks(f));
    }
    if (_irBuffer != null) {
      _flushIrActiveBlockInternal(deactivate: true, notify: false);
    }
    final range = _selectedTextBlockRange();
    if (range == null) return;
    if (documentBinding == null) sealHistory();
    final newBlocks = [..._blocks];
    var changed = false;
    for (var i = range.$1; i <= range.$2; i++) {
      final b = newBlocks[i];
      if (b is TextBlock) {
        final nb = f(b);
        if (nb != b) {
          newBlocks[i] = nb;
          changed = true;
        }
      }
    }
    if (!changed) return;
    _commit(
      newBlocks,
      _selection,
      sealBeforeCommit: true,
      intent: const EditorStructureIntent('_mapSelectedTextBlocks'),
      groupWithPrevious: false,
    );
    if (_mode == EditorMode.ir) {
      _activateIrBufferForCurrentCollapsedSelection(notify: false);
    }
    sealHistory();
  }

  /// 若选区落在单个含软换行 `\n` 的文本块内、且覆盖的逻辑行严格小于整块，
  /// 则先按逻辑行边界拆分该块（移除分隔 `\n`），使后续块级命令仅作用于当前行。
  /// 必须在 [runAtomicEdit] 内调用。
  void _isolateSelectedSoftLines() {
    if (_irBuffer != null) {
      _flushIrActiveBlockInternal(deactivate: true, notify: false);
    }
    final sel = _selection;
    if (sel == null || !sel.isSingleBlock) return;
    final norm = normalizedSelection();
    if (norm == null) return;
    final block = textBlockById(norm.$1.blockId);
    if (block == null) return;
    final text = block.content.text;
    if (!text.contains('\n')) return;
    final from = norm.$1.offset.clamp(0, text.length);
    final to = norm.$2.offset.clamp(0, text.length);
    final lineStart = from == 0 ? 0 : text.lastIndexOf('\n', from - 1) + 1;
    final nlAfter = text.indexOf('\n', to);
    final lineEnd = nlAfter < 0 ? text.length : nlAfter;
    if (lineStart == 0 && lineEnd == text.length) return;

    final reversed = sel.base.offset > sel.extent.offset;
    final targetBlockId = block.id;

    // 1. 先切开当前行之后的软行（使用纯拆块，不触发空列表项/容器误退壳）
    if (lineEnd < text.length) {
      final idx = indexOfBlock(targetBlockId);
      final cur = _blocks[idx] as TextBlock;
      final nextBlocks = [..._blocks];
      nextBlocks[idx] = cur.copyWith(
        content: cur.content.delete(lineEnd, lineEnd + 1),
      );
      _commit(
        nextBlocks,
        EditorSelection.collapsed(
          EditorPosition(blockId: targetBlockId, offset: lineEnd),
        ),
        sealBeforeCommit: true,
        intent: const EditorStructureIntent('deleteForward'),
        groupWithPrevious: false,
      );
      _splitTextBlockRaw(targetBlockId, lineEnd);
    }

    // 2. 再切开当前行之前的软行，使目标行成为独立新块
    var activeBlockId = targetBlockId;
    if (lineStart > 0) {
      final idx = indexOfBlock(targetBlockId);
      final cur = _blocks[idx] as TextBlock;
      final nextBlocks = [..._blocks];
      nextBlocks[idx] = cur.copyWith(
        content: cur.content.delete(lineStart - 1, lineStart),
      );
      _commit(
        nextBlocks,
        EditorSelection.collapsed(
          EditorPosition(blockId: targetBlockId, offset: lineStart - 1),
        ),
        sealBeforeCommit: true,
        intent: const EditorStructureIntent('backspace'),
        groupWithPrevious: false,
      );
      activeBlockId =
          _splitTextBlockRaw(targetBlockId, lineStart - 1) ?? targetBlockId;
    }

    // 3. 将选区平移到目标块内
    final relFrom = from - lineStart;
    final relTo = to - lineStart;
    _selection = EditorSelection(
      base: EditorPosition(
        blockId: activeBlockId,
        offset: reversed ? relTo : relFrom,
      ),
      extent: EditorPosition(
        blockId: activeBlockId,
        offset: reversed ? relFrom : relTo,
      ),
    );
  }

  /// 设置标题级别;null = 回段落。软换行段内仅作用于光标/选区覆盖的逻辑行；
  /// 若目标块已全为目标类型则直接早退，避免无意义的软行拆分与空历史步。
  void setHeading(int? level) => runAtomicEdit(() {
    final preRange = _selectedTextBlockRange();
    if (preRange == null) return;
    final preBlocks = _blocks
        .sublist(preRange.$1, preRange.$2 + 1)
        .whereType<TextBlock>()
        .toList();
    if (preBlocks.isEmpty) return;
    final alreadyTarget = level == null
        ? preBlocks.every((b) => b.isParagraph)
        : preBlocks.every((b) => b.isHeading && b.headingLevel == level);
    if (alreadyTarget) return;
    _isolateSelectedSoftLines();
    _mapSelectedTextBlocks(
      (b) => level == null ? b.asParagraph() : b.asHeading(level),
    );
  });

  /// toggle 标题:选区全为该级 heading → 回段落;否则设为该级。
  void toggleHeading(int level) => runAtomicEdit(() {
    _isolateSelectedSoftLines();
    final range = _selectedTextBlockRange();
    if (range == null) return;
    final all = _blocks
        .sublist(range.$1, range.$2 + 1)
        .whereType<TextBlock>()
        .toList();
    if (all.isEmpty) return;
    final isAll = all.every((b) => b.isHeading && b.headingLevel == level);
    _mapSelectedTextBlocks(
      (b) => isAll ? b.asParagraph() : b.asHeading(level),
    );
  });

  // 仅记住刚手打的标记。链接标签的 [] 与 [ ] 需要逐字恢复，不能从勾选状态反推。
  ({int revision, EditorPosition after, String label})? _typedChecklist;

  /// 输入右括号后补一个分隔空格，已有空格时直接将光标移到其后。
  void applyChecklistInputRule(
    String blockId, {
    required int start,
    required int end,
    required bool checked,
    required bool permanent,
  }) => runAtomicEdit(() {
    _flushIrActiveBlockInternal(deactivate: true, notify: false);
    final i = indexOfBlock(blockId);
    if (i < 0) return;
    final block = _blocks[i];
    if (block is! TextBlock || end > block.content.length) return;
    final task = ChecklistRun(checked: checked, permanent: permanent);
    final hasSpace = block.content.text.startsWith(' ', end);
    var content = block.content.delete(start, end).insertAtom(start, task);
    if (!hasSpace) content = content.insert(start + 1, ' ');
    final next = [..._blocks];
    next[i] = block.copyWith(content: content);
    _commit(
      next,
      EditorSelection.collapsed(
        EditorPosition(blockId: blockId, offset: start + 2),
      ),
      intent: const EditorStructureIntent('insertAtom'),
      sealBeforeCommit: true,
      groupWithPrevious: false,
    );
    if (_mode == EditorMode.ir) {
      _activateIrBufferForCurrentCollapsedSelection(notify: false);
    }
    _typedChecklist = hasSpace ? null : (
      revision: _docRevision,
      after: _selection!.extent,
      label: block.content.text.substring(start, end),
    );
    sealHistory();
  });

  /// 紧接着输入链接目标或引用时，恢复刚刚转换的标签，交给已有链接规则。
  bool restoreChecklistLinkLabel() {
    final typed = _typedChecklist;
    if (typed == null || _docRevision != typed.revision + 1) return false;
    final after = typed.after;
    if (_selection?.extent != after.copyWith(offset: after.offset + 1)) {
      return false;
    }
    final block = textBlockById(after.blockId);
    final start = after.offset - 2;
    if (block == null ||
        displayBlockFor(block).content.atoms[start] is! ChecklistRun) {
      return false;
    }
    _typedChecklist = null;
    imeReplace(
      after.blockId,
      start,
      after.offset,
      typed.label,
      caretOffset: start + typed.label.length + 1,
    );
    return true;
  }

  static EditableTextContent _prependTask(EditableTextContent content) =>
      content.insert(0, ' ').insertAtom(0, const ChecklistRun(checked: false));

  /// 只切换可编辑的任务，保留永久标记及标题、正文样式。
  void toggleTaskCompletion() => runAtomicEdit(() {
    final range = _selectedTextBlockRange();
    if (range == null) return;
    final tasks = <String, ChecklistRun>{};
    for (final block in _blocks.sublist(range.$1, range.$2 + 1)) {
      if (block is! TextBlock || !block.isListItem) continue;
      final task = block.content.atoms[0];
      if (task is ChecklistRun && !task.permanent) tasks[block.id] = task;
    }
    if (tasks.isEmpty) return;
    final check = tasks.values.any((task) => !task.checked);
    _mapSelectedTextBlocks((b) {
      final task = tasks[b.id];
      if (task == null || task.checked == check) return b;
      return b.copyWith(
        content: b.content.replaceAtom(0, ChecklistRun(checked: check)),
      );
    });
  });

  /// 切换选中行的任务标记。已完成项在混合选区内保留完成状态。
  void toggleChecklist() => runAtomicEdit(() {
    _isolateSelectedSoftLines();
    final range = _selectedTextBlockRange();
    final sel = _selection;
    if (range == null || sel == null) return;
    final items = _blocks
        .sublist(range.$1, range.$2 + 1)
        .whereType<TextBlock>();
    final remove = items.every(
      (b) => b.isListItem && b.content.atoms[0] is ChecklistRun,
    );
    final changes = <String, int>{};
    final updated = [..._blocks];
    for (var i = range.$1; i <= range.$2; i++) {
      final item = updated[i];
      if (item is! TextBlock) continue;
      final content = item.content;
      final next = remove
          ? content.delete(0, item.taskPrefixLength)
          : content.atoms[0] is ChecklistRun
          ? content
          : _prependTask(content);
      changes[item.id] = next.length - content.length;
      updated[i] = (item.isListItem ? item : item.asListItem(ordered: false))
          .copyWith(content: next);
    }
    EditorPosition shift(EditorPosition pos) {
      final offset = pos.offset + (changes[pos.blockId] ?? 0);
      return pos.copyWith(offset: offset < 0 ? 0 : offset);
    }

    _commit(
      updated,
      EditorSelection(base: shift(sel.base), extent: shift(sel.extent)),
      intent: const EditorStructureIntent('toggleChecklist'),
      sealBeforeCommit: true,
      groupWithPrevious: false,
    );
    sealHistory();
  });

  /// toggle 列表:选区全为同类列表 → 还原段落（并提升紧随子项防悬空）;
  /// 否则统一转为该类列表（保留已有列表项嵌套深度 depth）。
  void toggleList({required bool ordered}) => runAtomicEdit(() {
    _isolateSelectedSoftLines();
    final range = _selectedTextBlockRange();
    if (range == null) return;
    final all = _blocks
        .sublist(range.$1, range.$2 + 1)
        .whereType<TextBlock>()
        .toList();
    if (all.isEmpty) return;
    final isAll = all.every((b) => b.isListItem && b.ordered == ordered);
    if (!isAll) {
      _mapSelectedTextBlocks(
        (b) => b.isListItem
            ? b.asListItem(
                ordered: ordered,
                depth: b.depth,
                listStart: b.ordered == ordered ? b.listStart : 1,
              )
            : b.asListItem(ordered: ordered),
      );
      return;
    }
    if (documentBinding == null) sealHistory();
    final newBlocks = [..._blocks];
    List<ContainerFrame>? lastExitedContainers;
    var changed = false;
    for (var i = range.$1; i <= range.$2; i++) {
      final b = newBlocks[i];
      if (b is TextBlock) {
        final nb = b.asParagraph();
        if (nb != b) {
          newBlocks[i] = nb;
          changed = true;
        }
        lastExitedContainers = b.containers;
      }
    }
    if (lastExitedContainers != null) {
      _normalizeAfterListExit(newBlocks, range.$2, lastExitedContainers);
    }
    if (!changed) return;
    _commit(
      newBlocks,
      _selection,
      sealBeforeCommit: true,
      intent: const EditorStructureIntent('_mapSelectedTextBlocks'),
      groupWithPrevious: false,
    );
    if (_mode == EditorMode.ir) {
      _activateIrBufferForCurrentCollapsedSelection(notify: false);
    }
    sealHistory();
  });

  /// 退出列表后，后续同容器子项从第零层重新排列，避免缩进悬空。
  static void _normalizeAfterListExit(
    List<EditorBlock> blocks,
    int last,
    List<ContainerFrame> containers,
  ) {
    if (last + 1 >= blocks.length) return;
    final first = blocks[last + 1];
    if (first is! TextBlock || !first.isListItem || first.depth == 0) return;
    var prevDepth = -1;
    for (var i = last + 1; i < blocks.length; i++) {
      final block = blocks[i];
      if (block is! TextBlock ||
          !block.isListItem ||
          !listEquals(block.containers, containers) ||
          block.depth == 0) {
        break;
      }
      final depth = (block.depth - first.depth).clamp(0, prevDepth + 1);
      if (depth != block.depth) blocks[i] = block.copyWith(depth: depth);
      prevDepth = depth;
    }
  }

  /// 列表项缩进(Tab)。上限 = 前一同容器相邻 listItem.depth + 1（禁止跨容器挂接）。
  void indentListItem() {
    final sel = _selection;
    if (sel == null || !sel.isCollapsed) return;
    final i = indexOfBlock(sel.extent.blockId);
    if (i < 0) return;
    final block = _blocks[i];
    if (block is! TextBlock || !block.isListItem) return;
    final prev = i > 0 ? _blocks[i - 1] : null;
    final maxDepth =
        prev is TextBlock &&
            prev.isListItem &&
            listEquals(prev.containers, block.containers)
        ? prev.depth + 1
        : 0;
    if (block.depth >= maxDepth) return;
    _updateBlockAttrs(i, block.copyWith(depth: block.depth + 1));
  }

  /// 列表项反缩进(Shift+Tab):depth>0 减层;0 → 退出列表，并同步提升紧随子项。
  void outdentListItem() {
    final sel = _selection;
    if (sel == null || !sel.isCollapsed) return;
    final i = indexOfBlock(sel.extent.blockId);
    if (i < 0) return;
    final block = _blocks[i];
    if (block is! TextBlock || !block.isListItem) return;
    _demoteListItemWithSubtree(i);
  }

  /// toggle 引用:选区覆盖块全在引用内 → 弹出最内层 Quote;否则外层包一层。
  void toggleQuote() => runAtomicEdit(() {
    _isolateSelectedSoftLines();
    final range = _selectedTextBlockRange();
    if (range == null) return;
    final all = _blocks
        .sublist(range.$1, range.$2 + 1)
        .whereType<TextBlock>()
        .toList();
    if (all.isEmpty) return;
    final isAll = all.every((b) => b.containers.any((f) => f is QuoteFrame));
    // 包层:选区覆盖块共享同一个新帧(一个引用包全部)
    final newFrame = QuoteFrame(groupId: nextFrameGroupId());
    _mapSelectedTextBlocks((b) {
      if (isAll) {
        final idx = b.containers.lastIndexWhere((f) => f is QuoteFrame);
        if (idx < 0) return b;
        final next = [...b.containers]..removeAt(idx);
        return b.copyWith(containers: next);
      }
      return b.copyWith(containers: [newFrame, ...b.containers]);
    });
  });

  /// 对选区覆盖块统一在最外层包一层容器(spoiler/details/callout 等)。
  void wrapInContainer(ContainerFrame frame) => runAtomicEdit(() {
    _isolateSelectedSoftLines();
    _mapSelectedTextBlocks(
      (b) => b.copyWith(containers: [frame, ...b.containers]),
    );
  });

  /// 替换 [groupId] 容器帧为 [newFrame](改 details summary / callout title)。
  /// 同时更新 [TextBlock] 与 [IslandBlock]；传入 [anchorBlockId] 时仅更新包含该块的连续容器 run。
  void updateContainerFrame(
    String groupId,
    ContainerFrame newFrame, {
    String? anchorBlockId,
  }) {
    assert(newFrame.groupId == groupId, '保持 groupId 才能不破坏分组');
    if (_irBuffer != null && _irBuffer!.dirty) {
      _flushIrActiveBlockInternal(deactivate: false, notify: false);
    }
    if (documentBinding == null) sealHistory();
    final newBlocks = <EditorBlock>[..._blocks];
    var start = 0;
    var end = newBlocks.length - 1;
    if (anchorBlockId != null) {
      final anchorIdx = indexOfBlock(anchorBlockId);
      if (anchorIdx < 0) return;
      if (!newBlocks[anchorIdx].containers.any((f) => f.groupId == groupId)) {
        return;
      }
      start = anchorIdx;
      while (start > 0 &&
          newBlocks[start - 1].containers.any((f) => f.groupId == groupId)) {
        start--;
      }
      end = anchorIdx;
      while (end + 1 < newBlocks.length &&
          newBlocks[end + 1].containers.any((f) => f.groupId == groupId)) {
        end++;
      }
    }
    var changed = false;
    for (var i = start; i <= end; i++) {
      final b = newBlocks[i];
      final idx = b.containers.indexWhere((f) => f.groupId == groupId);
      if (idx < 0) continue;
      final next = [...b.containers];
      next[idx] = newFrame;
      newBlocks[i] = switch (b) {
        final TextBlock tb => tb.copyWith(containers: next),
        final IslandBlock ib => ib.copyWith(containers: next),
      };
      changed = true;
    }
    if (!changed) return;
    _commit(
      newBlocks,
      _selection,
      sealBeforeCommit: true,
      intent: const EditorStructureIntent('updateContainerFrame'),
      groupWithPrevious: false,
    );
    sealHistory();
  }

  /// 块级规则应用:删标记字符 + [transform] 换块属性,光标落到内容起点。
  /// 当所在块含多个软行时，同时隔离当前软行之前与之后的软行（三段隔离）。
  void applyBlockInputRule(
    String blockId, {
    required int markerLength,
    int lineStart = 0,
    required TextBlock Function(TextBlock) transform,
    bool recordInputRuleUndo = true,
  }) {
    if (!_atomicEditActive) {
      return runAtomicEdit(
        () => applyBlockInputRule(
          blockId,
          markerLength: markerLength,
          lineStart: lineStart,
          transform: transform,
          recordInputRuleUndo: recordInputRuleUndo,
        ),
      );
    }
    if (_irBuffer != null) {
      _flushIrActiveBlockInternal(deactivate: true, notify: false);
    }
    final i = indexOfBlock(blockId);
    if (i < 0) return;
    final block = _blocks[i];
    if (block is! TextBlock) return;
    final beforeEntry = _currentHistoryEntry;
    final revBefore = _docRevision;
    final text = block.content.text;
    final safeLineStart = lineStart.clamp(0, text.length);
    final nlAfter = text.indexOf('\n', safeLineStart);
    final lineEnd = nlAfter < 0 ? text.length : nlAfter;

    // 1. 先切开当前软行之后的软行（避免后续软行被块级转换连带修改）
    if (lineEnd < text.length) {
      final idx = indexOfBlock(blockId);
      final cur = _blocks[idx] as TextBlock;
      final nextBlocks = [..._blocks];
      nextBlocks[idx] = cur.copyWith(
        content: cur.content.delete(lineEnd, lineEnd + 1),
      );
      _commit(
        nextBlocks,
        EditorSelection.collapsed(
          EditorPosition(blockId: blockId, offset: lineEnd),
        ),
        sealBeforeCommit: true,
        intent: const EditorStructureIntent('deleteForward'),
        groupWithPrevious: false,
      );
      _splitTextBlockRaw(blockId, lineEnd);
    }

    // 2. 再切开当前软行之前的软行
    var targetId = blockId;
    if (safeLineStart > 0) {
      final idx = indexOfBlock(blockId);
      final cur = _blocks[idx] as TextBlock;
      final nextBlocks = [..._blocks];
      nextBlocks[idx] = cur.copyWith(
        content: cur.content.delete(safeLineStart - 1, safeLineStart),
      );
      _commit(
        nextBlocks,
        EditorSelection.collapsed(
          EditorPosition(blockId: blockId, offset: safeLineStart - 1),
        ),
        sealBeforeCommit: true,
        intent: const EditorStructureIntent('backspace'),
        groupWithPrevious: false,
      );
      targetId = _splitTextBlockRaw(blockId, safeLineStart - 1) ?? blockId;
    }

    // 3. 在隔离后的目标块中删除行首标记并应用块级转换
    final targetIdx = indexOfBlock(targetId);
    if (targetIdx < 0) return;
    final target = _blocks[targetIdx] as TextBlock;
    final len = markerLength.clamp(0, target.content.length);
    final newBlocks = [..._blocks];
    newBlocks[targetIdx] = transform(
      target.copyWith(content: target.content.delete(0, len)),
    );
    _commit(
      newBlocks,
      EditorSelection.collapsed(EditorPosition(blockId: targetId, offset: 0)),
      sealBeforeCommit: true,
      intent: const EditorStructureIntent('applyBlockInputRule'),
      groupWithPrevious: false,
    );
    if (_mode == EditorMode.ir) {
      _activateIrBufferForCurrentCollapsedSelection(notify: false);
    }
    sealHistory();
    if (recordInputRuleUndo) {
      _recordInputRuleUndo(before: beforeEntry, revisionBefore: revBefore);
    }
  }

  // -----------------------------------------------------------------
  // 块级上下重排（Alt+↑/↓ 与块操作菜单共用）
  // -----------------------------------------------------------------

  /// 判断 [blockId] 对应块是否允许沿 [delta] 方向（`< 0` 上移、`> 0` 下移）重排。
  ///
  /// 传入 [containerGroupId] 时，按该容器整组在直接父作用域内判断是否可移动
  /// （供容器外框菜单使用，避免误判为移动容器内部子块）。
  /// 纯只读查询、零副作用，供块操作菜单动态决定「上移/下移」是否可用。
  bool canMoveBlockById(
    String blockId, {
    required int delta,
    String? containerGroupId,
  }) {
    if (delta == 0 || _blocks.length < 2) return false;
    final idx = indexOfBlock(blockId);
    if (idx < 0) return false;
    return _computeBlockMovePlan(
          _blocks,
          idx,
          delta < 0 ? -1 : 1,
          containerGroupId: containerGroupId,
        ) !=
        null;
  }

  /// 上移（`delta < 0`）或下移（`delta > 0`）当前光标所在块或单选孤岛块。
  ///
  /// 跨多块选区、无选区、已在顶/底边界或受语义门禁不支持时返回 `false`；
  /// 成功重排后返回 `true` 并单步进入撤销栈。
  bool moveCurrentBlock({required int delta}) {
    if (delta == 0) return false;
    final sel = _selection;
    if (sel == null || !sel.isSingleBlock) return false;
    return moveBlockById(sel.extent.blockId, delta: delta);
  }

  /// 按块 ID 上移（`delta < 0`）或下移（`delta > 0`）对应块或容器单元。
  ///
  /// 移动规则：
  /// - 传入 [containerGroupId] 时，直接以该容器整组作为移动单元与其外层相邻单元互换，
  ///   不互换容器内部子块；未命中该容器帧时返回 `false`；
  /// - 未传 [containerGroupId] 时，同容器组内相邻子块优先在容器内互换，
  ///   到达容器顶/底边界时逐层向外冒泡按整组容器单元与外层相邻单元互换；
  /// - 顶层独立块、孤岛块、顶层列表项子树与顶层容器组按顶层单元互换，不劈裂容器；
  /// - 深层列表子项（`depth > 0`）未指定外层容器时仅在同一父项的同深度兄弟之间互换；
  /// - 若存在 IR 活跃缓冲则先无损落盘；单步进入撤销栈并同步刷新文档绑定；
  /// - 若目标结构被文档绑定门禁拒绝，自动完整回滚所有状态并返回 `false`。
  bool moveBlockById(
    String blockId, {
    required int delta,
    String? containerGroupId,
  }) {
    if (delta == 0 || _blocks.length < 2) return false;
    final idx = indexOfBlock(blockId);
    if (idx < 0) return false;
    final step = delta < 0 ? -1 : 1;
    if (_computeBlockMovePlan(
          _blocks,
          idx,
          step,
          containerGroupId: containerGroupId,
        ) ==
        null) {
      return false;
    }

    try {
      return runAtomicEdit(() {
        if (_irBuffer != null) {
          if (_irBuffer!.dirty) {
            // 先封口前序输入历史组，确保脏缓冲落盘与块重排合为本次独立撤销步。
            sealHistory();
          }
          _flushIrActiveBlockInternal(deactivate: true, notify: false);
        }
        final refreshedIdx = indexOfBlock(blockId);
        if (refreshedIdx < 0) return false;
        final plan = _computeBlockMovePlan(
          _blocks,
          refreshedIdx,
          step,
          containerGroupId: containerGroupId,
        );
        if (plan == null) return false;

        final firstStart =
            plan.srcStart < plan.adjStart ? plan.srcStart : plan.adjStart;
        final firstEnd =
            plan.srcStart < plan.adjStart ? plan.srcEnd : plan.adjEnd;
        final secondStart =
            plan.srcStart < plan.adjStart ? plan.adjStart : plan.srcStart;
        final secondEnd =
            plan.srcStart < plan.adjStart ? plan.adjEnd : plan.srcEnd;
        if (firstEnd + 1 != secondStart) return false;

        if (documentBinding == null) {
          sealHistory();
        }
        final nextBlocks = <EditorBlock>[
          ..._blocks.sublist(0, firstStart),
          ..._blocks.sublist(secondStart, secondEnd + 1),
          ..._blocks.sublist(firstStart, firstEnd + 1),
          ..._blocks.sublist(secondEnd + 1),
        ];
        _commit(
          nextBlocks,
          _selection,
          sealBeforeCommit: true,
          intent: const EditorStructureIntent('moveBlock'),
          groupWithPrevious: false,
        );
        if (_mode == EditorMode.ir) {
          _activateIrBufferForCurrentCollapsedSelection(notify: false);
        }
        sealHistory();
        return true;
      });
    } on EditorDocumentRejection {
      return false;
    }
  }

  static bool _hasContainerPrefix(
    List<ContainerFrame> containers,
    List<ContainerFrame> prefix,
  ) {
    if (containers.length < prefix.length) return false;
    for (var i = 0; i < prefix.length; i++) {
      if (containers[i] != prefix[i]) return false;
    }
    return true;
  }

  /// 求包含 [idx] 且满足 [prefix] 容器栈前缀的最大连续区间 `[start, end]`（含端点）。
  static (int, int) _containerRunBounds(
    List<EditorBlock> blocks,
    int idx,
    List<ContainerFrame> prefix, {
    int minIndex = 0,
    int? maxIndex,
  }) {
    final upper = maxIndex ?? (blocks.length - 1);
    var start = idx;
    while (start > minIndex &&
        _hasContainerPrefix(blocks[start - 1].containers, prefix)) {
      start--;
    }
    var end = idx;
    while (end < upper &&
        _hasContainerPrefix(blocks[end + 1].containers, prefix)) {
      end++;
    }
    return (start, end);
  }

  /// 求列表项 [idx] 及其紧随同容器深层子项的连续子树末下标（含端点）。
  static int _listSubtreeEnd(List<EditorBlock> blocks, int idx, int maxIndex) {
    final head = blocks[idx];
    if (head is! TextBlock || !head.isListItem) return idx;
    var end = idx;
    while (end < maxIndex) {
      final next = blocks[end + 1];
      if (next is! TextBlock ||
          !next.isListItem ||
          !listEquals(next.containers, head.containers) ||
          next.depth <= head.depth) {
        break;
      }
      end++;
    }
    return end;
  }

  /// 计算 [blocks] 中索引 [idx] 沿 [step]（`-1` 上移、`+1` 下移）重排的相邻区间对。
  ///
  /// 指定 [containerGroupId] 时，直接定位该容器在 `blocks[idx].containers` 中的层级
  /// 并仅按该整组容器在其直接父作用域内与相邻单元互换，不交换容器内部子块。
  static ({int srcStart, int srcEnd, int adjStart, int adjEnd})?
  _computeBlockMovePlan(
    List<EditorBlock> blocks,
    int idx,
    int step, {
    String? containerGroupId,
  }) {
    if (idx < 0 || idx >= blocks.length || blocks.length < 2) return null;
    final target = blocks[idx];

    int? fixedParentDepth;
    if (containerGroupId != null) {
      final frameIdx = target.containers.indexWhere(
        (f) => f.groupId == containerGroupId,
      );
      if (frameIdx < 0) return null;
      fixedParentDepth = frameIdx;
    }

    // 深层列表子项（depth > 0）未指定外层容器时仅在当前父列表项内的同深度兄弟间互换。
    if (fixedParentDepth == null &&
        target is TextBlock &&
        target.isListItem &&
        target.depth > 0) {
      final scopeEnd = blocks.length - 1;
      final srcStart = idx;
      final srcEnd = _listSubtreeEnd(blocks, idx, scopeEnd);
      if (step < 0) {
        if (srcStart == 0) return null;
        var p = srcStart - 1;
        while (p >= 0) {
          final cand = blocks[p];
          if (cand is! TextBlock ||
              !cand.isListItem ||
              !listEquals(cand.containers, target.containers)) {
            return null;
          }
          if (cand.depth < target.depth) return null;
          if (cand.depth == target.depth) {
            return (
              srcStart: srcStart,
              srcEnd: srcEnd,
              adjStart: p,
              adjEnd: srcStart - 1,
            );
          }
          p--;
        }
        return null;
      } else {
        final nextIdx = srcEnd + 1;
        if (nextIdx >= blocks.length) return null;
        final next = blocks[nextIdx];
        if (next is! TextBlock ||
            !next.isListItem ||
            !listEquals(next.containers, target.containers) ||
            next.depth != target.depth) {
          return null;
        }
        final adjEnd = _listSubtreeEnd(blocks, nextIdx, scopeEnd);
        return (
          srcStart: srcStart,
          srcEnd: srcEnd,
          adjStart: nextIdx,
          adjEnd: adjEnd,
        );
      }
    }

    // 未指定 containerGroupId 时自最内层容器逐层向外查找并触边冒泡；
    // 指定 containerGroupId 时仅以该容器整组在直接父作用域内与相邻单元互换。
    final startParentDepth = fixedParentDepth ?? target.containers.length;
    final minParentDepth = fixedParentDepth ?? 0;
    for (
      var parentDepth = startParentDepth;
      parentDepth >= minParentDepth;
      parentDepth--
    ) {
      final scope = parentDepth == 0
          ? const <ContainerFrame>[]
          : target.containers.sublist(0, parentDepth);
      final (scopeStart, scopeEnd) = parentDepth == 0
          ? (0, blocks.length - 1)
          : _containerRunBounds(blocks, idx, scope);

      final int srcStart;
      final int srcEnd;
      if (parentDepth == target.containers.length) {
        srcStart = idx;
        srcEnd = target is TextBlock && target.isListItem
            ? _listSubtreeEnd(blocks, idx, scopeEnd)
            : idx;
      } else {
        final childPrefix = target.containers.sublist(0, parentDepth + 1);
        final bounds = _containerRunBounds(
          blocks,
          idx,
          childPrefix,
          minIndex: scopeStart,
          maxIndex: scopeEnd,
        );
        srcStart = bounds.$1;
        srcEnd = bounds.$2;
      }

      if (step < 0) {
        if (srcStart <= scopeStart) continue;
        final adjEnd = srcStart - 1;
        final adjBlock = blocks[adjEnd];
        final int adjStart;
        if (adjBlock.containers.length > parentDepth) {
          final adjPrefix = adjBlock.containers.sublist(0, parentDepth + 1);
          adjStart = _containerRunBounds(
            blocks,
            adjEnd,
            adjPrefix,
            minIndex: scopeStart,
            maxIndex: adjEnd,
          ).$1;
        } else if (adjBlock is TextBlock && adjBlock.isListItem) {
          var p = adjEnd;
          while (p > scopeStart) {
            final cur = blocks[p] as TextBlock;
            if (cur.depth == 0) break;
            final prev = blocks[p - 1];
            if (prev is! TextBlock ||
                !prev.isListItem ||
                !listEquals(prev.containers, scope)) {
              break;
            }
            p--;
          }
          adjStart = p;
        } else {
          adjStart = adjEnd;
        }
        return (
          srcStart: srcStart,
          srcEnd: srcEnd,
          adjStart: adjStart,
          adjEnd: adjEnd,
        );
      } else {
        if (srcEnd >= scopeEnd) continue;
        final adjStart = srcEnd + 1;
        final adjBlock = blocks[adjStart];
        final int adjEnd;
        if (adjBlock.containers.length > parentDepth) {
          final adjPrefix = adjBlock.containers.sublist(0, parentDepth + 1);
          adjEnd = _containerRunBounds(
            blocks,
            adjStart,
            adjPrefix,
            minIndex: adjStart,
            maxIndex: scopeEnd,
          ).$2;
        } else if (adjBlock is TextBlock && adjBlock.isListItem) {
          adjEnd = _listSubtreeEnd(blocks, adjStart, scopeEnd);
        } else {
          adjEnd = adjStart;
        }
        return (
          srcStart: srcStart,
          srcEnd: srcEnd,
          adjStart: adjStart,
          adjEnd: adjEnd,
        );
      }
    }

    return null;
  }
}
