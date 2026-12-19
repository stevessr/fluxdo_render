part of 'semantic_editor.dart';

/// 显式操作只认整根节点边界；不猜测容器拆分或跨节点文本拼接。
int _rootBoundary(SemanticEditorProjection p, int boundary) {
  if (boundary < 0 || boundary > p._blocks.length) {
    throw RangeError.range(boundary, 0, p._blocks.length, 'boundary');
  }
  final paths = p._blocks.map((b) => p._paths[b.id]).toList();
  int root(String path) => int.parse(path.split('/')[1]);
  if (boundary == 0) return 0;
  if (boundary == paths.length || paths[boundary] == null) {
    return p.source.content.length;
  }
  final right = root(paths[boundary]!);
  if (paths[boundary - 1] != null && root(paths[boundary - 1]!) == right) {
    throw const SemanticEditorUnsupported('片段操作仅支持整根节点边界，不支持容器内拆分或跨节点文本拼接');
  }
  return right;
}

EditorBlock _fragmentBlockId(
  EditorBlock block,
  String id,
  List<ContainerFrame>? frames,
) => switch (block) {
  TextBlock b => TextBlock(
    id: id,
    content: b.content,
    kind: b.kind,
    headingLevel: b.headingLevel,
    ordered: b.ordered,
    depth: b.depth,
    listStart: b.listStart,
    listLoose: b.listLoose,
    containers: frames ?? b.containers,
  ),
  IslandBlock b => IslandBlock(
    id: id,
    node: b.node,
    containers: frames ?? b.containers,
  ),
};

void _seedReusableFrames(
  Map<String, ContainerFrame> frames,
  EditorBlock generated,
  EditorBlock? prior,
) {
  if (prior == null) return;
  for (
    var i = 0;
    i < generated.containers.length && i < prior.containers.length;
    i++
  ) {
    if (generated.containers[i].runtimeType == prior.containers[i].runtimeType) {
      frames.putIfAbsent(
        generated.containers[i].groupId,
        () => prior.containers[i],
      );
    }
  }
}

List<ContainerFrame>? _mapGeneratedFrames(
  Map<String, ContainerFrame> frames,
  EditorBlock generated,
  EditorBlock? prior,
) {
  if (generated.containers.isEmpty) return null;
  return [
    for (var i = 0; i < generated.containers.length; i++)
      frames.putIfAbsent(
        generated.containers[i].groupId,
        () => prior != null &&
                i < prior.containers.length &&
                generated.containers[i].runtimeType ==
                    prior.containers[i].runtimeType
            ? prior.containers[i]
            : _fragmentFrameId(generated.containers[i], nextFrameGroupId()),
      ),
  ];
}

ContainerFrame _fragmentFrameId(ContainerFrame frame, String id) =>
    switch (frame) {
      QuoteFrame() => QuoteFrame(groupId: id, aiGenerated: frame.aiGenerated),
      QuoteCardFrame f => QuoteCardFrame(
        aiGenerated: f.aiGenerated,
        groupId: id,
        username: f.username,
        displayName: f.displayName,
        postNumber: f.postNumber,
        topicId: f.topicId,
        full: f.full,
      ),
      DetailsFrame f => DetailsFrame(
        aiGenerated: f.aiGenerated,
        groupId: id,
        summary: f.summary,
        open: f.open,
      ),
      TocFrame() => TocFrame(groupId: id),
      ExcerptFrame() => ExcerptFrame(groupId: id),
      SpoilerFrame() => SpoilerFrame(groupId: id),
      CalloutFrame f => CalloutFrame(
        groupId: id,
        kind: f.kind,
        typeRaw: f.typeRaw,
        title: f.title,
        foldable: f.foldable,
      ),
    };

int _fragmentId = 0;

/// 若 [node] 为标题、列表或普通引用且最末落点是可直接续写的可编辑文本叶节点，
/// 返回该叶子节点供粘贴后直接落光标；孤岛及卡片容器（details/quote/spoiler/callout）
/// 返回 null 以保留尾随逃生空段。
SemanticNode? _lastDirectTextLeafForPaste(SemanticNode node) {
  if (node.type == 'heading') {
    return SemanticEditorProjection._inline(node) == null ? null : node;
  }
  if (node.type == 'bullet_list' ||
      node.type == 'ordered_list' ||
      node.type == 'blockquote') {
    return _lastEditableLeafInside(node);
  }
  return null;
}

SemanticNode? _lastEditableLeafInside(SemanticNode node) {
  if (node.content.isEmpty) return null;
  final last = node.content.last;
  if (last.type == 'paragraph' || last.type == 'heading') {
    return SemanticEditorProjection._inline(last) == null ? null : last;
  }
  if (last.type == 'list_item' ||
      last.type == 'bullet_list' ||
      last.type == 'ordered_list' ||
      last.type == 'blockquote') {
    return _lastEditableLeafInside(last);
  }
  return null;
}

