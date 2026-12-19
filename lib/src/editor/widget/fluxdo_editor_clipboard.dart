/// 剪贴板复制/剪切/粘贴、跨块纯文本与语义富粘贴桥接及代码/分隔线快捷插入。
part of 'fluxdo_editor.dart';

/// 内容操作句柄：将作用于正文内容的命令（剪贴板/全选/撤销重做/对象选区）暴露给宿主。
///
/// 编辑器未挂载时所有方法静默无操作，属性查询返回安全默认值。
class FluxdoEditorContentActions {
  _FluxdoEditorState? _state;

  /// 编辑器是否已挂载可用。
  bool get isAttached => _state?.mounted ?? false;

  EditorState? get _editorState => _state?.widget.state;

  bool get canUndo => _editorState?.canUndo ?? false;
  bool get canRedo => _editorState?.canRedo ?? false;

  /// 当前是否存在非折叠选区。
  bool get hasSelection {
    final sel = _editorState?.selection;
    return sel != null && !sel.isCollapsed;
  }

  /// 当前是否存在处于内联编辑态的复合块（代码块 / 表格等）。
  bool get hasActivePendingInlineEdit =>
      _state?._hasActivePendingInlineEdit ?? false;

  /// 当前是否存在编辑器内部的局部 Esc 目标（活跃内联编辑块或对象选中态）。
  bool get hasLocalEscapeTarget {
    final state = _state;
    if (state == null || !state.mounted) return false;
    return state._hasActivePendingInlineEdit ||
        state._explicitObjectTarget != null ||
        state._gridImageSel != null ||
        state._computeObjectSelection() != null;
  }

  /// 同步提交所有活跃内联编辑。
  bool commitPendingInlineEdits() =>
      _state?._commitPendingInlineEdits() ?? false;

  /// 异步提交所有活跃内联编辑。
  Future<bool> commitPendingInlineEditsAsync() async =>
      await _state?._commitPendingInlineEditsAsync() ?? false;

  void undo() {
    final s = _editorState;
    if (s == null) return;
    _state?._commitPendingInlineEdits();
    s.sealHistory();
    s.undo();
    _state?._syncImeIfFocused(show: false);
  }

  void redo() {
    final s = _editorState;
    if (s == null) return;
    _state?._commitPendingInlineEdits();
    s.redo();
    _state?._syncImeIfFocused(show: false);
  }

  void selectAll() {
    _editorState?.selectAll();
  }

  /// 复用内核字素移动与真实行布局进行水平光标移动。
  void moveHorizontal(int direction, {required bool extend}) {
    _editorState?.moveCaretHorizontal(direction, extend: extend);
    _state?._syncImeIfFocused(show: false);
  }

  void moveVertical(int direction, {required bool extend}) {
    _state?._moveCaretVertical(direction, extend: extend);
    _state?._syncImeIfFocused(show: false);
  }

  void copy() => _state?._clipboardCopy();

  void cut() => _state?._clipboardCut();

  void paste() => _state?._clipboardPaste();

  void selectObject(EditorObjectTarget target, {bool showMenu = false}) {
    _state?._selectObject(target);
    if (showMenu) _state?._requestObjectMenu();
  }

  /// 按全局鼠标位置打开对象菜单。
  void showObjectMenuAt(Offset position) => _state?._onSecondaryTapUp(
    TapUpDetails(globalPosition: position, kind: PointerDeviceKind.mouse),
    objectsOnly: true,
  );

  /// 按需测量当前可视绘制区域的全局矩形集合。
  List<Rect> visibleContentRects() =>
      _state?._visiblePaintedRects() ?? const [];

  Rect? visibleViewportRect() => _state?._visibleViewportRect();

  EditorObjectSelection? get objectSelection =>
      _state?._computeObjectSelection();

  void continueAfterDocument() => _state?._continueAfterDocument();

  /// 供宿主把行内编辑浮层定位在编号或徽标旁。
  Rect? atomBounds(String blockId, int offset) =>
      _state?._atomBounds(blockId, offset);

  /// 返回目标对象所在外层块/容器的全局边界矩形。
  Rect? objectBounds(EditorObjectTarget target) {
    final state = _state;
    if (state == null) return null;
    final object = resolveEditorObject(state.widget.state, target);
    if (object == null) return null;
    final key = target is EditorContainerTarget
        ? state._containerKeys[(target.groupId, object.blocks.first.id)]
        : state._blockKeys[target.blockId];
    return state._objectRect(key);
  }

  /// 桌面悬停辅助的只读块/容器命中测试，不改变选区、焦点或文档版本。
  EditorObjectSelection? blockAt(Offset position, {double leadingSlop = 0}) =>
      _state?._blockAt(position, leadingSlop: leadingSlop);

  void clearObjectSelection({bool clearEditorSelection = true}) {
    _state?._explicitObjectTarget = null;
    _state?._setGridImageSelection(null);
    if (clearEditorSelection) {
      _editorState?.updateSelection(null);
    }
    _state?._syncImeIfFocused(show: false);
  }
}

