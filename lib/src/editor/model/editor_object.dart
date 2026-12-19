import 'dart:ui' show Offset, Rect;
import 'package:flutter/foundation.dart';

import '../../node/node.dart';
import 'editable_text_content.dart';
import 'editor_image_commands.dart';
import 'editor_state.dart';
import 'markdown_serializer.dart';

/// 对象身份与屏幕位置分离；动作执行时重新解析，不能操作已删除的旧对象。
@immutable
sealed class EditorObjectTarget {
  const EditorObjectTarget(this.blockId);
  final String blockId;
}

class EditorBlockTarget extends EditorObjectTarget {
  const EditorBlockTarget(super.blockId);
  @override
  bool operator ==(Object other) =>
      other is EditorBlockTarget && blockId == other.blockId;
  @override
  int get hashCode => Object.hash(EditorBlockTarget, blockId);
}

class EditorImageTarget extends EditorObjectTarget {
  const EditorImageTarget(super.blockId, this.offset, this.src);
  final int offset;
  final String src;
  @override
  bool operator ==(Object other) =>
      other is EditorImageTarget &&
      blockId == other.blockId &&
      offset == other.offset &&
      src == other.src;
  @override
  int get hashCode => Object.hash(EditorImageTarget, blockId, offset, src);
}

class EditorGridImageTarget extends EditorObjectTarget {
  const EditorGridImageTarget(super.blockId, this.index, this.src);
  final int index;
  final String src;
  @override
  bool operator ==(Object other) =>
      other is EditorGridImageTarget &&
      blockId == other.blockId &&
      index == other.index &&
      src == other.src;
  @override
  int get hashCode => Object.hash(EditorGridImageTarget, blockId, index, src);
}

class EditorContainerTarget extends EditorObjectTarget {
  const EditorContainerTarget(super.blockId, this.groupId);
  final String groupId;
  @override
  bool operator ==(Object other) =>
      other is EditorContainerTarget &&
      blockId == other.blockId &&
      groupId == other.groupId;
  @override
  int get hashCode => Object.hash(EditorContainerTarget, blockId, groupId);
}

@immutable
class EditorObjectSelection {
  const EditorObjectSelection({
    required this.target,
    required this.globalRect,
    required this.revision,
  });
  final EditorObjectTarget target;
  final Rect globalRect;
  final int revision;
  @override
  bool operator ==(Object other) =>
      other is EditorObjectSelection &&
      target == other.target &&
      globalRect == other.globalRect &&
      revision == other.revision;
  @override
  int get hashCode => Object.hash(target, globalRect, revision);
}

/// 右键携带鼠标坐标，直接打开临时菜单，不依赖工具栏完成布局。
class EditorObjectMenuRequest {
  const EditorObjectMenuRequest({
    required this.target,
    this.globalPosition,
    this.globalAnchorRect,
    this.transient = false,
  });
  final EditorObjectTarget target;
  final Offset? globalPosition;
  final Rect? globalAnchorRect;
  final bool transient;
}

/// 同一解析结果驱动选区、复制、删除与前后输入，容器只覆盖连续的本组内容。
class ResolvedEditorObject {
  const ResolvedEditorObject({
    required this.target,
    required this.blocks,
    required this.start,
    required this.end,
    this.image,
    this.frame,
    this.frameDepth,
  });
  final EditorObjectTarget target;
  final List<EditorBlock> blocks;
  final int start;
  final int end;
  final ImageRun? image;
  final ContainerFrame? frame;
  final int? frameDepth;
  EditorBlock get block => blocks.first;
  EditorSelection get selection => switch (target) {
    EditorImageTarget(:final offset) => EditorSelection(
      base: EditorPosition(blockId: block.id, offset: offset),
      extent: EditorPosition(blockId: block.id, offset: offset + 1),
    ),
    _ => EditorSelection(
      base: EditorPosition(blockId: block.id, offset: 0),
      extent: EditorPosition(
        blockId: blocks.last.id,
        offset: blocks.last.selectionLength,
      ),
    ),
  };

  List<ContainerFrame> get containers => block.containers;

  List<ContainerFrame> get parentFrames => frameDepth == null
      ? block.containers
      : block.containers.take(frameDepth!).toList();

  List<EditorBlock> get fragment {
    if (image != null) {
      return [
        TextBlock(
          id: block.id,
          content: EditableTextContent.fromInlines([image!]),
        ),
      ];
    }
    return [
      for (final block in blocks)
        if (block is TextBlock)
          block.copyWith(
            containers: frameDepth == null
                ? const []
                : block.containers.sublist(frameDepth!),
          )
        else if (block is IslandBlock)
          block.copyWith(
            containers: frameDepth == null
                ? const []
                : block.containers.sublist(frameDepth!),
          )
        else
          block,
    ];
  }

  String get markdown => docToMarkdown(fragment);