/// 由明确的节点替换范围产生来源映射，而不是从任意新扁平块推测来源。
SemanticEditorProjection _fragmentPlan(
  SemanticEditorProjection previous,
  int start,
  int end,
  List<SemanticNode> inserted,
) {
  final tree = previous.source.copy(
    content: [
      ...previous.source.content.take(start),
      ...inserted,
      ...previous.source.content.skip(end),
    ],
  );
  final projected = SemanticEditorProjection.project(tree);
  final result = SemanticEditorProjection._(tree);
  final oldByPath = {
    for (final b in previous._blocks)
      if (previous._paths[b.id] != null) previous._paths[b.id]!: b,
  };
  final frames = <String, ContainerFrame>{};
  final entries =
      <(EditorBlock generated, String? path, EditorBlock? old, String id)>[];
  for (final generated in projected._blocks) {
    final path = projected._paths[generated.id];
    String? oldPath;
    if (path != null) {
      final pieces = path.split('/');
      final root = int.parse(pieces[1]);
      if (root < start || root >= start + inserted.length) {
        pieces[1] =
            '${root < start ? root : root - inserted.length + end - start}';
        oldPath = pieces.join('/');
      }
    }
    final old = path == null
        ? previous._blocks
              .where((b) => !previous._paths.containsKey(b.id))
              .firstOrNull
        : oldByPath[oldPath];
    final id = old?.id ?? 'semantic_fragment_${_fragmentId++}';
    _seedReusableFrames(frames, generated, old);
    entries.add((generated, path, old, id));
  }
  for (final (generated, path, old, id) in entries) {
    final mappedFrames = _mapGeneratedFrames(frames, generated, old);
    // 未改来源复用原块，尤其不能因路径变化重建不透明岛的内部 node id。
    result._blocks.add(old ?? _fragmentBlockId(generated, id, mappedFrames));
    if (path != null) {
      result._paths[id] = path;
      result._sources[id] = projected._sources[generated.id]!;
    }
  }
  result._transients.addAll(previous._transients);
  _validateTransients(previous, result.blocks);
  return result;
}

/// 独立片段都从 0 编号。先分配文档内唯一的编号和标签，
/// 再把引用插到光标处、定义合并到文末，避免拆开正文或串用旧定义。
(List<SemanticNode>, SemanticNode?) _prepareFootnotes(
  SemanticNode document,
  SemanticNode fragment,
) {
  final body = [...fragment.content];
  final section = body.where((n) => n.type == 'footnote_block').firstOrNull;
  if (section == null) return (body, null);
  body.remove(section);
  final used = <String>{};
  var next = 0;
  for (final root in document.content.where(
    (n) => n.type == 'footnote_block',
  )) {
    for (final note in root.content) {
      final id = note.attrs['id'] as int;
      if (id >= next) next = id + 1;
      used.add((note.attrs['label'] ?? id + 1).toString());
    }
  }
  final mapping = <int, (int, String?)>{};
  for (final note in section.content) {
    final original = note.attrs['id'] as int;
    final id = next++;
    final label = note.attrs['label'] as String?;
    var candidate = label ?? '${id + 1}';
    var suffix = id + 1;
    while (!used.add(candidate)) {
      candidate = label == null ? '${++suffix}' : '$label-${++suffix}';
    }
    mapping[original] = (
      id,
      label == null && candidate == '${id + 1}' ? null : candidate,
    );
  }
  SemanticNode remap(SemanticNode node) {
    final children = node.content.map(remap).toList();
    if (node.type == 'footnote' || node.type == 'footnote_ref') {
      final pair = mapping[node.attrs['id']];
      if (pair != null) {
        final attrs = {...node.attrs, 'id': pair.$1};
        if (pair.$2 == null) {
          attrs.remove('label');
        } else {
          attrs['label'] = pair.$2;
        }
        return node.copy(attrs: attrs, content: children);
      }
    }
    return listEquals(children, node.content)
        ? node
        : node.copy(content: children);
  }

  return (body.map(remap).toList(), remap(section));
}

/// 构造独立脚注片段，插入时按目标文档已有的引用重新分配编号。
SemanticNode footnoteFragment(List<SemanticNode> blocks) {
  const id = {'id': 0};
  return SemanticNode(
    'doc',
    content: [
      SemanticNode(
        'paragraph',
        content: [SemanticNode('footnote_ref', attrs: id)],
      ),
      SemanticNode(
        'footnote_block',
        content: [SemanticNode('footnote', attrs: id, content: blocks)],
      ),
    ],
  );
}

/// 此扩展提供节点级片段操作；不接受 Markdown 或扁平块作为新节点来源。
extension SemanticFragmentOperations on SemanticEditorSession {
  SemanticEditorProjection get _currentProjection =>
      editor.documentBindingState as SemanticEditorProjection;

  /// 直接裁剪原语义树，保留手动输入的强调、代码与链接，不重新解析整篇文档。
  bool convertTypedFootnote(EditorSelection range) {
    final folded = editor.toFoldedSelection(range);
    final block = _currentProjection._sources[folded.base.blockId];
    if (!folded.isSingleBlock || block == null ||
        folded.extent.offset - folded.base.offset <= 3) {
      return false;
    }
    final body = _sliceSemanticInline(
      block,
      folded.base.offset + 2,
      folded.extent.offset - 1,
    );
    if (body.isEmpty || body.any((n) => n.type == 'footnote_ref')) return false;
    insertFragmentAtSelection(
      footnoteFragment([SemanticNode('paragraph', content: body)]),
      selection: range,
    );
    return true;
  }

  /// 只在目标定义仍存在且未被编辑时替换脚注，不影响其他条目和引用。
  bool editFootnote(SemanticNode previous, SemanticNode paragraph) =>
      paragraph.type == 'paragraph' &&
      editFootnoteContent(previous, [paragraph]);

  bool editFootnoteContent(SemanticNode previous, List<SemanticNode> blocks) {
    if (previous.type != 'footnote' ||
        blocks.isEmpty ||
        blocks.any((n) => n.type == 'footnote_block')) {
      return false;
    }
    final p = _currentProjection;
    for (final entry in p._sources.entries) {
      final section = entry.value;
      if (section.type != 'footnote_block' ||
          !section.content.contains(previous)) {
        continue;
      }
      final updated = section.copy(
        content: [
          for (final note in section.content)
            if (identical(note, previous))
              note.copy(content: blocks)
            else
              note,
        ],
      );
      return replaceBlockWithNode(entry.key, updated);
    }
    return false;
  }

