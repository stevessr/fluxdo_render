/// 语义树的保守可逆编辑适配；不经过 Markdown 或阅读端反向转换。
library;

import 'dart:collection';
import 'package:flutter/foundation.dart';
import 'dart:ui' show TextAlign;
import '../../node/node.dart';
import '../../parser/paragraph_parser.dart';
import '../model/editable_text_content.dart';
import '../model/editor_object.dart';
import '../model/editor_state.dart';
import '../model/raw_media_html.dart';
import '../model/inline_spin.dart';
import 'document.dart';
import 'document_codec.dart';

export 'document.dart';

part 'structural_projection.dart';
part 'operation_adapters.dart';
part 'fragment_operations.dart';
part 'transient_operations.dart';
part 'inline_projection.dart';
part 'media_projection.dart';
part 'block_projection.dart';
part 'export_operations.dart';

const _semanticMarkRank = {
  'em': 0,
  'strong': 1,
  'underline': 2,
  'strikethrough': 3,
  'spoiler': 4,
  'link': 5,
  'code': 6,
};

class SemanticEditorUnsupported implements Exception {
  const SemanticEditorUnsupported(this.message);
  final String message;
  @override
  String toString() => 'SemanticEditorUnsupported: $message';
}

const _kinds = {
  'em': MarkKind.em,
  'strong': MarkKind.strong,
  'code': MarkKind.inlineCode,
  'link': MarkKind.link,
  'underline': MarkKind.underline,
  'strikethrough': MarkKind.lineThrough,
  'spoiler': MarkKind.spoilerInline,
};

const _semanticKindToType = {
  MarkKind.em: 'em',
  MarkKind.strong: 'strong',
  MarkKind.inlineCode: 'code',
  MarkKind.link: 'link',
  MarkKind.underline: 'underline',
  MarkKind.lineThrough: 'strikethrough',
  MarkKind.spoilerInline: 'spoiler',
};

const _expandableContainers = {
  'callout',
  'wrap',
  'excerpt',
  'toc',
  'spoiler',
  'blockquote',
  'quote',
  'list_item',
  'ordered_list',
  'bullet_list',
};

/// 原树是唯一事实来源；投影块 id 只在本实例内稳定。
/// 未支持的结构操作显式失败，不从扁平块猜测丢失的容器边界。
class SemanticEditorProjection {
  /// 测试可见：统计全树 `SemanticEditorProjection.project` 执行次数（仅 debug/test 模式计数）。
  @visibleForTesting
  static int debugFullProjectCount = 0;

  /// 测试可见：统计 `synchronizeSnapshot` 命中原位快路径次数（仅 debug/test 模式计数）。
  @visibleForTesting
  static int debugFastPathCount = 0;

  SemanticEditorProjection._(this.source)
    : _blocks = [],
      _sources = {},
      _paths = {},
      _transients = {};

  SemanticEditorProjection._fast(
    this.source, {
    required List<EditorBlock> blocks,
    required Map<String, SemanticNode> sources,
    required Map<String, String> paths,
    required Map<Object, List<String>> transients,
  }) : _blocks = blocks,
       _sources = sources,
       _paths = paths,
       _transients = transients;

  final SemanticNode source;
  final List<EditorBlock> _blocks;
  final Map<String, SemanticNode> _sources;
  final Map<String, String> _paths;
  // token 绑定稳定块来源，不用节点值相等判断身份。
  final Map<Object, List<String>> _transients;
  SemanticEditorProjection? _stalePadPruned;
  List<EditorBlock> get blocks => List.unmodifiable(_blocks);
  Map<String, SemanticNode> get sources => Map.unmodifiable(_sources);

  factory SemanticEditorProjection.project(SemanticNode source) {
    assert(() {
      debugFullProjectCount++;
      return true;
    }());
    if (source.type != 'doc') {
      throw const SemanticEditorUnsupported('根节点必须是 doc');
    }
    final result = SemanticEditorProjection._(source);
    result._walk(source, '', const [], null, 0);
    if (!result._blocks.any((b) => b is TextBlock)) {
      result._blocks.add(
        TextBlock(id: 'semantic_pad', content: EditableTextContent.empty),
      );
    }
    return result;
  }

  void _walk(
    SemanticNode n,
    String path,
    List<ContainerFrame> frames,
    SemanticNode? list,
    int depth, {
    bool livePhoto = false,
  }) {
    final id = 'semantic_${_blocks.length}';
    final inline = _inline(n);
    if ({'paragraph', 'heading'}.contains(n.type) &&
        inline != null &&
        (n.type != 'heading' ||
            (n.attrs['level'] is int &&
                n.attrs['level'] >= 1 &&
                n.attrs['level'] <= 6))) {
      _add(
        path,
        n,
        TextBlock(
          id: id,
          content: inline,
          kind: n.type == 'heading'
              ? TextBlockKind.heading
              : list != null
              ? TextBlockKind.listItem
              : TextBlockKind.paragraph,
          headingLevel: n.type == 'heading' ? n.attrs['level'] as int : 1,
          containers: frames,
          depth: depth,
          ordered: list?.type == 'ordered_list',
          listStart: list?.attrs['order'] is int
              ? list!.attrs['order'] as int
              : 1,
          listLoose: list != null && list.attrs['tight'] == false,
        ),
      );
      return;
    }
    final media = _projectMedia(n, id);
    if (media != null) {
      _add(
        path,
        n,
        IslandBlock(
          id: id,
          node: livePhoto && media is VideoNode && media.poster != null
              ? media.asLivePhoto()
              : media,
          containers: frames,
        ),
      );
      return;
    }
    final block = _projectSemanticBlock(n, id);
    if (block != null) {
      _add(path, n, IslandBlock(id: id, node: block, containers: frames));
      return;
    }
    var nextFrames = frames;
    var children = n.content;
    var skip = 0;
    if (n.type == 'callout') {
      nextFrames = [
        ...frames,
        CalloutFrame(
          kind: CalloutKind.fromType(n.attrs['typeRaw'] as String? ?? 'note'),
          groupId: 'semantic_frame_$path',
          typeRaw: n.attrs['typeRaw'] as String? ?? 'note',
          title: n.attrs['title'] as String?,
          foldable: n.attrs['foldable'] as bool?,
        ),
      ];
    } else if (n.type == 'wrap') {
      // wrap 无额外显示 frame；嵌套归属与属性由来源路径保留。
      nextFrames = frames;
    } else if (n.type == 'toc') {
      nextFrames = [...frames, TocFrame(groupId: 'semantic_frame_$path')];
    } else if (n.type == 'excerpt') {
      nextFrames = [...frames, ExcerptFrame(groupId: 'semantic_frame_$path')];
    } else if (n.type == 'spoiler') {
      nextFrames = [...frames, SpoilerFrame(groupId: 'semantic_frame_$path')];
    } else if (n.type == 'blockquote') {
      nextFrames = [...frames, QuoteFrame(groupId: 'semantic_frame_$path', aiGenerated: n.attrs['ai'] == true)];
    } else if (n.type == 'quote') {
      nextFrames = [
        ...frames,
        QuoteCardFrame(
          aiGenerated: n.attrs['ai'] == true,
          groupId: 'semantic_frame_$path',
          username: '${n.attrs['username'] ?? ''}',
          displayName: n.attrs['displayName']?.toString(),
          postNumber: int.tryParse('${n.attrs['postNumber']}'),
          topicId: int.tryParse('${n.attrs['topicId']}'),
          full: n.attrs['full'] == true,
        ),
      ];
    } else if (n.type == 'details' &&
        children.isNotEmpty &&
        children.first.type == 'summary') {
      nextFrames = [
        ...frames,
        DetailsFrame(
          aiGenerated: n.attrs['ai'] == true,
          groupId: 'semantic_frame_$path',
          summary: children.first.textContent,
          open: n.attrs['open'] == true,
        ),
      ];
      skip = 1; // summary 原树保留，当前仅编辑正文。
    } else if (!{
      'doc',
      'list_item',
      'ordered_list',
      'bullet_list',
    }.contains(n.type)) {
      _opaque(path, n, id, frames);
      return;
    }
    if (children.length == skip && n.type != 'doc') {
      _opaque(path, n, id, frames); // 空容器不可虚构正文，整体保留。
      return;
    }
    final isList = {'ordered_list', 'bullet_list'}.contains(n.type);
    for (var i = skip; i < children.length; i++) {
      _walk(
        children[i],
        '$path/$i',
        nextFrames,
        isList ? n : list,
        isList && list != null ? depth + 1 : depth,
        livePhoto: livePhoto ||
            (n.type == 'wrap' && n.attrs['data-wrap'] == 'live-photo'),
      );
    }
  }

