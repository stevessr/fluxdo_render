part of 'editor_state.dart';

/// 编辑器剪贴板导出/粘贴与行内原子/孤岛块操作职责域。
mixin _EditorStateClipboardMixin on _EditorStateBase {
  /// 折叠光标处插入原子(emoji picker / mention 补全 / 测试)。
  @override
  void insertAtom(InlineNode atom) {
    if (!_atomicEditActive) {
      return runAtomicEdit(() => insertAtom(atom));
    }
    if (normalizedSelection() == null) return;
    _flushIrActiveBlockInternal(deactivate: true, notify: false);
    if (!(_selection?.isCollapsed ?? true)) {
      deleteSelection();
    }
    final pos = _selection!.extent;
    final i = indexOfBlock(pos.blockId);
    if (i < 0) return;
    final block = _blocks[i];
    if (block is! TextBlock) return;
    if (documentBinding == null) sealHistory();
    final newBlocks = [..._blocks];
    newBlocks[i] = block.copyWith(
      content: block.content.insertAtom(pos.offset, atom),
    );
    _commit(
      newBlocks,
      EditorSelection.collapsed(pos.copyWith(offset: pos.offset + 1)),
      sealBeforeCommit: true,
      intent: const EditorStructureIntent('insertAtom'),
      groupWithPrevious: false,
    );
    if (_mode == EditorMode.ir) {
      _activateIrBufferForCurrentCollapsedSelection(notify: false);
    }
    sealHistory();
  }

  /// 替换 [blockId] 块 [offset] 处的原子(date chip 编辑确认 / 图片缩放/改 alt)。
  /// 该位置不是原子时无操作，单步可撤销。
  ///
  /// [reselect] 为 true 时提交后保持原子整选 `[offset, offset+1]`，false(默认)
  /// 将光标折叠到原子之后。
  void replaceAtomAt(
    String blockId,
    int offset,
    InlineNode newAtom, {
    bool reselect = false,
  }) {
    if (!_atomicEditActive) {
      return runAtomicEdit(
        () => replaceAtomAt(blockId, offset, newAtom, reselect: reselect),
      );
    }
    var targetOffset = offset;
    final buf = _irBuffer;
    if (_mode == EditorMode.ir && buf != null && buf.blockId == blockId) {
      final rawIdx = indexOfBlock(blockId);
      final rawBlock = rawIdx >= 0 ? _blocks[rawIdx] : null;
      if (buf.sourceContent.isAtomAt(offset)) {
        targetOffset = buf.mapSourceOffsetToFolded(offset);
      } else if (rawBlock is TextBlock && rawBlock.content.isAtomAt(offset)) {
        targetOffset = offset;
      } else {
        targetOffset = buf.mapSourceOffsetToFolded(offset);
      }
      _flushIrActiveBlockInternal(deactivate: true, notify: false);
    }
    final i = indexOfBlock(blockId);
    if (i < 0) return;
    final block = _blocks[i];
    if (block is! TextBlock) return;
    if (!block.content.isAtomAt(targetOffset)) return;
    if (documentBinding == null) sealHistory();
    final newBlocks = [..._blocks];
    newBlocks[i] = block.copyWith(
      content: block.content.replaceAtom(targetOffset, newAtom),
    );
    _commit(
      newBlocks,
      reselect
          ? EditorSelection(
              base: EditorPosition(blockId: blockId, offset: targetOffset),
              extent: EditorPosition(
                blockId: blockId,
                offset: targetOffset + 1,
              ),
            )
          : EditorSelection.collapsed(
              EditorPosition(
                blockId: blockId,
                offset: targetOffset == 0 && newAtom is ChecklistRun
                    ? math.max(1, block.taskPrefixLength)
                    : targetOffset + 1,
              ),
            ),
      sealBeforeCommit: true,
      intent: const EditorStructureIntent('replaceAtomAt'),
      groupWithPrevious: false,
    );
    if (_mode == EditorMode.ir && !reselect) {
      _activateIrBufferForCurrentCollapsedSelection(notify: false);
    }
    sealHistory();
  }

  /// 编辑链接原子，保留导入来源；普通 mark 链接仍走原有 IR 路径。
  bool editLinkAtomAt(
    String blockId,
    int offset, {
    required String text,
    required String href,
  }) {
    final rawBlock = textBlockById(blockId);
    final atom = rawBlock == null
        ? null
        : displayBlockFor(rawBlock).content.atoms[offset];
    if (atom is! LinkRun) return false;
    final oldText = EditableTextContent.fromInlines(atom.children).text;
    replaceAtomAt(
      blockId,
      offset,
      LinkRun(
        href: href,
        children: text == oldText ? atom.children : [TextRun(text)],
        isAttachment: atom.isAttachment,
        filename: text == oldText ? atom.filename : text,
        origHref: atom.origHref == null ? null : href,
        hashtagRef: atom.hashtagRef,
        hashtagIcon: atom.hashtagIcon,
        isOneboxLink: atom.isOneboxLink,
        editorLinkSource: atom.editorLinkSource,
        editorLinkTitle: atom.editorLinkTitle,
        editorAngleLink: atom.editorAngleLink && text == href,
      ),
      reselect: true,
    );
    return true;
  }

  /// 用 [replacement] 替换 `blocks[start..end]`(含端点)，单次 _commit 形成单步 undo。
  void replaceBlockRange(
    int start,
    int end,
    List<EditorBlock> replacement, {
    EditorSelection? selection,
    EditorStructureIntent? intent,
  }) {
    if (!_atomicEditActive) {
      return runAtomicEdit(
        () => replaceBlockRange(
          start,
          end,
          replacement,
          selection: selection,
          intent: intent,
        ),
      );
    }
    _flushIrActiveBlockInternal(deactivate: true, notify: false);
    assert(start >= 0 && end < _blocks.length && start <= end);
    if (documentBinding == null) {
      sealHistory();
    }
    final newBlocks = [
      ..._blocks.sublist(0, start),
      ...replacement,
      ..._blocks.sublist(end + 1),
    ];
    EditorSelection? targetSelection = selection ?? _selection;
    if (selection == null && targetSelection != null) {
      final ids = {for (final b in newBlocks) b.id};
      if (!ids.contains(targetSelection.base.blockId) ||
          !ids.contains(targetSelection.extent.blockId)) {
        targetSelection = _selectionAfterBlockRemoval(newBlocks, start);
      }
    }
    _commit(
      newBlocks,
      targetSelection,
      sealBeforeCommit: true,
      intent:
          intent ??
          EditorStructureIntent('replaceBlockRange', fragment: replacement),
      groupWithPrevious: false,
    );
    if (_mode == EditorMode.ir) {
      _activateIrBufferForCurrentCollapsedSelection(notify: false);
    }
    sealHistory();
  }

  /// 在 [blockId] 之后插入孤岛块。
  void insertIslandAfter(String blockId, BlockNode node) {
    _flushIrActiveBlockInternal(deactivate: true, notify: false);
    final i = indexOfBlock(blockId);
    if (i < 0) return;
    if (documentBinding == null) sealHistory();
    final islandId = _nextId();
    final newBlocks = [..._blocks];
    newBlocks.insert(i + 1, IslandBlock(id: islandId, node: node));
    _commit(
      newBlocks,
      EditorSelection(
        base: EditorPosition(blockId: islandId, offset: 0),
        extent: EditorPosition(blockId: islandId, offset: 1),
      ),
      sealBeforeCommit: true,
      intent: const EditorStructureIntent('insertIslandAfter'),
      groupWithPrevious: false,
    );
    sealHistory();
  }

  /// 提取当前选区为独立块片段(复制)。空/折叠选区返回空表。
  ///
  /// 端点四象限与 [deleteSelection] 同口径:岛端点 @0/@1 决定计入与否;
  /// 文本块取 slice 子区间，原样保留块属性与容器栈。
  List<EditorBlock> copySelectionAsBlocks() {
    final norm = normalizedSelection();
    if (norm == null || _selection!.isCollapsed) return const [];
    var (from, to) = norm;
    var fi = indexOfBlock(from.blockId);
    var ti = indexOfBlock(to.blockId);
    if (fi < 0 || ti < 0) return const [];

    // 岛端点归一(deleteSelection 同口径四象限)
    if (_blocks[fi] is IslandBlock && from.offset >= 1) {
      fi += 1;
      if (fi > ti) return const [];
      from = EditorPosition(blockId: _blocks[fi].id, offset: 0);
    }
    if (_blocks[ti] is IslandBlock && to.offset <= 0) {
      ti -= 1;
      if (ti < fi) return const [];
      to = EditorPosition(
        blockId: _blocks[ti].id,
        offset: _blocks[ti].selectionLength,
      );
    }

    final out = <EditorBlock>[];
    for (var i = fi; i <= ti; i++) {
      final b = _blocks[i];
      if (b is IslandBlock) {
        out.add(b); // 原引用直存(不可变节点,共享安全)
        continue;
      }
      b as TextBlock;
      final effective = displayBlockFor(b);
      final s = i == fi ? from.offset.clamp(0, effective.content.length) : 0;
      final e = i == ti
          ? to.offset.clamp(0, effective.content.length)
          : effective.content.length;
      out.add(effective.copyWith(content: effective.content.slice(s, e)));
    }
    return out;
  }

  /// 将活跃编辑坐标 [livePos] 折算到折叠态坐标（对应 [exportBlocks] 输出）。
  @override
  EditorPosition toFoldedPosition(
    EditorPosition livePos, {
    List<EditorBlock>? blocks,
  }) {
    if (_mode != EditorMode.ir) return livePos;
    if (blocks == null &&
        _irBuffer != null &&
        _irBuffer!.blockId == livePos.blockId) {
      final foldedOffset = _irBuffer!.mapSourceOffsetToFolded(livePos.offset);
      if (foldedOffset == livePos.offset) return livePos;
      return livePos.copyWith(offset: foldedOffset);
    }
    final source = blocks ?? _blocks;
    final block = source.where((b) => b.id == livePos.blockId).firstOrNull;
    if (block is! TextBlock) return livePos;
    final foldedOffset = mapLiveOffsetToFolded(block.content, livePos.offset);
    if (foldedOffset == livePos.offset) return livePos;
    return livePos.copyWith(offset: foldedOffset);
  }

  /// 将活跃编辑选区 [liveSel]（支持单块、跨块与反向选区）折算到折叠态坐标。
  @override
  EditorSelection toFoldedSelection(
    EditorSelection liveSel, {
    List<EditorBlock>? blocks,
  }) {
    if (_mode != EditorMode.ir) return liveSel;
    if (blocks == null &&
        liveSel.isSingleBlock &&
        _irBuffer != null &&
        _irBuffer!.blockId == liveSel.base.blockId) {
      if (liveSel.isCollapsed) {
        final folded = _irBuffer!.mapSourceOffsetToFolded(liveSel.base.offset);
        if (folded == liveSel.base.offset) return liveSel;
        return EditorSelection.collapsed(
          liveSel.base.copyWith(offset: folded),
        );
      }
      final mapped = _irBuffer!.mapSourceOffsetsToFolded([
        liveSel.base.offset,
        liveSel.extent.offset,
      ]);
      if (mapped[0] == liveSel.base.offset &&
          mapped[1] == liveSel.extent.offset) {
        return liveSel;
      }
      return EditorSelection(
        base: liveSel.base.copyWith(offset: mapped[0]),
        extent: liveSel.extent.copyWith(offset: mapped[1]),
      );
    }
    final source = blocks ?? _blocks;
    if (liveSel.isSingleBlock) {
      final block =
          source.where((b) => b.id == liveSel.base.blockId).firstOrNull;
      if (block is! TextBlock) return liveSel;
      if (liveSel.isCollapsed) {
        final folded = mapLiveOffsetToFolded(
          block.content,
          liveSel.base.offset,
        );
        if (folded == liveSel.base.offset) return liveSel;
        return EditorSelection.collapsed(
          liveSel.base.copyWith(offset: folded),
        );
      }
      final mapped = mapLiveOffsetsToFolded(block.content, [
        liveSel.base.offset,
        liveSel.extent.offset,
      ]);
      if (mapped[0] == liveSel.base.offset &&
          mapped[1] == liveSel.extent.offset) {
        return liveSel;
      }
      return EditorSelection(
        base: liveSel.base.copyWith(offset: mapped[0]),
        extent: liveSel.extent.copyWith(offset: mapped[1]),
      );
    }
    final foldedBase = toFoldedPosition(liveSel.base, blocks: source);
    final foldedExtent = toFoldedPosition(liveSel.extent, blocks: source);
    if (foldedBase == liveSel.base && foldedExtent == liveSel.extent) {
      return liveSel;
    }
    return EditorSelection(base: foldedBase, extent: foldedExtent);
  }

  /// 一次性导出当前文档的折叠态块列表与同步折算后的折叠态选区（不改变编辑状态）。
  ({List<EditorBlock> blocks, EditorSelection? selection})
  exportNormalizedSnapshot() {
    if (_mode != EditorMode.ir) {
      return (
        blocks: List<EditorBlock>.unmodifiable(_blocks),
        selection: _selection,
      );
    }
    if (_irBuffer != null && _irBuffer!.dirty) {
      _flushIrActiveBlockInternal(deactivate: false, notify: false);
    }
    var foldedBase = _selection?.base;
    var foldedExtent = _selection?.extent;
    final outBlocks = <EditorBlock>[];
    for (final block in _blocks) {
      if (block is! TextBlock) {
        outBlocks.add(block);
        continue;
      }
      final display = displayBlockFor(block);
      final baseHere = foldedBase != null && foldedBase.blockId == block.id;
      final extentHere =
          foldedExtent != null && foldedExtent.blockId == block.id;
      final carets = <int>[
        if (baseHere) foldedBase.offset,
        if (extentHere) foldedExtent.offset,
      ];
      final res = foldInlineMarksForExport(display.content, carets: carets);
      outBlocks.add(
        identical(res.content, block.content)
            ? block
            : block.copyWith(content: res.content),
      );
      var idx = 0;
      if (baseHere) {
        foldedBase = foldedBase.copyWith(offset: res.carets[idx++]);
      }
      if (extentHere) {
        foldedExtent = foldedExtent.copyWith(offset: res.carets[idx++]);
      }
    }
    final sel = _selection;
    final foldedSel = sel == null
        ? null
        : (foldedBase == sel.base && foldedExtent == sel.extent)
        ? sel
        : EditorSelection(base: foldedBase!, extent: foldedExtent!);
    return (
      blocks: List<EditorBlock>.unmodifiable(outBlocks),
      selection: foldedSel,
    );
  }

  /// 导出当前文档或 [fragment] 的只读语义块快照，不经过 Markdown。
  ///
  /// IR 仅在快照中关闭光标守卫、折叠完整行内语法；若活跃源缓冲存在脏改动，
  /// 先无损落盘回 L1。非脏状态下不改变正文引用、选区、composing、修订、
  /// 撤销历史，也不发送通知。不可变块可与原文档共享。
  @override
  List<EditorBlock> exportBlocks({List<EditorBlock>? fragment}) {
    if (fragment == null && _irBuffer != null && _irBuffer!.dirty) {
      _flushIrActiveBlockInternal(deactivate: false, notify: false);
    }
    final source = fragment ?? _blocks;
    if (_mode != EditorMode.ir) return List.unmodifiable(source);
    return List<EditorBlock>.unmodifiable([
      for (final block in source)
        if (block is TextBlock)
          () {
            final res = foldInlineMarksForExport(block.content);
            return identical(res.content, block.content)
                ? block
                : block.copyWith(content: res.content);
          }()
        else
          block,
    ]);
  }

  /// 导出当前编辑文档或原坐标切出的片段，不改变编辑状态（若活跃源缓冲脏则先落盘）。
  String exportMarkdown({List<EditorBlock>? fragment}) {
    if (fragment == null && _irBuffer != null && _irBuffer!.dirty) {
      _flushIrActiveBlockInternal(deactivate: false, notify: false);
    }
    final binding = documentBinding;
    if (binding is EditorDocumentExportBinding) {
      return (binding as EditorDocumentExportBinding).exportDocument(
        _documentBindingState!,
        fragment: fragment,
      );
    }
    return docToMarkdown(exportBlocks(fragment: fragment));
  }

  /// 当前选区 → markdown(系统剪贴板文本;跨应用粘贴通用格式)。
  String copySelectionAsMarkdown() {
    if (_irBuffer != null && _irBuffer!.dirty) {
      _flushIrActiveBlockInternal(deactivate: false, notify: false);
    }
    final binding = documentBinding;
    if (binding is EditorDocumentExportBinding) {
      final selection = _selection;
      if (selection == null || selection.isCollapsed) return '';
      return (binding as EditorDocumentExportBinding).exportSelection(
        _documentBindingState!,
        selection,
        blocks: _displayBlocksSnapshot(),
      );
    }
    final blocks = copySelectionAsBlocks();
    if (blocks.isEmpty) return '';
    return exportMarkdown(fragment: blocks);
  }

  /// 粘贴块片段(内部结构化路径;markdown → 块由视图层经 cook 链路转)。
  ///
  /// 拼接语义:
  /// - 片段纯段落首块与光标块内联合并(光标块属性胜出)；
  /// - 中间块整块插入(重发块 id 防碰撞)；
  /// - 片段纯段落尾块与光标块尾段合并；单块纯段落片段为纯内联插入；
  /// - 首/尾块是孤岛或带块属性时不合并，按整块插入。
  void pasteBlocks(List<EditorBlock> fragment) {
    if (!_atomicEditActive) {
      return runAtomicEdit(() => pasteBlocks(fragment));
    }
    if (fragment.isEmpty || normalizedSelection() == null) return;
    if (_irBuffer != null) {
      _flushIrActiveBlockInternal(deactivate: true, notify: false);
    }
    final draft = EditorState(blocks: _blocks);
    draft._idCounter = _idCounter;
    draft._selection = _selection;
    draft._mode = _mode;
    try {
      draft._pasteBlocksImpl(fragment);
      if (documentBinding == null) {
        _idCounter = draft._idCounter;
        sealHistory();
      }
      _commit(
        draft._blocks,
        draft._selection,
        sealBeforeCommit: true,
        intent: EditorStructureIntent(
          'pasteBlocks',
          fragment: exportBlocks(fragment: fragment),
        ),
        groupWithPrevious: false,
      );
      if (documentBinding != null) {
        _idCounter = draft._idCounter;
      }
      if (_mode == EditorMode.ir) {
        _activateIrBufferForCurrentCollapsedSelection(notify: false);
      }
      sealHistory();
    } finally {
      draft.dispose();
    }
  }

  void _pasteBlocksImpl(List<EditorBlock> fragment) {
    if (fragment.isEmpty) return;
    if (normalizedSelection() == null) return;
    if (!(_selection?.isCollapsed ?? true)) {
      deleteSelection();
    }
    final pos = _selection!.extent;
    final i = indexOfBlock(pos.blockId);
    if (i < 0) return;
    final host = _blocks[i];

    sealHistory();
    _clearPending();

    // 片段容器帧 groupId 重发(自我复制粘贴时避免与原文档同组吸并)。
    fragment = _reGroupFragment(fragment);

    // 光标在岛上(防御路径):落到岛后插整段；末块为孤岛时整选 0..1 禁止折叠落岛。
    if (host is! TextBlock) {
      final newBlocks = [..._blocks];
      final inserted = <EditorBlock>[
        for (final b in fragment) _reIdBlock(b),
      ];
      newBlocks.insertAll(i + 1, inserted);
      final last = inserted.last;
      final nextSelection = last is IslandBlock
          ? EditorSelection(
              base: EditorPosition(blockId: last.id, offset: 0),
              extent: EditorPosition(blockId: last.id, offset: 1),
            )
          : EditorSelection.collapsed(
              EditorPosition(blockId: last.id, offset: last.selectionLength),
            );
      _commit(
        newBlocks,
        nextSelection,
        intent: const EditorStructureIntent('_pasteBlocksImpl'),
        groupWithPrevious: false,
      );
      sealHistory();
      return;
    }

    final offset = pos.offset.clamp(0, host.content.length);
    final first = fragment.first;

    // 单纯段落片段:纯内联并入(不分裂宿主)。带块属性的单块整块插入保留结构。
    final firstPlain =
        first is TextBlock && first.containers.isEmpty && first.isParagraph;
    if (fragment.length == 1 && firstPlain) {
      final newBlocks = [..._blocks];
      newBlocks[i] = host.copyWith(
        content: _spliceContent(host.content, offset, first.content),
      );
      _commit(
        newBlocks,
        EditorSelection.collapsed(
          pos.copyWith(offset: offset + first.content.length),
        ),
        intent: const EditorStructureIntent('_pasteBlocksImpl'),
        groupWithPrevious: false,
      );
      sealHistory();
      return;
    }

    // 多块(或带块属性的单块):宿主在光标处劈开,纯段落首块并入前半,
    // 纯段落尾块并入后半;带块属性的首/尾块整块插入。
    final (head, tail) = host.content.split(offset);
    final newBlocks = [..._blocks];
    newBlocks.removeAt(i);

    final assembled = <EditorBlock>[];
    final firstText = firstPlain ? first : null;
    if (firstText != null || head.length > 0) {
      assembled.add(
        host.copyWith(
          content: firstText != null
              ? _spliceContent(head, head.length, firstText.content)
              : head,
        ),
      );
    }

    final last = fragment.last;
    final lastPlain =
        fragment.length > 1 &&
        last is TextBlock &&
        last.containers.isEmpty &&
        last.isParagraph;
    final lastText = lastPlain ? last : null;

    for (var k = (firstText != null ? 1 : 0);
        k < fragment.length - (lastText != null ? 1 : 0);
        k++) {
      final item = _reIdBlock(fragment[k]);
      // 宿主在容器/列表内粘贴多段纯段落时，中间纯段落继承宿主容器与列表归属，
      // 防止将外层容器劈裂成两半。
      if (item is TextBlock &&
          item.isParagraph &&
          item.containers.isEmpty &&
          (host.containers.isNotEmpty || host.isListItem)) {
        assembled.add(
          TextBlock(
            id: item.id,
            content: item.content,
            kind: host.isListItem ? host.kind : item.kind,
            ordered: host.isListItem ? host.ordered : item.ordered,
            depth: host.isListItem ? host.depth : item.depth,
            listLoose: host.isListItem ? host.listLoose : item.listLoose,
            containers: host.containers,
          ),
        );
      } else {
        assembled.add(item);
      }
    }

    EditorPosition caret;
    if (lastText != null) {
      // 纯段落尾块:并入宿主后半(tail 接在其后)，继承宿主容器与列表归属
      final tailId = _nextId();
      assembled.add(
        TextBlock(
          id: tailId,
          content: lastText.content.concat(tail),
          kind: host.isListItem ? host.kind : lastText.kind,
          headingLevel: lastText.headingLevel,
          ordered: host.isListItem ? host.ordered : lastText.ordered,
          depth: host.isListItem ? host.depth : lastText.depth,
          listStart: 1,
          listLoose: host.isListItem ? host.listLoose : lastText.listLoose,
          containers: host.containers,
        ),
      );
      caret = EditorPosition(blockId: tailId, offset: lastText.content.length);
    } else {
      // 顶层空段尾粘贴标题/列表项/普通引用时，不额外制造无谓空段，直接落在该块末尾；
      // 孤岛、卡片容器（QuoteCard/Details/Spoiler/Callout）或有宿主残余时仍保留尾段。
      final lastAssembled = assembled.isNotEmpty ? assembled.last : null;
      final canLandOnLastAssembled =
          tail.length == 0 &&
          host.isParagraph &&
          host.containers.isEmpty &&
          lastAssembled is TextBlock &&
          lastAssembled.containers.every((f) => f is QuoteFrame);
      if (canLandOnLastAssembled) {
        caret = EditorPosition(
          blockId: lastAssembled.id,
          offset: lastAssembled.content.length,
        );
      } else {
        // 尾块整块插入(岛/卡片容器块/有残余正文):tail 单独成段。
        final tailId = _nextId();
        final dropEmptyHostContainers =
            tail.length == 0 &&
            host.containers.isNotEmpty &&
            !listEquals(last.containers, host.containers);
        assembled.add(
          TextBlock(
            id: tailId,
            content: tail,
            kind: dropEmptyHostContainers
                ? TextBlockKind.paragraph
                : host.kind,
            headingLevel: host.headingLevel,
            ordered: host.ordered,
            listLoose: host.listLoose,
            depth: dropEmptyHostContainers ? 0 : host.depth,
            containers: dropEmptyHostContainers ? const [] : host.containers,
          ),
        );
        caret = EditorPosition(blockId: tailId, offset: 0);
      }
    }

    newBlocks.insertAll(i, assembled);
    _commit(
      newBlocks,
      EditorSelection.collapsed(caret),
      intent: const EditorStructureIntent('_pasteBlocksImpl'),
      groupWithPrevious: false,
    );
    sealHistory();
  }

  /// 纯文本粘贴降级(cook 不可用/剪贴板无结构):按段落与基础块级语法拆分插入。
  ///
  /// 连续/多层嵌套引用行（`> ` / `> > `）按层共享 [QuoteFrame] 帧栈，
  /// 遇空行或非引用行重置，避免每行碎成独立引用卡片。
  void pastePlainText(String text) {
    if (!_atomicEditActive) {
      return runAtomicEdit(() => pastePlainText(text));
    }
    final sanitized = EditableTextContent.sanitizeText(
      text,
    ).replaceAll('\r\n', '\n').replaceAll('\r', '\n');
    if (sanitized.isEmpty) return;
    final blocks = <EditorBlock>[];
    var n = 0;
    final hrRe = RegExp(r'^\s*(-{3,}|\*{3,}|_{3,})\s*$');
    final blockLineRe = RegExp(r'^(#{1,6} |[-*] |\d{1,9}[.)] )');
    final quotePrefixRe = RegExp(r'^>(?: |$)');
    // 双换行分段；段内遇到单行分隔线或连续块级前缀时逐行拆块。
    for (final para in sanitized.split('\n\n')) {
      final lines = para.split('\n');
      final buf = <String>[];
      final quoteStack = <QuoteFrame>[];
      void flushBuf() {
        if (buf.isEmpty) return;
        blocks.add(_paragraphFromMarkdown('p_${n++}', buf.join('\n')));
        buf.clear();
      }

      for (final line in lines) {
        var quoteDepth = 0;
        var rest = line;
        while (quotePrefixRe.hasMatch(rest)) {
          quoteDepth++;
          rest = rest.length >= 2 && rest[1] == ' '
              ? rest.substring(2)
              : rest.substring(1);
        }
        if (quoteDepth > 0) {
          flushBuf();
          if (quoteStack.length > quoteDepth) {
            quoteStack.removeRange(quoteDepth, quoteStack.length);
          }
          while (quoteStack.length < quoteDepth) {
            quoteStack.add(QuoteFrame(groupId: nextFrameGroupId()));
          }
          final containers = List<ContainerFrame>.unmodifiable(quoteStack);
          if (hrRe.hasMatch(rest)) {
            final id = 'p_${n++}';
            blocks.add(
              IslandBlock(
                id: id,
                node: HorizontalRuleNode(id: id),
                containers: containers,
              ),
            );
          } else {
            blocks.add(
              _paragraphFromMarkdown(
                'p_${n++}',
                rest,
                quoteContainers: containers,
              ),
            );
          }
          continue;
        }
        quoteStack.clear();
        if (hrRe.hasMatch(line)) {
          flushBuf();
          final id = 'p_${n++}';
          blocks.add(IslandBlock(id: id, node: HorizontalRuleNode(id: id)));
        } else if (blockLineRe.hasMatch(line)) {
          flushBuf();
          blocks.add(_paragraphFromMarkdown('p_${n++}', line));
        } else {
          buf.add(line);
        }
      }
      flushBuf();
    }
    if (blocks.isEmpty) return;
    pasteBlocks(blocks);
  }

  /// 一段纯文本 → 块:行首块级标记(`# `/`- `/`1. `/`> `)转结构,
  /// 正文走轻量行内解析。
  static TextBlock _paragraphFromMarkdown(
    String id,
    String source, {
    List<ContainerFrame>? quoteContainers,
  }) {
    var body = source;
    List<ContainerFrame> containers = quoteContainers ?? const [];
    if (quoteContainers == null && body.startsWith('> ')) {
      final parsed = <QuoteFrame>[];
      while (body.startsWith('> ')) {
        body = body.substring(2);
        parsed.add(QuoteFrame(groupId: nextFrameGroupId()));
      }
      containers = parsed;
    }
    final heading = RegExp(r'^(#{1,6}) ').firstMatch(body);
    final bullet = RegExp(r'^[-*] ').firstMatch(body);
    final ordered = RegExp(r'^(\d{1,9})[.)] ').firstMatch(body);
    final marker = heading ?? bullet ?? ordered;
    if (marker != null) body = body.substring(marker.group(0)!.length);

    var block = TextBlock(id: id, content: parseInlineMarkdown(body));
    if (heading != null) {
      block = block.asHeading(heading.group(1)!.length);
    } else if (bullet != null) {
      block = block.asListItem(ordered: false);
    } else if (ordered != null) {
      block = block.asListItem(
        ordered: true,
        listStart: int.tryParse(ordered.group(1)!) ?? 1,
      );
    }
    if (containers.isNotEmpty) {
      block = block.copyWith(containers: containers);
    }
    return block;
  }

  /// 片段块重发 id(粘贴片段可能来自本文档自身的复制,原 id 会碰撞)。
  EditorBlock _reIdBlock(EditorBlock b) => switch (b) {
    final TextBlock tb => TextBlock(
      id: _nextId(),
      content: tb.content,
      kind: tb.kind,
      headingLevel: tb.headingLevel,
      ordered: tb.ordered,
      depth: tb.depth,
      listStart: tb.listStart,
      listLoose: tb.listLoose,
      containers: tb.containers,
    ),
    final IslandBlock ib => ib.copyWith(id: _nextId()),
  };

  /// 片段容器帧 groupId 重发:片段内同组映射到同一个新 id(保持分组),
  /// 与原文档的旧 id 隔离。同时覆盖 [IslandBlock]。
  static List<EditorBlock> _reGroupFragment(List<EditorBlock> fragment) {
    final mapping = <String, String>{};
    ContainerFrame remap(ContainerFrame f) {
      final newId = mapping.putIfAbsent(f.groupId, nextFrameGroupId);
      return f.withGroupId(newId);
    }

    var changed = false;
    final out = <EditorBlock>[];
    for (final b in fragment) {
      if (b.containers.isNotEmpty) {
        final nextContainers = [for (final f in b.containers) remap(f)];
        out.add(
          switch (b) {
            final TextBlock tb => tb.copyWith(containers: nextContainers),
            final IslandBlock ib => ib.copyWith(containers: nextContainers),
          },
        );
        changed = true;
      } else {
        out.add(b);
      }
    }
    return changed ? out : fragment;
  }

  /// 原位更新 [islandId] 岛的节点(同类型形变,如图片缩放档切换)。
  /// 不 re-id、不动光标/选区、保留 [IslandBlock.containers]。
  void updateIslandNode(String islandId, BlockNode newNode) {
    final preIdx = indexOfBlock(islandId);
    if (preIdx < 0 || _blocks[preIdx] is! IslandBlock) return;
    if (!_atomicEditActive) {
      return runAtomicEdit(() => updateIslandNode(islandId, newNode));
    }
    if (_irBuffer != null) {
      _flushIrActiveBlockInternal(deactivate: true, notify: false);
    }
    final i = indexOfBlock(islandId);
    if (i < 0 || _blocks[i] is! IslandBlock) return;
    if (documentBinding == null) sealHistory();
    final newBlocks = [..._blocks];
    newBlocks[i] = (_blocks[i] as IslandBlock).copyWith(node: newNode);
    _commit(
      newBlocks,
      _selection,
      sealBeforeCommit: true,
      intent: const EditorStructureIntent('updateIslandNode'),
      groupWithPrevious: false,
    );
    if (_mode == EditorMode.ir) {
      _activateIrBufferForCurrentCollapsedSelection(notify: false);
    }
    sealHistory();
  }

  /// 用 [fragment] 整体替换 [islandId] 岛(岛源码编辑确认后调用)。
  ///
  /// 空片段视为删岛；片段重发 id，光标落片段末尾（末块为孤岛时整选 0..1）。
  void replaceIsland(String islandId, List<EditorBlock> fragment) {
    final preIdx = indexOfBlock(islandId);
    if (preIdx < 0 || _blocks[preIdx] is! IslandBlock) return;
    if (!_atomicEditActive) {
      return runAtomicEdit(() => replaceIsland(islandId, fragment));
    }
    if (_irBuffer != null) {
      _flushIrActiveBlockInternal(deactivate: true, notify: false);
    }
    final i = indexOfBlock(islandId);
    if (i < 0 || _blocks[i] is! IslandBlock) return;
    if (documentBinding == null) sealHistory();
    final newBlocks = [..._blocks];
    newBlocks.removeAt(i);
    if (fragment.isEmpty) {
      // 删岛:光标落最近邻可编辑块，禁止回退到文首或折叠落岛
      final ensured = _ensureTextBlock(newBlocks);
      _commit(
        ensured,
        _selectionAfterBlockRemoval(ensured, i),
        sealBeforeCommit: true,
        intent: const EditorStructureIntent('replaceIsland'),
        groupWithPrevious: false,
      );
      if (_mode == EditorMode.ir) {
        _activateIrBufferForCurrentCollapsedSelection(notify: false);
      }
      sealHistory();
      return;
    }
    final inserted = [for (final b in fragment) _reIdBlock(b)];
    newBlocks.insertAll(i, inserted);
    final last = inserted.last;
    final nextSelection = last is IslandBlock
        ? EditorSelection(
            base: EditorPosition(blockId: last.id, offset: 0),
            extent: EditorPosition(blockId: last.id, offset: 1),
          )
        : EditorSelection.collapsed(
            EditorPosition(blockId: last.id, offset: last.selectionLength),
          );
    _commit(
      newBlocks,
      nextSelection,
      sealBeforeCommit: true,
      intent: const EditorStructureIntent('replaceIsland'),
      groupWithPrevious: false,
    );
    if (_mode == EditorMode.ir) {
      _activateIrBufferForCurrentCollapsedSelection(notify: false);
    }
    sealHistory();
  }
}
