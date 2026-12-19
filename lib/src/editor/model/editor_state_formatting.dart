part of 'editor_state.dart';

/// 编辑器行内样式、链接、清除格式与行内输入规则职责域。
mixin _EditorStateFormattingMixin on _EditorStateBase {
  static final RegExp _unsafeUrlControlRe = RegExp(r'[\x00-\x20]');
  static final RegExp _urlSchemePrefixRe = RegExp(
    r'^([a-zA-Z][a-zA-Z0-9+.-]*):',
  );
  static final RegExp _pasteSingleUrlRe = RegExp(
    r'^(https?://[^\s<>]+|mailto:[^\s<>@]+@[^\s<>@]+\.[^\s<>@]+)$',
    caseSensitive: false,
  );
  static final RegExp _autoHttpUrlRe = RegExp(
    r'^https?://[^\s<>]+$',
    caseSensitive: false,
  );
  static final RegExp _autoWwwUrlRe = RegExp(
    r'^www\.[a-zA-Z0-9-]+(?:\.[a-zA-Z0-9-]+)+(?:/[^\s<>]*)?$',
    caseSensitive: false,
  );
  static final RegExp _autoEmailRe = RegExp(
    r'^[a-zA-Z0-9.!#$%&*+/=?^_`{|}~-]+@[a-zA-Z0-9-]+(?:\.[a-zA-Z0-9-]+)+$',
  );
  static const Set<String> _autoLinkLeadingWrappers = {
    '(',
    '（',
    '「',
    '『',
    '【',
    '《',
    '"',
    "'",
  };
  static const Set<String> _autoLinkTrailingPunct = {
    '.',
    ',',
    ';',
    ':',
    '!',
    '?',
    '"',
    "'",
    ')',
    ']',
    '>',
    '」',
    '』',
    '）',
    '】',
    '》',
    '、',
    '。',
    '，',
    '；',
    '：',
    '！',
    '？',
  };

  static bool _isSafeLinkHref(String href, {bool allowRelative = true}) {
    if (href.isEmpty || _unsafeUrlControlRe.hasMatch(href)) return false;
    final m = _urlSchemePrefixRe.firstMatch(href);
    if (m == null) return allowRelative;
    final scheme = m.group(1)!.toLowerCase();
    return scheme == 'http' ||
        scheme == 'https' ||
        scheme == 'mailto' ||
        (allowRelative && scheme == 'upload');
  }

  /// 光标是否正处于连续编辑流末端(用于即时渲染模式末端延伸豁免)。
  @override
  bool _isContinuousEditAt(String blockId, int offset) {
    final le = _lastEditPos;
    return le != null && le.blockId == blockId && le.offset == offset;
  }

  /// 是否压制在 [offset] 处末端延伸：
  /// - 仅 IR 模式下对非 `inlineCode` 的可物化 mark 压制含定界符或非连续编辑延伸；
  /// - WYSIWYG 模式与 `inlineCode` 永不因定界符字符阻断延伸（如 `my_var`/`arr[0]`/`List<T>`）。
  @override
  bool _suppressEndExtension(
    EditableTextContent c,
    String blockId,
    int offset,
    String inserted,
  ) {
    if (_mode != EditorMode.ir) return false;
    if (hasInlineDelimiterChar(inserted)) {
      final hasRefoldableAtEnd = c.marks.any(
        (m) =>
            m.end == offset &&
            m.kind != MarkKind.inlineCode &&
            EditableTextContent.isInclusiveMark(m) &&
            isRefoldableMark(c, m),
      );
      if (hasRefoldableAtEnd) return true;
    }
    return _irSuppressEndExtension(c, blockId, offset);
  }

  bool _irSuppressEndExtension(
    EditableTextContent c,
    String blockId,
    int offset,
  ) {
    if (_mode != EditorMode.ir) return false;
    if (_isContinuousEditAt(blockId, offset)) {
      return false; // 连续编辑:仍在格式内
    }
    return c.marks.any(
      (m) =>
          m.end == offset &&
          m.kind != MarkKind.inlineCode &&
          EditableTextContent.isInclusiveMark(m) &&
          isRefoldableMark(c, m),
    );
  }

  /// toggle 行内样式:选区非空 → 区间 toggle;折叠 → pending(下次输入生效)。
  ///
  /// [MarkKind.link] 不走本方法(带 href,用 [applyLink]/[removeLink])。
  void toggleMark(MarkKind kind) {
    assert(kind != MarkKind.link, 'link 用 applyLink/removeLink');
    final sel = _selection;
    if (sel == null) return;

    if (sel.isCollapsed) {
      final block = textBlockById(sel.extent.blockId);
      if (block == null) return;
      final current = (_pendingMarks != null && _pendingAnchor == sel.extent)
          ? _pendingMarks!
          : effectiveMarksAtCaret();
      final next = {...current};
      if (!next.remove(kind)) next.add(kind);
      _clearInputRuleUndo();
      _pendingMarks = next;
      _pendingAnchor = sel.extent;
      _pendingConsumedInComposing = false;
      _pendingClearAttrMarks = false;
      notifyListeners();
      return;
    }

    // 区间 toggle:支持单块与跨块文本选区。
    if (!_atomicEditActive) {
      return runAtomicEdit(() => toggleMark(kind));
    }
    final keepIrExpanded =
        _mode == EditorMode.ir &&
        _irBuffer != null &&
        sel.isSingleBlock &&
        _irBuffer!.blockId == sel.extent.blockId;
    if (_irBuffer != null) {
      _flushIrActiveBlockInternal(deactivate: true, notify: false);
    }
    final activeSel = _selection!;
    final norm = normalizedSelection()!;
    final (from, to) = norm;
    final fromIdx = indexOfBlock(from.blockId);
    final toIdx = indexOfBlock(to.blockId);
    if (fromIdx < 0 || toIdx < 0) return;
    if (fromIdx == toIdx) {
      final block = _blocks[fromIdx];
      if (block is! TextBlock) return;
      if (documentBinding == null) sealHistory();
      final newBlocks = [..._blocks];
      newBlocks[fromIdx] = block.copyWith(
        content: block.content.toggleMarkInRange(from.offset, to.offset, kind),
      );
      _commit(
        newBlocks,
        activeSel,
        sealBeforeCommit: true,
        intent: const EditorStructureIntent('toggleMark'),
        groupWithPrevious: false,
      );
      if (keepIrExpanded) {
        _reactivateIrBufferForSingleBlockSelection();
      }
      sealHistory();
      return;
    }
    // 跨块选区:收集各文本块内的非空覆盖区间，全覆盖则移除，否则统一施加。
    final targets = <(int index, TextBlock block, int start, int end)>[];
    for (var i = fromIdx; i <= toIdx; i++) {
      final block = _blocks[i];
      if (block is! TextBlock) continue;
      final start =
          i == fromIdx ? from.offset.clamp(0, block.content.length) : 0;
      final end = i == toIdx
          ? to.offset.clamp(0, block.content.length)
          : block.content.length;
      if (start < end) {
        targets.add((i, block, start, end));
      }
    }
    if (targets.isEmpty) return;
    final allMarked = targets.every(
      (t) => t.$2.content.isRangeFullyMarked(t.$3, t.$4, kind),
    );
    if (documentBinding == null) sealHistory();
    final newBlocks = [..._blocks];
    for (final (idx, block, start, end) in targets) {
      newBlocks[idx] = block.copyWith(
        content: allMarked
            ? block.content.removeMark(start, end, kind)
            : block.content.applyMark(start, end, kind),
      );
    }
    _commit(
      newBlocks,
      activeSel,
      sealBeforeCommit: true,
      intent: const EditorStructureIntent('toggleMark'),
      groupWithPrevious: false,
    );
    sealHistory();
  }

  /// 移除指定区间内除 [MarkKind.link] 外的带属性行内样式（供折叠态清除格式续打使用）。
  @override
  EditableTextContent _stripNonLinkAttrMarks(
    EditableTextContent content,
    int start,
    int end,
  ) {
    var out = content;
    for (final kind in MarkKind.values) {
      if (kind.requiresAttr && kind != MarkKind.link) {
        out = out.removeMark(start, end, kind);
      }
    }
    return out;
  }

  /// 清除行内格式：
  /// - 非折叠选区（支持单块和跨块）：清除选区覆盖范围内除 [MarkKind.link] 外的全部行内样式，
  ///   保留超链接、全部行内原子及文本内容；范围内无可清除样式时空操作且不产历史；
  /// - 折叠光标：清空当前光标处除超链接外的续打样式态，确保后续输入以纯文本打出。
  void clearFormatting() {
    final sel = _selection;
    if (sel == null) return;

    if (sel.isCollapsed) {
      final block = textBlockById(sel.extent.blockId);
      if (block == null) return;
      _clearInputRuleUndo();
      _pendingMarks = const <MarkKind>{};
      _pendingAnchor = sel.extent;
      _pendingConsumedInComposing = false;
      _pendingClearAttrMarks = true;
      _lastEditPos = null;
      notifyListeners();
      return;
    }

    if (!_atomicEditActive) {
      return runAtomicEdit(clearFormatting);
    }
    final keepIrExpanded =
        _mode == EditorMode.ir &&
        _irBuffer != null &&
        sel.isSingleBlock &&
        _irBuffer!.blockId == sel.extent.blockId;
    if (_irBuffer != null) {
      _flushIrActiveBlockInternal(deactivate: true, notify: false);
    }
    final activeSel = _selection;
    final norm = normalizedSelection();
    if (activeSel == null || norm == null) return;
    final (from, to) = norm;
    final fromIdx = indexOfBlock(from.blockId);
    final toIdx = indexOfBlock(to.blockId);
    if (fromIdx < 0 || toIdx < 0) return;

    final newBlocks = [..._blocks];
    var changed = false;
    for (var i = fromIdx; i <= toIdx; i++) {
      final block = newBlocks[i];
      if (block is! TextBlock) continue;
      final start =
          i == fromIdx ? from.offset.clamp(0, block.content.length) : 0;
      final end = i == toIdx
          ? to.offset.clamp(0, block.content.length)
          : block.content.length;
      if (start >= end) continue;
      final kindsToRemove = <MarkKind>{
        for (final m in block.content.marks)
          if (m.kind != MarkKind.link && m.start < end && m.end > start) m.kind,
      };
      if (kindsToRemove.isEmpty) continue;
      var nextContent = block.content;
      for (final kind in kindsToRemove) {
        nextContent = nextContent.removeMark(start, end, kind);
      }
      if (nextContent != block.content) {
        newBlocks[i] = block.copyWith(content: nextContent);
        changed = true;
      }
    }
    if (!changed) {
      if (keepIrExpanded) {
        _reactivateIrBufferForSingleBlockSelection();
      }
      return;
    }

    if (documentBinding == null) sealHistory();
    _commit(
      newBlocks,
      activeSel,
      sealBeforeCommit: true,
      intent: const EditorStructureIntent('clearFormatting'),
      groupWithPrevious: false,
    );
    if (keepIrExpanded) {
      _reactivateIrBufferForSingleBlockSelection();
    }
    sealHistory();
  }

  /// 对选区施加链接(单块选区;覆盖旧链接)。折叠选区无操作 ——
  /// 视图层负责"无选区时插入 [text](url) 文本"的路径。
  void applyLink(String href) => _applySelectionMark(MarkKind.link, href);

  /// 为单块选区设置文字颜色，保留原始 CSS 色值。
  void applyTextColor(String colorValue) =>
      _applySelectionMark(MarkKind.textColor, colorValue);

  void _applySelectionMark(MarkKind kind, String value) {
    if (!_atomicEditActive) {
      return runAtomicEdit(() => _applySelectionMark(kind, value));
    }
    final preSel = _selection;
    final keepIrExpanded =
        _mode == EditorMode.ir &&
        _irBuffer != null &&
        preSel != null &&
        !preSel.isCollapsed &&
        preSel.isSingleBlock &&
        _irBuffer!.blockId == preSel.extent.blockId;
    if (_irBuffer != null) {
      _flushIrActiveBlockInternal(deactivate: true, notify: false);
    }
    final norm = normalizedSelection();
    if (norm == null || _selection!.isCollapsed) {
      if (_mode == EditorMode.ir && _selection?.isCollapsed == true) {
        _activateIrBufferForCurrentCollapsedSelection(notify: false);
      }
      return;
    }
    final (from, to) = norm;
    if (from.blockId != to.blockId) return;
    final i = indexOfBlock(from.blockId);
    if (i < 0) return;
    final block = _blocks[i];
    if (block is! TextBlock) return;
    if (documentBinding == null) sealHistory();
    final newBlocks = [..._blocks];
    newBlocks[i] = block.copyWith(
      content: block.content.applyMark(
        from.offset,
        to.offset,
        kind,
        attr: value,
        isAutoLink: kind == MarkKind.link ? false : null,
      ),
    );
    _commit(
      newBlocks,
      _selection,
      sealBeforeCommit: true,
      intent: kind == MarkKind.link
          ? const EditorStructureIntent('applyLink')
          : const EditorStructureIntent('applyTextColor'),
      groupWithPrevious: false,
    );
    if (keepIrExpanded) {
      _reactivateIrBufferForSingleBlockSelection();
    }
    sealHistory();
  }

  /// 将 [LinkRun] 原子展开为富文本片段，保留其全部子 marks/atoms/softBreaks，
  /// 并叠加 [host] 中覆盖 [atomOffset] 的外层非 [MarkKind.link] 样式。
  static EditableTextContent _expandLinkAtom(
    EditableTextContent host,
    int atomOffset,
    LinkRun atom,
  ) {
    var expanded = EditableTextContent.fromInlines(atom.children);
    if (expanded.text.isEmpty) return expanded;
    for (final m in host.marks) {
      if (m.kind == MarkKind.link) continue;
      if (m.start <= atomOffset && atomOffset < m.end) {
        expanded = expanded.applyMark(
          0,
          expanded.length,
          m.kind,
          attr: m.attr,
          isAutoLink: m.isAutoLink,
        );
      }
    }
    return expanded;
  }

  /// 移除选区或当前光标所在处的链接(单块)。
  ///
  /// - 折叠光标落在非自动裸链的 [MarkKind.link] 内时整链移除（光标留在原位）；
  ///   裸自动链在折叠态不拆链；
  /// - 折叠光标紧邻或选区包含 [LinkRun] 原子时，通过
  ///   [EditableTextContent.fromInlines] 展开保留子 marks/atoms/softBreaks 并
  ///   继承外层非链接 marks，非折叠选区同步调整为覆盖展开后的完整范围（保持方向）。
  void removeLink() {
    if (!_atomicEditActive) {
      return runAtomicEdit(removeLink);
    }
    final preSel = _selection;
    final hadIrBuffer = _irBuffer != null;
    final keepIrExpanded =
        _mode == EditorMode.ir &&
        _irBuffer != null &&
        preSel != null &&
        !preSel.isCollapsed &&
        preSel.isSingleBlock &&
        _irBuffer!.blockId == preSel.extent.blockId;
    if (_irBuffer != null) {
      _flushIrActiveBlockInternal(deactivate: true, notify: false);
    }
    final sel = _selection;
    final norm = normalizedSelection();
    if (sel == null || norm == null) return;
    final (from, to) = norm;
    if (from.blockId != to.blockId) return;
    final i = indexOfBlock(from.blockId);
    if (i < 0) return;
    final block = _blocks[i];
    if (block is! TextBlock) return;

    if (sel.isCollapsed) {
      final pos = from.offset.clamp(0, block.content.length);
      final probe = block.content.text.isEmpty ? -1 : (pos > 0 ? pos - 1 : 0);
      MarkSpan? targetLink;
      if (probe >= 0) {
        for (final m in block.content.marks) {
          if (m.kind == MarkKind.link && m.start <= probe && probe < m.end) {
            targetLink = m;
            break;
          }
        }
      }
      if (targetLink != null) {
        if (block.content.isBareLink(targetLink)) {
          if (hadIrBuffer && _mode == EditorMode.ir) {
            _activateIrBufferForCurrentCollapsedSelection(notify: false);
          }
          return;
        }
        if (documentBinding == null) sealHistory();
        final newBlocks = [..._blocks];
        newBlocks[i] = block.copyWith(
          content: block.content.removeMark(
            targetLink.start,
            targetLink.end,
            MarkKind.link,
          ),
        );
        _commit(
          newBlocks,
          sel,
          sealBeforeCommit: true,
          intent: const EditorStructureIntent('removeLink'),
          groupWithPrevious: false,
        );
        if (_mode == EditorMode.ir) {
          _activateIrBufferForCurrentCollapsedSelection(notify: false);
        }
        sealHistory();
        return;
      }
      int? atomOffset;
      if (pos > 0 && block.content.atoms[pos - 1] is LinkRun) {
        atomOffset = pos - 1;
      } else if (block.content.atoms[pos] is LinkRun) {
        atomOffset = pos;
      }
      if (atomOffset == null) {
        if (hadIrBuffer && _mode == EditorMode.ir) {
          _activateIrBufferForCurrentCollapsedSelection(notify: false);
        }
        return;
      }
      final atom = block.content.atoms[atomOffset] as LinkRun;
      final expanded = _expandLinkAtom(block.content, atomOffset, atom);
      final newContent = _spliceContent(
        block.content.delete(atomOffset, atomOffset + 1),
        atomOffset,
        expanded,
      );
      final nextCaret =
          pos > atomOffset ? atomOffset + expanded.length : atomOffset;
      if (documentBinding == null) sealHistory();
      final newBlocks = [..._blocks];
      newBlocks[i] = block.copyWith(content: newContent);
      _commit(
        newBlocks,
        EditorSelection.collapsed(
          EditorPosition(blockId: from.blockId, offset: nextCaret),
        ),
        sealBeforeCommit: true,
        intent: const EditorStructureIntent('removeLink'),
        groupWithPrevious: false,
      );
      if (_mode == EditorMode.ir) {
        _activateIrBufferForCurrentCollapsedSelection(notify: false);
      }
      sealHistory();
      return;
    }

    if (documentBinding == null) sealHistory();
    var content = block.content;
    final linkAtomOffsets = [
      for (final e in content.atoms.entries)
        if (e.key >= from.offset && e.key < to.offset && e.value is LinkRun)
          e.key,
    ]..sort((a, b) => b.compareTo(a));
    var delta = 0;
    for (final atomOff in linkAtomOffsets) {
      final atom = content.atoms[atomOff] as LinkRun;
      final expanded = _expandLinkAtom(content, atomOff, atom);
      content = _spliceContent(
        content.delete(atomOff, atomOff + 1),
        atomOff,
        expanded,
      );
      delta += expanded.length - 1;
    }
    final nextEnd = (to.offset + delta).clamp(from.offset, content.length);
    content = content.removeMark(from.offset, nextEnd, MarkKind.link);
    final isReversed = sel.base.offset > sel.extent.offset;
    final nextSel = delta == 0
        ? sel
        : EditorSelection(
            base: EditorPosition(
              blockId: from.blockId,
              offset: isReversed ? nextEnd : from.offset,
            ),
            extent: EditorPosition(
              blockId: from.blockId,
              offset: isReversed ? from.offset : nextEnd,
            ),
          );
    final newBlocks = [..._blocks];
    newBlocks[i] = block.copyWith(content: content);
    _commit(
      newBlocks,
      nextSel,
      sealBeforeCommit: true,
      intent: const EditorStructureIntent('removeLink'),
      groupWithPrevious: false,
    );
    if (keepIrExpanded) {
      _reactivateIrBufferForSingleBlockSelection();
    }
    sealHistory();
  }

  /// 物化事务:把 [mark] 从样式区间还原为真实字面文本(投影显形的反向操作)。
  ///
  /// mark 摘除，mark.start 前插开定界符、mark.end 后插闭定界符(与序列化
  /// [markOpeningDelimiter]/[markClosingDelimiter] 单一真相)，文本变成普通可编辑
  /// 内容；单次 _commit 形成独立 undo 步。
  void materializeMarkAt(String blockId, MarkSpan mark, {int? caretOffset}) {
    if (_irBuffer != null) {
      _flushIrActiveBlockInternal(deactivate: true, notify: false);
    }
    final i = indexOfBlock(blockId);
    if (i < 0) return;
    final block = _blocks[i];
    if (block is! TextBlock) return;
    final content = block.content;
    if (!content.marks.contains(mark)) return;
    final opening = markOpeningDelimiter(mark);
    final closing = markClosingDelimiter(mark);
    if (opening.isEmpty && closing.isEmpty) return; // 覆盖不了的 kind
    if (documentBinding == null) sealHistory();
    // 摘掉目标 mark(其余 marks/atoms 原样),再插字面定界符
    var next = EditableTextContent(
      text: content.text,
      marks: [
        for (final m in content.marks)
          if (m != mark) m,
      ],
      atoms: content.atoms,
      softBreaks: content.softBreaks,
    );
    next = next.insert(mark.end, closing);
    next = next.insert(mark.start, opening);
    final caret =
        caretOffset?.clamp(0, next.length) ??
        mark.end + opening.length + closing.length;
    final newBlocks = [..._blocks];
    newBlocks[i] = block.copyWith(content: next);
    _commit(
      newBlocks,
      EditorSelection.collapsed(
        EditorPosition(blockId: blockId, offset: caret),
      ),
      sealBeforeCommit: true,
      intent: const EditorStructureIntent('materializeMarkAt'),
      groupWithPrevious: false,
    );
    sealHistory();
  }

  /// `![alt](src)` input rule:整段字面换成图片原子。
  void applyImageInputRule(
    String blockId, {
    required int start,
    required int end,
    required InlineNode image,
  }) {
    if (!_atomicEditActive) {
      return runAtomicEdit(
        () => applyImageInputRule(blockId, start: start, end: end, image: image),
      );
    }
    if (_irBuffer != null) {
      _flushIrActiveBlockInternal(deactivate: true, notify: false);
    }
    final i = indexOfBlock(blockId);
    if (i < 0) return;
    final block = _blocks[i];
    if (block is! TextBlock) return;
    if (end > block.content.length) return;
    final beforeEntry = _currentHistoryEntry;
    final revBefore = _docRevision;
    final content = block.content.delete(start, end).insertAtom(start, image);
    final newBlocks = [..._blocks];
    newBlocks[i] = block.copyWith(content: content);
    _commit(
      newBlocks,
      EditorSelection.collapsed(
        EditorPosition(blockId: blockId, offset: start + 1),
      ),
      intent: const EditorStructureIntent('applyImageInputRule'),
      groupWithPrevious: false,
    );
    if (_mode == EditorMode.ir) {
      _activateIrBufferForCurrentCollapsedSelection(notify: false);
    }
    _recordInputRuleUndo(before: beforeEntry, revisionBefore: revBefore);
  }

  /// `[文字](href)` / `[文字](href "title")` input rule:
  /// - 无 title 时保留锚文本与既有内外样式,仅删除定界符并施加 link mark；
  /// - 带 title 时在原子事务内删除字面区间并经 [insertAtom] 插入带
  ///   `editorLinkTitle` 的 [LinkRun]，保证单步 undo 与语义层无损保存。
  void applyLinkInputRule(
    String blockId, {
    required int start,
    required int end,
    required String label,
    required String href,
    String? title,
  }) {
    if (!_isSafeLinkHref(href)) return;
    if (!_atomicEditActive) {
      return runAtomicEdit(
        () => applyLinkInputRule(
          blockId,
          start: start,
          end: end,
          label: label,
          href: href,
          title: title,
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
    final labelStart = start + 1;
    final labelEnd = labelStart + label.length;
    if (start < 0 || end > block.content.length || labelEnd > end) return;
    bool hasInlineCodeOverlap(int rangeStart, int rangeEnd) {
      if (rangeStart >= rangeEnd) return false;
      return block.content.marks.any(
        (m) =>
            m.kind == MarkKind.inlineCode &&
            m.start < rangeEnd &&
            m.end > rangeStart,
      );
    }

    if (hasInlineCodeOverlap(start, labelStart) ||
        hasInlineCodeOverlap(labelEnd, end)) {
      return;
    }
    final matchesSyntax = block.content.text[start] == '[' &&
        block.content.text.substring(labelStart, labelEnd) == label;

    if (title != null) {
      final children = matchesSyntax
          ? block.content.slice(labelStart, labelEnd).toInlines()
          : <InlineNode>[TextRun(label)];
      runAtomicEdit(() {
        final idx = indexOfBlock(blockId);
        if (idx < 0) return;
        final beforeEntry = _currentHistoryEntry;
        final revBefore = _docRevision;
        final cur = _blocks[idx] as TextBlock;
        final nextBlocks = [..._blocks];
        nextBlocks[idx] = cur.copyWith(content: cur.content.delete(start, end));
        _commit(
          nextBlocks,
          EditorSelection.collapsed(
            EditorPosition(blockId: blockId, offset: start),
          ),
          sealBeforeCommit: true,
          intent: const EditorStructureIntent('deleteSelection'),
          groupWithPrevious: false,
        );
        insertAtom(
          LinkRun(
            href: href,
            children: children.isEmpty ? [TextRun(label)] : children,
            editorLinkTitle: title,
            editorLinkSource: (isAutoLink: false),
          ),
        );
        _recordInputRuleUndo(before: beforeEntry, revisionBefore: revBefore);
      });
      return;
    }

    final beforeEntry = _currentHistoryEntry;
    final revBefore = _docRevision;
    final content = (matchesSyntax
            ? block.content.delete(labelEnd, end).delete(start, labelStart)
            : block.content.delete(start, end).insert(start, label))
        .applyMark(
          start,
          start + label.length,
          MarkKind.link,
          attr: href,
          isAutoLink: false,
        );
    final newBlocks = [..._blocks];
    newBlocks[i] = block.copyWith(content: content);
    _commit(
      newBlocks,
      EditorSelection.collapsed(
        EditorPosition(blockId: blockId, offset: start + label.length),
      ),
      intent: const EditorStructureIntent('applyLinkInputRule'),
      groupWithPrevious: false,
    );
    if (_mode == EditorMode.ir) {
      _activateIrBufferForCurrentCollapsedSelection(notify: false);
    }
    sealHistory();
    _recordInputRuleUndo(before: beforeEntry, revisionBefore: revBefore);
  }

  /// `<https://...>` / `<user@example.com>` 尖括号自动链接 input rule：
  /// 校验安全协议与非代码区后，在原子事务内先删字面再经 [insertAtom]
  /// 写入 `editorAngleLink: true` 的 [LinkRun]，同时兼容无绑定与语义绑定。
  void applyAngleAutolinkInputRule(
    String blockId, {
    required int start,
    required int end,
    required String display,
    required String href,
  }) {
    if (display.isEmpty || !_isSafeLinkHref(href, allowRelative: false)) return;
    if (_irBuffer != null) {
      _flushIrActiveBlockInternal(deactivate: true, notify: false);
    }
    final i = indexOfBlock(blockId);
    if (i < 0) return;
    final block = _blocks[i];
    if (block is! TextBlock) return;
    if (start < 0 || end > block.content.length || start >= end) return;
    final overlapsCode = block.content.marks.any(
      (m) => m.kind == MarkKind.inlineCode && m.start < end && m.end > start,
    );
    if (overlapsCode) return;
    runAtomicEdit(() {
      final idx = indexOfBlock(blockId);
      if (idx < 0) return;
      final beforeEntry = _currentHistoryEntry;
      final revBefore = _docRevision;
      final cur = _blocks[idx] as TextBlock;
      final nextBlocks = [..._blocks];
      nextBlocks[idx] = cur.copyWith(content: cur.content.delete(start, end));
      _commit(
        nextBlocks,
        EditorSelection.collapsed(
          EditorPosition(blockId: blockId, offset: start),
        ),
        sealBeforeCommit: true,
        intent: const EditorStructureIntent('deleteSelection'),
        groupWithPrevious: false,
      );
      insertAtom(
        LinkRun(
          href: href,
          children: [TextRun(display)],
          editorAngleLink: true,
          editorLinkSource: (isAutoLink: false),
        ),
      );
      if (_mode == EditorMode.ir) {
        _activateIrBufferForCurrentCollapsedSelection(notify: false);
      }
      _recordInputRuleUndo(before: beforeEntry, revisionBefore: revBefore);
    });
  }

  /// 扫描 [blockId] 中 [boundaryOffset] 之前的当前词，若为安全裸 URL / 邮箱
  /// 则施加 `isAutoLink: true` 的 [MarkKind.link] 并提交。未命中返回 false。
  @override
  bool applyAutoLinkifyBeforeOffset(String blockId, int boundaryOffset) {
    if (_irBuffer != null && _irBuffer!.dirty) {
      _flushIrActiveBlockInternal(deactivate: false, notify: false);
    }
    final i = indexOfBlock(blockId);
    if (i < 0) return false;
    final block = _blocks[i];
    if (block is! TextBlock) return false;
    final text = block.content.text;
    if (boundaryOffset <= 0 || boundaryOffset > text.length) return false;

    bool isDelimiter(int cu) =>
        cu == 0x20 ||
        cu == 0x09 ||
        cu == 0x0A ||
        cu == 0x0D ||
        cu == 0x3000 ||
        cu == 0xFFFC;

    var tokenStart = boundaryOffset;
    while (tokenStart > 0 && !isDelimiter(text.codeUnitAt(tokenStart - 1))) {
      tokenStart--;
    }
    if (tokenStart >= boundaryOffset) return false;

    var linkStart = tokenStart;
    while (linkStart < boundaryOffset &&
        _autoLinkLeadingWrappers.contains(text[linkStart])) {
      // 跳过括号前确认不是 Markdown `[label](url)` 形态
      if (text[linkStart] == '(' &&
          linkStart > 0 &&
          text[linkStart - 1] == ']') {
        return false;
      }
      linkStart++;
    }
    if (linkStart > 0) {
      final prevChar = text[linkStart - 1];
      if (prevChar == '`' || prevChar == '<') return false;
      if (prevChar == '(' && linkStart >= 2 && text[linkStart - 2] == ']') {
        return false;
      }
    }

    var linkEnd = boundaryOffset;
    while (linkEnd > linkStart) {
      final tail = text[linkEnd - 1];
      if (!_autoLinkTrailingPunct.contains(tail)) break;
      if (tail == ')') {
        final slice = text.substring(linkStart, linkEnd);
        final opens = '('.allMatches(slice).length;
        final closes = ')'.allMatches(slice).length;
        if (closes <= opens) break;
      }
      linkEnd--;
    }
    if (linkEnd <= linkStart) return false;

    for (final atomOffset in block.content.atoms.keys) {
      if (atomOffset >= linkStart && atomOffset < linkEnd) return false;
    }
    final overlapsProtected = block.content.marks.any(
      (m) =>
          (m.kind == MarkKind.inlineCode || m.kind == MarkKind.link) &&
          m.start < linkEnd &&
          m.end > linkStart,
    );
    if (overlapsProtected) return false;

    final candidate = text.substring(linkStart, linkEnd);
    String? href;
    if (_autoHttpUrlRe.hasMatch(candidate)) {
      final uri = Uri.tryParse(candidate);
      if (uri != null &&
          uri.host.isNotEmpty &&
          (uri.host.contains('.') || uri.host.toLowerCase() == 'localhost')) {
        href = candidate;
      }
    } else if (_autoWwwUrlRe.hasMatch(candidate)) {
      // 裸 www. 默认补全 http:// 协议前缀。
      href = 'http://$candidate';
    } else if (_autoEmailRe.hasMatch(candidate)) {
      href = 'mailto:$candidate';
    }
    if (href == null || !_isSafeLinkHref(href, allowRelative: false)) {
      return false;
    }

    final wasNestedAtomic = _atomicEditActive;
    bool commitAutoLink() {
      if (_irBuffer != null && _irBuffer!.blockId == blockId) {
        _flushIrActiveBlockInternal(deactivate: true, notify: false);
      }
      if (!wasNestedAtomic && documentBinding == null) {
        sealHistory();
      }
      final beforeEntry = _currentHistoryEntry;
      final revBefore = _docRevision;
      final cur = _blocks[i] as TextBlock;
      final newBlocks = [..._blocks];
      newBlocks[i] = cur.copyWith(
        content: cur.content.applyMark(
          linkStart,
          linkEnd,
          MarkKind.link,
          attr: href,
          isAutoLink: true,
        ),
      );
      _commit(
        newBlocks,
        _selection,
        sealBeforeCommit: true,
        intent: const EditorStructureIntent('applyLink'),
        groupWithPrevious: false,
      );
      if (_mode == EditorMode.ir) {
        _activateIrBufferForCurrentCollapsedSelection(notify: false);
      }
      if (!wasNestedAtomic) {
        sealHistory();
      }
      _recordInputRuleUndo(before: beforeEntry, revisionBefore: revBefore);
      return true;
    }

    if (!wasNestedAtomic) {
      return runAtomicEdit(commitAutoLink);
    }
    return commitAutoLink();
  }

  /// 选中单块非空文本时粘贴单个合法安全 URL（`http(s)://` / `mailto:`），
  /// 直接将选区包装为超链接而不是替换文本；不满足条件返回 false 交由常规粘贴处理。
  bool tryPasteUrlOverSelection(String text) {
    final sel = _selection;
    if (sel == null || sel.isCollapsed || !sel.isSingleBlock) return false;
    if (_isSingleImageAtomSelection(sel)) return false;
    final norm = normalizedSelection();
    if (norm == null) return false;
    final (from, to) = norm;
    final block = textBlockById(from.blockId);
    if (block == null || from.offset >= to.offset) return false;
    final overlapsCode = block.content.marks.any(
      (m) =>
          m.kind == MarkKind.inlineCode &&
          m.start < to.offset &&
          m.end > from.offset,
    );
    if (overlapsCode) return false;
    final trimmed = text.trim();
    if (!_pasteSingleUrlRe.hasMatch(trimmed) ||
        !_isSafeLinkHref(trimmed, allowRelative: false)) {
      return false;
    }
    final uri = Uri.tryParse(trimmed);
    if (uri == null) return false;
    final scheme = uri.scheme.toLowerCase();
    if ((scheme == 'http' || scheme == 'https') && uri.host.isEmpty) {
      return false;
    }
    if (scheme == 'mailto' && !uri.path.contains('@')) {
      return false;
    }
    applyLink(trimmed);
    return true;
  }

  /// 行内规则应用:`[matchStart, matchStart+delim+content+delim)` 区间,
  /// 删两侧定界符、对内容施加 [kind],光标落内容尾。独立 undo 步。
  void applyInlineInputRule(
    String blockId, {
    required int matchStart,
    required int delimLength,
    required int contentLength,
    required MarkKind kind,

    /// 光标落在内容尾(默认,对应"刚打完闭定界符")还是内容首。
    bool caretAtEnd = true,

    /// 开定界符长度(不传则同 [delimLength],对称定界符如 `**`/`~~`)。
    int? openLength,

    /// mark 附加值(color/size 的色值/百分比),同 [MarkSpan.attr]。
    String? attr,

    /// WYSIWYG 闭定界符收尾时自动退出当前 [kind]，使后续打字自然回到正文；
    /// 填内容与 `inlineCode` 传 false 保持样式延续。
    bool exitMarkAtEnd = false,
  }) {
    if (_irBuffer != null) {
      _flushIrActiveBlockInternal(deactivate: true, notify: false);
    }
    final i = indexOfBlock(blockId);
    if (i < 0) return;
    final block = _blocks[i];
    if (block is! TextBlock) return;
    final openLen = openLength ?? delimLength;
    final contentStart = matchStart + openLen;
    final contentEnd = contentStart + contentLength;
    final matchEnd = contentEnd + delimLength;
    if (matchEnd > block.content.length) return;
    final beforeEntry = _currentHistoryEntry;
    final revBefore = _docRevision;

    // 先删尾定界符再删头(避免偏移平移),再对留下的内容区间加 mark
    var content = block.content
        .delete(contentEnd, matchEnd)
        .delete(matchStart, contentStart);
    content = content.applyMark(
      matchStart,
      matchStart + contentLength,
      kind,
      attr: attr,
    );
    final newBlocks = [..._blocks];
    newBlocks[i] = block.copyWith(content: content);
    final caretOffset = caretAtEnd ? matchStart + contentLength : matchStart;
    _commit(
      newBlocks,
      EditorSelection.collapsed(
        EditorPosition(blockId: blockId, offset: caretOffset),
      ),
      intent: const EditorStructureIntent('applyInlineInputRule'),
      groupWithPrevious: false,
    );
    _recordInputRuleUndo(before: beforeEntry, revisionBefore: revBefore);
    if (exitMarkAtEnd && caretAtEnd && _mode == EditorMode.wysiwyg) {
      final remaining = {...content.marksAt(caretOffset)}..remove(kind);
      _pendingMarks = remaining;
      _pendingAnchor = EditorPosition(blockId: blockId, offset: caretOffset);
      _pendingConsumedInComposing = false;
      _pendingClearAttrMarks = false;
      notifyListeners();
    }
    sealHistory();
  }
}