  /// 光标处插入可信树片段；保留原始 inline attrs 和容器，不经 Markdown。
  void insertFragmentAtSelection(
    SemanticNode fragmentDoc, {
    EditorSelection? selection,
  }) {
    if (fragmentDoc.type != 'doc') {
      throw const SemanticEditorUnsupported('片段根节点必须是 doc');
    }
    if (fragmentDoc.content.isEmpty) return;
    editor.runAtomicEdit(() {
      if (selection != null) editor.updateSelection(selection);
      if (editor.selection == null) return;
      if (!editor.selection!.isCollapsed) editor.deleteSelection();
      final (plan, target) = _selectionFragmentPlan(fragmentDoc);
      _applyFragmentPlan(plan);
      if (target != null) {
        editor.updateSelection(EditorSelection.collapsed(target));
      }
    });
  }

  /// 只构造计划，调用者可在发布前添加 transient 授权。
  /// 调用前须在 atomic edit 内处理非折叠选区。
  (SemanticEditorProjection, EditorPosition?) _selectionFragmentPlan(
    SemanticNode fragmentDoc, {
    bool mergeParagraphs = true,
  }) {
    final p = _currentProjection;
    // IR 模式下编辑器选区与块内容可能处于物化态，须先经 E1 API 折算为折叠态坐标
    // 并按投影快照的折叠态块长切分，避免偏位或越界。
    final caret = editor.toFoldedPosition(editor.selection!.extent);
    final projectedBlock =
        p._blocks.where((b) => b.id == caret.blockId).firstOrNull;
    final block = projectedBlock ?? editor.blockById(caret.blockId);
    final original = p._sources[caret.blockId];
    final path = p._paths[caret.blockId];
    final (inserted, notes) = _prepareFootnotes(p.source, fragmentDoc);
    if (inserted.isEmpty) {
      throw const SemanticEditorUnsupported('片段缺少脚注正文');
    }
    var caretNode = inserted.last;
    var caretOffset = 0;
    if (block is TextBlock) {
      final base = original ?? SemanticNode('paragraph');
      final foldedLen = original == null
          ? 0
          : (projectedBlock is TextBlock
              ? projectedBlock.content.length
              : (SemanticEditorProjection._inline(original)?.length ?? 0));
      final offset = caret.offset.clamp(0, foldedLen);
      final head = base.copy(content: _sliceSemanticInline(base, 0, offset));
      final tail = base.copy(
        content: _sliceSemanticInline(base, offset, foldedLen),
      );
      final first = inserted.first;
      final last = inserted.last;
      final mergeFirst =
          mergeParagraphs &&
          first.type == 'paragraph' &&
          first.attrs.isEmpty &&
          first.marks.isEmpty;
      final mergeLast =
          mergeParagraphs &&
          last.type == 'paragraph' &&
          last.attrs.isEmpty &&
          last.marks.isEmpty;
      if (inserted.length == 1 && mergeFirst) {
        caretOffset =
            offset + (SemanticEditorProjection._inline(first)?.length ?? 0);
        caretNode = base.copy(
          content: [...head.content, ...first.content, ...tail.content],
        );
        inserted[0] = caretNode;
      } else {
        if (mergeFirst) {
          inserted[0] = head.copy(content: [...head.content, ...first.content]);
        } else if (head.content.isNotEmpty) {
          inserted.insert(0, head);
        }
        if (mergeLast) {
          caretOffset = SemanticEditorProjection._inline(last)?.length ?? 0;
          caretNode = tail.copy(content: [...last.content, ...tail.content]);
          inserted[inserted.length - 1] = caretNode;
        } else {
          // 顶层无残余普通段粘贴标题/列表/普通引用时，不额外制造无谓空段，
          // 直接将光标落在目标片段的末文本叶末尾；孤岛与卡片容器仍保留逃生空段。
          final tailLeaf = mergeParagraphs &&
                  tail.content.isEmpty &&
                  block.isParagraph &&
                  block.containers.isEmpty &&
                  base.type == 'paragraph' &&
                  base.attrs.isEmpty &&
                  base.marks.isEmpty
              ? _lastDirectTextLeafForPaste(last)
              : null;
          if (tailLeaf != null) {
            caretNode = tailLeaf;
            caretOffset =
                SemanticEditorProjection._inline(tailLeaf)?.length ?? 0;
          } else {
            caretNode = tail;
            inserted.add(tail);
          }
        }
      }
    } else {
      caretNode = SemanticNode('paragraph');
      inserted.add(caretNode);
      if (original != null) inserted.insert(0, original);
    }
    SemanticNode replace(SemanticNode node, String currentPath) {
      final children = <SemanticNode>[];
      for (var i = 0; i < node.content.length; i++) {
        final childPath = '$currentPath/$i';
        if (childPath == path) {
          children.addAll(inserted);
        } else {
          children.add(replace(node.content[i], childPath));
        }
      }
      if (currentPath.isEmpty && path == null) children.addAll(inserted);
      return listEquals(children, node.content)
          ? node
          : node.copy(content: children);
    }

    var tree = replace(p.source, '');
    if (notes != null) {
      final roots = [...tree.content];
      final existing = roots.indexWhere((n) => n.type == 'footnote_block');
      if (existing == -1) {
        roots.add(notes);
      } else {
        final section = roots[existing];
        roots[existing] = section.copy(
          content: [...section.content, ...notes.content],
        );
      }
      tree = tree.copy(content: roots);
    }
    final projected = SemanticEditorProjection.project(tree);
    final plan = SemanticEditorProjection._(tree);
    plan._transients.addAll(p._transients);
    final used = <String>{};
    EditorPosition? target;
    final frames = <String, ContainerFrame>{};
    final entries =
        <(EditorBlock generated, SemanticNode? source, EditorBlock? prior, String id)>[];
    for (final generated in projected._blocks) {
      final source = projected._sources[generated.id];
      final prior = p._blocks
          .where(
            (b) => !used.contains(b.id) && identical(p._sources[b.id], source),
          )
          .firstOrNull;
      final id = prior?.id ?? 'semantic_fragment_${_fragmentId++}';
      used.add(id);
      _seedReusableFrames(frames, generated, prior);
      entries.add((generated, source, prior, id));
    }
    for (final (generated, source, prior, id) in entries) {
      final mapped = _mapGeneratedFrames(frames, generated, prior);
      plan._blocks.add(prior ?? _fragmentBlockId(generated, id, mapped));
      if (source != null) {
        plan._sources[id] = source;
        plan._paths[id] = projected._paths[generated.id]!;
      }
      if (identical(source, caretNode)) {
        target = EditorPosition(blockId: id, offset: caretOffset);
      }
    }
    _validateTransients(p, plan.blocks);
    return (plan, target);
  }