  void _add(String path, SemanticNode n, EditorBlock block) {
    _blocks.add(block);
    _sources[block.id] = n;
    _paths[block.id] = path;
  }

  void _opaque(
    String path,
    SemanticNode n,
    String id,
    List<ContainerFrame> frames,
  ) {
    // 仅占位，不将 JSON 冒充可提交的 rawMarkdown；宿主尚未接入此适配。
    _add(
      path,
      n,
      IslandBlock(
        id: id,
        node: CodeBlockNode(id: id, code: '不透明语义节点：${n.type}'),
        containers: frames,
      ),
    );
  }

  static EditableTextContent? _inline(SemanticNode n) {
    final text = StringBuffer();
    final marks = <MarkSpan>[];
    final atoms = <int, InlineNode>{};
    final softBreaks = <int>{};
    for (final c in n.content) {
      if (c.type == 'html_inline') {
        final nested = _projectSemanticHtml(c);
        if (nested == null) return null;
        final start = text.length;
        text.write(nested.text);
        marks.addAll(
          nested.marks.map(
            (m) => m.copyWith(start: m.start + start, end: m.end + start),
          ),
        );
        atoms.addAll(nested.atoms.map((k, v) => MapEntry(k + start, v)));
        softBreaks.addAll(nested.softBreaks.map((v) => v + start));
        continue;
      }
      final atom = _semanticInlineAtom(c);
      if (atom != null) {
        final start = text.length;
        atoms[start] = atom;
        text.write(kAtomChar);
        for (final mark in c.marks) {
          // 特殊链接已由 LinkRun 承载，不再叠加同一 link。
          if (atom is LinkRun && mark.type == 'link') continue;
          marks.add(
            MarkSpan(
              start: start,
              end: text.length,
              kind: _kinds[mark.type]!,
              attr: mark.type == 'link' ? mark.attrs['href'] as String : null,
              isAutoLink: mark.type == 'link' ? false : null,
            ),
          );
        }
        continue;
      }
      final isBreak = _semanticInlineBreak(c);
      if ((!isBreak &&
              (c.type != 'text' ||
                  c.text == null ||
                  c.text!.isEmpty ||
                  c.content.isNotEmpty)) ||
          !_validSemanticInlineMarks(c) ||
          c.marks.any(
            (m) =>
                !_kinds.containsKey(m.type) ||
                (m.type == 'link' &&
                    (!_validSemanticLinkAttrs(m.attrs) ||
                        m.attrs['href'] is! String ||
                        m.attrs['attachment'] == true ||
                        !{null, 'linkify', 'bare'}.contains(m.attrs['markup']))),
          )) {
        return null;
      }
      final start = text.length;
      if (isBreak && c.attrs['soft'] == true) softBreaks.add(start);
      text.write(isBreak ? '\n' : c.text);
      for (final m in c.marks) {
        marks.add(
          MarkSpan(
            start: start,
            end: text.length,
            kind: _kinds[m.type]!,
            attr: m.type == 'link' ? m.attrs['href'] as String : null,
            isAutoLink: m.type == 'link'
                ? {'linkify', 'bare'}.contains(m.attrs['markup'])
                : null,
          ),
        );
      }
    }
    return EditableTextContent(
      text: text.toString(),
      marks: marks,
      atoms: atoms,
      softBreaks: softBreaks,
    );
  }

  /// 已批准树与稳定块 id 一起成为下一次同步的不可变来源快照。
  SemanticEditorProjection synchronizeSnapshot(
    List<EditorBlock> current, {
    EditorStructureIntent? intent,
  }) {
    if (_transients.isNotEmpty) {
      _validateTransients(this, current);
    }
    // 文本编辑快路径：无虚拟落点且为原位同块表编辑（不含 addImageAtomToGrid 跨块迁图）时，
    // 跳过全树重投影与全树旧节点收集，仅校验受改块及受改路径祖先链。
    if (_sources.length == _blocks.length) {
      if (intent == null) {
        final inPlace = _synchronizeInPlace(current);
        if (inPlace != null) {
          return _buildFastPathSnapshot(current, inPlace);
        }
      } else if (intent.command != 'toggleChecklist' &&
          intent.command != 'addImageAtomToGrid' &&
          _canSynchronizeInPlaceWithIntent(current)) {
        final inPlace = _synchronizeInPlace(
          current,
          allowNewAtoms: intent.command == 'insertAtom',
        );
        if (inPlace != null) {
          return _buildFastPathSnapshot(current, inPlace);
        }
      }
    }
    final tree = intent == null
        ? synchronize(current)
        : _applyStructureIntent(this, current, intent);
    final projected = SemanticEditorProjection.project(tree);
    bool isStaleVirtualPad(EditorBlock b) =>
        !_sources.containsKey(b.id) &&
        b is TextBlock &&
        b.isParagraph &&
        b.containers.isEmpty &&
        b.content.length == 0 &&
        _blocks.any((old) => old.id == b.id && !_sources.containsKey(old.id));

    List<EditorBlock> projectedBlocks = projected._blocks;
    List<EditorBlock> effectiveCurrent = current;
    var hasStalePad = false;

    if (projectedBlocks.length != current.length) {
      final hasRealText = projectedBlocks.any(
        (b) => b is TextBlock && projected._sources.containsKey(b.id),
      );
      final withoutStalePads = [
        for (final b in current)
          if (!isStaleVirtualPad(b)) b,
      ];
      if (hasRealText &&
          withoutStalePads.length < current.length &&
          withoutStalePads.length == projectedBlocks.length) {
        effectiveCurrent = withoutStalePads;
        hasStalePad = true;
      } else if (projectedBlocks.length == current.length + 1 &&
          projectedBlocks.last is TextBlock &&
          !projected._sources.containsKey(projectedBlocks.last.id)) {
        // 全岛文档删除唯一正文段后不强迫 EditorState 立即多出虚拟落点。
        projectedBlocks = projectedBlocks.sublist(0, current.length);
      } else {
        throw const SemanticEditorUnsupported('结构投影块数不一致');
      }
    }

    SemanticEditorProjection buildResult(
      List<EditorBlock> actualBlocks,
      List<EditorBlock> generatedBlocks,
    ) {
      final snap = SemanticEditorProjection._(tree);
      snap._transients.addAll(_transients);
      for (var i = 0; i < actualBlocks.length; i++) {
        final generated = generatedBlocks[i];
        final actual = actualBlocks[i];
        if (generated is TextBlock && actual is TextBlock) {
          if (!_sameEditableContent(generated.content, actual.content) ||
              generated.kind != actual.kind ||
              generated.depth != actual.depth ||
              (actual.isListItem &&
                  (generated.ordered != actual.ordered ||
                      generated.listStart != actual.listStart ||
                      generated.listLoose != actual.listLoose)) ||
              generated.headingLevel != actual.headingLevel ||
              generated.containers.length != actual.containers.length) {
            throw const SemanticEditorUnsupported('结构投影语义不一致');
          }
        } else if (generated is! IslandBlock ||
            actual is! IslandBlock ||
            generated.containers.length != actual.containers.length) {
          throw const SemanticEditorUnsupported('结构投影不透明边界不一致');
        }
        snap._blocks.add(actual);
        final node = projected._sources[generated.id];
        if (node != null) {
          snap._sources[actual.id] = node;
          snap._paths[actual.id] = projected._paths[generated.id]!;
        }
      }
      return snap;
    }

    final prunedSnap = buildResult(effectiveCurrent, projectedBlocks);
    _checkSemanticTreeDelta(this, prunedSnap);
    if (!hasStalePad) return prunedSnap;

    // 保留当前事务快照与待退场的干净快照，提交后经 remapDocumentHistory 自动清理残留 semantic_pad。
    final result = SemanticEditorProjection._(tree);
    result._transients.addAll(_transients);
    result._blocks.addAll(current);
    result._sources.addAll(prunedSnap._sources);
    result._paths.addAll(prunedSnap._paths);
    result._stalePadPruned = prunedSnap;
    return result;
  }