extension _FluxdoEditorClipboard on _FluxdoEditorState {
  /// macOS AppKit selector 快捷键桥接（与按键事件路径幂等）。
  bool _onImeSelector(String name) {
    switch (name) {
      case 'selectAll:':
        widget.state.selectAll();
        return true;
      case 'copy:':
        _clipboardCopy();
        return true;
      case 'cut:':
        _clipboardCut();
        return true;
      case 'paste:':
        _clipboardPaste();
        return true;
    }
    return false;
  }

  /// 复制当前选区为 Markdown 并写入系统剪贴板。
  void _clipboardCopy() {
    final md = widget.state.copySelectionAsMarkdown();
    if (md.isEmpty) return;
    Clipboard.setData(ClipboardData(text: md));
  }

  /// 剪切当前选区为 Markdown 写入系统剪贴板并删除选区内容。
  void _clipboardCut() {
    final md = widget.state.copySelectionAsMarkdown();
    if (md.isEmpty) return;
    Clipboard.setData(ClipboardData(text: md));
    widget.state.deleteSelection();
    _syncImeIfFocused(show: false);
  }

  /// 输入规则命中分隔线时经语义或 Markdown 导入器插入分隔线孤岛。
  Future<void> _insertHorizontalRule(String blockId) async {
    if (widget.semanticMarkdownInserter != null) {
      await _insertSemanticRule('---', widget.state.selection);
      return;
    }
    final importer = widget.markdownImporter;
    if (importer == null) return;
    List<EditorBlock>? frag;
    try {
      frag = await importer('---');
    } catch (_) {
      return;
    }
    if (!mounted || frag == null || frag.isEmpty) return;
    widget.state.pasteBlocks(frag);
    _syncImeIfFocused(show: false);
  }

  /// 输入规则命中 `[!type] ` 时向宿主征集完整内容后一次性插入提示框孤岛。
  Future<void> _insertCalloutFromTyping(String blockId) async {
    final type = widget.state.pendingCalloutType;
    widget.state.pendingCalloutType = null;
    final trigger = widget.onCalloutTypeTrigger;
    final importer = widget.markdownImporter;
    final semantic = widget.semanticMarkdownInserter;
    final selection = widget.state.selection;
    final revision = widget.state.docRevision;
    if (trigger == null ||
        (importer == null && semantic == null) ||
        type == null ||
        type.isEmpty) {
      return;
    }
    final markdown = await trigger(type);
    if (!mounted || markdown == null || markdown.isEmpty) return;
    if (semantic != null) {
      if (revision != widget.state.docRevision ||
          selection != widget.state.selection) {
        return;
      }
      await _insertSemanticRule(markdown, selection);
      return;
    }
    List<EditorBlock>? frag;
    try {
      frag = await importer!(markdown);
    } catch (_) {
      return;
    }
    if (!mounted || frag == null || frag.isEmpty) return;
    widget.state.pasteBlocks(frag);
    _syncImeIfFocused(show: false);
  }

  /// 规则生成的源码经同一语义入口插入，失败时保留源码纯文本兜底。
  Future<void> _insertSemanticRule(
    String markdown,
    EditorSelection? selection,
  ) async {
    final revision = widget.state.docRevision;
    if (await _trySemanticMarkdown(markdown, selection)) return;
    if (!mounted ||
        revision != widget.state.docRevision ||
        selection != widget.state.selection) {
      return;
    }
    List<EditorBlock>? fragment;
    try {
      fragment = await widget.markdownImporter?.call(markdown);
    } catch (_) {}
    if (!mounted ||
        revision != widget.state.docRevision ||
        selection != widget.state.selection) {
      return;
    }
    if (fragment != null && fragment.isNotEmpty) {
      widget.state.pasteBlocks(fragment);
    } else {
      widget.state.pastePlainText(markdown);
    }
    _syncImeIfFocused(show: false);
  }

  Future<bool> _trySemanticMarkdown(
    String markdown,
    EditorSelection? selection,
  ) async {
    try {
      final consumed =
          await widget.semanticMarkdownInserter?.call(markdown, selection) ??
          false;
      if (consumed) _syncImeIfFocused(show: false);
      return consumed;
    } catch (_) {
      return false;
    }
  }

  Future<void> _clipboardPaste() async {
    final ticket = ++_pasteTicket;
    final selection = widget.state.selection;
    final revision = widget.state.docRevision;
    final semantic =
        widget.semanticMarkdownInserter != null ||
        widget.semanticRichPasteInserter != null;
    bool valid() =>
        mounted &&
        ticket == _pasteTicket &&
        (!semantic ||
            (revision == widget.state.docRevision &&
                selection == widget.state.selection));
    final semanticRich = widget.semanticRichPasteInserter;
    // 在首个 await 前同步调用，便于宿主立即建立语义书签。
    if (semanticRich != null) {
      try {
        if (await semanticRich(selection)) {
          _syncImeIfFocused(show: false);
          return;
        }
      } catch (_) {}
      if (!valid()) return;
    }

    // 富格式粘贴优先，落空或异常时自动降级到纯文本/Markdown 路径。
    final rich = widget.richPasteImporter;
    if (rich != null) {
      List<EditorBlock>? frag;
      try {
        frag = await rich();
      } catch (_) {
        frag = null;
      }
      if (!valid()) return;
      if (frag != null && frag.isNotEmpty) {
        widget.state.pasteBlocks(frag);
        _syncImeIfFocused(show: false);
        return;
      }
    }

    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text;
    if (text == null || text.isEmpty) return;
    if (!valid()) return;

    if (widget.semanticMarkdownInserter != null) {
      if (await _trySemanticMarkdown(text, selection)) return;
      if (!valid()) return;
    }
    final importer = widget.markdownImporter;
    List<EditorBlock>? fragment;
    if (importer != null) {
      try {
        fragment = await importer(text);
      } catch (_) {
        fragment = null;
      }
      if (!valid()) return;
    }

    if (fragment != null && fragment.isNotEmpty) {
      widget.state.pasteBlocks(fragment);
    } else {
      widget.state.pastePlainText(text);
    }
    _syncImeIfFocused(show: false);
  }