  void insertFragmentAtBlock(int boundaryIndex, SemanticNode fragmentDoc) {
    if (fragmentDoc.type != 'doc') {
      throw const SemanticEditorUnsupported('片段根节点必须是 doc');
    }
    if (fragmentDoc.content.any((n) => n.type == 'text' || n.type == 'doc')) {
      throw const SemanticEditorUnsupported('片段必须包含块节点，不支持裸 text 拼接或嵌套 doc');
    }
    final current = _currentProjection;
    final boundary = _rootBoundary(current, boundaryIndex);
    if (fragmentDoc.content.isEmpty) return;
    _applyFragmentPlan(
      _fragmentPlan(current, boundary, boundary, fragmentDoc.content),
    );
  }

  void insertNodeAtBlock(int boundaryIndex, SemanticNode node) {
    if (node.type == 'doc' || node.type == 'text') {
      throw const SemanticEditorUnsupported('整节点插入不接受 doc 或裸 text');
    }
    insertFragmentAtBlock(boundaryIndex, SemanticNode('doc', content: [node]));
  }

  /// 返回原始节点，保留未知 attrs、marks 及不透明子树。
  SemanticNode copyFragmentAtBlockRange(int start, int end) {
    final p = _currentProjection;
    final first = _rootBoundary(p, start), last = _rootBoundary(p, end);
    if (start > end) throw ArgumentError('片段范围起点不能大于终点');
    if (p._transients.values.any((ids) {
      final root = int.parse(p._paths[ids.first]!.split('/')[1]);
      return root >= first && root < last;
    })) {
      throw const SemanticEditorUnsupported('临时节点不可复制，请先 resolveTransient');
    }
    return SemanticNode('doc', content: p.source.content.sublist(first, last));
  }

  void deleteNodesAtBlockRange(int start, int end) {
    final p = _currentProjection;
    final first = _rootBoundary(p, start), last = _rootBoundary(p, end);
    if (start > end) throw ArgumentError('片段范围起点不能大于终点');
    if (first == last) return;
    _applyFragmentPlan(_fragmentPlan(p, first, last, const []));
  }

  void _applyFragmentPlan(
    SemanticEditorProjection plan, {
    EditorSelection? selection,
  }) {
    if (_binding.trustedPlan != null) {
      throw const SemanticEditorUnsupported('不可嵌套片段事务');
    }
    _checkSemanticTreeDelta(_currentProjection, plan);
    _binding.trustedPlan = plan;
    try {
      editor.replaceBlockRange(
        0,
        editor.blocks.length - 1,
        plan.blocks,
        selection: selection,
      );
    } finally {
      _binding.trustedPlan = null;
    }
  }
}

final _kOneboxUrlSchemeRe = RegExp(r'^[a-zA-Z][a-zA-Z0-9+.-]*:');

({String href, String text, String markup})? _normalizeOneboxDemoteUrl(
  String url, {
  required bool autolink,
}) {
  final trimmed = url.trim();
  if (trimmed.isEmpty) return null;
  final hasScheme = _kOneboxUrlSchemeRe.hasMatch(trimmed);
  final href = hasScheme
      ? trimmed
      : (autolink ? 'https://$trimmed' : 'http://$trimmed');
  if (!isSafeSemanticUrl(href)) return null;
  return (
    href: href,
    text: autolink ? href : trimmed,
    markup: autolink ? 'autolink' : 'linkify',
  );
}

bool _isPathBlockedByTransient(SemanticEditorProjection p, String path) {
  for (final ids in p._transients.values) {
    final tp = _transientPath(p, ids);
    if (path == tp || path.startsWith('$tp/') || tp.startsWith('$path/')) {
      return true;
    }
  }
  return false;
}

