part of 'semantic_editor.dart';

List<SemanticNode> _newTaskPrefix() => [
  SemanticNode('check', attrs: {'checked': false, 'permanent': false}),
  SemanticNode('text', text: ' '),
];

/// 命令来源决定叶节点所有权；删除/合并保留存活 id 的块属性，
/// 被删除 id 的属性随该块删除，历史快照仍保存完整原树。
SemanticNode _applyStructureIntent(
  SemanticEditorProjection p,
  List<EditorBlock> blocks,
  EditorStructureIntent intent,
) {
  if (listEquals(blocks, p._blocks) &&
      !List.generate(blocks.length, (i) {
        final a = p._blocks[i], b = blocks[i];
        return a is IslandBlock && b is IslandBlock &&
            a.node is ImageGridNode && b.node is ImageGridNode &&
            !identical(a.node, b.node);
      }).any((changed) => changed)) {
    return p.source;
  }
  // 文本/IR 和同 ID 岛更新优先原位改写，绝不重组祖先容器或 list_item 分段。
  // 岛字段由 synchronize 的媒体/语义适配器校验；不支持的修改不得退回结构重建。
  if (intent.command != 'toggleChecklist' &&
      intent.command != 'addImageAtomToGrid' &&
      blocks.length == p._blocks.length &&
      List.generate(blocks.length, (i) {
        final a = p._blocks[i], b = blocks[i];
        return a is TextBlock && b is TextBlock
            ? a.copyWith(content: b.content, headingLevel: b.headingLevel) == b
            : a is IslandBlock && b is IslandBlock
            ? a.id == b.id && listEquals(a.containers, b.containers)
            : a == b;
      }).every((same) => same)) {
    try {
      return p.synchronize(
        blocks,
        allowNewAtoms: intent.command == 'insertAtom',
      );
    } on SemanticEditorUnsupported {
      // 虚拟落点晋升仍走显式来源路径。
      if (blocks.every((b) => p._sources.containsKey(b.id))) rethrow;
    }
  }
  final old = {for (final b in p._blocks) b.id: b};

  final nodes = <String, SemanticNode>{};
  void index(SemanticNode n, String path) {
    nodes[path] = n;
    for (var i = 0; i < n.content.length; i++) {
      index(n.content[i], '$path/$i');
    }
  }

  index(p.source, '');
  final frameSources = <String, SemanticNode>{};
  final framePaths = <String, String>{};
  for (final b in p._blocks) {
    final path = p._paths[b.id];
    if (path == null) continue;
    final ancestors = <String>[];
    var parent = path.substring(0, path.lastIndexOf('/'));
    while (parent.isNotEmpty) {
      if (!{
        'list_item',
        'bullet_list',
        'ordered_list',
        'wrap',
      }.contains(nodes[parent]!.type)) {
        ancestors.insert(0, parent);
      }
      parent = parent.substring(0, parent.lastIndexOf('/'));
    }
    for (var i = 0; i < b.containers.length && i < ancestors.length; i++) {
      frameSources[b.containers[i].groupId] = nodes[ancestors[i]]!;
      framePaths[b.containers[i].groupId] = ancestors[i];
    }
  }

  final isImageGridIntent = {
    'addImageAtomToGrid',
    'removeImageGrid',
    'moveImageOutsideGrid',
  }.contains(intent.command);

  if (intent.command == 'replaceBlockRange' &&
      !isImageGridIntent &&
      !((intent.fragment?.every(
                (b) =>
                    b is TextBlock &&
                    b.isParagraph &&
                    b.content == EditableTextContent.empty &&
                    b.containers.every((f) => frameSources.containsKey(f.groupId)),
              ) ??
              false) &&
          blocks.length == 1 &&
          blocks.single is TextBlock &&
          (blocks.single as TextBlock).isParagraph &&
          (blocks.single as TextBlock).content == EditableTextContent.empty &&
          blocks.single.containers
              .every((f) => frameSources.containsKey(f.groupId))) &&
      blocks.isNotEmpty &&
      blocks.every((b) => !old.containsKey(b.id))) {
    throw const SemanticEditorUnsupported('整文档替换须使用可信片段计划');
  }
  final root = _StructureBranch('', p.source);
  List<_StructureBranch> active = [root];
  void append(List<(String, SemanticNode)> wrappers, SemanticNode leaf) {
    var shared = 0;
    while (shared < wrappers.length &&
        shared + 1 < active.length &&
        active[shared + 1].key == wrappers[shared].$1 &&
        active[shared + 1].source.type == wrappers[shared].$2.type &&
        mapEquals(active[shared + 1].source.attrs, wrappers[shared].$2.attrs)) {
      shared++;
    }
    active = active.take(shared + 1).toList();
    for (var i = shared; i < wrappers.length; i++) {
      final branch = _StructureBranch(wrappers[i].$1, wrappers[i].$2);
      active.last.children.add(branch);
      active.add(branch);
    }
    active.last.children.add(leaf);
  }

  final splitSources = <String, SemanticNode>{};
  // Enter 的前后两段明确继承被切分叶节点的精确切片，而非让前半段退回跨节点差量删除。
  if (intent.command == 'splitBlock') {
    for (var i = 0; i < blocks.length; i++) {
      final first = blocks[i];
      final original = old[first.id];
      final origin = p._sources[first.id];
      if (first is! TextBlock || original is! TextBlock || origin == null) {
        continue;
      }
      var offset = first.content.length;
      var matchedTails = 0;
      for (
        var j = i + 1;
        j < blocks.length && !old.containsKey(blocks[j].id);
        j++
      ) {
        final tail = blocks[j];
        if (tail is! TextBlock) break;
        final task =
            tail.isListItem &&
            tail.content.atoms[0] is ChecklistRun &&
            offset >= 1 &&
            origin.content.firstOrNull?.type == 'check';
        final length = tail.content.length - (task ? 2 : 0);
        if (offset + length > original.content.length) break;
        final candidate = origin.copy(
          content: [
            if (task) ..._newTaskPrefix(),
            ..._sliceSemanticInline(origin, offset, offset + length),
          ],
        );
        final inline = SemanticEditorProjection._inline(candidate);
        if (inline == null || !_sameEditableContent(inline, tail.content)) {
          break;
        }
        splitSources[tail.id] = candidate;
        matchedTails++;
        offset += length;
      }
      if (matchedTails > 0 && first.content.length <= original.content.length) {
        final headCandidate = origin.copy(
          content: _sliceSemanticInline(origin, 0, first.content.length),
        );
        final headInline = SemanticEditorProjection._inline(headCandidate);
        if (headInline != null &&
            _sameEditableContent(headInline, first.content)) {
          splitSources[first.id] = headCandidate;
        }
      }
    }
  }
  final pasteSources = <String, SemanticNode>{};
  final paste = intent.fragment;
  if (intent.command == 'pasteBlocks' && paste != null && paste.isNotEmpty) {
    final start = old[intent.startBlockId];
    final end = old[intent.endBlockId];
    final host = p._sources[intent.startBlockId];
    final endNode = p._sources[intent.endBlockId];
    if (start is TextBlock &&
        end is TextBlock &&
        host != null &&
        endNode != null) {
      final safeStart = intent.startOffset!.clamp(0, start.content.length);
      final safeEnd = intent.endOffset!.clamp(0, end.content.length);
      final head = _sliceSemanticInline(host, 0, safeStart);
      final tail = _sliceSemanticInline(
        endNode,
        safeEnd,
        end.content.length,
      );
      SemanticNode leaf(EditorBlock b) {
        if (b is IslandBlock) return _semanticNodeFromBlock(b.node);
        final text = b as TextBlock;
        final original = p._sources[b.id];
        final prior = old[b.id];
        if (original != null &&
            prior is TextBlock &&
            prior.content == text.content) {
          return original;
        }
        final base = SemanticNode(
          text.isHeading ? 'heading' : 'paragraph',
          attrs: text.isHeading ? {'level': text.headingLevel} : const {},
        );
        return base.copy(
          content: SemanticEditorProjection._rewrite(
            base,
            EditableTextContent.empty,
            text.content,
            allowNewAtoms: true,
          ),
        );
      }

      final first = paste.first, last = paste.last;
      final firstPlain =
          first is TextBlock && first.isParagraph && first.containers.isEmpty;
      final lastPlain =
          paste.length > 1 &&
          last is TextBlock &&
          last.isParagraph &&
          last.containers.isEmpty;
      final assembled = <SemanticNode>[];
      if (paste.length == 1 && firstPlain) {
        assembled.add(
          host.copy(content: [...head, ...leaf(first).content, ...tail]),
        );
      } else {
        if (firstPlain || head.isNotEmpty) {
          assembled.add(
            host.copy(
              content: [...head, if (firstPlain) ...leaf(first).content],
            ),
          );
        }
        for (
          var i = firstPlain ? 1 : 0;
          i < paste.length - (lastPlain ? 1 : 0);
          i++
        ) {
          assembled.add(leaf(paste[i]));
        }
        final canLandOnLast =
            !lastPlain &&
            tail.isEmpty &&
            start.isParagraph &&
            start.containers.isEmpty &&
            last is TextBlock &&
            last.containers.every((f) => f is QuoteFrame);
        if (!canLandOnLast) {
          assembled.add(
            (lastPlain ? leaf(last) : host).copy(
              content: [if (lastPlain) ...leaf(last).content, ...tail],
            ),
          );
        }
      }
      final startIndex = p._blocks.indexOf(start);
      for (
        var i = 0;
        i < assembled.length && startIndex + i < blocks.length;
        i++
      ) {
        final targetBlock = blocks[startIndex + i];
        var node = assembled[i];
        if (targetBlock is TextBlock) {
          final inline = SemanticEditorProjection._inline(node);
          if (inline != null &&
              !_sameEditableContent(inline, targetBlock.content)) {
            node = node.copy(
              content: SemanticEditorProjection._rewrite(
                node,
                inline,
                targetBlock.content,
                allowNewAtoms: true,
              ),
            );
          }
        }
        pasteSources[targetBlock.id] = node;
      }
    }
  }
  final mergedContent = <String, List<SemanticNode>>{};
  // 显式跨块选区的剩余头尾来自原始范围，保留双方 inline attrs/marks。
  final startId = intent.startBlockId, endId = intent.endBlockId;
  if (startId != null &&
      endId != null &&
      startId != endId &&
      {
        'deleteSelection',
        'replaceCrossBlockSelection',
      }.contains(intent.command)) {
    final first = old[startId], last = old[endId];
    if (first is TextBlock &&
        last is TextBlock &&
        p._sources[startId] != null &&
        p._sources[endId] != null) {
      final safeStart = intent.startOffset!.clamp(0, first.content.length);
      final safeEnd = intent.endOffset!.clamp(0, last.content.length);
      final head = _sliceSemanticInline(
        p._sources[startId]!,
        0,
        safeStart,
      );
      final tail = _sliceSemanticInline(
        p._sources[endId]!,
        safeEnd,
        last.content.length,
      );
      final next = blocks
          .whereType<TextBlock>()
          .where((b) => b.id == startId)
          .firstOrNull;
      if (next != null) {
        final candidate = p._sources[startId]!.copy(
          content: [...head, ...tail],
        );
        final inline = SemanticEditorProjection._inline(candidate)!;
        mergedContent[startId] = _sameEditableContent(inline, next.content)
            ? candidate.content
            : SemanticEditorProjection._rewrite(
                candidate,
                inline,
                next.content,
              );
      }
    }
  }
  if (intent.command == 'mergeWithPrevious' ||
      intent.command == 'backspace' ||
      intent.command == 'deleteForward') {
    for (var i = 0; i + 1 < p._blocks.length; i++) {
      final a = p._blocks[i], b = p._blocks[i + 1];
      if (a is! TextBlock ||
          b is! TextBlock ||
          blocks.any((n) => n.id == b.id)) {
        continue;
      }
      final next = blocks
          .whereType<TextBlock>()
          .where((n) => n.id == a.id)
          .firstOrNull;
      if (next != null && next.content == a.content.concat(b.content)) {
        mergedContent[a.id] = [
          ...p._sources[a.id]!.content,
          ...p._sources[b.id]!.content,
        ];
      }
    }
  }
  // 图片网格专用结构 intent（P0-06）：无损迁移原 SemanticNode('image') 与前后文本，
  // 完整保留原图未知属性、外链、data-mode 与外层容器/[wrap] 归属。
  final imageGridSources = <String, SemanticNode>{};
  final originPathForWrap = <String, String>{};

  List<SemanticNode> collectImageNodes(SemanticNode rootNode) {
    final list = <SemanticNode>[];
    void visit(SemanticNode n) {
      if (n.type == 'image') list.add(n);
      for (final child in n.content) {
        visit(child);
      }
    }

    visit(rootNode);
    return list;
  }

  SemanticNode? extractSingleImage(List<SemanticNode> slice) {
    final found = <SemanticNode>[];
    for (final n in slice) {
      found.addAll(collectImageNodes(n));
    }
    return found.length == 1 ? found.single : null;
  }

  final currentById = {for (final b in blocks) b.id: b};

  if (intent.command == 'removeImageGrid') {
    final removedGrid = p._blocks
        .whereType<IslandBlock>()
        .where(
          (b) => b.node is ImageGridNode && !currentById.containsKey(b.id),
        )
        .firstOrNull;
    final gridId = removedGrid?.id;
    final gridSource = gridId == null ? null : p._sources[gridId];
    final gridPath = gridId == null ? null : p._paths[gridId];
    final frag = intent.fragment;
    if (gridSource != null && gridSource.type == 'image_grid' && frag != null) {
      final originImages = collectImageNodes(gridSource);
      if (originImages.length == frag.length) {
        for (var i = 0; i < frag.length; i++) {
          final piece = frag[i];
          if (piece is! TextBlock) continue;
          final img = piece.content.atoms[0];
          if (img is! ImageRun) continue;
          imageGridSources[piece.id] = SemanticNode(
            'paragraph',
            content: [_rewriteSemanticAtom(originImages[i], img)],
          );
          if (gridPath != null) originPathForWrap[piece.id] = gridPath;
        }
      }
    }
  } else if (intent.command == 'moveImageOutsideGrid') {
    final frag = intent.fragment;
    if (frag != null) {
      final keptGrid = frag.whereType<IslandBlock>().firstOrNull;
      final removedGrid = keptGrid == null
          ? p._blocks
                .whereType<IslandBlock>()
                .where(
                  (b) =>
                      b.node is ImageGridNode && !currentById.containsKey(b.id),
                )
                .firstOrNull
          : old[keptGrid.id] as IslandBlock?;
      final gridId = removedGrid?.id;
      final gridSource = gridId == null ? null : p._sources[gridId];
      final gridPath = gridId == null ? null : p._paths[gridId];
      final movedBlock = frag
          .whereType<TextBlock>()
          .where((b) => !old.containsKey(b.id))
          .firstOrNull;
      final movedImg = movedBlock?.content.atoms[0];
      if (removedGrid != null &&
          removedGrid.node is ImageGridNode &&
          gridSource != null &&
          gridSource.type == 'image_grid' &&
          movedBlock != null &&
          movedImg is ImageRun) {
        final oldGridImages = (removedGrid.node as ImageGridNode).images;
        var imgIndex = oldGridImages.indexWhere(
          (candidate) => identical(candidate, movedImg),
        );
        if (imgIndex < 0) {
          imgIndex = oldGridImages.indexOf(movedImg);
        }
        final originImages = collectImageNodes(gridSource);
        if (imgIndex >= 0 && imgIndex < originImages.length) {
          imageGridSources[movedBlock.id] = SemanticNode(
            'paragraph',
            content: [_rewriteSemanticAtom(originImages[imgIndex], movedImg)],
          );
          if (gridPath != null) originPathForWrap[movedBlock.id] = gridPath;
        }
      }
    }
  } else if (intent.command == 'addImageAtomToGrid') {
    final frag = intent.fragment;
    final targetGrid = frag
        ?.whereType<IslandBlock>()
        .where((b) => b.node is ImageGridNode)
        .firstOrNull;
    if (frag != null && targetGrid != null) {
      final gridId = targetGrid.id;
      final oldGridBlock = old[gridId];
      final oldGridNode = p._sources[gridId];
      final originTextBlock = p._blocks.whereType<TextBlock>().where((b) {
        if (!p._sources.containsKey(b.id)) return false;
        final cur = currentById[b.id];
        return cur == null || cur != b;
      }).firstOrNull;
      final textId = originTextBlock?.id;
      final originTextNode = textId == null ? null : p._sources[textId];
      final originTextPath = textId == null ? null : p._paths[textId];
      if (originTextBlock != null && originTextNode != null) {
        final targetImages = (targetGrid.node as ImageGridNode).images;
        ImageRun? movedImg;
        bool prepend = false;
        if (oldGridBlock is IslandBlock &&
            oldGridBlock.node is ImageGridNode &&
            oldGridNode != null &&
            oldGridNode.type == 'image_grid') {
          prepend =
              p._blocks.indexOf(originTextBlock) <
              p._blocks.indexOf(oldGridBlock);
          movedImg = targetImages.isEmpty
              ? null
              : (prepend ? targetImages.first : targetImages.last);
        } else {
          movedImg = targetImages.length == 1 ? targetImages.single : null;
        }

        int? offset;
        if (movedImg != null) {
          for (final entry in originTextBlock.content.atoms.entries) {
            if (identical(entry.value, movedImg)) {
              offset = entry.key;
              break;
            }
          }
          if (offset == null) {
            for (final entry in originTextBlock.content.atoms.entries) {
              if (entry.value == movedImg) {
                offset = entry.key;
                break;
              }
            }
          }
        }

        if (offset != null &&
            offset >= 0 &&
            offset < originTextBlock.content.length) {
          final slicedImg = _sliceSemanticInline(
            originTextNode,
            offset,
            offset + 1,
          );
          final rawMigrated = extractSingleImage(slicedImg);
          // image_grid 仅承载裸图片节点，若原行内图带外链 link mark 需剥除避免回投影拒编。
          final migratedImage = rawMigrated == null
              ? null
              : (rawMigrated.marks.any((m) => m.type == 'link')
                    ? rawMigrated.copy(
                        marks: [
                          for (final m in rawMigrated.marks)
                            if (m.type != 'link') m,
                        ],
                      )
                    : rawMigrated);
          if (migratedImage != null) {
            if (oldGridBlock is IslandBlock &&
                oldGridNode != null &&
                oldGridNode.type == 'image_grid') {
              // 合并到前邻或后邻已有网格：保留网格全部原图与未知属性，按方位插入原图节点。
              final paras = List<SemanticNode>.of(oldGridNode.content);
              if (paras.isEmpty) {
                paras.add(SemanticNode('paragraph', content: [migratedImage]));
              } else if (prepend) {
                paras[0] = paras.first.copy(
                  content: [migratedImage, ...paras.first.content],
                );
              } else {
                paras[paras.length - 1] = paras.last.copy(
                  content: [...paras.last.content, migratedImage],
                );
              }
              imageGridSources[gridId] = oldGridNode.copy(content: paras);
              if (currentById.containsKey(textId)) {
                final head = _sliceSemanticInline(originTextNode, 0, offset);
                final tail = _sliceSemanticInline(
                  originTextNode,
                  offset + 1,
                  originTextBlock.content.length,
                );
                imageGridSources[textId!] = originTextNode.copy(
                  content: [...head, ...tail],
                );
              }
            } else {
              // 原地新建单图网格，精确保留 head/tail 语义切片与容器/[wrap] 归属。
              imageGridSources[gridId] = SemanticNode(
                'image_grid',
                attrs: const {'data-mode': 'grid'},
                content: [
                  SemanticNode('paragraph', content: [migratedImage]),
                ],
              );
              if (originTextPath != null) {
                originPathForWrap[gridId] = originTextPath;
              }
              if (currentById.containsKey(textId)) {
                imageGridSources[textId!] = originTextNode.copy(
                  content: _sliceSemanticInline(originTextNode, 0, offset),
                );
              }
              final tailBlock = frag
                  .whereType<TextBlock>()
                  .where((b) => !old.containsKey(b.id))
                  .firstOrNull;
              if (tailBlock != null) {
                imageGridSources[tailBlock.id] = originTextNode.copy(
                  content: _sliceSemanticInline(
                    originTextNode,
                    offset + 1,
                    originTextBlock.content.length,
                  ),
                );
                if (originTextPath != null) {
                  originPathForWrap[tailBlock.id] = originTextPath;
                }
              }
            }
          }
        }
      }
    }
  }

  /// 按基类 [EditorBlock.containers] 与 [wrapPaths] 统一构建容器包裹链：
  /// - 强制修补 `#8a`：若新 `frame.groupId`（经容器劈裂生成）未直接命中 `frameSources`，
  ///   回退复用 `before` 同深度同类型帧的原 `frameSources`/`framePaths`（保未知属性与
  ///   `[wrap]` 顺序），但仍以新 `frame.groupId` 作 branch key 确保容器分离。
  List<(String, SemanticNode)> buildContainerWrappers(
    EditorBlock block,
    EditorBlock? before,
    String? sourcePath,
  ) {
    final wrappers = <(String, SemanticNode)>[];
    final wrapPaths = <String>[];
    var ancestor = sourcePath;
    while (ancestor != null && ancestor.lastIndexOf('/') > 0) {
      ancestor = ancestor.substring(0, ancestor.lastIndexOf('/'));
      if (nodes[ancestor]?.type == 'wrap') wrapPaths.insert(0, ancestor);
    }
    var wrapIndex = 0;
    for (var depth = 0; depth < block.containers.length; depth++) {
      final frame = block.containers[depth];
      var frameSource = frameSources[frame.groupId];
      var framePath = framePaths[frame.groupId];
      var branchKey = framePath ?? frame.groupId;
      if (frameSource == null &&
          before != null &&
          depth < before.containers.length &&
          before.containers[depth].runtimeType == frame.runtimeType) {
        final beforeFrame = before.containers[depth];
        frameSource = frameSources[beforeFrame.groupId];
        framePath = framePaths[beforeFrame.groupId];
        // 新 groupId 保持独立分支 key，避免与前半段容器误合并。
        branchKey = frame.groupId;
      }
      while (wrapIndex < wrapPaths.length &&
          framePath != null &&
          framePath.startsWith('${wrapPaths[wrapIndex]}/')) {
        final path = wrapPaths[wrapIndex++];
        wrappers.add((path, nodes[path]!));
      }
      wrappers.add((branchKey, _structureFrame(frame, frameSource)));
    }
    while (wrapIndex < wrapPaths.length) {
      final path = wrapPaths[wrapIndex++];
      wrappers.add((path, nodes[path]!));
    }
    return wrappers;
  }

  String? lastList;
  var listSerial = 0;
  for (final block in blocks) {
    final before = old[block.id];
    final source =
        pasteSources[block.id] ??
        imageGridSources[block.id] ??
        p._sources[block.id] ??
        splitSources[block.id];
    if (block is IslandBlock) {
      final migratedLeaf = imageGridSources[block.id];
      if (before == null) {
        final wrappers = buildContainerWrappers(
          block,
          null,
          originPathForWrap[block.id],
        );
        append(wrappers, migratedLeaf ?? source ?? _semanticNodeFromBlock(block.node));
        lastList = null;
        continue;
      }
      if (source == null || before is! IslandBlock) {
        throw const SemanticEditorUnsupported('已有岛来源类型不一致');
      }
      final oldPath = p._paths[block.id]!;
      var walkPath = oldPath;
      final rawAncestors = <String>[];
      while (walkPath.lastIndexOf('/') > 0) {
        walkPath = walkPath.substring(0, walkPath.lastIndexOf('/'));
        rawAncestors.insert(0, walkPath);
      }
      final insideList = rawAncestors.any(
        (ancestorPath) => {
          'list_item',
          'bullet_list',
          'ordered_list',
        }.contains(nodes[ancestorPath]?.type),
      );
      final wrappers = insideList && listEquals(before.containers, block.containers)
          ? <(String, SemanticNode)>[
              for (final ancestorPath in rawAncestors)
                (ancestorPath, nodes[ancestorPath]!),
            ]
          : buildContainerWrappers(block, before, oldPath);
      final SemanticNode? leaf;
      if (migratedLeaf != null) {
        leaf = migratedLeaf;
      } else {
        final reorderedGrid =
            before.node is ImageGridNode &&
            block.node is ImageGridNode &&
            !identical(before.node, block.node);
        leaf = (before.node == block.node && !reorderedGrid)
            ? source
            : (_synchronizeMedia(source, before.node, block.node) ??
                  _synchronizeSemanticBlock(source, before.node, block.node));
      }
      if (leaf == null) throw const SemanticEditorUnsupported('岛修改需要明确适配');
      append(wrappers, leaf);
      lastList = null;
      continue;
    }
    final text = block as TextBlock;
    // 空文档/全岛的虚拟落点（含 EditorState._ensureTextBlock 在末位自动补出的逃生空段，
    // 它既不在旧快照也不在本次 intent.fragment 内）不参与树，首次输入才晋升。
    final isSyntheticEnsurePad =
        source == null &&
        before == null &&
        text.isParagraph &&
        text.content.length == 0 &&
        text.containers.isEmpty &&
        intent.fragment != null &&
        !intent.fragment!.any((f) => f.id == text.id) &&
        blocks.whereType<TextBlock>().length == 1;
    if ((source == null &&
            before == text &&
            text.content.length == 0 &&
            !text.isListItem &&
            text.containers.isEmpty) ||
        isSyntheticEnsurePad) {
      continue;
    }
    final wrappers = buildContainerWrappers(
      text,
      before,
      p._paths[text.id] ?? originPathForWrap[text.id],
    );
    if (text.isListItem) {
      final oldPath = p._paths[text.id];
      final listPaths = <String>[];
      if (oldPath != null) {
        var path = oldPath;
        while (path.lastIndexOf('/') > 0) {
          path = path.substring(0, path.lastIndexOf('/'));
          if ({'bullet_list', 'ordered_list'}.contains(nodes[path]!.type)) {
            listPaths.insert(0, path);
          }
        }
      }
      lastList ??= 'new_list_${listSerial++}';
      for (var depth = 0; depth <= text.depth; depth++) {
        final activeIndex = wrappers.length + 1;
        final previousList =
            activeIndex < active.length &&
                {
                  'ordered_list',
                  'bullet_list',
                }.contains(active[activeIndex].source.type)
            ? active[activeIndex]
            : null;
        final path = depth < listPaths.length
            ? listPaths[depth]
            : previousList?.key ?? '$lastList/$depth';
        final original = nodes[path];
        // 祖先列表层级 (depth < text.depth) 绝不能用最内层子项的 ordered/listStart
        // 覆写祖先类型：优先复用当前活跃的 previousList，其次回查原树对应深度祖先。
        if (depth < text.depth) {
          if (previousList != null) {
            wrappers.add((previousList.key, previousList.source));
          } else if (original != null &&
              {'ordered_list', 'bullet_list'}.contains(original.type)) {
            wrappers.add((path, original));
          } else {
            final fallbackType =
                text.ordered ? 'ordered_list' : 'bullet_list';
            final fallbackAttrs = <String, dynamic>{
              if (text.ordered) 'order': text.listStart,
              if (text.listLoose) 'tight': false,
            };
            wrappers.add((
              path,
              SemanticNode(fallbackType, attrs: fallbackAttrs),
            ));
          }
        } else {
          final attrs = {...?original?.attrs};
          if (text.ordered) {
            attrs['order'] = text.listStart;
          } else {
            attrs.remove('order');
          }
          if (text.listLoose || attrs.containsKey('tight')) {
            attrs['tight'] = !text.listLoose;
          }
          final listType = text.ordered ? 'ordered_list' : 'bullet_list';
          wrappers.add((
            path,
            original != null &&
                    original.type == listType &&
                    mapEquals(attrs, original.attrs)
                ? original
                : SemanticNode(
                    listType,
                    attrs: attrs,
                    marks: original?.marks ?? const [],
                  ),
          ));
        }
        final itemPath = oldPath != null && depth == text.depth
            ? oldPath.substring(0, oldPath.lastIndexOf('/'))
            : '$path/item';
        // 当前层 item 按稳定来源区分；嵌套层挂前项由深度路径分组。
        // 普通段落的父节点可能是 doc/引用/详情，只有真实 list_item
        // 才能复用其属性与来源，不能将任意原父节点塞进列表。
        final previousItem = activeIndex + 1 < active.length
            ? active[activeIndex + 1]
            : null;
        wrappers.add((
          depth < text.depth && previousItem != null
              ? previousItem.key
              : oldPath != null && before is TextBlock && before.isListItem
              ? itemPath
              : '$itemPath:${text.id}',
          depth < text.depth && previousItem != null
              ? previousItem.source
              : nodes[itemPath]?.type == 'list_item'
              ? nodes[itemPath]!
              : SemanticNode('list_item'),
        ));
      }
    } else {
      lastList = null;
    }
    final base = source ?? SemanticNode('paragraph');
    final attrs = {...base.attrs};
    if (text.isHeading) {
      attrs['level'] = text.headingLevel;
    } else {
      attrs.remove('level');
    }
    List<SemanticNode>? checklistContent;
    if (intent.command == 'toggleChecklist' &&
        before is TextBlock &&
        before.content != text.content) {
      checklistContent = text.content.length > before.content.length
          ? [..._newTaskPrefix(), ...base.content]
          : _sliceSemanticInline(
              base,
              before.content.length - text.content.length,
              before.content.length,
            );
    }
    final content =
        checklistContent ??
        pasteSources[text.id]?.content ??
        imageGridSources[text.id]?.content ??
        mergedContent[text.id] ??
        (splitSources.containsKey(text.id)
            ? splitSources[text.id]!.content
            : before is TextBlock && source != null
            ? before.content == text.content
                  ? source.content
                  : SemanticEditorProjection._rewrite(
                      source,
                      before.content,
                      text.content,
                    )
            : SemanticEditorProjection._rewrite(
                base,
                EditableTextContent.empty,
                text.content,
              ));
    final type = text.isHeading ? 'heading' : 'paragraph';
    final leaf =
        type == base.type &&
            mapEquals(attrs, base.attrs) &&
            listEquals(content, base.content)
        ? base
        : SemanticNode(type, attrs: attrs, marks: base.marks, content: content);
    append(wrappers, leaf);
  }
  return root.build();
}

