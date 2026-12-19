part of 'editor_state.dart';

/// 编辑器历史栈、事务提交与文档绑定同步职责域。
mixin _EditorStateHistoryMixin on _EditorStateBase {
  /// 空闲自动封口:连续打字每次续期,停顿 [_sealIdleDelay] 后当前组
  /// 自动 seal —— undo 粒度 = 一阵输入。
  static const Duration _sealIdleDelay = Duration(milliseconds: 800);
  static const int _maxHistory = 200;

  @override
  _HistoryEntry get _currentHistoryEntry => _HistoryEntry(
    blocks: _blocks,
    selection: _selection == null ? null : _toL1Selection(_selection!),
    documentBindingState: _documentBindingState,
  );

  /// 原子重写当前及全部历史；不增加 undo 步，也不清空 redo。
  /// 绑定必须同时给出正文与语义快照，禁止只映射一侧。
  void remapDocumentHistory(Object operation) {
    final binding = documentBinding;
    if (binding is! EditorDocumentHistoryBinding) {
      throw StateError('当前绑定未实现历史重映射协议');
    }
    runAtomicEdit(() {
      _flushIrActiveBlockInternal(deactivate: true, notify: false);
      _HistoryEntry map(_HistoryEntry entry) {
        // IR 模式下先将快照与选区同步折算到折叠态坐标系，避免物化态坐标与
        // 语义重映射后的折叠块错位。
        final baseEntry =
            _mode == EditorMode.ir ? _foldHistoryEntry(entry) : entry;
        final mapped = (binding as EditorDocumentHistoryBinding).remapHistory(
          EditorDocumentHistorySnapshot(
            baseEntry.blocks,
            baseEntry.documentBindingState,
          ),
          operation,
        );
        final blocks = mapped.blocks;
        if (!blocks.any((b) => b is TextBlock) ||
            blocks.map((b) => b.id).toSet().length != blocks.length) {
          throw StateError('历史映射必须保留文本落点和唯一块 id');
        }
        EditorPosition position(EditorPosition old) {
          final surviving =
              blocks.where((b) => b.id == old.blockId).firstOrNull;
          if (surviving != null) {
            final offset = surviving is TextBlock
                ? snapToValidUtf16Offset(surviving.content.text, old.offset)
                : old.offset.clamp(0, surviving.selectionLength);
            return EditorPosition(blockId: surviving.id, offset: offset);
          }
          final index = baseEntry.blocks.indexWhere((b) => b.id == old.blockId);
          final anchor = index < 0 ? 0 : index.clamp(0, blocks.length - 1);
          // 原块被删或替换时优先向后找最近 TextBlock（落段首 0），
          // 无则向前找最近 TextBlock（落段尾），绝不将光标落到 IslandBlock。
          for (var i = anchor; i < blocks.length; i++) {
            final candidate = blocks[i];
            if (candidate is TextBlock) {
              return EditorPosition(blockId: candidate.id, offset: 0);
            }
          }
          for (var i = anchor - 1; i >= 0; i--) {
            final candidate = blocks[i];
            if (candidate is TextBlock) {
              return EditorPosition(
                blockId: candidate.id,
                offset: candidate.content.length,
              );
            }
          }
          final fallback = blocks.firstWhere((b) => b is TextBlock);
          return EditorPosition(blockId: fallback.id, offset: 0);
        }

        final selection = baseEntry.selection;
        return _HistoryEntry(
          blocks: blocks,
          documentBindingState: mapped.documentState,
          selection: selection == null
              ? null
              : EditorSelection(
                  base: position(selection.base),
                  extent: position(selection.extent),
                ),
        );
      }

      final current = map(_currentHistoryEntry);
      final undo = _undoStack.map(map).toList();
      final redo = _redoStack.map(map).toList();
      sealHistory();
      _undoStack
        ..clear()
        ..addAll(undo);
      _redoStack
        ..clear()
        ..addAll(redo);
      _blocks = current.blocks;
      _selection = current.selection;
      _documentBindingState = current.documentBindingState;
      _advanceIdCounter(current.blocks);
      for (final e in undo) {
        _advanceIdCounter(e.blocks);
      }
      for (final e in redo) {
        _advanceIdCounter(e.blocks);
      }
      _composing = TextRange.empty;
      _lastEditPos = null;
      _clearPending();
      _clearInputRuleUndo();
      _irReconcilePending = false;
      _pendingIrReconcileFrom = null;
      _docRevision++;
      if (_mode == EditorMode.ir) {
        _activateIrBufferForCurrentCollapsedSelection(notify: false);
      }
      _irVisualRevision++;
      notifyListeners();
    });
  }

  /// 同步复合编辑：失败恢复全部编辑状态并原样抛出，成功最多通知一次。
  /// 嵌套调用加入外层事务，不创建保存点；不要在回调内吞掉编辑异常。
  /// 每次提交仍调用 binding.prepare，因此不支持的中间态仍可能被拒绝，
  /// 即使最终状态合法；最终态批量校验留待后续协议扩展。
  /// 首次历史记录保留既有合组规则，后续提交并入同一步；需要独立 undo
  /// 时调用方先 sealHistory。无历史提交不会凭空生成历史。不可执行异步
  /// 编辑、dispose 或依赖可回滚的外部副作用；binding 快照必须不可变。
  @override
  T runAtomicEdit<T>(T Function() edit) {
    if (_atomicEditActive) return edit();
    final blocks = _blocks;
    final selection = _selection;
    final composing = _composing;
    final revision = _docRevision;
    final bindingState = _documentBindingState;
    final undo = List<_HistoryEntry>.of(_undoStack);
    final redo = List<_HistoryEntry>.of(_redoStack);
    final openGroup = _openGroup;
    final pendingMarks = _pendingMarks;
    final pendingAnchor = _pendingAnchor;
    final pendingConsumedInComposing = _pendingConsumedInComposing;
    final pendingClearAttrMarks = _pendingClearAttrMarks;
    final lastEditPos = _lastEditPos;
    final lastInputRuleUndo = _lastInputRuleUndo;
    final idCounter = _idCounter;
    final mode = _mode;
    final softBreak = enterInsertsSoftBreak;
    final callout = pendingCalloutType;
    final island = _pendingIslandEdit;
    final reconcile = _irReconcilePending;
    final reconcileFrom = _pendingIrReconcileFrom;
    final irBuffer = _irBuffer?.clone();
    final irVisualRevision = _irVisualRevision;
    _atomicEditActive = true;
    _atomicEditNotified = false;
    _atomicHistoryRecorded = false;
    _atomicTimerAction = null;
    late T result;
    try {
      result = edit();
      if (result is Future) {
        throw StateError('runAtomicEdit 仅接受同步回调');
      }
    } catch (_) {
      _blocks = blocks;
      _selection = selection;
      _composing = composing;
      _docRevision = revision;
      _documentBindingState = bindingState;
      _undoStack
        ..clear()
        ..addAll(undo);
      _redoStack
        ..clear()
        ..addAll(redo);
      _openGroup = openGroup;
      _pendingMarks = pendingMarks;
      _pendingAnchor = pendingAnchor;
      _pendingConsumedInComposing = pendingConsumedInComposing;
      _pendingClearAttrMarks = pendingClearAttrMarks;
      _lastEditPos = lastEditPos;
      _lastInputRuleUndo = lastInputRuleUndo;
      _idCounter = idCounter;
      _mode = mode;
      enterInsertsSoftBreak = softBreak;
      pendingCalloutType = callout;
      _pendingIslandEdit = island;
      _irReconcilePending = reconcile;
      _pendingIrReconcileFrom = reconcileFrom;
      _irBuffer = irBuffer;
      _irVisualRevision = irVisualRevision;
      _atomicEditActive = false;
      _atomicEditNotified = false;
      _atomicHistoryRecorded = false;
      _atomicTimerAction = null;
      rethrow;
    }
    final notify = _atomicEditNotified;
    final timerAction = _atomicTimerAction;
    _atomicEditActive = false;
    _atomicEditNotified = false;
    _atomicHistoryRecorded = false;
    _atomicTimerAction = null;
    if (timerAction != null) _updateSealTimer(timerAction);
    if (notify) notifyListeners();
    return result;
  }

  @override
  void notifyListeners() {
    if (_atomicEditActive) {
      _atomicEditNotified = true;
      return;
    }
    super.notifyListeners();
  }

  // 同步回调期间保留原计时器，不取消也不续期。失败因此保留精确的
  // 原截止时间（含 fake_async）；成功才应用最后一次计时意图。
  void _updateSealTimer(bool schedule) {
    if (_atomicEditActive) {
      _atomicTimerAction = schedule;
      return;
    }
    _sealIdleTimer?.cancel();
    _sealIdleTimer = schedule ? Timer(_sealIdleDelay, sealHistory) : null;
  }

  @override
  void _recordInputRuleUndo({
    required _HistoryEntry before,
    required int revisionBefore,
  }) {
    final sel = _selection;
    if (_docRevision == revisionBefore || sel == null || !sel.isCollapsed) {
      _lastInputRuleUndo = null;
      return;
    }
    _lastInputRuleUndo = _InputRuleUndoEntry(
      before: before,
      appliedSelection: sel.extent,
      appliedRevision: _docRevision,
    );
  }

  /// 命中输入规则瞬态回滚槽时，单步还原为规则触发前的字面文本、选区与绑定快照。
  @override
  bool _tryUndoInputRule() {
    final entry = _lastInputRuleUndo;
    if (entry == null) return false;
    final sel = _selection;
    if (sel == null ||
        !sel.isCollapsed ||
        sel.extent != entry.appliedSelection ||
        _docRevision != entry.appliedRevision) {
      _lastInputRuleUndo = null;
      return false;
    }
    _lastInputRuleUndo = null;
    sealHistory();
    _clearPending();
    // 将规则应用后的状态压入撤销栈，使本次退格还原本身也可被 undo 撤销。
    _recordHistory(groupWithPrevious: false);
    final before = entry.before;
    _blocks = before.blocks;
    _documentBindingState = before.documentBindingState;
    _docRevision++;
    _irBuffer = null;
    _selection =
        before.selection == null ? null : _clampSelection(before.selection!);
    _composing = TextRange.empty;
    _lastEditPos = null;
    _irReconcilePending = false;
    _pendingIrReconcileFrom = null;
    if (_mode == EditorMode.ir) {
      _activateIrBufferForCurrentCollapsedSelection(notify: false);
    }
    _irVisualRevision++;
    sealHistory();
    notifyListeners();
    return true;
  }

  void _recordHistory({required bool groupWithPrevious}) {
    if (groupWithPrevious) {
      _updateSealTimer(true);
    }
    if (_atomicEditActive) {
      if (_atomicHistoryRecorded) return;
      _atomicHistoryRecorded = true;
    }
    if (groupWithPrevious && _openGroup && _undoStack.isNotEmpty) {
      return;
    }
    _undoStack.add(_currentHistoryEntry);
    if (_undoStack.length > _maxHistory) _undoStack.removeAt(0);
    _redoStack.clear();
    _openGroup = groupWithPrevious;
  }

  /// 封口当前历史组(composition 结束/结构操作/空闲/点击时调用)。
  @override
  void sealHistory() {
    _updateSealTimer(false);
    _openGroup = false;
  }

  bool get canUndo => _undoStack.isNotEmpty;
  bool get canRedo => _redoStack.isNotEmpty;

  void undo() {
    if (_irBuffer != null && _irBuffer!.dirty) {
      _flushIrActiveBlockInternal(deactivate: true, notify: false);
    }
    if (_undoStack.isEmpty) return;
    sealHistory();
    _clearPending();
    _clearInputRuleUndo();
    _redoStack.add(_currentHistoryEntry);
    final entry = _undoStack.removeLast();
    _irBuffer = null;
    _blocks = entry.blocks;
    _documentBindingState = entry.documentBindingState;
    _docRevision++;
    // 历史里的选区可能指向已不存在的块/越界偏移,必须 clamp。
    _selection =
        entry.selection == null ? null : _clampSelection(entry.selection!);
    _composing = TextRange.empty;
    _lastEditPos = null;
    _irReconcilePending = false;
    _pendingIrReconcileFrom = null;
    if (_mode == EditorMode.ir) {
      _activateIrBufferForCurrentCollapsedSelection(notify: false);
    }
    _irVisualRevision++;
    notifyListeners();
  }

  void redo() {
    if (_irBuffer != null && _irBuffer!.dirty) {
      _flushIrActiveBlockInternal(deactivate: true, notify: false);
    }
    if (_redoStack.isEmpty) return;
    sealHistory();
    _clearPending();
    _clearInputRuleUndo();
    _undoStack.add(_currentHistoryEntry);
    final entry = _redoStack.removeLast();
    _irBuffer = null;
    _blocks = entry.blocks;
    _documentBindingState = entry.documentBindingState;
    _docRevision++;
    _selection =
        entry.selection == null ? null : _clampSelection(entry.selection!);
    _composing = TextRange.empty;
    _lastEditPos = null;
    _irReconcilePending = false;
    _pendingIrReconcileFrom = null;
    if (_mode == EditorMode.ir) {
      _activateIrBufferForCurrentCollapsedSelection(notify: false);
    }
    _irVisualRevision++;
    notifyListeners();
  }

  /// 清理临时任务占位的历史引用，不改变当前正文和用户其他撤销记录。
  /// 调用方应在正式内容替换临时块之后调用，防止 undo 恢复无主占位。
  void forgetTransientBlockInHistory(String blockId) {
    // 不能只改 blocks 留下过期语义历史；绑定未提供历史重映射协议。
    if (documentBinding != null) {
      throw const EditorDocumentRejection(
        '文档绑定尚不支持清理临时块历史',
        code: 'history_remap_unsupported',
      );
    }
    _HistoryEntry clean(_HistoryEntry entry) {
      final blocks = entry.blocks
          .where((block) => block.id != blockId)
          .toList();
      if (blocks.length == entry.blocks.length) return entry;
      final selection = entry.selection;
      return _HistoryEntry(
        blocks: List.unmodifiable(_ensureTextBlock(blocks)),
        selection:
            selection?.base.blockId == blockId ||
                selection?.extent.blockId == blockId
            ? null
            : selection,
      );
    }

    for (var i = 0; i < _undoStack.length; i++) {
      _undoStack[i] = clean(_undoStack[i]);
    }
    for (var i = 0; i < _redoStack.length; i++) {
      _redoStack[i] = clean(_redoStack[i]);
    }
  }

  /// 唯一的文档快照替换出口(imeReplace 也走这里,无旁路):
  /// [composing] 透传给状态(IME 预编辑标记;非 IME 事务默认清空)。
  ///
  /// 默认每次提交成功后统一清理 `_pendingMarks`（在 [documentBinding] 校验
  /// 通过之后执行，绑定拒绝时保留原 pending）；仅 IME composing 进行中传入
  /// `clearPendingOnCommit: false` 延续本次 pending 意图。
  ///
  /// 事务落盘后若已注册扩展 [FluxdoEditorExtension.transactionGuards]，按优先级
  /// 执行后置规范化守卫并在最大轮次内收敛；未注册守卫时零额外开销。
  @override
  void _commit(
    List<EditorBlock> newBlocks,
    EditorSelection? newSelection, {
    required bool groupWithPrevious,
    TextRange composing = TextRange.empty,
    bool recordHistory = true,
    bool sealBeforeCommit = false,
    bool clearPendingOnCommit = true,
    EditorStructureIntent? intent,
  }) {
    final previousBlocks = _blocks;
    final previousSelection = _selection;
    // 先在副本上准备语义快照，拒绝必须早于历史、正文和通知。
    final preparedBlocks = List<EditorBlock>.unmodifiable(
      _reIdDisjointContainerRuns(_ensureTextBlock(newBlocks)),
    );
    final binding = documentBinding;
    // 无绑定时跳过整篇 exportBlocks；但 intent.withRange 使用提交前归一化选区且会
    // 透传给无绑定 transactionGuards，仅当意图绑定与守卫均不存在时才可省略。
    if (intent != null &&
        (binding is EditorDocumentIntentBinding ||
            _extensions.hasTransactionGuards)) {
      final rawRange = normalizedSelection();
      final foldedRange = rawRange == null
          ? null
          : toFoldedSelection(
              EditorSelection(base: rawRange.$1, extent: rawRange.$2),
            );
      intent = intent.withRange(
        foldedRange?.base.blockId,
        foldedRange?.base.offset,
        foldedRange?.extent.blockId,
        foldedRange?.extent.offset,
      );
    }
    Object? preparedState;
    if (binding != null) {
      final normalized = exportBlocks(fragment: preparedBlocks);
      preparedState = binding is EditorDocumentIntentBinding && intent != null
          ? (binding as EditorDocumentIntentBinding).prepareWithIntent(
              _documentBindingState,
              normalized,
              intent,
            )
          : binding.prepare(_documentBindingState, normalized);
    }
    // 单次提交仍独立校验；复合命令由 runAtomicEdit 提供回滚边界。
    // 无绑定路径仍由调用方在原位置执行；绑定拒绝不能打断连续输入。
    if (binding != null && sealBeforeCommit && !_runningTransactionGuards) {
      sealHistory();
    }
    if (clearPendingOnCommit) _clearPending();
    _clearInputRuleUndo();
    // recordHistory=false:语义保持变换(光标进入/离开触发的物化/折叠,
    // 文档的含义没变只是表示形态变了)不进 undo；守卫阶段的后置规范化同样
    // 并入本次原始事务，避免额外污染撤销栈。
    final effectiveRecordHistory = recordHistory && !_runningTransactionGuards;
    if (effectiveRecordHistory) {
      _recordHistory(groupWithPrevious: groupWithPrevious);
    }
    _blocks = preparedBlocks;
    _documentBindingState = preparedState;
    _docRevision++;
    _selection = newSelection == null ? null : _clampSelection(newSelection);
    _composing = _clampComposing(composing, _selection);
    // 连续编辑追踪(ir 末端延伸豁免):编辑事务(recordHistory)后光标
    // 位 = 编辑流末端;语义保持变换(物化/折叠,false)坐标已平移,清。
    _lastEditPos = effectiveRecordHistory && (_selection?.isCollapsed ?? false)
        ? _selection!.extent
        : null;

    if (_runningTransactionGuards) {
      _guardMutatedInPass = true;
      return;
    }

    if (_extensions.hasTransactionGuards) {
      _runTransactionGuards(
        previousBlocks: previousBlocks,
        previousSelection: previousSelection,
        intent: intent,
        recordHistory: recordHistory,
      );
    }

    notifyListeners();
  }

  /// 在事务落盘后按扩展优先级运行后置规范化守卫，带最大轮次保护防止无限循环。
  void _runTransactionGuards({
    required List<EditorBlock> previousBlocks,
    required EditorSelection? previousSelection,
    required EditorStructureIntent? intent,
    required bool recordHistory,
  }) {
    _runningTransactionGuards = true;
    try {
      var prevBlocks = previousBlocks;
      var prevSelection = previousSelection;
      for (var pass = 0; pass < kMaxTransactionGuardPasses; pass++) {
        _guardMutatedInPass = false;
        final passStartBlocks = _blocks;
        final passStartSelection = _selection;
        final guards = _extensions.transactionGuards;
        for (final guard in guards) {
          final context = EditorTransactionContext(
            previousBlocks: prevBlocks,
            nextBlocks: _blocks,
            previousSelection: prevSelection,
            nextSelection: _selection,
            intent: intent,
            recordHistory: recordHistory,
            pass: pass,
          );
          guard(this as EditorState, context);
        }
        if (!_guardMutatedInPass) break;
        prevBlocks = passStartBlocks;
        prevSelection = passStartSelection;
      }
    } finally {
      _runningTransactionGuards = false;
      _guardMutatedInPass = false;
    }
  }
}