  /// 快路径快照构建：仅对受改块做回投影一致性校验，未改块直接复用旧引用，
  /// 并按受改路径做定点 Schema 校验。
  SemanticEditorProjection _buildFastPathSnapshot(
    List<EditorBlock> current,
    _InPlaceSyncResult inPlace,
  ) {
    assert(() {
      debugFastPathCount++;
      return true;
    }());
    final changedIndices = inPlace.changedBlockIndices;
    if (changedIndices.isEmpty) {
      if (_transients.isEmpty) {
        return this;
      }
      final snap = SemanticEditorProjection._fast(
        inPlace.tree,
        blocks: _blocks,
        sources: _sources,
        paths: _paths,
        transients: Map<Object, List<String>>.of(_transients),
      );
      _checkSemanticTreeFastDelta(this, snap, const {});
      return snap;
    }

    final nextBlocks = List<EditorBlock>.of(_blocks);
    final nextSources = Map<String, SemanticNode>.of(_sources);
    final schemaChangedPaths = <String, SemanticNode>{};

    for (final idx in changedIndices) {
      final actual = current[idx];
      final path = _paths[actual.id]!;
      final oldNode = _sources[actual.id]!;
      final newNode = inPlace.changedNodesByPath[path]!;
      _validateFastPathBlock(actual, newNode);
      nextBlocks[idx] = actual;
      nextSources[actual.id] = newNode;
      if (!identical(newNode, oldNode)) {
        schemaChangedPaths[path] = newNode;
      }
    }

    final snap = SemanticEditorProjection._fast(
      inPlace.tree,
      blocks: nextBlocks,
      sources: nextSources,
      paths: _paths,
      transients: _transients.isEmpty
          ? <Object, List<String>>{}
          : Map<Object, List<String>>.of(_transients),
    );
    _checkSemanticTreeFastDelta(this, snap, schemaChangedPaths);
    return snap;
  }

  static void _validateFastPathBlock(
    EditorBlock actual,
    SemanticNode newNode,
  ) {
    if (actual is TextBlock) {
      final validTextNode =
          (newNode.type == 'paragraph' || newNode.type == 'heading') &&
          (newNode.type != 'heading' ||
              (newNode.attrs['level'] is int &&
                  (newNode.attrs['level'] as int) >= 1 &&
                  (newNode.attrs['level'] as int) <= 6));
      final projectedInline = validTextNode ? _inline(newNode) : null;
      if (projectedInline == null) {
        throw const SemanticEditorUnsupported('结构投影不透明边界不一致');
      }
      final expectedLevel =
          newNode.type == 'heading' ? newNode.attrs['level'] as int : 1;
      if (!_sameEditableContent(projectedInline, actual.content) ||
          expectedLevel != actual.headingLevel) {
        throw const SemanticEditorUnsupported('结构投影语义不一致');
      }
      return;
    }
    if (actual is IslandBlock) {
      final isTextNode =
          (newNode.type == 'paragraph' || newNode.type == 'heading') &&
          (newNode.type != 'heading' ||
              (newNode.attrs['level'] is int &&
                  (newNode.attrs['level'] as int) >= 1 &&
                  (newNode.attrs['level'] as int) <= 6)) &&
          _inline(newNode) != null;
      if (isTextNode) {
        throw const SemanticEditorUnsupported('结构投影不透明边界不一致');
      }
      if (_projectMedia(newNode, actual.id) != null) return;
      if (_projectSemanticBlock(newNode, actual.id) != null) return;
      if (newNode.type == 'doc') {
        throw const SemanticEditorUnsupported('结构投影块数不一致');
      }
      if (newNode.type == 'details') {
        if (newNode.content.length > 1 &&
            newNode.content.first.type == 'summary') {
          throw const SemanticEditorUnsupported('结构投影块数不一致');
        }
      } else if (_expandableContainers.contains(newNode.type) &&
          newNode.content.isNotEmpty) {
        throw const SemanticEditorUnsupported('结构投影块数不一致');
      }
      return;
    }
    throw const SemanticEditorUnsupported('结构投影不透明边界不一致');
  }

  /// 对齐 `_applyStructureIntent` 的原位编辑前置条件：
  /// 未改块直接 `identical` O(1) 短路，仅允许同 ID 文本块改 content/headingLevel
  /// 或同 ID 同容器岛块更新；块类型、列表或容器变化必须返回 false 回退结构意图。
  bool _canSynchronizeInPlaceWithIntent(List<EditorBlock> current) {
    if (current.length != _blocks.length) return false;
    for (var i = 0; i < current.length; i++) {
      final a = _blocks[i], b = current[i];
      if (identical(a, b)) continue;
      if (a.id != b.id) return false;
      if (a is TextBlock && b is TextBlock) {
        if (a.copyWith(content: b.content, headingLevel: b.headingLevel) != b) {
          return false;
        }
      } else if (a is IslandBlock && b is IslandBlock) {
        if (!listEquals(a.containers, b.containers)) return false;
      } else {
        return false;
      }
    }
    return true;
  }

  _InPlaceSyncResult? _synchronizeInPlace(
    List<EditorBlock> current, {
    bool allowNewAtoms = false,
  }) {
    if (current.length != _blocks.length) return null;
    for (var i = 0; i < current.length; i++) {
      if (current[i].id != _blocks[i].id) return null;
    }
    final changes = <String, SemanticNode>{};
    final changedBlockIndices = <int>[];
    for (var i = 0; i < current.length; i++) {
      final old = _blocks[i], next = current[i];
      if (identical(old, next)) continue;
      final reorderedGrid = old is IslandBlock &&
          next is IslandBlock &&
          old.node is ImageGridNode &&
          next.node is ImageGridNode &&
          !identical(old.node, next.node);
      if (old == next && !reorderedGrid) continue;
      final node = _sources[old.id];
      if (old is IslandBlock &&
          next is IslandBlock &&
          listEquals(old.containers, next.containers) &&
          node != null) {
        final media =
            _synchronizeMedia(node, old.node, next.node) ??
            _synchronizeSemanticBlock(node, old.node, next.node);
        if (media != null) {
          changes[_paths[old.id]!] = media;
          changedBlockIndices.add(i);
          continue;
        }
      }
      if (old is! TextBlock || next is! TextBlock || node == null) {
        throw const SemanticEditorUnsupported('不透明节点或虚拟落点不能编辑');
      }
      if (old.copyWith(
                content: next.content,
                headingLevel: next.headingLevel,
              ) !=
              next ||
          (!old.isHeading && old.headingLevel != next.headingLevel)) {
        throw const SemanticEditorUnsupported('容器、列表、块类型结构变化尚不支持');
      }
      changes[_paths[old.id]!] = node.copy(
        attrs: old.headingLevel == next.headingLevel
            ? null
            : {...node.attrs, 'level': next.headingLevel},
        content: old.content == next.content
            ? null
            : _rewrite(
                node,
                old.content,
                next.content,
                allowNewAtoms: allowNewAtoms,
              ),
      );
      changedBlockIndices.add(i);
    }
    if (changes.isEmpty) {
      return _InPlaceSyncResult(
        tree: source,
        changedNodesByPath: const {},
        changedBlockIndices: const [],
      );
    }
    final tree = _applyPathChanges(source, changes);
    return _InPlaceSyncResult(
      tree: tree,
      changedNodesByPath: changes,
      changedBlockIndices: changedBlockIndices,
    );
  }

  SemanticNode synchronize(
    List<EditorBlock> current, {
    bool allowNewAtoms = false,
  }) {
    final inPlace = _synchronizeInPlace(current, allowNewAtoms: allowNewAtoms);
    if (inPlace != null) return inPlace.tree;
    return _synchronizeStructure(this, current);
  }