class _StructureBranch {
  _StructureBranch(this.key, this.source);
  final String key;
  final SemanticNode source;
  final List<Object> children = [];
  SemanticNode build() {
    final content = <SemanticNode>[
      if (source.type == 'details' &&
          source.content.firstOrNull?.type == 'summary')
        source.content.first,
      for (final child in children)
        child is _StructureBranch ? child.build() : child as SemanticNode,
    ];
    return listEquals(content, source.content)
        ? source
        : source.copy(content: content);
  }
}

SemanticNode _structureFrame(ContainerFrame frame, SemanticNode? old) {
  final attrs = {...?old?.attrs};
  String type;
  List<SemanticNode> content = old?.content ?? const [];
  switch (frame) {
    case QuoteFrame():
      type = 'blockquote';
      if (frame.aiGenerated) attrs['ai'] = true;
    case QuoteCardFrame f:
      type = 'quote';
      if (frame.aiGenerated) attrs['ai'] = true;
      attrs['username'] = f.username;
      if (f.postNumber != null || attrs.containsKey('postNumber')) {
        attrs['postNumber'] = f.postNumber;
      }
      if (f.topicId != null || attrs.containsKey('topicId')) {
        attrs['topicId'] = f.topicId;
      }
      if (f.full || attrs.containsKey('full')) attrs['full'] = f.full;
      if (f.displayName != null || attrs.containsKey('displayName')) {
        attrs['displayName'] = f.displayName;
      }
    case DetailsFrame f:
      type = 'details';
      if (frame.aiGenerated) attrs['ai'] = true;
      if (f.open || attrs.containsKey('open')) attrs['open'] = f.open;
      if (content.firstOrNull?.textContent != f.summary) {
        content = [
          SemanticNode(
            'summary',
            content: f.summary.isEmpty
                ? const []
                : [SemanticNode('text', text: f.summary)],
          ),
        ];
      }
    case TocFrame():
      type = 'toc';
    case ExcerptFrame():
      type = 'excerpt';
    case SpoilerFrame():
      type = 'spoiler';
    case CalloutFrame f:
      type = 'callout';
      if (f.typeRaw != 'note' || attrs.containsKey('typeRaw')) {
        attrs['typeRaw'] = f.typeRaw;
      }
      if (f.title != null || attrs.containsKey('title')) {
        attrs['title'] = f.title;
      }
      if (f.foldable != null || attrs.containsKey('foldable')) {
        attrs['foldable'] = f.foldable;
      }
  }
  if (old != null &&
      type == old.type &&
      mapEquals(attrs, old.attrs) &&
      identical(content, old.content)) {
    return old;
  }
  return SemanticNode(
    type,
    attrs: attrs,
    marks: old?.marks ?? const [],
    content: content,
  );
}