  Future<void> _clipboardPastePlainText() async {
    final handler = widget.onPastePlainText;
    if (handler != null) {
      await handler();
      if (!mounted) return;
      _syncImeIfFocused(show: false);
      return;
    }
    final targetState = widget.state;
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text;
    if (!mounted ||
        widget.state != targetState ||
        text == null ||
        text.isEmpty) {
      return;
    }
    targetState.insertText(text);
    _syncImeIfFocused(show: false);
  }

  /// 上下文代码格式化（Cmd/Ctrl+E）：
  /// - 空选区且位于空顶层普通段 → 插入代码块；
  /// - 非折叠选区跨多块或含换行 → 将纯文本包裹为围栏代码块；
  /// - 其余情况 → 切换 `inlineCode` 行内代码样式。
  Future<void> _formatCodeFromShortcut() async {
    final sel = widget.state.selection;
    if (sel == null) return;
    final canInsertCodeBlock =
        widget.semanticMarkdownInserter != null ||
        widget.markdownImporter != null;
    if (canInsertCodeBlock) {
      if (sel.isCollapsed) {
        final block = _displayTextBlockById(sel.extent.blockId);
        if (block != null &&
            block.isParagraph &&
            block.content.text.isEmpty &&
            block.containers.isEmpty) {
          await _insertCodeBlockFence('');
          return;
        }
      } else {
        final isMultiBlock = !sel.isSingleBlock;
        final block = isMultiBlock
            ? null
            : _displayTextBlockById(sel.extent.blockId);
        final selectedText = isMultiBlock
            ? _extractSelectedPlainText()
            : block == null
            ? ''
            : block.content.text.substring(
                math.min(sel.base.offset, sel.extent.offset),
                math.max(sel.base.offset, sel.extent.offset),
              );
        if (isMultiBlock || selectedText.contains('\n')) {
          await _insertCodeBlockFence(selectedText);
          return;
        }
      }
    }
    widget.state.toggleMark(MarkKind.inlineCode);
    _syncImeIfFocused(show: false);
  }

  String _extractSelectedPlainText() {
    final norm = widget.state.normalizedSelection();
    if (norm == null) return '';
    final (from, to) = norm;
    final startIdx = widget.state.indexOfBlock(from.blockId);
    final endIdx = widget.state.indexOfBlock(to.blockId);
    if (startIdx < 0 || endIdx < 0) return '';
    final parts = <String>[];
    for (var i = startIdx; i <= endIdx; i++) {
      final b = widget.state.blocks[i];
      if (b is! TextBlock) continue;
      final t = widget.state.displayBlockFor(b).content.text;
      final s = i == startIdx ? from.offset.clamp(0, t.length) : 0;
      final e = i == endIdx ? to.offset.clamp(s, t.length) : t.length;
      parts.add(t.substring(s, e));
    }
    return parts.join('\n\n');
  }

  Future<void> _insertCodeBlockFence(String code) async {
    final sanitized = EditableTextContent.sanitizeText(code);
    var fenceLen = 3;
    for (final m in RegExp(r'`+').allMatches(sanitized)) {
      if (m.group(0)!.length >= fenceLen) {
        fenceLen = m.group(0)!.length + 1;
      }
    }
    final fence = '`' * fenceLen;
    final markdown = '$fence\n$sanitized\n$fence';
    final targetState = widget.state;
    final sel = targetState.selection;
    if (widget.semanticMarkdownInserter != null) {
      await _insertSemanticRule(markdown, sel);
      return;
    }
    final importer = widget.markdownImporter;
    if (importer == null) return;
    List<EditorBlock>? frag;
    try {
      frag = await importer(markdown);
    } catch (_) {
      return;
    }
    if (!mounted ||
        widget.state != targetState ||
        frag == null ||
        frag.isEmpty) {
      return;
    }
    targetState.pasteBlocks(frag);
    _syncImeIfFocused(show: false);
  }

  void _insertHorizontalRuleFromShortcut() {
    final sel = widget.state.selection;
    if (sel == null) return;
    if (widget.semanticMarkdownInserter == null &&
        widget.markdownImporter == null) {
      return;
    }
    _insertHorizontalRule(sel.extent.blockId);
  }
}