  /// 单一连续替换的来源归属；无法唯一归属 attrs 的跨段替换必须拒绝。
  static List<SemanticNode> _rewrite(
    SemanticNode parent,
    EditableTextContent old,
    EditableTextContent next, {
    bool allowNewAtoms = false,
  }) {
    if (parent.content.any((n) => n.type == 'html_inline')) {
      return _rewriteSemanticNested(
        parent,
        old,
        next,
        allowNewAtoms: allowNewAtoms,
      );
    }
    // 纯 HTML 样式以成对标签保存。先生成带常规 marks 的内容，再按投影
    // 坐标包裹样式，跨越加粗、链接等边界时仍保留其原始语义。
    final html = next.marks
        .where((m) => !_semanticKindToType.containsKey(m.kind))
        .firstOrNull;
    if (html != null) {
      final tag = _semanticHtmlStyles.entries
          .where((e) => e.value == html.kind)
          .firstOrNull
          ?.key;
      if (tag != null && html.end > html.start) {
        final inner = EditableTextContent(
          text: next.text,
          marks: [...next.marks]..remove(html),
          atoms: next.atoms,
          softBreaks: next.softBreaks,
        );
        final base = parent.copy(
          content: _rewrite(parent, old, inner, allowNewAtoms: allowNewAtoms),
        );
        return [
          ..._sliceSemanticInline(base, 0, html.start),
          SemanticNode(
            'html_inline',
            attrs: {'tag': tag},
            content: _sliceSemanticInline(base, html.start, html.end),
          ),
          ..._sliceSemanticInline(base, html.end, next.length),
        ];
      }
    }
    for (final offset in next.softBreaks) {
      if (offset < 0 ||
          offset >= next.length ||
          next.text.codeUnitAt(offset) != 0x0A) {
        throw const SemanticEditorUnsupported('软换行坐标与文本不一致');
      }
    }

    // 文本变化时不能把相邻的 FFFC 当作同一个来源；优先匹配保留的实例。
    final textUnchanged =
        identical(old.text, next.text) || old.text == next.text;
    var prefix = 0;
    var suffix = 0;
    if (textUnchanged) {
      prefix = old.length;
    } else {
      final Set<InlineNode>? oldAtomIdentities = old.atoms.isNotEmpty
          ? (Set<InlineNode>.identity()..addAll(old.atoms.values))
          : null;
      bool sameUnit(int a, int b) {
        if (old.text.codeUnitAt(a) != next.text.codeUnitAt(b)) return false;
        if (!old.atoms.containsKey(a)) return true;
        final atom = next.atoms[b];
        if (atom != null && oldAtomIdentities!.contains(atom)) {
          return identical(old.atoms[a], atom);
        }
        return old.atoms[a] == atom;
      }

      final minLen = old.length < next.length ? old.length : next.length;
      while (prefix < minLen && sameUnit(prefix, prefix)) {
        prefix++;
      }
      final maxSuffix = minLen - prefix;
      while (suffix < maxSuffix &&
          sameUnit(old.length - suffix - 1, next.length - suffix - 1)) {
        suffix++;
      }
    }

    // 预扫描 parent.content：建偏移区间、缓存 atom/break 判定、预索引候选 mark 与复用桶。
    bool isAutoMark(SemanticMark m) =>
        m.attrs['markup'] == 'linkify' || m.attrs['markup'] == 'bare';

    final origNodes = <_InlineOriginInfo>[];
    final nonLinkCandidates = <String, _MarkCandidateBucket>{};
    final linkCandidates = <(Object?, bool), _MarkCandidateBucket>{};
    final oldNodesByKey = <(String, String?), List<SemanticNode>>{};

    var oldCursor = 0;
    for (final n in parent.content) {
      final atom = _semanticInlineAtom(n);
      final isBreak = atom == null && _semanticInlineBreak(n);
      final isPlainText = n.type == 'text' && atom == null;
      final len = (atom != null || isBreak) ? 1 : n.text!.length;
      origNodes.add(
        _InlineOriginInfo(
          start: oldCursor,
          end: oldCursor + len,
          node: n,
          atom: atom,
          isBreak: isBreak,
          isPlainText: isPlainText,
        ),
      );
      oldCursor += len;

      (oldNodesByKey[(n.type, n.text)] ??= <SemanticNode>[]).add(n);
      for (final m in n.marks) {
        if (m.type == 'link') {
          final key = (m.attrs['href'], isAutoMark(m));
          final bucket = linkCandidates[key];
          if (bucket == null) {
            linkCandidates[key] = _MarkCandidateBucket(m);
          } else if (!bucket.ambiguous &&
              !sameSemanticMarks([m], [bucket.first])) {
            bucket.ambiguous = true;
          }
        } else {
          final bucket = nonLinkCandidates[m.type];
          if (bucket == null) {
            nonLinkCandidates[m.type] = _MarkCandidateBucket(m);
          } else if (!bucket.ambiguous &&
              !sameSemanticMarks([m], [bucket.first])) {
            bucket.ambiguous = true;
          }
        }
      }
    }

    // 计算替换窗口的新增文本归属，跨不同 text attrs 必须拒绝。
    final oldEditEnd = old.length - suffix;
    final nextEditEnd = next.length - suffix;
    SemanticNode? insertedOrigin;
    var hasAffectedPlainText = false;
    for (final info in origNodes) {
      if (info.end <= prefix) continue;
      if (info.start >= oldEditEnd) break;
      if (!info.isPlainText) continue;
      if (!hasAffectedPlainText) {
        hasAffectedPlainText = true;
        insertedOrigin = info.node;
      } else if (!mapEquals(info.node.attrs, insertedOrigin!.attrs)) {
        throw const SemanticEditorUnsupported('跨不同 text attrs 的替换归属不明确');
      }
    }
    if (!hasAffectedPlainText && oldCursor > 0) {
      final nearbyOffset = prefix == 0 ? 0 : prefix - 1;
      for (final info in origNodes) {
        if (nearbyOffset >= info.start && nearbyOffset < info.end) {
          insertedOrigin = info.isPlainText ? info.node : null;
          break;
        }
      }
    }

    _validateSemanticAtomEdit(old, next);
    if (next.length == 0) return const [];

    // 按 [0, prefix)、[prefix, nextEditEnd)、[nextEditEnd, next.length) 构造来源区间序列。
    final originSegments = <_OriginSegment>[];
    if (prefix > 0) {
      for (final info in origNodes) {
        if (info.start >= prefix) break;
        final segEnd = info.end < prefix ? info.end : prefix;
        if (segEnd > info.start) {
          originSegments.add(
            _OriginSegment(
              start: info.start,
              end: segEnd,
              node: info.node,
              atom: info.atom,
              isBreak: info.isBreak,
              isPlainText: info.isPlainText,
              isWholeUnmodifiedTextNode:
                  info.isPlainText && info.end <= prefix,
            ),
          );
        }
      }
    }
    if (prefix < nextEditEnd) {
      originSegments.add(
        _OriginSegment(
          start: prefix,
          end: nextEditEnd,
          node: insertedOrigin,
          atom: null,
          isBreak: false,
          isPlainText: insertedOrigin != null,
          isWholeUnmodifiedTextNode: false,
        ),
      );
    }
    if (suffix > 0) {
      final shift = nextEditEnd - oldEditEnd;
      for (final info in origNodes) {
        if (info.end <= oldEditEnd) continue;
        final segStart = info.start > oldEditEnd ? info.start : oldEditEnd;
        if (info.end > segStart) {
          originSegments.add(
            _OriginSegment(
              start: segStart + shift,
              end: info.end + shift,
              node: info.node,
              atom: info.atom,
              isBreak: info.isBreak,
              isPlainText: info.isPlainText,
              isWholeUnmodifiedTextNode:
                  info.isPlainText && info.start >= oldEditEnd,
            ),
          );
        }
      }
    }

    _OriginSegment originAt(int offset) {
      var lo = 0;
      var hi = originSegments.length - 1;
      while (lo <= hi) {
        final mid = (lo + hi) >> 1;
        final seg = originSegments[mid];
        if (offset < seg.start) {
          hi = mid - 1;
        } else if (offset >= seg.end) {
          lo = mid + 1;
        } else {
          return seg;
        }
      }
      return originSegments.last;
    }

    // 显式允许新增 atom 时为无原子来源的哨兵位置构造新语义节点。
    Map<int, ({SemanticNode node, InlineNode? atom})>? atomOverrides;
    if (allowNewAtoms && next.atoms.isNotEmpty) {
      for (final entry in next.atoms.entries) {
        final seg = originAt(entry.key);
        if (seg.node == null || seg.atom == null) {
          final created = _newSemanticAtom(entry.value);
          (atomOverrides ??= {})[entry.key] = (
            node: created,
            atom: _semanticInlineAtom(created),
          );
        }
      }
    }

    // 收集有序切点：来源边界、mark 起止边界、atom 边界、换行符边界。
    final cuts = <int>[0, next.length];
    for (final seg in originSegments) {
      cuts.add(seg.start);
      cuts.add(seg.end);
    }

    final effectiveSpans = <_ActiveMarkEntry>[];
    for (var idx = 0; idx < next.marks.length; idx++) {
      final span = next.marks[idx];
      final start = span.start < 0 ? 0 : span.start;
      final end = span.end > next.length ? next.length : span.end;
      if (start < end) {
        effectiveSpans.add(
          _ActiveMarkEntry(start: start, end: end, order: idx, span: span),
        );
        cuts.add(start);
        cuts.add(end);
      }
    }
    if (effectiveSpans.length > 1) {
      effectiveSpans.sort((a, b) {
        final c = a.start.compareTo(b.start);
        return c != 0 ? c : a.order.compareTo(b.order);
      });
    }

    for (final pos in next.atoms.keys) {
      cuts.add(pos);
      cuts.add(pos + 1);
    }
    var nlPos = next.text.indexOf('\n');
    while (nlPos >= 0) {
      cuts.add(nlPos);
      cuts.add(nlPos + 1);
      nlPos = next.text.indexOf('\n', nlPos + 1);
    }

    cuts.sort();
    var uniqueLen = 1;
    for (var i = 1; i < cuts.length; i++) {
      if (cuts[i] != cuts[uniqueLen - 1]) {
        cuts[uniqueLen++] = cuts[i];
      }
    }

    SemanticNode reuseOrKeep(SemanticNode rawNode) {
      final node =
          rawNode.type == 'text' &&
                  rawNode.attrs.containsKey('literalSource') &&
                  rawNode.attrs['literalSource'] != rawNode.text
              ? rawNode.copy(attrs: _attrsWithoutLiteralSource(rawNode.attrs))
              : rawNode;
      final bucket = oldNodesByKey[(node.type, node.text)];
      if (bucket != null) {
        for (final oldNode in bucket) {
          if (listEquals(oldNode.content, node.content) &&
              mapEquals(oldNode.attrs, node.attrs) &&
              sameSemanticMarks(oldNode.marks, node.marks)) {
            return oldNode;
          }
        }
      }
      return node;
    }

    List<SemanticMark> resolveMarks(
      SemanticNode? originNode,
      List<_ActiveMarkEntry> activeSpans,
    ) {
      if (activeSpans.isEmpty) return const <SemanticMark>[];
      final marks = <SemanticMark>[];
      final originMarks = originNode?.marks;
      for (final entry in activeSpans) {
        final span = entry.span;
        final type = _semanticKindToType[span.kind];
        if (type == null) {
          throw const SemanticEditorUnsupported('新增 mark 尚未适配');
        }
        final wantsAutoLink = type == 'link' && span.isAutoLink == true;
        SemanticMark? originMark;
        if (originMarks != null) {
          for (final m in originMarks) {
            if (m.type == type) {
              originMark = m;
              break;
            }
          }
        }
        final SemanticMark? local;
        if (originMark == null) {
          local = null;
        } else if (type == 'link' &&
            (originMark.attrs['href'] != span.attr ||
                isAutoMark(originMark) != wantsAutoLink)) {
          final nextAttrs = <String, dynamic>{
            ...originMark.attrs,
            'href': span.attr,
            if (originMark.attrs['data-orig-href'] != null)
              'data-orig-href': span.attr,
          };
          if (wantsAutoLink) {
            if (!isAutoMark(originMark)) nextAttrs['markup'] = 'linkify';
          } else if (isAutoMark(originMark)) {
            nextAttrs.remove('markup');
          }
          local = SemanticMark(type, nextAttrs);
        } else {
          local = originMark;
        }
        if (local != null) {
          marks.add(local);
        } else {
          final bucket = type == 'link'
              ? linkCandidates[(span.attr, wantsAutoLink)]
              : nonLinkCandidates[type];
          if (bucket != null && bucket.ambiguous) {
            throw const SemanticEditorUnsupported('mark 未知属性来源有歧义');
          }
          marks.add(
            bucket?.first ??
                SemanticMark(
                  type,
                  type == 'link'
                      ? {
                          'href': span.attr,
                          if (wantsAutoLink) 'markup': 'linkify',
                        }
                      : const {},
                ),
          );
        }
      }
      if (marks.length > 1) {
        marks.sort(
          (a, b) => (_semanticMarkRank[a.type] ?? -1).compareTo(
            _semanticMarkRank[b.type] ?? -1,
          ),
        );
      }
      return marks;
    }

    final result = <SemanticNode>[];
    var hasPending = false;
    var pendingStart = 0;
    var pendingEnd = 0;
    var pendingAttrs = const <String, dynamic>{};
    var pendingMarks = const <SemanticMark>[];
    SemanticNode? pendingLastOrigin;
    SemanticNode? pendingExactNode;

    void flushPending() {
      if (!hasPending) return;
      hasPending = false;
      final exact = pendingExactNode;
      pendingExactNode = null;
      if (exact != null &&
          sameSemanticMarks(exact.marks, pendingMarks) &&
          (!exact.attrs.containsKey('literalSource') ||
              exact.attrs['literalSource'] == exact.text)) {
        final bucket = oldNodesByKey[(exact.type, exact.text)];
        if (bucket != null &&
            bucket.isNotEmpty &&
            identical(bucket.first, exact)) {
          result.add(exact);
        } else {
          result.add(reuseOrKeep(exact));
        }
        return;
      }
      final text = next.text.substring(pendingStart, pendingEnd);
      result.add(
        reuseOrKeep(
          SemanticNode(
            'text',
            text: text,
            attrs: pendingAttrs,
            marks: pendingMarks,
          ),
        ),
      );
    }

    var origCursor = 0;
    var markCursor = 0;
    final activeSpans = <_ActiveMarkEntry>[];

    for (var s = 0; s < uniqueLen - 1; s++) {
      final segStart = cuts[s];
      final segEnd = cuts[s + 1];

      while (origCursor < originSegments.length - 1 &&
          originSegments[origCursor].end <= segStart) {
        origCursor++;
      }
      final seg = originSegments[origCursor];

      if (activeSpans.isNotEmpty) {
        activeSpans.removeWhere((e) => e.end <= segStart);
      }
      var addedSpan = false;
      while (markCursor < effectiveSpans.length &&
          effectiveSpans[markCursor].start <= segStart) {
        final candidate = effectiveSpans[markCursor++];
        if (candidate.end > segStart) {
          activeSpans.add(candidate);
          addedSpan = true;
        }
      }
      if (addedSpan && activeSpans.length > 1) {
        activeSpans.sort((a, b) => a.order.compareTo(b.order));
      }

      final atom = segEnd - segStart == 1 ? next.atoms[segStart] : null;
      if (atom != null) {
        flushPending();
        final override = atomOverrides?[segStart];
        final origin = override != null ? override.node : seg.node;
        final originAtom = override != null ? override.atom : seg.atom;
        if (origin == null || originAtom == null) {
          throw const SemanticEditorUnsupported('新增或移动 atom 来源不明确');
        }
        if (!textUnchanged && originAtom != atom) {
          throw const SemanticEditorUnsupported('文本与 atom 同时变化的来源有歧义');
        }
        final resolvedMarks = resolveMarks(origin, activeSpans);
        final marks = resolvedMarks.isEmpty
            ? <SemanticMark>[]
            : List<SemanticMark>.of(resolvedMarks);
        final rewritten = _rewriteSemanticAtom(origin, atom);
        if (atom is LinkRun &&
            rewritten.type != 'hashtag' &&
            rewritten.type != 'onebox_inline') {
          marks.add(rewritten.marks.firstWhere((m) => m.type == 'link'));
        }
        if (marks.length > 1) {
          marks.sort(
            (a, b) => (_semanticMarkRank[a.type] ?? -1).compareTo(
              _semanticMarkRank[b.type] ?? -1,
            ),
          );
        }
        // 格式集合未变化时保留原来源顺序与实例；新增/删除格式时按 schema 规范顺序排列。
        final sameSet =
            rewritten.marks.length == marks.length &&
            rewritten.marks.every(
              (original) =>
                  marks.any((m) => sameSemanticMarks([original], [m])),
            );
        final marked = sameSet ? rewritten : rewritten.copy(marks: marks);
        if (_semanticInlineAtom(marked) == null) {
          throw const SemanticEditorUnsupported('atom 格式来源无法无损表达');
        }
        result.add(reuseOrKeep(marked));
        continue;
      }

      final marks = resolveMarks(seg.node, activeSpans);

      if (segEnd - segStart == 1 && next.text.codeUnitAt(segStart) == 0x0A) {
        flushPending();
        final origin = seg.isBreak ? seg.node : null;
        final soft = next.softBreaks.contains(segStart);
        result.add(
          reuseOrKeep(
            SemanticNode(
              'hard_break',
              attrs: {
                ...?origin?.attrs,
                if (origin == null || (origin.attrs['soft'] == true) != soft)
                  'soft': soft,
              },
              marks: marks,
            ),
          ),
        );
        continue;
      }

      final attrs = seg.isPlainText
          ? seg.node!.attrs
          : const <String, dynamic>{};
      final isBareAutoLink = marks.any(
        (m) => m.type == 'link' && isAutoMark(m),
      );
      if (hasPending) {
        final sameOrigin = identical(seg.node, pendingLastOrigin);
        if (sameSemanticMarks(pendingMarks, marks) &&
            (sameOrigin || !isBareAutoLink) &&
            mapEquals(
              _attrsWithoutLiteralSource(pendingAttrs),
              _attrsWithoutLiteralSource(attrs),
            )) {
          final keepLiteral = sameOrigin && mapEquals(pendingAttrs, attrs);
          if (!keepLiteral) {
            pendingAttrs = _attrsWithoutLiteralSource(pendingAttrs);
          }
          pendingEnd = segEnd;
          pendingLastOrigin = seg.node;
          pendingExactNode = null;
          continue;
        }
        flushPending();
      }

      hasPending = true;
      pendingStart = segStart;
      pendingEnd = segEnd;
      pendingAttrs = attrs;
      pendingMarks = marks;
      pendingLastOrigin = seg.node;
      pendingExactNode =
          seg.isWholeUnmodifiedTextNode &&
              segStart == seg.start &&
              segEnd == seg.end
          ? seg.node
          : null;
    }

    flushPending();
    return result;
  }
}