  /// 菜单能力判定不序列化正文；大代码块/容器滚动时也保持轻量。
  bool get canCopy =>
      image != null ||
      frame != null ||
      blocks.any(
        (block) => switch (block) {
          TextBlock() =>
            block.content.length > 0 || block.kind != TextBlockKind.paragraph,
          IslandBlock(:final node) =>
            islandSerializable(node) &&
                switch (node) {
                  BlankLineNode() => false,
                  OneboxNode(:final url) => url?.isNotEmpty ?? false,
                  LazyVideoNode(:final url) => url.isNotEmpty,
                  FootnotesSectionNode(:final entries) => entries.isNotEmpty,
                  DefinitionListNode(:final items) => items.isNotEmpty,
                  ImageGridNode(:final images) => images.isNotEmpty,
                  SvgNode(:final svgSource) => svgSource.isNotEmpty,
                  VideoNode(:final src) ||
                  AudioNode(:final src) => src.isNotEmpty,
                  ParagraphNode(:final inlines) => inlines.isNotEmpty,
                  _ => true,
                },
        },
      );
}

ResolvedEditorObject? resolveEditorObject(
  EditorState state,
  EditorObjectTarget target,
) {
  final index = state.indexOfBlock(target.blockId);
  if (index < 0) return null;
  final block = state.blocks[index];
  switch (target) {
    case EditorImageTarget(:final offset, :final src):
      if (block is! TextBlock) return null;
      var resolvedOffset = offset;
      var image = block.content.atoms[resolvedOffset];
      if ((image is! ImageRun || image.src != src) &&
          state.mode == EditorMode.ir) {
        // IR 活跃源缓冲存在时，调用方可能传入 L2 源坐标；先在源缓冲确认图片身份再折算回 L1 坐标。
        final display = state.displayBlockFor(block);
        if (!identical(display, block)) {
          final sourceAtom = display.content.atoms[offset];
          if (sourceAtom is ImageRun && sourceAtom.src == src) {
            final foldedOffset = state
                .toFoldedPosition(
                  EditorPosition(blockId: block.id, offset: offset),
                )
                .offset;
            final l1Atom = block.content.atoms[foldedOffset];
            if (l1Atom is ImageRun && l1Atom.src == src) {
              resolvedOffset = foldedOffset;
              image = l1Atom;
            }
          }
        }
      }
      if (image is! ImageRun || image.src != src) return null;
      return ResolvedEditorObject(
        target: resolvedOffset == offset
            ? target
            : EditorImageTarget(target.blockId, resolvedOffset, src),
        blocks: [block],
        start: index,
        end: index,
        image: image,
      );
    case EditorGridImageTarget(:final index, :final src):
      final node = block is IslandBlock ? block.node : null;
      if (node is! ImageGridNode ||
          index < 0 ||
          index >= node.images.length ||
          node.images[index].src != src) {
        return null;
      }
      return ResolvedEditorObject(
        target: target,
        blocks: [block],
        start: state.indexOfBlock(block.id),
        end: state.indexOfBlock(block.id),
        image: node.images[index],
      );
    case EditorContainerTarget(:final groupId):
      final depth = block.containers.indexWhere(
        (frame) => frame.groupId == groupId,
      );
      if (depth < 0) return null;
      bool belongs(EditorBlock candidate) =>
          candidate.containers.length > depth &&
          listEquals(
            candidate.containers.take(depth + 1).toList(),
            block.containers.take(depth + 1).toList(),
          );
      var start = index;
      var end = index;
      while (start > 0 && belongs(state.blocks[start - 1])) {
        start--;
      }
      while (end + 1 < state.blocks.length && belongs(state.blocks[end + 1])) {
        end++;
      }
      return ResolvedEditorObject(
        target: target,
        blocks: state.blocks.sublist(start, end + 1),
        start: start,
        end: end,
        frame: block.containers[depth],
        frameDepth: depth,
      );
    case EditorBlockTarget():
      return ResolvedEditorObject(
        target: target,
        blocks: [block],
        start: index,
        end: index,
      );
  }
}