/// 按 [targetPath] 递归替换任意层级单个节点（支持顶层及容器内），
/// 复用全部未变更块与外层容器 frame，并保持指定原块 id 稳定。
({
  SemanticEditorProjection plan,
  Map<SemanticNode, String> replacementIds,
})? _buildPathReplacementPlan(
  SemanticEditorProjection p, {
  required String targetPath,
  required List<SemanticNode> replacements,
  EditorBlock? priorTargetBlock,
  String? reuseBlockIdForSingle,
}) {
  if (_isPathBlockedByTransient(p, targetPath)) return null;
  var matched = false;
  SemanticNode replace(SemanticNode node, String currentPath) {
    final children = <SemanticNode>[];
    for (var i = 0; i < node.content.length; i++) {
      final childPath = '$currentPath/$i';
      if (childPath == targetPath) {
        matched = true;
        children.addAll(replacements);
      } else {
        children.add(replace(node.content[i], childPath));
      }
    }
    return listEquals(children, node.content)
        ? node
        : node.copy(content: children);
  }

  final tree = replace(p.source, '');
  if (!matched) return null;

  final projected = SemanticEditorProjection.project(tree);
  final plan = SemanticEditorProjection._(tree);
  plan._transients.addAll(p._transients);

  final replacementSet = Set<SemanticNode>.identity()..addAll(replacements);
  final used = <String>{};
  final frames = <String, ContainerFrame>{};
  final entries =
      <(
        EditorBlock generated,
        SemanticNode? source,
        String? path,
        EditorBlock? prior,
        EditorBlock? frameDonor,
        String id,
      )>[];

  for (final generated in projected._blocks) {
    final source = projected._sources[generated.id];
    final path = projected._paths[generated.id];
    EditorBlock? prior;
    if (source != null) {
      prior = p._blocks
          .where(
            (b) =>
                !used.contains(b.id) &&
                identical(p._sources[b.id], source),
          )
          .firstOrNull;
    } else {
      prior = p._blocks
          .where(
            (b) => !used.contains(b.id) && !p._paths.containsKey(b.id),
          )
          .firstOrNull;
    }

    final isReplacedNode = source != null && replacementSet.contains(source);
    final frameDonor = prior ?? (isReplacedNode ? priorTargetBlock : null);
    final String id;
    if (prior != null) {
      id = prior.id;
    } else if (reuseBlockIdForSingle != null &&
        replacements.length == 1 &&
        identical(source, replacements.single) &&
        !used.contains(reuseBlockIdForSingle)) {
      id = reuseBlockIdForSingle;
    } else {
      id = 'semantic_fragment_${_fragmentId++}';
    }
    used.add(id);
    _seedReusableFrames(frames, generated, frameDonor);
    entries.add((generated, source, path, prior, frameDonor, id));
  }

  final replacementIds = Map<SemanticNode, String>.identity();
  for (final (generated, source, path, prior, frameDonor, id) in entries) {
    if (prior != null) {
      plan._blocks.add(prior);
    } else {
      final mapped = _mapGeneratedFrames(frames, generated, frameDonor);
      plan._blocks.add(_fragmentBlockId(generated, id, mapped));
    }
    if (source != null) {
      plan._sources[id] = source;
      plan._paths[id] = path!;
      if (replacementSet.contains(source)) {
        replacementIds[source] = id;
      }
    }
  }
  _validateTransients(p, plan.blocks);
  _checkSemanticTreeDelta(p, plan);
  return (plan: plan, replacementIds: replacementIds);
}

/// 递归按折叠偏移替换 `[start, end)` 行内范围；兼容嵌套 `html_inline`，
/// 禁止跨节点半边撕裂。
List<SemanticNode>? _replaceSemanticInlineRange(
  List<SemanticNode> children,
  int start,
  int end,
  SemanticNode? Function(List<SemanticNode> matched) buildReplacement,
) {
  if (start < 0 || start >= end) return null;
  final result = <SemanticNode>[];
  final matched = <SemanticNode>[];
  var offset = 0;
  var inserted = false;

  for (final child in children) {
    final len = _semanticInlineLength(child);
    final childEnd = offset + len;

    if (childEnd <= start || offset >= end) {
      result.add(child);
      offset = childEnd;
      continue;
    }

    if (child.type == 'html_inline') {
      // 区间完全落在 html_inline 内部时递归替换；半跨边界拒绝，避免撕裂 DOM 树。
      if (offset <= start && end <= childEnd) {
        final inner = _replaceSemanticInlineRange(
          child.content,
          start - offset,
          end - offset,
          buildReplacement,
        );
        if (inner == null) return null;
        result.add(child.copy(content: inner));
        inserted = true;
        offset = childEnd;
        continue;
      }
      return null;
    }

    final left = start > offset ? start - offset : 0;
    final right = end < childEnd ? end - offset : len;
    if (left > 0) {
      if (child.type != 'text' || child.text == null) return null;
      result.add(
        child.copy(
          text: child.text!.substring(0, left),
          attrs: _attrsWithoutLiteralSource(child.attrs),
        ),
      );
    }
    if (left == 0 && right == len) {
      matched.add(child);
    } else {
      if (child.type != 'text' || child.text == null) return null;
      matched.add(
        child.copy(
          text: child.text!.substring(left, right),
          attrs: _attrsWithoutLiteralSource(child.attrs),
        ),
      );
    }

    final reachesEnd = end <= childEnd;
    if (reachesEnd) {
      final replacement = buildReplacement(matched);
      if (replacement == null) return null;
      result.add(replacement);
      inserted = true;
    }

    if (right < len) {
      if (child.type != 'text' || child.text == null) return null;
      result.add(
        child.copy(
          text: child.text!.substring(right),
          attrs: _attrsWithoutLiteralSource(child.attrs),
        ),
      );
    }

    offset = childEnd;
  }

  return inserted ? result : null;
}

EditorPosition _nearestTextPositionAroundIndex(
  List<EditorBlock> blocks,
  int anchorIndex,
) {
  final clamped = anchorIndex.clamp(0, blocks.length - 1);
  for (var i = clamped; i < blocks.length; i++) {
    final b = blocks[i];
    if (b is TextBlock) {
      return EditorPosition(blockId: b.id, offset: 0);
    }
  }
  for (var i = clamped - 1; i >= 0; i--) {
    final b = blocks[i];
    if (b is TextBlock) {
      return EditorPosition(blockId: b.id, offset: b.content.length);
    }
  }
  final fallback = blocks.firstWhere((b) => b is TextBlock);
  return EditorPosition(blockId: fallback.id, offset: 0);
}