class _InPlaceSyncResult {
  const _InPlaceSyncResult({
    required this.tree,
    required this.changedNodesByPath,
    required this.changedBlockIndices,
  });
  final SemanticNode tree;
  final Map<String, SemanticNode> changedNodesByPath;
  final List<int> changedBlockIndices;
}

class _InlineOriginInfo {
  const _InlineOriginInfo({
    required this.start,
    required this.end,
    required this.node,
    required this.atom,
    required this.isBreak,
    required this.isPlainText,
  });
  final int start;
  final int end;
  final SemanticNode node;
  final InlineNode? atom;
  final bool isBreak;
  final bool isPlainText;
}

class _OriginSegment {
  const _OriginSegment({
    required this.start,
    required this.end,
    required this.node,
    required this.atom,
    required this.isBreak,
    required this.isPlainText,
    required this.isWholeUnmodifiedTextNode,
  });
  final int start;
  final int end;
  final SemanticNode? node;
  final InlineNode? atom;
  final bool isBreak;
  final bool isPlainText;
  final bool isWholeUnmodifiedTextNode;
}

class _ActiveMarkEntry {
  const _ActiveMarkEntry({
    required this.start,
    required this.end,
    required this.order,
    required this.span,
  });
  final int start;
  final int end;
  final int order;
  final MarkSpan span;
}