bool deleteEditorObject(EditorState state, EditorObjectTarget target) {
  final object = resolveEditorObject(state, target);
  if (object == null) return false;
  switch (target) {
    case EditorGridImageTarget(:final index):
      return removeImageFromGrid(state, target.blockId, index);
    case EditorImageTarget():
      // object.selection 恒为 L1 坐标；删除前先退出 IR 活跃源缓冲避免坐标失配。
      state.runAtomicEdit(() {
        state.flushIrActiveBlock();
        state.updateSelection(object.selection);
        state.deleteSelection();
      });
    case EditorBlockTarget() || EditorContainerTarget():
      final parents = object.parentFrames;
      final afterBlock = object.end + 1 < state.blocks.length
          ? state.blocks[object.end + 1]
          : null;
      final beforeBlock = object.start > 0
          ? state.blocks[object.start - 1]
          : null;

      bool sharesParents(EditorBlock? candidate) =>
          candidate != null &&
          candidate.containers.length >= parents.length &&
          listEquals(
            candidate.containers.take(parents.length).toList(),
            parents,
          );

      // 删除嵌套容器内的唯一子块/唯一子容器时，补留同父容器空段保留父容器外壳。
      if (parents.isNotEmpty &&
          !sharesParents(beforeBlock) &&
          !sharesParents(afterBlock)) {
        final empty = TextBlock(
          id: state.nextBlockId(),
          content: EditableTextContent.empty,
          containers: parents,
        );
        state.replaceBlockRange(
          object.start,
          object.end,
          [empty],
          selection: EditorSelection.collapsed(
            EditorPosition(blockId: empty.id, offset: 0),
          ),
        );
        break;
      }

      if (afterBlock == null && beforeBlock == null) {
        final empty = TextBlock(
          id: state.nextBlockId(),
          content: EditableTextContent.empty,
        );
        state.replaceBlockRange(
          object.start,
          object.end,
          [empty],
          selection: EditorSelection.collapsed(
            EditorPosition(blockId: empty.id, offset: 0),
          ),
        );
        break;
      }

      // 优先落回同容器上一文本块末尾，其次同容器下一文本块开头，再跨容器回退前/后文本块；
      // 若紧邻均无文本段，绝不让折叠光标落入 IslandBlock，改为原地整选紧邻孤岛（P1-35）。
      bool sameExactContainers(EditorBlock? candidate) =>
          candidate != null && listEquals(candidate.containers, parents);

      final EditorSelection nextSelection;
      if (beforeBlock is TextBlock && sameExactContainers(beforeBlock)) {
        nextSelection = EditorSelection.collapsed(
          EditorPosition(
            blockId: beforeBlock.id,
            offset: beforeBlock.selectionLength,
          ),
        );
      } else if (afterBlock is TextBlock && sameExactContainers(afterBlock)) {
        nextSelection = EditorSelection.collapsed(
          EditorPosition(blockId: afterBlock.id, offset: 0),
        );
      } else if (beforeBlock is TextBlock) {
        nextSelection = EditorSelection.collapsed(
          EditorPosition(
            blockId: beforeBlock.id,
            offset: beforeBlock.selectionLength,
          ),
        );
      } else if (afterBlock is TextBlock) {
        nextSelection = EditorSelection.collapsed(
          EditorPosition(blockId: afterBlock.id, offset: 0),
        );
      } else {
        final neighborIsland = (beforeBlock ?? afterBlock)!;
        nextSelection = EditorSelection(
          base: EditorPosition(blockId: neighborIsland.id, offset: 0),
          extent: EditorPosition(
            blockId: neighborIsland.id,
            offset: neighborIsland.selectionLength,
          ),
        );
      }
      state.replaceBlockRange(
        object.start,
        object.end,
        const [],
        selection: nextSelection,
      );
  }
  return true;
}

void placeCaretBesideEditorObject(
  EditorState state,
  EditorObjectTarget target, {
  required bool after,
}) {
  final object = resolveEditorObject(state, target);
  if (object == null) return;
  if (object.target case EditorImageTarget(:final offset)) {
    state.runAtomicEdit(() {
      state.flushIrActiveBlock();
      state.placeCaretBesideObject(
        target.blockId,
        atomOffset: offset,
        after: after,
      );
    });
    return;
  }
  final edge = after ? object.end : object.start;
  final neighborIndex = edge + (after ? 1 : -1);
  final parents = object.parentFrames;
  if (neighborIndex >= 0 && neighborIndex < state.blocks.length) {
    final neighbor = state.blocks[neighborIndex];
    if (neighbor is TextBlock && listEquals(neighbor.containers, parents)) {
      state.updateSelection(
        EditorSelection.collapsed(
          EditorPosition(
            blockId: neighbor.id,
            offset: after ? 0 : neighbor.selectionLength,
          ),
        ),
      );
      return;
    }
  }
  final empty = TextBlock(
    id: state.nextBlockId(),
    content: EditableTextContent.empty,
    containers: parents,
  );
  state.replaceBlockRange(
    edge,
    edge,
    after ? [state.blocks[edge], empty] : [empty, state.blocks[edge]],
    selection: EditorSelection.collapsed(
      EditorPosition(blockId: empty.id, offset: 0),
    ),
  );
}

bool unwrapEditorContainer(EditorState state, EditorContainerTarget target) {
  final object = resolveEditorObject(state, target);
  if (object == null) return false;
  state.replaceBlockRange(object.start, object.end, [
    for (final block in object.blocks)
      if (block is TextBlock)
        block.copyWith(
          containers: [...block.containers]..removeAt(object.frameDepth!),
        )
      else if (block is IslandBlock)
        block.copyWith(
          containers: [...block.containers]..removeAt(object.frameDepth!),
        )
      else
        block,
  ], selection: object.selection);
  return true;
}