List<SemanticMark> _sortSemanticMarks(List<SemanticMark> marks) {
  final copy = [...marks];
  copy.sort(
    (a, b) => SemanticSchema.markOrder
        .indexOf(a.type)
        .compareTo(SemanticSchema.markOrder.indexOf(b.type)),
  );
  return copy;
}

extension _OneboxSemanticSessionOps on SemanticEditorSession {
  void _commitProjectionPlan(
    SemanticEditorProjection previous,
    SemanticEditorProjection plan, {
    required bool recordHistory,
    EditorSelection? nextSelection,
  }) {
    if (recordHistory) {
      _applyFragmentPlan(plan, selection: nextSelection);
      return;
    }
    _checkSemanticTreeDelta(previous, plan);
    editor.runAtomicEdit(() {
      editor.remapDocumentHistory(_ReplaceCurrentSnapshot(previous, plan));
      if (nextSelection != null) {
        editor.updateSelection(nextSelection);
      }
    });
  }

  bool _replaceBlockWithNodeImpl(
    String blockId,
    SemanticNode replacement, {
    bool recordHistory = true,
  }) {
    if (replacement.type == 'doc' ||
        replacement.type == 'text' ||
        SemanticSchema.inlines.contains(replacement.type)) {
      return false;
    }
    final p = _currentProjection;
    final path = p._paths[blockId];
    final oldBlock = p._blocks.where((b) => b.id == blockId).firstOrNull;
    if (path == null || oldBlock == null) return false;
    final oldIndex = p._blocks.indexOf(oldBlock);

    try {
      final built = _buildPathReplacementPlan(
        p,
        targetPath: path,
        replacements: [replacement],
        priorTargetBlock: oldBlock,
      );
      if (built == null) return false;

      final rawSel = editor.selection;
      final foldedSel = rawSel == null ? null : editor.toFoldedSelection(rawSel);
      EditorSelection? nextSelection;
      if (foldedSel != null &&
          (foldedSel.base.blockId == blockId ||
              foldedSel.extent.blockId == blockId)) {
        final newId = built.replacementIds[replacement];
        final newBlock = newId == null
            ? null
            : built.plan._blocks.where((b) => b.id == newId).firstOrNull;
        final fallbackPos = newBlock is TextBlock
            ? EditorPosition(
                blockId: newBlock.id,
                offset: newBlock.selectionLength,
              )
            : _nearestTextPositionAroundIndex(built.plan._blocks, oldIndex);
        nextSelection = EditorSelection(
          base: foldedSel.base.blockId == blockId
              ? fallbackPos
              : foldedSel.base,
          extent: foldedSel.extent.blockId == blockId
              ? fallbackPos
              : foldedSel.extent,
        );
      }

      _commitProjectionPlan(
        p,
        built.plan,
        recordHistory: recordHistory,
        nextSelection: nextSelection,
      );
      return true;
    } on SemanticEditorUnsupported {
      return false;
    } on SemanticCodecUnsupported {
      return false;
    } on EditorDocumentRejection {
      return false;
    }
  }