class _MarkCandidateBucket {
  _MarkCandidateBucket(this.first);
  final SemanticMark first;
  bool ambiguous = false;
}

class _PathPatch {
  SemanticNode? replacement;
  Map<int, _PathPatch>? children;
}

class _CheckBranch {
  bool isChangedLeaf = false;
  bool isExcluded = false;
  Map<int, _CheckBranch>? children;
}

List<int> _parseSemanticPath(String path) {
  if (path.isEmpty) return const [];
  final parts = path.split('/');
  return [for (var i = 1; i < parts.length; i++) int.parse(parts[i])];
}

/// 按变更路径做写时复制替换，未触碰的兄弟子树保持原对象 identical 引用。
SemanticNode _applyPathChanges(
  SemanticNode root,
  Map<String, SemanticNode> changes,
) {
  if (changes.isEmpty) return root;
  final patchRoot = _PathPatch();
  for (final entry in changes.entries) {
    final indices = _parseSemanticPath(entry.key);
    var cur = patchRoot;
    for (final index in indices) {
      cur = (cur.children ??= <int, _PathPatch>{}).putIfAbsent(
        index,
        _PathPatch.new,
      );
    }
    cur.replacement = entry.value;
  }

  SemanticNode apply(SemanticNode node, _PathPatch patch) {
    if (patch.replacement != null) return patch.replacement!;
    final childPatches = patch.children;
    if (childPatches == null || childPatches.isEmpty) return node;
    List<SemanticNode>? updated;
    for (final entry in childPatches.entries) {
      final idx = entry.key;
      final oldChild = node.content[idx];
      final nextChild = apply(oldChild, entry.value);
      if (!identical(nextChild, oldChild)) {
        updated ??= List<SemanticNode>.of(node.content);
        updated[idx] = nextChild;
      }
    }
    return updated == null ? node : node.copy(content: updated);
  }

  return apply(root, patchRoot);
}

Map<String, dynamic> _attrsWithoutLiteralSource(Map<String, dynamic> attrs) {
  if (!attrs.containsKey('literalSource')) return attrs;
  return {
    for (final e in attrs.entries)
      if (e.key != 'literalSource') e.key: e.value,
  };
}

/// 扁平编辑模型中同区间不同样式的列表顺序无语义差异；
/// 语义树按 [SemanticSchema.markOrder] 规范化后，回投影验证以多重集合比较 marks。
bool _sameEditableContent(EditableTextContent a, EditableTextContent b) {
  if (a == b) return true;
  if (a.text != b.text ||
      a.marks.length != b.marks.length ||
      !mapEquals(a.atoms, b.atoms) ||
      !setEquals(a.softBreaks, b.softBreaks)) {
    return false;
  }
  final rest = [...b.marks];
  for (final m in a.marks) {
    if (!rest.remove(m)) return false;
  }
  return true;
}

void _collectIdentityNodesInto(SemanticNode root, Set<SemanticNode> target) {
  if (!target.add(root)) return;
  for (final child in root.content) {
    _collectIdentityNodesInto(child, target);
  }
}

Set<SemanticNode> _collectIdentityNodes(SemanticNode root) {
  final nodes = Set<SemanticNode>.identity();
  _collectIdentityNodesInto(root, nodes);
  return nodes;
}

/// 快路径定点 Schema 校验：仅构造受改路径节点及其到根祖先链的裁剪视图，
/// 正确剥离 `_transients` 并跳过受改块内从旧树复用的未改子节点，
/// 避免全树收集 `_collectIdentityNodes(previous.source)`。
void _checkSemanticTreeFastDelta(
  SemanticEditorProjection previous,
  SemanticEditorProjection next,
  Map<String, SemanticNode> changedNodesByPath,
) {
  if (changedNodesByPath.isEmpty && next._transients.isEmpty) {
    return;
  }

  final branchRoot = _CheckBranch();
  for (final path in changedNodesByPath.keys) {
    var cur = branchRoot;
    for (final index in _parseSemanticPath(path)) {
      cur = (cur.children ??= <int, _CheckBranch>{}).putIfAbsent(
        index,
        _CheckBranch.new,
      );
    }
    cur.isChangedLeaf = true;
  }
  for (final ids in next._transients.values) {
    final path = _transientPath(next, ids);
    var cur = branchRoot;
    for (final index in _parseSemanticPath(path)) {
      cur = (cur.children ??= <int, _CheckBranch>{}).putIfAbsent(
        index,
        _CheckBranch.new,
      );
    }
    cur.isExcluded = true;
  }

  final skipNodes = Set<SemanticNode>.identity();

  SemanticNode? buildView(
    SemanticNode newNode,
    SemanticNode oldNode,
    _CheckBranch branch,
  ) {
    if (branch.isExcluded) return null;
    if (branch.isChangedLeaf) {
      _collectIdentityNodesInto(oldNode, skipNodes);
      return newNode;
    }
    final childBranches = branch.children;
    if (childBranches == null || childBranches.isEmpty) {
      return newNode;
    }

    final sortedKeys = childBranches.keys.toList()..sort();
    final prunedChildren = <SemanticNode>[];

    if (newNode.type == 'details') {
      // details 依赖剥离临时节点后的首子节点校验 summary 约束。
      var firstKeptIdx = -1;
      for (var i = 0; i < newNode.content.length; i++) {
        if (childBranches[i]?.isExcluded == true) continue;
        firstKeptIdx = i;
        break;
      }
      if (firstKeptIdx >= 0 && !childBranches.containsKey(firstKeptIdx)) {
        final firstChild = newNode.content[firstKeptIdx];
        skipNodes.add(firstChild);
        prunedChildren.add(firstChild);
      }
    }

    for (final idx in sortedKeys) {
      final sub = buildView(
        newNode.content[idx],
        oldNode.content[idx],
        childBranches[idx]!,
      );
      if (sub != null) {
        prunedChildren.add(sub);
      }
    }

    return newNode.copy(content: prunedChildren);
  }

  final prunedRoot =
      buildView(next.source, previous.source, branchRoot) ??
      SemanticNode('doc');
  try {
    SemanticSchema().check(
      prunedRoot,
      strictFootnotes: false,
      skipNodes: skipNodes,
      allowOpaqueBlocks: true,
    );
  } on SemanticCodecUnsupported catch (error) {
    throw SemanticEditorUnsupported(error.message);
  }
}

/// 按路径剥离未提交的临时节点，同时保持所有未触碰兄弟子树的 identical 身份。
SemanticNode _stripTransientsPreservingIdentity(SemanticEditorProjection p) {
  if (p._transients.isEmpty) return p.source;
  final excluded = p._transients.values
      .map((ids) => _transientPath(p, ids))
      .toSet();
  SemanticNode? visit(SemanticNode node, String path) {
    if (excluded.contains(path)) return null;
    if (node.content.isEmpty) return node;
    List<SemanticNode>? changed;
    for (var i = 0; i < node.content.length; i++) {
      final original = node.content[i];
      final child = visit(original, '$path/$i');
      if (!identical(child, original)) {
        changed ??= node.content.sublist(0, i);
      }
      if (changed != null && child != null) {
        changed.add(child);
      }
    }
    return changed == null ? node : node.copy(content: changed);
  }

  return visit(p.source, '') ?? SemanticNode('doc');
}

/// 仅对相对于 [previous] 新增或变更的子树做差量 Schema 校验，
/// 自动跳过未改动的旧子树（identical）并排除未提交的临时占位节点。
void _checkSemanticTreeDelta(
  SemanticEditorProjection previous,
  SemanticEditorProjection next,
) {
  final exportable = _stripTransientsPreservingIdentity(next);
  final oldNodes = _collectIdentityNodes(previous.source);
  try {
    SemanticSchema().check(
      exportable,
      strictFootnotes: false,
      skipNodes: oldNodes,
      allowOpaqueBlocks: true,
    );
  } on SemanticCodecUnsupported catch (error) {
    throw SemanticEditorUnsupported(error.message);
  }
}

Set<int> _collectFootnoteRefIds(SemanticEditorProjection projection) {
  final excluded = projection._transients.isEmpty
      ? const <String>{}
      : projection._transients.values
            .map((ids) => _transientPath(projection, ids))
            .toSet();
  final refs = <int>{};
  void visit(SemanticNode node, String path) {
    if (excluded.contains(path)) return;
    if (node.type == 'footnote_ref' && node.attrs['id'] is int) {
      refs.add(node.attrs['id'] as int);
    }
    for (var i = 0; i < node.content.length; i++) {
      visit(node.content[i], '$path/$i');
    }
  }

  visit(projection.source, '');
  return refs;
}

class _PruneOrphanFootnotes {
  const _PruneOrphanFootnotes(this.target, this.pruned);
  final SemanticEditorProjection target;
  final SemanticEditorProjection pruned;
}

class _PruneSemanticPad {
  const _PruneSemanticPad(this.target, this.pruned);
  final SemanticEditorProjection target;
  final SemanticEditorProjection pruned;
}

class _ReplaceCurrentSnapshot {
  const _ReplaceCurrentSnapshot(this.target, this.next);
  final SemanticEditorProjection target;
  final SemanticEditorProjection next;
}

/// 从当前快照同步删除已无正文引用的脚注定义；若脚注块变空则整块移除。
SemanticEditorProjection? _pruneOrphanFootnotesPlan(
  SemanticEditorProjection current,
  Set<int> deadIds,
) {
  if (deadIds.isEmpty) return null;
  final transientPaths = current._transients.isEmpty
      ? const <String>{}
      : current._transients.values
            .map((ids) => _transientPath(current, ids))
            .toSet();

  SemanticNode? prune(SemanticNode node, String path) {
    if (transientPaths.contains(path)) return node;
    if (node.type == 'footnote_block') {
      final kept = <SemanticNode>[];
      for (final child in node.content) {
        if (child.type == 'footnote' &&
            child.attrs['id'] is int &&
            deadIds.contains(child.attrs['id'])) {
          continue;
        }
        kept.add(child);
      }
      if (kept.length == node.content.length) return node;
      if (kept.isEmpty) return null;
      return node.copy(content: kept);
    }
    if (node.content.isEmpty) return node;
    List<SemanticNode>? changed;
    for (var i = 0; i < node.content.length; i++) {
      final original = node.content[i];
      final next = prune(original, '$path/$i');
      if (!identical(next, original)) {
        changed ??= node.content.sublist(0, i);
      }
      if (changed != null && next != null) {
        changed.add(next);
      }
    }
    return changed == null ? node : node.copy(content: changed);
  }

  final prunedTree = prune(current.source, '') ?? SemanticNode('doc');
  if (identical(prunedTree, current.source)) return null;

  final projected = SemanticEditorProjection.project(prunedTree);
  final plan = SemanticEditorProjection._(prunedTree);
  plan._transients.addAll(current._transients);
  final used = <String>{};
  final frames = <String, ContainerFrame>{};
  final entries =
      <
        (
          EditorBlock generated,
          SemanticNode? source,
          String? path,
          EditorBlock? prior,
          EditorBlock? shrunkFootnoteBlock,
          String id,
        )
      >[];
  for (final generated in projected._blocks) {
    final source = projected._sources[generated.id];
    final path = projected._paths[generated.id];
    EditorBlock? prior;
    if (source != null) {
      prior = current._blocks
          .where(
            (b) =>
                !used.contains(b.id) &&
                identical(current._sources[b.id], source),
          )
          .firstOrNull;
    } else {
      prior = current._blocks
          .where(
            (b) => !used.contains(b.id) && !current._paths.containsKey(b.id),
          )
          .firstOrNull;
    }
    // 缩减条目后的 footnote_block 复用共享残留条目的原岛 id，避免块身份漂移。
    final shrunkFootnoteBlock =
        prior == null && source?.type == 'footnote_block'
        ? current._blocks
              .where(
                (b) =>
                    !used.contains(b.id) &&
                    current._sources[b.id]?.type == 'footnote_block' &&
                    source!.content.any(
                      (c) => current._sources[b.id]!.content.any(
                        (oldChild) => identical(oldChild, c),
                      ),
                    ),
              )
              .firstOrNull
        : null;
    final id =
        prior?.id ??
        shrunkFootnoteBlock?.id ??
        'semantic_fragment_${_fragmentId++}';
    used.add(id);
    _seedReusableFrames(frames, generated, prior ?? shrunkFootnoteBlock);
    entries.add((generated, source, path, prior, shrunkFootnoteBlock, id));
  }
  for (final (generated, source, path, prior, shrunkFootnoteBlock, id)
      in entries) {
    if (prior != null) {
      plan._blocks.add(prior);
    } else if (source?.type == 'footnote_block' && generated is IslandBlock) {
      final mapped = _mapGeneratedFrames(
        frames,
        generated,
        shrunkFootnoteBlock,
      );
      final rebuilt = _projectSemanticBlock(source!, id)!;
      plan._blocks.add(
        IslandBlock(id: id, node: rebuilt, containers: mapped ?? const []),
      );
    } else {
      final mapped = _mapGeneratedFrames(frames, generated, null);
      plan._blocks.add(_fragmentBlockId(generated, id, mapped));
    }
    if (source != null) {
      plan._sources[id] = source;
      plan._paths[id] = path!;
    }
  }
  _validateTransients(current, plan.blocks);
  return plan;
}