  bool _promoteLinkToOneboxImpl({
    required String blockId,
    required int start,
    required int end,
    required String url,
    required String html,
    bool appendTrailingParagraph = false,
    bool recordHistory = false,
  }) {
    if (url.isEmpty || html.isEmpty || !isSafeSemanticUrl(url)) return false;
    final p = _currentProjection;
    final path = p._paths[blockId];
    final source = p._sources[blockId];
    final projectedBlock = p._blocks
        .whereType<TextBlock>()
        .where((b) => b.id == blockId)
        .firstOrNull;
    if (path == null ||
        source == null ||
        source.type != 'paragraph' ||
        projectedBlock == null) {
      return false;
    }

    final text = projectedBlock.content.text;
    final foldedLen = text.length;
    if (start < 0 || start >= end || end > foldedLen) return false;

    // 对齐 Discourse onebox.js splitParagraphAroundOnebox：
    // 链接须位于独立软行（前为段首或换行，后仅允许尾随水平空白直到换行或段尾）。
    if (start > 0 && text[start - 1] != '\n') return false;
    var lineEnd = end;
    while (lineEnd < foldedLen &&
        !projectedBlock.content.atoms.containsKey(lineEnd) &&
        (text[lineEnd] == ' ' || text[lineEnd] == '\t')) {
      lineEnd++;
    }
    if (lineEnd < foldedLen && text[lineEnd] != '\n') return false;

    try {
      final targetSlice = _sliceSemanticInline(source, start, end);
      if (targetSlice.isEmpty ||
          targetSlice.any((n) => n.marks.any((m) => m.type == 'code'))) {
        return false;
      }

      SemanticNode? beforePara;
      var beforeLen = 0;
      if (start > 1) {
        final beforeContent = _sliceSemanticInline(source, 0, start - 1);
        if (beforeContent.isNotEmpty) {
          beforePara = source.copy(content: beforeContent);
          beforeLen = start - 1;
        }
      }

      final oneboxNode = SemanticNode(
        'onebox',
        attrs: {'url': url, 'html': html},
      );

      SemanticNode? afterPara;
      var afterLen = 0;
      if (lineEnd + 1 < foldedLen) {
        final afterContent = _sliceSemanticInline(
          source,
          lineEnd + 1,
          foldedLen,
        );
        if (afterContent.isNotEmpty) {
          afterPara = source.copy(content: afterContent);
          afterLen = foldedLen - (lineEnd + 1);
        }
      }

      final isLastRootBlock = path == '/${p.source.content.length - 1}';
      SemanticNode? trailingPara;
      if (appendTrailingParagraph && afterPara == null && isLastRootBlock) {
        trailingPara = SemanticNode('paragraph');
      }

      final replacements = <SemanticNode>[
        ?beforePara,
        oneboxNode,
        ?afterPara,
        ?trailingPara,
      ];

      final built = _buildPathReplacementPlan(
        p,
        targetPath: path,
        replacements: replacements,
        priorTargetBlock: projectedBlock,
      );
      if (built == null) return false;

      final beforeId =
          beforePara == null ? null : built.replacementIds[beforePara];
      final oneboxId = built.replacementIds[oneboxNode];
      final afterId =
          afterPara == null ? null : built.replacementIds[afterPara];
      final trailingId =
          trailingPara == null ? null : built.replacementIds[trailingPara];
      final oneboxIndex = oneboxId == null
          ? p._blocks.indexOf(projectedBlock)
          : built.plan._blocks.indexWhere((b) => b.id == oneboxId);

      final rawSel = editor.selection;
      final foldedSel = rawSel == null ? null : editor.toFoldedSelection(rawSel);
      EditorSelection? nextSelection;
      if (foldedSel != null &&
          (foldedSel.base.blockId == blockId ||
              foldedSel.extent.blockId == blockId)) {
        EditorPosition afterOneboxPos() {
          if (afterId != null) {
            return EditorPosition(blockId: afterId, offset: 0);
          }
          if (trailingId != null) {
            return EditorPosition(blockId: trailingId, offset: 0);
          }
          return _nearestTextPositionAroundIndex(
            built.plan._blocks,
            oneboxIndex + 1,
          );
        }

        EditorPosition mapPos(EditorPosition pos) {
          if (pos.blockId != blockId) return pos;
          if (beforeId != null && pos.offset < start) {
            return EditorPosition(
              blockId: beforeId,
              offset: pos.offset.clamp(0, beforeLen),
            );
          }
          if (afterId != null && pos.offset > lineEnd) {
            return EditorPosition(
              blockId: afterId,
              offset: (pos.offset - (lineEnd + 1)).clamp(0, afterLen),
            );
          }
          return afterOneboxPos();
        }

        nextSelection = EditorSelection(
          base: mapPos(foldedSel.base),
          extent: mapPos(foldedSel.extent),
        );
      }

      _commitProjectionPlan(
        p,
        built.plan,
        recordHistory: recordHistory,
        nextSelection: nextSelection,
      );
      return true;
    } on SemanticEditorUnsupported {
      return false;
    } on SemanticCodecUnsupported {
      return false;
    } on EditorDocumentRejection {
      return false;
    }
  }

  bool _promoteLinkToInlineOneboxImpl({
    required String blockId,
    required int start,
    required int end,
    required String url,
    required String title,
    String? cssClass,
    bool recordHistory = false,
  }) {
    if (url.isEmpty || title.isEmpty || !isSafeSemanticUrl(url)) return false;
    final p = _currentProjection;
    final path = p._paths[blockId];
    final source = p._sources[blockId];
    final projectedBlock = p._blocks
        .whereType<TextBlock>()
        .where((b) => b.id == blockId)
        .firstOrNull;
    if (path == null ||
        source == null ||
        !{'paragraph', 'heading'}.contains(source.type) ||
        projectedBlock == null) {
      return false;
    }
    if (start < 0 || start >= end || end > projectedBlock.content.length) {
      return false;
    }

    try {
      final nextContent = _replaceSemanticInlineRange(
        source.content,
        start,
        end,
        (matched) {
          if (matched.isEmpty) return null;
          if (matched.any(
            (n) =>
                n.type != 'text' ||
                n.marks.any((m) => m.type == 'code') ||
                !n.marks.any((m) => m.type == 'link'),
          )) {
            return null;
          }
          // 仅保留各切片共同拥有的外层非 link/code marks。
          final outerMarks = <SemanticMark>[
            for (final m in matched.first.marks)
              if (m.type != 'link' &&
                  m.type != 'code' &&
                  matched.skip(1).every(
                    (other) => other.marks.any(
                      (om) => sameSemanticMarks([om], [m]),
                    ),
                  ))
                m,
          ];
          return SemanticNode(
            'onebox_inline',
            attrs: {
              'url': url,
              'title': title,
              if (cssClass != null && cssClass.isNotEmpty) 'cssClass': cssClass,
            },
            marks: _sortSemanticMarks(outerMarks),
          );
        },
      );
      if (nextContent == null) return false;

      final updatedNode = source.copy(content: nextContent);
      final built = _buildPathReplacementPlan(
        p,
        targetPath: path,
        replacements: [updatedNode],
        priorTargetBlock: projectedBlock,
        reuseBlockIdForSingle: blockId,
      );
      if (built == null) return false;

      final rawSel = editor.selection;
      final foldedSel = rawSel == null ? null : editor.toFoldedSelection(rawSel);
      EditorSelection? nextSelection;
      if (foldedSel != null &&
          (foldedSel.base.blockId == blockId ||
              foldedSel.extent.blockId == blockId)) {
        final delta = 1 - (end - start);
        EditorPosition mapPos(EditorPosition pos) {
          if (pos.blockId != blockId) return pos;
          final nextOffset = pos.offset <= start
              ? pos.offset
              : pos.offset >= end
              ? pos.offset + delta
              : start + 1;
          return EditorPosition(blockId: blockId, offset: nextOffset);
        }

        nextSelection = EditorSelection(
          base: mapPos(foldedSel.base),
          extent: mapPos(foldedSel.extent),
        );
      }

      _commitProjectionPlan(
        p,
        built.plan,
        recordHistory: recordHistory,
        nextSelection: nextSelection,
      );
      return true;
    } on SemanticEditorUnsupported {
      return false;
    } on SemanticCodecUnsupported {
      return false;
    } on EditorDocumentRejection {
      return false;
    }
  }