/// 在 EditorState 提交前计算树快照；失败不会进入正文和历史。
class _SemanticBinding
    implements
        EditorDocumentBinding,
        EditorDocumentHistoryBinding,
        EditorDocumentIntentBinding,
        EditorDocumentExportBinding {
  @override
  String exportDocument(Object state, {List<EditorBlock>? fragment}) =>
      _exportSemanticDocument(state as SemanticEditorProjection, fragment);

  @override
  String exportSelection(Object state, EditorSelection selection,
      {required List<EditorBlock> blocks}) {
    final snapshot = state as SemanticEditorProjection;
    return _exportSemanticSelection(snapshot, selection, liveBlocks: blocks);
  }

  @override
  EditorDocumentHistorySnapshot remapHistory(
    EditorDocumentHistorySnapshot snapshot,
    Object operation,
  ) {
    if (operation is _PruneOrphanFootnotes) {
      return identical(snapshot.documentState, operation.target)
          ? EditorDocumentHistorySnapshot(
              operation.pruned.blocks,
              operation.pruned,
            )
          : snapshot;
    }
    if (operation is _PruneSemanticPad) {
      return identical(snapshot.documentState, operation.target)
          ? EditorDocumentHistorySnapshot(
              operation.pruned.blocks,
              operation.pruned,
            )
          : snapshot;
    }
    if (operation is _ReplaceCurrentSnapshot) {
      return identical(snapshot.documentState, operation.target)
          ? EditorDocumentHistorySnapshot(
              operation.next.blocks,
              operation.next,
            )
          : snapshot;
    }
    return _remapTransientHistory(snapshot, operation);
  }

  _SemanticBinding(this.projection);
  final SemanticEditorProjection projection;
  SemanticEditorProjection? trustedPlan;
  SemanticEditorProjection? _lastPreparedProjection;
  final Set<int> _pendingRemovedFootnoteRefs = <int>{};

  void _recordPreparedProjection(
    SemanticEditorProjection previous,
    SemanticEditorProjection next,
  ) {
    _lastPreparedProjection = next;
    // 无脚注定义块的文档直接快退，零额外整树遍历开销。
    if (!previous._sources.values.any((n) => n.type == 'footnote_block')) {
      return;
    }
    final removed = _collectFootnoteRefIds(previous)
        .difference(_collectFootnoteRefIds(next));
    if (removed.isNotEmpty) {
      _pendingRemovedFootnoteRefs.addAll(removed);
    }
  }

  SemanticEditorProjection? takePendingFootnotePrune(
    SemanticEditorProjection current,
  ) {
    final matched = identical(current, _lastPreparedProjection);
    _lastPreparedProjection = null;
    if (!matched || _pendingRemovedFootnoteRefs.isEmpty) {
      _pendingRemovedFootnoteRefs.clear();
      return null;
    }
    final pending = {..._pendingRemovedFootnoteRefs};
    _pendingRemovedFootnoteRefs.clear();
    final deadIds = pending.difference(_collectFootnoteRefIds(current));
    if (deadIds.isEmpty) return null;
    return _pruneOrphanFootnotesPlan(current, deadIds);
  }

  @override
  Object prepareWithIntent(
    Object? previousState,
    List<EditorBlock> blocks,
    EditorStructureIntent intent,
  ) {
    if (trustedPlan != null) return prepare(previousState, blocks);
    try {
      final previous = previousState as SemanticEditorProjection? ?? projection;
      final next = previous.synchronizeSnapshot(blocks, intent: intent);
      _recordPreparedProjection(previous, next);
      return next;
    } on SemanticEditorUnsupported catch (error) {
      throw EditorDocumentRejection(
        error.message,
        code: 'semantic_unsupported',
      );
    }
  }

  @override
  Object prepare(Object? previousState, List<EditorBlock> normalizedBlocks) {
    try {
      final previous = previousState as SemanticEditorProjection? ?? projection;
      final plan = trustedPlan;
      if (plan != null) {
        // 提交前一次性消费，通知监听器不能复用此操作的授权。
        trustedPlan = null;
        if (!listEquals(plan.blocks, normalizedBlocks)) {
          throw const SemanticEditorUnsupported('显式片段计划与提交块不一致');
        }
        _recordPreparedProjection(previous, plan);
        return plan;
      }
      final next = previous.synchronizeSnapshot(normalizedBlocks);
      _recordPreparedProjection(previous, next);
      return next;
    } on SemanticEditorUnsupported catch (error) {
      throw EditorDocumentRejection(
        error.message,
        code: 'semantic_unsupported',
      );
    }
  }
}

/// 真实 EditorState 的语义绑定；IR 使用只读归一化块，不经过 Markdown。
/// undo/redo 与正文同时恢复已批准的树快照，不额外维护一套历史。
class SemanticEditorSession extends ChangeNotifier {
  SemanticEditorSession(SemanticNode source)
    : projection = SemanticEditorProjection.project(source) {
    _binding = _SemanticBinding(projection);
    editor = EditorState(blocks: projection.blocks, documentBinding: _binding);
    editor.addListener(_onEditorChanged);
  }
  final SemanticEditorProjection projection;
  late final EditorState editor;
  late final _SemanticBinding _binding;
  final Set<Object> _usedTransientTokens = {};
  SemanticNode get tree =>
      (editor.documentBindingState as SemanticEditorProjection).source;

  /// 按对象目标从当前已批准语义树直接裁剪序列化，避免经扁平片段反推触发拒编（P0-07）。
  /// 返回 null 表示对象已失效、为临时占位或对应语义子树不可导出。
  String? exportObjectMarkdown(EditorObjectTarget target) {
    final snapshot = editor.documentBindingState as SemanticEditorProjection?;
    if (snapshot == null) return null;
    return _exportSemanticObject(snapshot, editor, target);
  }

  /// 按语义树精确路径替换单个块（兼容顶层与任意容器内，#C6）。
  bool replaceBlockWithNode(
    String blockId,
    SemanticNode replacement, {
    bool recordHistory = true,
  }) => _replaceBlockWithNodeImpl(
    blockId,
    replacement,
    recordHistory: recordHistory,
  );

  /// 将独立软行链接升级为块级 `onebox`（支持软换行拆段与文末补空段）。
  bool promoteLinkToOnebox({
    required String blockId,
    required int start,
    required int end,
    required String url,
    required String html,
    bool appendTrailingParagraph = false,
    bool recordHistory = false,
  }) => _promoteLinkToOneboxImpl(
    blockId: blockId,
    start: start,
    end: end,
    url: url,
    html: html,
    appendTrailingParagraph: appendTrailingParagraph,
    recordHistory: recordHistory,
  );

  /// 将行内链接升级为 `onebox_inline` 行内预览原子（保留外层 marks）。
  bool promoteLinkToInlineOnebox({
    required String blockId,
    required int start,
    required int end,
    required String url,
    required String title,
    String? cssClass,
    bool recordHistory = false,
  }) => _promoteLinkToInlineOneboxImpl(
    blockId: blockId,
    start: start,
    end: end,
    url: url,
    title: title,
    cssClass: cssClass,
    recordHistory: recordHistory,
  );

  /// 将块级 `onebox` 退回为链接段落（`autolink: true` 输出 `<url>`，无协议补 `https://`）。
  bool demoteOneboxToLink(
    String blockId, {
    required String url,
    bool autolink = true,
    bool recordHistory = true,
  }) => _demoteOneboxToLinkImpl(
    blockId,
    url: url,
    autolink: autolink,
    recordHistory: recordHistory,
  );

  /// 将 `onebox_inline` 退回为链接并保留全部外层 marks。
  bool demoteInlineOneboxToLink({
    required String blockId,
    required int atomOffset,
    required String url,
    bool autolink = true,
    bool recordHistory = true,
  }) => _demoteInlineOneboxToLinkImpl(
    blockId: blockId,
    atomOffset: atomOffset,
    url: url,
    autolink: autolink,
    recordHistory: recordHistory,
  );

  void _onEditorChanged() {
    final current = editor.documentBindingState as SemanticEditorProjection?;
    if (current != null) {
      final prunedPad = current._stalePadPruned;
      if (prunedPad != null) {
        current._stalePadPruned = null;
        editor.remapDocumentHistory(_PruneSemanticPad(current, prunedPad));
        return;
      }
      final pruned = _binding.takePendingFootnotePrune(current);
      if (pruned != null) {
        // 仅重写当前快照而不改动 undo 历史，使单步 undo 同步恢复正文引用与脚注定义。
        editor.remapDocumentHistory(_PruneOrphanFootnotes(current, pruned));
        return;
      }
    }
    notifyListeners();
  }

  @override
  void dispose() {
    editor.removeListener(_onEditorChanged);
    editor.dispose();
    super.dispose();
  }
}