  bool _demoteOneboxToLinkImpl(
    String blockId, {
    required String url,
    bool autolink = true,
    bool recordHistory = true,
  }) {
    final normalized = _normalizeOneboxDemoteUrl(url, autolink: autolink);
    if (normalized == null) return false;
    final p = _currentProjection;
    final path = p._paths[blockId];
    final source = p._sources[blockId];
    final oldBlock = p._blocks.where((b) => b.id == blockId).firstOrNull;
    if (path == null ||
        source == null ||
        source.type != 'onebox' ||
        oldBlock == null) {
      return false;
    }

    try {
      final linkNode = SemanticNode(
        'text',
        text: normalized.text,
        marks: [
          SemanticMark('link', {
            'href': normalized.href,
            'markup': normalized.markup,
          }),
        ],
      );
      final paragraph = SemanticNode('paragraph', content: [linkNode]);
      final built = _buildPathReplacementPlan(
        p,
        targetPath: path,
        replacements: [paragraph],
        priorTargetBlock: oldBlock,
      );
      if (built == null) return false;

      final newId = built.replacementIds[paragraph];
      final newBlock = newId == null
          ? null
          : built.plan._blocks.whereType<TextBlock>().where((b) => b.id == newId).firstOrNull;
      final rawSel = editor.selection;
      final foldedSel = rawSel == null ? null : editor.toFoldedSelection(rawSel);
      final selOnBlock = foldedSel != null &&
          (foldedSel.base.blockId == blockId ||
              foldedSel.extent.blockId == blockId);
      EditorSelection? nextSelection;
      if (newBlock != null && (recordHistory || selOnBlock)) {
        nextSelection = EditorSelection.collapsed(
          EditorPosition(
            blockId: newBlock.id,
            offset: newBlock.selectionLength,
          ),
        );
      }

      _commitProjectionPlan(
        p,
        built.plan,
        recordHistory: recordHistory,
        nextSelection: nextSelection,
      );
      return true;
    } on SemanticEditorUnsupported {
      return false;
    } on SemanticCodecUnsupported {
      return false;
    } on EditorDocumentRejection {
      return false;
    }
  }

  bool _demoteInlineOneboxToLinkImpl({
    required String blockId,
    required int atomOffset,
    required String url,
    bool autolink = true,
    bool recordHistory = true,
  }) {
    final normalized = _normalizeOneboxDemoteUrl(url, autolink: autolink);
    if (normalized == null) return false;
    final p = _currentProjection;
    final path = p._paths[blockId];
    final source = p._sources[blockId];
    final projectedBlock = p._blocks
        .whereType<TextBlock>()
        .where((b) => b.id == blockId)
        .firstOrNull;
    if (path == null ||
        source == null ||
        !{'paragraph', 'heading'}.contains(source.type) ||
        projectedBlock == null) {
      return false;
    }
    if (atomOffset < 0 || atomOffset >= projectedBlock.content.length) {
      return false;
    }
    final atom = projectedBlock.content.atoms[atomOffset];
    if (atom is! LinkRun || !atom.isOneboxLink) return false;

    try {
      final nextContent = _replaceSemanticInlineRange(
        source.content,
        atomOffset,
        atomOffset + 1,
        (matched) {
          if (matched.length != 1 || matched.single.type != 'onebox_inline') {
            return null;
          }
          final outerMarks = matched.single.marks
              .where((m) => m.type != 'link' && m.type != 'code')
              .toList();
          final marks = _sortSemanticMarks([
            ...outerMarks,
            SemanticMark('link', {
              'href': normalized.href,
              'markup': normalized.markup,
            }),
          ]);
          return SemanticNode('text', text: normalized.text, marks: marks);
        },
      );
      if (nextContent == null) return false;

      final updatedNode = source.copy(content: nextContent);
      final built = _buildPathReplacementPlan(
        p,
        targetPath: path,
        replacements: [updatedNode],
        priorTargetBlock: projectedBlock,
        reuseBlockIdForSingle: blockId,
      );
      if (built == null) return false;

      final repLen = autolink ? 1 : normalized.text.length;
      final rawSel = editor.selection;
      final foldedSel = rawSel == null ? null : editor.toFoldedSelection(rawSel);
      EditorSelection? nextSelection;
      if (recordHistory) {
        nextSelection = EditorSelection.collapsed(
          EditorPosition(blockId: blockId, offset: atomOffset + repLen),
        );
      } else if (foldedSel != null &&
          (foldedSel.base.blockId == blockId ||
              foldedSel.extent.blockId == blockId)) {
        final delta = repLen - 1;
        EditorPosition mapPos(EditorPosition pos) {
          if (pos.blockId != blockId) return pos;
          final nextOffset = pos.offset <= atomOffset
              ? pos.offset
              : pos.offset + delta;
          return EditorPosition(blockId: blockId, offset: nextOffset);
        }

        nextSelection = EditorSelection(
          base: mapPos(foldedSel.base),
          extent: mapPos(foldedSel.extent),
        );
      }

      _commitProjectionPlan(
        p,
        built.plan,
        recordHistory: recordHistory,
        nextSelection: nextSelection,
      );
      return true;
    } on SemanticEditorUnsupported {
      return false;
    } on SemanticCodecUnsupported {
      return false;
    } on EditorDocumentRejection {
      return false;
    }
  }
}
