import 'dart:ui' show BoxHeightStyle, PointerDeviceKind;

import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoTextMagnifier;
import 'package:flutter/foundation.dart'
    show
        FlutterMemoryAllocations,
        ObjectCreated,
        ObjectDisposed,
        ObjectEvent,
        debugDefaultTargetPlatformOverride;
import 'package:flutter/rendering.dart'
    show
        PaintingContext,
        RenderBox,
        RenderCustomPaint,
        RenderParagraph,
        RenderProxyBox;
import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdo_render/fluxdo_render.dart';
import 'package:fluxdo_render/src/editor/model/editor_state.dart';
import 'package:fluxdo_render/src/editor/widget/editor_collapsed_handle.dart';
import 'package:fluxdo_render/src/editor/widget/fluxdo_editor.dart';
import 'package:fluxdo_render/src/render/document_order.dart';
import 'package:fluxdo_render/src/render/selectable_object_block.dart';
import 'package:fluxdo_render/src/render/selectable_text_box.dart';
import 'package:fluxdo_render/src/selection/hit_tester.dart';
import 'package:fluxdo_render/src/selection/projection.dart';
import 'package:fluxdo_render/src/selection/selectable_block_handle.dart';
import 'package:fluxdo_render/src/selection/selection_exporter.dart';
import 'package:fluxdo_render/src/selection/selection_geometry.dart';
import 'package:fluxdo_render/src/selection/selection_handles.dart';
import 'package:fluxdo_render/src/selection/selection_highlight_painter.dart';
import 'package:fluxdo_render/src/selection/selection_magnifier.dart';
import 'package:fluxdo_render/src/selection/selection_navigator.dart';
import 'package:fluxdo_render/src/selection/selection_range.dart';
import 'package:fluxdo_render/src/selection/selection_registry.dart';
import 'package:fluxdo_render/src/widget/selection_content_layer.dart';
import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' as html_parser;
import 'package:material_ui/material_ui.dart';

RenderTextProjection _textProjection(String text) {
  if (text.isEmpty) return RenderTextProjection.empty;
  return RenderTextProjection([
    ProjectionEntry(
      renderStart: 0,
      renderLen: text.length,
      logicalText: text,
      kind: ProjectionKind.text,
    ),
  ]);
}

class _FakeGeometry with BlockTextGeometry {
  _FakeGeometry({
    required this.box,
    required this.text,
    this.boxes = const [TextBox.fromLTRBD(0, 0, 40, 16, TextDirection.ltr)],
  });

  final RenderBox box;
  final String text;
  final List<TextBox> boxes;

  int getBoxesCalls = 0;
  BoxHeightStyle? lastBoxHeightStyle;
  final List<TextSelection> requestedSelections = [];

  @override
  RenderBox get renderBox => box;

  @override
  String get plainText => text;

  @override
  TextPosition getPositionForOffset(Offset local) =>
      TextPosition(offset: local.dx.round().clamp(0, text.length));

  @override
  TextRange getWordBoundary(TextPosition position) =>
      TextRange(start: 0, end: text.length);

  @override
  List<TextBox> getBoxesForSelection(
    TextSelection selection, {
    BoxHeightStyle boxHeightStyle = BoxHeightStyle.tight,
  }) {
    getBoxesCalls++;
    lastBoxHeightStyle = boxHeightStyle;
    requestedSelections.add(selection);
    return boxes;
  }

  @override
  Rect caretRectAt(int offset) => const Rect.fromLTWH(0, 0, 0, 16);
}

class _SpyBlockHandle extends SelectableBlockHandle {
  _SpyBlockHandle({
    required this.id,
    required this.projection,
    this.geometryProvider,
    this.rectOverride,
    this.useRectOverride = false,
  });

  @override
  final SelectableBlockId id;

  @override
  RenderTextProjection projection;

  BlockTextGeometry? Function()? geometryProvider;
  Rect? rectOverride;
  bool useRectOverride;
  int geometryReadCount = 0;

  @override
  RenderParagraph? get paragraph => null;

  @override
  BlockTextGeometry? get geometry {
    geometryReadCount++;
    return geometryProvider?.call();
  }

  @override
  Rect? globalRect() {
    if (useRectOverride) return rectOverride;
    return super.globalRect();
  }
}

/// 严格按原实现保留的 `HtmlChunker.chunkDocument` 差分参考基线，用于逐字段核验等价性。
List<HtmlChunk> _referenceChunkDocument({
  required String html,
  required dom.DocumentFragment document,
}) {
  const blockTags = {
    'table',
    'pre',
    'aside',
    'blockquote',
    'details',
    'hr',
    'h1',
    'h2',
    'h3',
    'h4',
    'h5',
    'h6',
    'ul',
    'ol',
    'dl',
    'figure',
    'video',
    'audio',
  };
  const specialClasses = {'spoiler', 'spoiled'};
  const blockDivClasses = {'md-table'};
  const maxMergeLength = 2000;
  const maxMergeParagraphs = 8;
  const inlineFlowTags = {
    'a',
    'span',
    'code',
    'em',
    'strong',
    'b',
    'i',
    'u',
    's',
    'del',
    'ins',
    'mark',
    'kbd',
    'samp',
    'tt',
    'sup',
    'sub',
    'small',
    'big',
    'img',
    'abbr',
    'q',
    'wbr',
    'font',
  };

  bool isBlock(dom.Element element) {
    final tagName = element.localName?.toLowerCase() ?? '';
    if (blockTags.contains(tagName)) return true;
    if (tagName == 'div') {
      final classes = element.classes;
      if (classes.any(specialClasses.contains)) return true;
      if (classes.any(blockDivClasses.contains)) return true;
    }
    if (tagName == 'span') {
      if (element.classes.any(specialClasses.contains)) return true;
    }
    return false;
  }

  HtmlChunkType chunkTypeOf(dom.Element element) {
    final tagName = element.localName?.toLowerCase() ?? '';
    switch (tagName) {
      case 'table':
        return HtmlChunkType.table;
      case 'pre':
        return HtmlChunkType.codeBlock;
      case 'blockquote':
        return HtmlChunkType.blockquote;
      case 'details':
        return HtmlChunkType.details;
      case 'hr':
        return HtmlChunkType.divider;
      case 'ul':
      case 'ol':
      case 'dl':
        return HtmlChunkType.list;
      case 'aside':
        if (element.classes.contains('quote')) return HtmlChunkType.quoteCard;
        if (element.classes.contains('onebox')) return HtmlChunkType.onebox;
        return HtmlChunkType.paragraph;
      case 'div':
        if (element.classes.contains('md-table')) return HtmlChunkType.table;
        return HtmlChunkType.paragraph;
      default:
        if (tagName.startsWith('h') && tagName.length == 2) {
          return HtmlChunkType.heading;
        }
        if (element.classes.contains('spoiler') ||
            element.classes.contains('spoiled')) {
          return HtmlChunkType.spoiler;
        }
        return HtmlChunkType.paragraph;
    }
  }

  bool isInlineFlowEl(dom.Element el) {
    final tag = el.localName?.toLowerCase() ?? '';
    if (tag == 'br') return true;
    if (tag == 'div') {
      return el.classes.contains('lightbox-wrapper') ||
          el.classes.contains('lb-spacer');
    }
    return inlineFlowTags.contains(tag);
  }

  bool startsInline(String s) {
    for (final n in html_parser.parseFragment(s).nodes) {
      if (n is dom.Text) {
        if (n.text.trim().isEmpty) continue;
        return true;
      }
      if (n is dom.Element) return isInlineFlowEl(n);
    }
    return false;
  }

  bool endsInline(String s) {
    for (final n in html_parser.parseFragment(s).nodes.reversed) {
      if (n is dom.Text) {
        if (n.text.trim().isEmpty) continue;
        return true;
      }
      if (n is dom.Element) return isInlineFlowEl(n);
    }
    return false;
  }

  final chunks = <HtmlChunk>[];
  final pendingNodes = <dom.Node>[];
  var pendingLength = 0;

  void flushPending() {
    if (pendingNodes.isEmpty) return;
    final buffer = StringBuffer();
    for (final node in pendingNodes) {
      if (node is dom.Element) {
        buffer.write(node.outerHtml);
      } else if (node is dom.Text) {
        buffer.write(node.text);
      }
    }
    final content = buffer.toString().trim();
    if (content.isNotEmpty) {
      chunks.add(
        HtmlChunk(
          html: content,
          type: HtmlChunkType.paragraph,
          index: chunks.length,
        ),
      );
    }
    pendingNodes.clear();
    pendingLength = 0;
  }

  for (final node in document.nodes) {
    if (node is dom.Element) {
      if (isBlock(node)) {
        flushPending();
        chunks.add(
          HtmlChunk(
            html: node.outerHtml,
            type: chunkTypeOf(node),
            index: chunks.length,
          ),
        );
      } else {
        pendingNodes.add(node);
        pendingLength += node.outerHtml.length;
        if (pendingLength > maxMergeLength ||
            pendingNodes.length >= maxMergeParagraphs) {
          flushPending();
        }
      }
    } else if (node is dom.Text) {
      final text = node.text;
      if (text.trim().isNotEmpty) {
        pendingNodes.add(node);
        pendingLength += text.length;
      }
    }
  }
  flushPending();

  for (var i = 0; i < chunks.length - 1; i++) {
    final chunk = chunks[i];
    if (chunk.type != HtmlChunkType.paragraph) continue;
    final trimmed = chunk.html.replaceFirst(RegExp(r'<br\s*/?>$'), '');
    if (trimmed.length != chunk.html.length) {
      chunks[i] = HtmlChunk(
        html: trimmed,
        type: chunk.type,
        index: chunk.index,
      );
    }
  }

  for (var i = 1; i < chunks.length; i++) {
    final chunk = chunks[i];
    if (chunk.type == HtmlChunkType.paragraph &&
        chunk.html.startsWith('<br')) {
      final replaced = chunk.html.replaceFirst(
        RegExp(r'^<br\s*/?>'),
        '<div class="lb-spacer"></div>',
      );
      chunks[i] = HtmlChunk(
        html: replaced,
        type: chunk.type,
        index: chunk.index,
      );
    }
  }

  for (var i = 0; i < chunks.length - 1; i++) {
    final a = chunks[i];
    final b = chunks[i + 1];
    if (a.type != HtmlChunkType.paragraph ||
        b.type != HtmlChunkType.paragraph) {
      continue;
    }
    if (endsInline(a.html) && startsInline(b.html)) {
      chunks[i] = a.copyWith(joinsNext: true);
      chunks[i + 1] = b.copyWith(joinsPrevious: true);
    }
  }

  if (chunks.length == 1) {
    return [HtmlChunk(html: html, type: chunks.first.type, index: 0)];
  }
  return chunks;
}

class _StatefulCounterCard extends StatefulWidget {
  const _StatefulCounterCard({super.key});

  @override
  State<_StatefulCounterCard> createState() => _StatefulCounterCardState();
}

class _StatefulCounterCardState extends State<_StatefulCounterCard> {
  int count = 0;

  void increment() => setState(() => count++);

  @override
  Widget build(BuildContext context) => Text('counter:$count');
}

class _AllocationTracker {
  final Set<OverlayEntry> createdOverlays = Set<OverlayEntry>.identity();
  final Set<OverlayEntry> disposedOverlays = Set<OverlayEntry>.identity();
  final Set<ValueNotifier<MagnifierInfo>> createdMagnifierInfos =
      Set<ValueNotifier<MagnifierInfo>>.identity();
  final Set<ValueNotifier<MagnifierInfo>> disposedMagnifierInfos =
      Set<ValueNotifier<MagnifierInfo>>.identity();

  void _onEvent(ObjectEvent event) {
    final obj = event.object;
    if (event is ObjectCreated) {
      if (obj is OverlayEntry) createdOverlays.add(obj);
      if (obj is ValueNotifier<MagnifierInfo>) createdMagnifierInfos.add(obj);
    } else if (event is ObjectDisposed) {
      if (obj is OverlayEntry) disposedOverlays.add(obj);
      if (obj is ValueNotifier<MagnifierInfo>) disposedMagnifierInfos.add(obj);
    }
  }

  void start() => FlutterMemoryAllocations.instance.addListener(_onEvent);
  void stop() => FlutterMemoryAllocations.instance.removeListener(_onEvent);
}

class _PaintCounter extends SingleChildRenderObjectWidget {
  const _PaintCounter({required this.onPaint, super.child});

  final VoidCallback onPaint;

  @override
  _RenderPaintCounter createRenderObject(BuildContext context) =>
      _RenderPaintCounter(onPaint);

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderPaintCounter renderObject,
  ) {
    renderObject.onPaint = onPaint;
  }
}

class _RenderPaintCounter extends RenderProxyBox {
  _RenderPaintCounter(this.onPaint);

  VoidCallback onPaint;

  @override
  void paint(PaintingContext context, Offset offset) {
    onPaint();
    super.paint(context, offset);
  }
}

void main() {
  group('P-P0-4 + L-P1-19: 选区 O(1) 区间、双索引缓存与幽灵块裁剪', () {
    test('blockRangeInSelection 与 expandSelection 逐块完全等价', () {
      final registry = SelectionRegistry();
      final blocks = <(SelectableBlockId, String)>[
        (const SelectableBlockId(0, chunkIndex: 0), 'Alpha'),
        (const SelectableBlockId(1, chunkIndex: 0), ''), // 空块
        (const SelectableBlockId(2, chunkIndex: 0), 'BetaGamma'),
        (const SelectableBlockId(0, chunkIndex: 1), 'Delta'),
        (const SelectableBlockId(1, chunkIndex: 1), ''), // 空块
        (const SelectableBlockId(2, chunkIndex: 1), 'Epsilon'),
        (const SelectableBlockId(0, chunkIndex: 2), 'Zeta'),
      ];
      // 故意乱序写入逻辑块表，验证排序不依赖插入顺序。
      for (final entry in blocks.reversed) {
        registry.updateLogical(entry.$1, _textProjection(entry.$2));
      }

      const missingId = SelectableBlockId(99, chunkIndex: 9);
      final allQueryIds = [for (final b in blocks) b.$1, missingId];

      final selections = <DocumentSelection>[
        // 正向跨多 chunk
        const DocumentSelection(
          base: DocumentPosition(
            blockId: SelectableBlockId(0, chunkIndex: 0),
            renderOffset: 2,
          ),
          extent: DocumentPosition(
            blockId: SelectableBlockId(0, chunkIndex: 2),
            renderOffset: 3,
          ),
        ),
        // 反向跨多 chunk
        const DocumentSelection(
          base: DocumentPosition(
            blockId: SelectableBlockId(0, chunkIndex: 2),
            renderOffset: 3,
          ),
          extent: DocumentPosition(
            blockId: SelectableBlockId(0, chunkIndex: 0),
            renderOffset: 2,
          ),
        ),
        // 同块正向 & 同块反向 & 同块折叠
        const DocumentSelection(
          base: DocumentPosition(
            blockId: SelectableBlockId(2, chunkIndex: 0),
            renderOffset: 1,
          ),
          extent: DocumentPosition(
            blockId: SelectableBlockId(2, chunkIndex: 0),
            renderOffset: 6,
          ),
        ),
        const DocumentSelection(
          base: DocumentPosition(
            blockId: SelectableBlockId(2, chunkIndex: 0),
            renderOffset: 6,
          ),
          extent: DocumentPosition(
            blockId: SelectableBlockId(2, chunkIndex: 0),
            renderOffset: 1,
          ),
        ),
        const DocumentSelection(
          base: DocumentPosition(
            blockId: SelectableBlockId(2, chunkIndex: 0),
            renderOffset: 4,
          ),
          extent: DocumentPosition(
            blockId: SelectableBlockId(2, chunkIndex: 0),
            renderOffset: 4,
          ),
        ),
        // 越界偏移（负偏移、超长偏移、同侧越界为空）
        const DocumentSelection(
          base: DocumentPosition(
            blockId: SelectableBlockId(0, chunkIndex: 0),
            renderOffset: -10,
          ),
          extent: DocumentPosition(
            blockId: SelectableBlockId(2, chunkIndex: 0),
            renderOffset: 999,
          ),
        ),
        const DocumentSelection(
          base: DocumentPosition(
            blockId: SelectableBlockId(0, chunkIndex: 0),
            renderOffset: 50,
          ),
          extent: DocumentPosition(
            blockId: SelectableBlockId(0, chunkIndex: 0),
            renderOffset: 100,
          ),
        ),
        const DocumentSelection(
          base: DocumentPosition(
            blockId: SelectableBlockId(0, chunkIndex: 0),
            renderOffset: -20,
          ),
          extent: DocumentPosition(
            blockId: SelectableBlockId(0, chunkIndex: 0),
            renderOffset: -1,
          ),
        ),
        // 起止落在空块
        const DocumentSelection(
          base: DocumentPosition(
            blockId: SelectableBlockId(1, chunkIndex: 0),
            renderOffset: 0,
          ),
          extent: DocumentPosition(
            blockId: SelectableBlockId(1, chunkIndex: 1),
            renderOffset: 0,
          ),
        ),
        // 首块从末尾开始、末块到 0 结束（仅中间块有效）
        const DocumentSelection(
          base: DocumentPosition(
            blockId: SelectableBlockId(0, chunkIndex: 0),
            renderOffset: 5,
          ),
          extent: DocumentPosition(
            blockId: SelectableBlockId(2, chunkIndex: 1),
            renderOffset: 0,
          ),
        ),
        // 缺 base / 缺 extent / 均缺失
        const DocumentSelection(
          base: DocumentPosition(blockId: missingId, renderOffset: 0),
          extent: DocumentPosition(
            blockId: SelectableBlockId(0, chunkIndex: 1),
            renderOffset: 3,
          ),
        ),
        const DocumentSelection(
          base: DocumentPosition(
            blockId: SelectableBlockId(0, chunkIndex: 0),
            renderOffset: 1,
          ),
          extent: DocumentPosition(blockId: missingId, renderOffset: 3),
        ),
      ];

      for (final sel in selections) {
        final expanded = expandSelection(registry, sel);
        final byId = {for (final r in expanded) r.id: r};
        for (final id in allQueryIds) {
          final expected = byId[id];
          final actual = blockRangeInSelection(registry, sel, id);
          if (expected == null) {
            expect(actual, isNull, reason: 'sel=$sel id=$id');
          } else {
            expect(actual, isNotNull, reason: 'sel=$sel id=$id');
            expect(actual!.id, expected.id);
            expect(actual.start, expected.start);
            expect(actual.end, expected.end);
            expect(identical(actual.projection, expected.projection), isTrue);
          }
        }
      }

      // 端点块全部不在 _live（模拟滚出视口回收）但仍在 _logical 时，
      // 中间块照常返回全段且完整导出全部文本。
      expect(registry.liveLength, 0);
      final crossAll = const DocumentSelection(
        base: DocumentPosition(
          blockId: SelectableBlockId(0, chunkIndex: 0),
          renderOffset: 0,
        ),
        extent: DocumentPosition(
          blockId: SelectableBlockId(0, chunkIndex: 2),
          renderOffset: 4,
        ),
      );
      final middle = blockRangeInSelection(
        registry,
        crossAll,
        const SelectableBlockId(0, chunkIndex: 1),
      );
      expect(middle, isNotNull);
      expect(middle!.start, 0);
      expect(middle.end, 'Delta'.length);

      final exported = SelectionExporter(registry).export(crossAll);
      expect(exported, isNotNull);
      expect(exported!.plainText, 'Alpha\nBetaGamma\nDelta\nEpsilon\nZeta');
    });

    test('SelectionRegistry 缓存有序不可变列表、裁剪幽灵块与阅读端回收保留语义', () {
      final registry = SelectionRegistry();
      const c0b0 = SelectableBlockId(0, chunkIndex: 0);
      const c0b1 = SelectableBlockId(1, chunkIndex: 0);
      const c0b2 = SelectableBlockId(2, chunkIndex: 0);
      const c1b0 = SelectableBlockId(0, chunkIndex: 1);

      registry.updateLogical(c1b0, _textProjection('Chunk1-0'));
      registry.updateLogical(c0b2, _textProjection('Chunk0-2'));
      registry.updateLogical(c0b0, _textProjection('Chunk0-0'));
      registry.updateLogical(c0b1, _textProjection('Chunk0-1'));

      final ordered1 = registry.orderedBlocks();
      expect(ordered1.map((b) => b.id).toList(), [c0b0, c0b1, c0b2, c1b0]);
      // 不可变视图：禁止外部修改
      expect(() => ordered1.clear(), throwsUnsupportedError);
      expect(
        () => ordered1.add(
          LogicalBlock(id: c0b0, projection: _textProjection('x')),
        ),
        throwsUnsupportedError,
      );

      // 重复读取命中缓存
      expect(identical(registry.orderedBlocks(), ordered1), isTrue);

      // 同键就地刷新 projection/codeLanguage 不失效有序缓存且立即可见
      final updatedProj = _textProjection('Chunk0-1-updated');
      registry.updateLogical(c0b1, updatedProj, codeLanguage: 'dart');
      final ordered2 = registry.orderedBlocks();
      expect(identical(ordered2, ordered1), isTrue);
      expect(identical(ordered2[1].projection, updatedProj), isTrue);
      expect(ordered2[1].codeLanguage, 'dart');

      // 单纯 register / unregister 不失效有序缓存，且不删逻辑表
      final h0 = _SpyBlockHandle(id: c0b0, projection: _textProjection('a'));
      registry.register(h0);
      expect(identical(registry.orderedBlocks(), ordered1), isTrue);
      registry.unregister(h0);
      expect(identical(registry.orderedBlocks(), ordered1), isTrue);
      expect(registry.logicalById(c0b0), isNotNull);

      // pruneChunkLogical 仅裁剪指定 chunk 高位幽灵块与 invalidatedOrders，
      // 绝不影响其他 chunk。
      registry.pruneChunkLogical(0, 2, invalidatedOrders: {0});
      final orderedAfterPrune = registry.orderedBlocks();
      expect(identical(orderedAfterPrune, ordered1), isFalse);
      expect(orderedAfterPrune.map((b) => b.id).toList(), [c0b1, c1b0]);
      expect(registry.logicalById(c0b0), isNull);
      expect(registry.logicalById(c0b2), isNull);
      expect(registry.logicalById(c1b0), isNotNull);

      // resetLogical 清空全部逻辑表并失效缓存
      registry.resetLogical();
      final orderedAfterReset = registry.orderedBlocks();
      expect(orderedAfterReset, isEmpty);
      expect(registry.length, 0);
    });

    testWidgets(
      'SelectionHighlight 同 ID 双 handle 守卫、outline、图片独立矩形与 shouldRepaint',
      (tester) async {
        final registry = SelectionRegistry();
        final controller = SelectionController(registry);
        addTearDown(controller.dispose);

        const recycledStart = SelectableBlockId(0, chunkIndex: 0);
        const visibleMid = SelectableBlockId(1, chunkIndex: 0);
        const recycledEnd = SelectableBlockId(2, chunkIndex: 0);
        registry.updateLogical(recycledStart, _textProjection('Start'));
        registry.updateLogical(visibleMid, _textProjection('Middle'));
        registry.updateLogical(recycledEnd, _textProjection('End'));

        final boxKey = GlobalKey();
        _FakeGeometry? staleGeo;
        _FakeGeometry? liveGeo;
        _SpyBlockHandle? staleHandle;
        _SpyBlockHandle? liveHandle;

        const highlightColor = Color(0x4D0000FF);

        await tester.pumpWidget(
          MaterialApp(
            home: Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  SelectionHighlight(
                    controller: controller,
                    blockHandleGetter: () => staleHandle,
                    color: highlightColor,
                    child: const SizedBox(width: 100, height: 24),
                  ),
                  SelectionHighlight(
                    controller: controller,
                    blockHandleGetter: () => liveHandle,
                    color: highlightColor,
                    child: SizedBox(key: boxKey, width: 100, height: 24),
                  ),
                ],
              ),
            ),
          ),
        );

        final box = boxKey.currentContext!.findRenderObject()! as RenderBox;
        staleGeo = _FakeGeometry(box: box, text: 'Middle');
        liveGeo = _FakeGeometry(box: box, text: 'Middle');
        staleHandle = _SpyBlockHandle(
          id: visibleMid,
          projection: _textProjection('Middle'),
          geometryProvider: () => staleGeo,
          useRectOverride: true,
          rectOverride: null, // 旧瞬态 handle 不可见
        );
        liveHandle = _SpyBlockHandle(
          id: visibleMid,
          projection: _textProjection('Middle'),
          geometryProvider: () => liveGeo,
          useRectOverride: true,
          rectOverride: const Rect.fromLTWH(0, 0, 100, 24),
        );
        registry.register(staleHandle);
        registry.register(liveHandle);

        // 端点已回收（不在 _live），中间可见块仍正常绘制，且同 ID 旧 handle 被守卫拦截
        controller.selection = const DocumentSelection(
          base: DocumentPosition(blockId: recycledStart, renderOffset: 0),
          extent: DocumentPosition(blockId: recycledEnd, renderOffset: 3),
        );
        await tester.pump();

        expect(staleGeo.getBoxesCalls, 0);
        expect(liveGeo.getBoxesCalls, greaterThan(0));
        expect(liveGeo.lastBoxHeightStyle, BoxHeightStyle.max);

        // 切换 outlineSelection -> 紧贴模式重绘
        controller.outlineSelection = true;
        await tester.pump();
        expect(liveGeo.lastBoxHeightStyle, BoxHeightStyle.tight);

        // 稳态 SelectableTextBox（成员方法 _currentHandle）rebuild 时 shouldRepaint == false，
        // 换 color / 换 documentOrder 时 shouldRepaint == true。
        final boxController = SelectionController(SelectionRegistry());
        addTearDown(boxController.dispose);
        var order = 0;
        var themePrimary = const Color(0xFF1565C0);
        late StateSetter setBoxHost;
        await tester.pumpWidget(
          StatefulBuilder(
            builder: (context, setState) {
              setBoxHost = setState;
              return MaterialApp(
                theme: ThemeData(
                  colorScheme: ColorScheme.fromSeed(seedColor: themePrimary),
                ),
                home: SelectionScope(
                  controller: boxController,
                  child: Scaffold(
                    body: SelectableTextBox(
                      projectionGetter: () => _textProjection('Hello'),
                      documentOrder: order,
                      child: const Text.rich(TextSpan(text: 'Hello')),
                    ),
                  ),
                ),
              );
            },
          ),
        );
        RenderCustomPaint findHighlightPaint() => tester
            .renderObjectList<RenderCustomPaint>(
              find.descendant(
                of: find.byType(SelectionHighlight),
                matching: find.byType(CustomPaint),
              ),
            )
            .single;

        final p1 = findHighlightPaint().foregroundPainter!;
        setBoxHost(() {});
        await tester.pump();
        final p2 = findHighlightPaint().foregroundPainter!;
        expect(p2.shouldRepaint(p1), isFalse);

        // 换 color（等待 MaterialApp AnimatedTheme 渐变完成）-> shouldRepaint == true
        setBoxHost(() => themePrimary = const Color(0xFFC62828));
        await tester.pumpAndSettle();
        final p3 = findHighlightPaint().foregroundPainter!;
        expect(p3.shouldRepaint(p2), isTrue);

        // 换 documentOrder（内部更换 _handle）-> shouldRepaint == true
        setBoxHost(() => order = 1);
        await tester.pump();
        final p4 = findHighlightPaint().foregroundPainter!;
        expect(p4.shouldRepaint(p3), isTrue);

        // 图片独立矩形：图片与前后文本分别取 box，不与文字合并为单一矩形
        final imgProjection = RenderTextProjection([
          const ProjectionEntry(
            renderStart: 0,
            renderLen: 2,
            logicalText: 'Hi',
            kind: ProjectionKind.text,
          ),
          const ProjectionEntry(
            renderStart: 2,
            renderLen: 1,
            logicalText: 'img',
            kind: ProjectionKind.image,
          ),
          const ProjectionEntry(
            renderStart: 3,
            renderLen: 2,
            logicalText: 'Go',
            kind: ProjectionKind.text,
          ),
        ]);
        final imgGeo = _FakeGeometry(
          box: box,
          text: 'Hi\uFFFCGo',
          boxes: const [TextBox.fromLTRBD(0, 0, 20, 16, TextDirection.ltr)],
        );
        final rects = selectionHighlightRects(
          imgGeo,
          BlockRange(visibleMid, imgProjection, 0, 5),
        );
        expect(imgGeo.requestedSelections, const [
          TextSelection(baseOffset: 0, extentOffset: 2),
          TextSelection(baseOffset: 2, extentOffset: 3),
          TextSelection(baseOffset: 3, extentOffset: 5),
        ]);
        expect(rects.length, 2);
      },
    );

    testWidgets(
      'RepaintBoundary 内 SelectionHighlight 响应逻辑端点裁剪/补回与投影变化，不误触发 controller 监听',
      (tester) async {
        final registry = SelectionRegistry();
        final controller = SelectionController(registry);
        addTearDown(controller.dispose);

        var controllerNotifyCount = 0;
        controller.addListener(() => controllerNotifyCount++);

        const id0 = SelectableBlockId(0, chunkIndex: 0);
        const id1 = SelectableBlockId(1, chunkIndex: 0);
        const id2 = SelectableBlockId(2, chunkIndex: 0);
        registry.updateLogical(id0, _textProjection('Start'));
        registry.updateLogical(id1, _textProjection('Middle'));
        registry.updateLogical(id2, _textProjection('End'));

        final boxKey = GlobalKey();
        _FakeGeometry? midGeo;
        _SpyBlockHandle? midHandle;
        SelectableBlockHandle? getMidHandle() => midHandle;

        var boundaryPaintCount = 0;
        late StateSetter setHostState;

        await tester.pumpWidget(
          MaterialApp(
            home: Center(
              child: StatefulBuilder(
                builder: (context, setState) {
                  setHostState = setState;
                  return RepaintBoundary(
                    child: _PaintCounter(
                      onPaint: () => boundaryPaintCount++,
                      child: SelectionHighlight(
                        controller: controller,
                        blockHandleGetter: getMidHandle,
                        color: const Color(0x4D0000FF),
                        child: SizedBox(key: boxKey, width: 100, height: 24),
                      ),
                    ),
                  );
                },
              ),
            ),
          ),
        );

        final box = boxKey.currentContext!.findRenderObject()! as RenderBox;
        midGeo = _FakeGeometry(box: box, text: 'Middle');
        midHandle = _SpyBlockHandle(
          id: id1,
          projection: _textProjection('Middle'),
          geometryProvider: () => midGeo,
          useRectOverride: true,
          rectOverride: const Rect.fromLTWH(0, 0, 100, 24),
        );
        registry.register(midHandle);
        // 让初始 painter 捕获注册后的 midHandle，后续步骤 1~5 全程不 rebuild。
        setHostState(() {});
        await tester.pump();

        RenderCustomPaint findHighlightPaint() => tester
            .renderObjectList<RenderCustomPaint>(
              find.descendant(
                of: find.byType(SelectionHighlight),
                matching: find.byType(CustomPaint),
              ),
            )
            .single;

        // 1. 设选区覆盖 0..2：中间块正常绘制高亮
        controller.selection = const DocumentSelection(
          base: DocumentPosition(blockId: id0, renderOffset: 0),
          extent: DocumentPosition(blockId: id2, renderOffset: 3),
        );
        await tester.pump();
        expect(midGeo.getBoxesCalls, 1);
        expect(
          midGeo.requestedSelections.last,
          const TextSelection(baseOffset: 0, extentOffset: 6),
        );
        controllerNotifyCount = 0;

        // 2. 仅裁剪端点 id2（不改 selection、不重建父级）：
        //    独立 RepaintBoundary 收到重绘通知并清除高亮，且不触发 controller 业务监听
        final paintsBeforePrune = boundaryPaintCount;
        final boxesBeforePrune = midGeo.getBoxesCalls;
        registry.pruneChunkLogical(0, 2);
        expect(controllerNotifyCount, 0);
        expect(findHighlightPaint().debugNeedsPaint, isTrue);
        await tester.pump();
        expect(findHighlightPaint().debugNeedsPaint, isFalse);
        expect(boundaryPaintCount, paintsBeforePrune + 1);
        expect(midGeo.getBoxesCalls, boxesBeforePrune);

        // 3. 补回端点 id2：独立 RepaintBoundary 再次自动重绘并恢复高亮
        final paintsBeforeRestore = boundaryPaintCount;
        final boxesBeforeRestore = midGeo.getBoxesCalls;
        registry.updateLogical(id2, _textProjection('End'));
        expect(controllerNotifyCount, 0);
        expect(findHighlightPaint().debugNeedsPaint, isTrue);
        await tester.pump();
        expect(boundaryPaintCount, paintsBeforeRestore + 1);
        expect(midGeo.getBoxesCalls, boxesBeforeRestore + 1);
        expect(
          midGeo.requestedSelections.last,
          const TextSelection(baseOffset: 0, extentOffset: 6),
        );

        // 4. 变更中间块逻辑投影长度：按新长度重绘高亮
        final paintsBeforeResize = boundaryPaintCount;
        final boxesBeforeResize = midGeo.getBoxesCalls;
        registry.updateLogical(id1, _textProjection('MiddleExtended'));
        expect(controllerNotifyCount, 0);
        expect(findHighlightPaint().debugNeedsPaint, isTrue);
        await tester.pump();
        expect(boundaryPaintCount, paintsBeforeResize + 1);
        expect(midGeo.getBoxesCalls, boxesBeforeResize + 1);
        expect(
          midGeo.requestedSelections.last,
          const TextSelection(baseOffset: 0, extentOffset: 14),
        );

        // 5. 选区外无关块（如块 99 或其他 chunk）updateLogical / pruneChunkLogical：
        //    严格落在选区端点 (0..2) 范围外，绝不唤醒屏上高亮 painter
        final paintsBeforeOutOfRange = boundaryPaintCount;
        const outOfRangeId = SelectableBlockId(99, chunkIndex: 0);
        registry.updateLogical(outOfRangeId, _textProjection('Unrelated block'));
        expect(controllerNotifyCount, 0);
        expect(findHighlightPaint().debugNeedsPaint, isFalse);
        await tester.pump();
        expect(boundaryPaintCount, paintsBeforeOutOfRange);

        registry.updateLogical(
          outOfRangeId,
          _textProjection('Unrelated block updated'),
        );
        expect(findHighlightPaint().debugNeedsPaint, isFalse);
        await tester.pump();
        expect(boundaryPaintCount, paintsBeforeOutOfRange);

        registry.updateLogical(
          const SelectableBlockId(0, chunkIndex: 2),
          _textProjection('Other chunk'),
        );
        registry.pruneChunkLogical(2, 0);
        expect(findHighlightPaint().debugNeedsPaint, isFalse);
        await tester.pump();
        expect(boundaryPaintCount, paintsBeforeOutOfRange);

        // 5b. 写入等价投影（无实质变化）：不触发冗余重绘
        final paintsBeforeNoop = boundaryPaintCount;
        registry.updateLogical(id1, _textProjection('MiddleExtended'));
        expect(findHighlightPaint().debugNeedsPaint, isFalse);
        await tester.pump();
        expect(boundaryPaintCount, paintsBeforeNoop);

        // 6. 稳态无变化 rebuild 仍保持 shouldRepaint == false 且不重绘边界
        final pBefore = findHighlightPaint().foregroundPainter!;
        final paintsBeforeRebuild = boundaryPaintCount;
        setHostState(() {});
        await tester.pump();
        final pAfter = findHighlightPaint().foregroundPainter!;
        expect(pAfter.shouldRepaint(pBefore), isFalse);
        expect(boundaryPaintCount, paintsBeforeRebuild);

        // 7. 清空选区后，逻辑块表变更不再触发多余重绘
        controller.clear();
        await tester.pump();
        final paintsAfterClear = boundaryPaintCount;
        registry.pruneChunkLogical(0, 1);
        expect(findHighlightPaint().debugNeedsPaint, isFalse);
        await tester.pump();
        expect(boundaryPaintCount, paintsAfterClear);

        // 8. 确认真实 SelectionHighlight 仅挂载到 highlightRepaintListenable，卸载后精确归零
        expect(controller.debugHighlightRepaintListenerCount, 1);
        await tester.pumpWidget(const SizedBox.shrink());
        expect(controller.debugHighlightRepaintListenerCount, 0);
      },
    );

    test(
      'highlightRepaintListenable 独立于 ChangeNotifier 线性列表，支持 O(1) 大批量注册/注销与选区内外过滤',
      () {
        final registry = SelectionRegistry();
        final controller = SelectionController(registry);

        const id0 = SelectableBlockId(0, chunkIndex: 0);
        const id1 = SelectableBlockId(1, chunkIndex: 0);
        const id2 = SelectableBlockId(2, chunkIndex: 0);
        const outOfRangeId = SelectableBlockId(99, chunkIndex: 0);
        registry.updateLogical(id0, _textProjection('Start'));
        registry.updateLogical(id1, _textProjection('Middle'));
        registry.updateLogical(id2, _textProjection('End'));

        // 1. 批量注册 2000 个高亮监听器，controller 自身 ChangeNotifier 保持零监听者
        const batchSize = 2000;
        var totalNotifications = 0;
        final listeners = List<VoidCallback>.generate(
          batchSize,
          (_) => () => totalNotifications++,
        );
        for (final listener in listeners) {
          controller.highlightRepaintListenable.addListener(listener);
        }
        expect(controller.debugHasControllerListeners, isFalse);
        expect(controller.debugHighlightRepaintListenerCount, batchSize);

        // 2. 选区变更与 outline 变更均转发一次通知给全部高亮监听器
        controller.selection = const DocumentSelection(
          base: DocumentPosition(blockId: id0, renderOffset: 0),
          extent: DocumentPosition(blockId: id2, renderOffset: 3),
        );
        expect(totalNotifications, batchSize);

        controller.outlineSelection = true;
        expect(totalNotifications, batchSize * 2);

        // 3. 选区内块更新触发通知；选区外块/分块更新严格零通知
        registry.updateLogical(id1, _textProjection('MiddleChanged'));
        expect(totalNotifications, batchSize * 3);

        registry.updateLogical(outOfRangeId, _textProjection('Outside'));
        registry.updateLogical(
          const SelectableBlockId(0, chunkIndex: 3),
          _textProjection('OutsideChunk'),
        );
        registry.pruneChunkLogical(3, 0);
        expect(totalNotifications, batchSize * 3);

        // 4. 批量注销全部 2000 个监听器后精确归零且 ChangeNotifier 始终零占用
        for (final listener in listeners) {
          controller.highlightRepaintListenable.removeListener(listener);
        }
        expect(controller.debugHighlightRepaintListenerCount, 0);
        expect(controller.debugHasControllerListeners, isFalse);

        // 5. dispose() 清理残留高亮监听器，后续迟到 removeListener 幂等安全
        var staleHits = 0;
        void staleListener() => staleHits++;
        controller.highlightRepaintListenable.addListener(staleListener);
        expect(controller.debugHighlightRepaintListenerCount, 1);

        controller.dispose();
        expect(controller.debugHighlightRepaintListenerCount, 0);
        controller.highlightRepaintListenable.removeListener(staleListener);
        controller.highlightRepaintListenable.addListener(staleListener);
        expect(controller.debugHighlightRepaintListenerCount, 0);
        expect(staleHits, 0);
      },
    );

    testWidgets(
      'SelectionHitTester 单次局部索引、更换子树准确命中、同 box 顺序与全部兜底',
      (tester) async {
        final registry = SelectionRegistry();
        final controller = SelectionController(registry);
        addTearDown(controller.dispose);
        final hitTester = SelectionHitTester(registry);

        final rootKey = GlobalKey();
        final textAKey = GlobalKey();
        final textBKey = GlobalKey();
        final atomKey = GlobalKey();
        var subtreeVersion = 0;
        late StateSetter setHostState;

        await tester.pumpWidget(
          MaterialApp(
            home: SelectionScope(
              controller: controller,
              child: Scaffold(
                body: StatefulBuilder(
                  builder: (context, setState) {
                    setHostState = setState;
                    return Container(
                      key: rootKey,
                      padding: const EdgeInsets.all(20),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          SelectableTextBox(
                            projectionGetter: () =>
                                _textProjection('First block $subtreeVersion'),
                            documentOrder: 0,
                            child: Text.rich(
                              TextSpan(text: 'First block $subtreeVersion'),
                              key: ValueKey('p0-$subtreeVersion'),
                            ),
                          ),
                          const SizedBox(height: 36), // padding 空隙
                          SelectableTextBox(
                            key: textAKey,
                            projectionGetter: () =>
                                _textProjection('Second block text'),
                            documentOrder: 1,
                            child: const Text.rich(
                              TextSpan(text: 'Second block text'),
                            ),
                          ),
                          const SizedBox(height: 16),
                          SelectableObjectBlock(
                            key: atomKey,
                            documentOrder: 2,
                            text: 'atom',
                            child: const ColoredBox(
                              color: Colors.transparent,
                              child: SizedBox(width: 120, height: 60),
                            ),
                          ),
                          const SizedBox(height: 16),
                          SelectableTextBox(
                            key: textBKey,
                            projectionGetter: () =>
                                _textProjection('Chunk1 block'),
                            documentOrder: 0,
                            chunkIndex: 1,
                            child: const Text.rich(
                              TextSpan(text: 'Chunk1 block'),
                            ),
                          ),
                        ],
                      ),
                    );
                  },
                ),
              ),
            ),
          ),
        );

        final rootRo = rootKey.currentContext!.findRenderObject()!;

        // 1. 框架命中首块，更换子树（新 ValueKey 重建新 RenderParagraph）后仍准确命中
        final firstCenter = tester.getCenter(find.text('First block 0'));
        final hit1 = hitTester.positionAt(firstCenter, hitTestRoot: rootRo);
        expect(hit1?.blockId, const SelectableBlockId(0, chunkIndex: 0));

        setHostState(() => subtreeVersion = 1);
        await tester.pump();
        final hit1AfterSwap = hitTester.positionAt(
          tester.getCenter(find.text('First block 1')),
          hitTestRoot: rootRo,
        );
        expect(
          hit1AfterSwap?.blockId,
          const SelectableBlockId(0, chunkIndex: 0),
        );

        // 2. padding 空隙：框架未直接命中文字，回退最近垂直距离兜底
        final firstRect = tester.getRect(find.text('First block 1'));
        final gapPoint = Offset(firstRect.left + 10, firstRect.bottom + 4);
        final gapHit = hitTester.positionAt(gapPoint, hitTestRoot: rootRo);
        expect(gapHit?.blockId, const SelectableBlockId(0, chunkIndex: 0));

        // 3. 原子对象边缘：落入原子块内配合 selectionBase 自动跨到外边缘
        final atomCenter = tester.getCenter(find.byKey(atomKey));
        final atomForward = hitTester.positionAt(
          atomCenter,
          hitTestRoot: rootRo,
          selectionBase: const DocumentPosition(
            blockId: SelectableBlockId(0, chunkIndex: 0),
            renderOffset: 0,
          ),
        );
        expect(atomForward?.blockId, const SelectableBlockId(2, chunkIndex: 0));
        expect(atomForward?.renderOffset, 1);

        final atomBackward = hitTester.positionAt(
          atomCenter,
          hitTestRoot: rootRo,
          selectionBase: const DocumentPosition(
            blockId: SelectableBlockId(0, chunkIndex: 1),
            renderOffset: 3,
          ),
        );
        expect(
          atomBackward?.blockId,
          const SelectableBlockId(2, chunkIndex: 0),
        );
        expect(atomBackward?.renderOffset, 0);

        // 4. 跨 chunk 兜底：以仅包住 textA 的 RenderBox 为 hitTestRoot，点击 chunk 1 仍回退命中 chunk 1
        final textARo = textAKey.currentContext!.findRenderObject()!;
        final chunk1Center = tester.getCenter(find.text('Chunk1 block'));
        final crossChunkHit = hitTester.positionAt(
          chunk1Center,
          hitTestRoot: textARo,
        );
        expect(
          crossChunkHit?.blockId,
          const SelectableBlockId(0, chunkIndex: 1),
        );

        // 5. 同 RenderBox 双 handle 首选顺序 + 单次 _frameworkHit 每 handle 仅读 1 次 geometry
        final spyRegistry = SelectionRegistry();
        final spyHitTester = SelectionHitTester(spyRegistry);
        final targetBox = textAKey.currentContext!.findRenderObject()!
            as RenderBox;
        final spyGeo1 = _FakeGeometry(box: targetBox, text: 'AAAA');
        final spyGeo2 = _FakeGeometry(box: targetBox, text: 'BBBB');
        final spy1 = _SpyBlockHandle(
          id: const SelectableBlockId(10),
          projection: _textProjection('AAAA'),
          geometryProvider: () => spyGeo1,
        );
        final spy2 = _SpyBlockHandle(
          id: const SelectableBlockId(11),
          projection: _textProjection('BBBB'),
          geometryProvider: () => spyGeo2,
        );
        spyRegistry.register(spy1);
        spyRegistry.register(spy2);

        final secondCenter = tester.getCenter(find.byKey(textAKey));
        final orderedHit = spyHitTester.positionAt(
          secondCenter,
          hitTestRoot: rootRo,
        );
        expect(orderedHit?.blockId, const SelectableBlockId(10));
        // 每个 live handle 仅读取 1 次 geometry（不再随路径深度乘倍）
        expect(spy1.geometryReadCount, 1);
        expect(spy2.geometryReadCount, 1);

        // 6. 最小包含矩形兜底（不走框架 hit-test，重叠两块取面积更小者）
        final overlapRegistry = SelectionRegistry();
        final overlapTester = SelectionHitTester(overlapRegistry);
        final outer = _SpyBlockHandle(
          id: const SelectableBlockId(0),
          projection: _textProjection('outer'),
          geometryProvider: () => _FakeGeometry(box: targetBox, text: 'outer'),
          useRectOverride: true,
          rectOverride: const Rect.fromLTWH(0, 0, 200, 200),
        );
        final inner = _SpyBlockHandle(
          id: const SelectableBlockId(1),
          projection: _textProjection('inner'),
          geometryProvider: () => _FakeGeometry(box: targetBox, text: 'inner'),
          useRectOverride: true,
          rectOverride: const Rect.fromLTWH(20, 20, 40, 40),
        );
        overlapRegistry.register(outer);
        overlapRegistry.register(inner);
        final overlapHit = overlapTester.positionAt(const Offset(30, 30));
        expect(overlapHit?.blockId, const SelectableBlockId(1));
      },
    );
  });

  group('P-P1-14: HtmlChunker.chunkDocument 逐字段等价与零 DOM 副作用', () {
    void expectMatchesReference(String html, {String? reason}) {
      final docForActual = html_parser.parseFragment(html);
      final beforeOuter = docForActual.outerHtml;
      final beforeCount = docForActual.nodes.length;

      final actual = HtmlChunker.chunkDocument(
        html: html,
        document: docForActual,
      );
      // 绝不修改传入的 DocumentFragment
      expect(docForActual.outerHtml, beforeOuter, reason: reason);
      expect(docForActual.nodes.length, beforeCount, reason: reason);

      final docForRef = html_parser.parseFragment(html);
      final expected = _referenceChunkDocument(html: html, document: docForRef);

      expect(actual.length, expected.length, reason: reason);
      for (var i = 0; i < expected.length; i++) {
        expect(actual[i].html, expected[i].html, reason: '$reason #$i html');
        expect(actual[i].type, expected[i].type, reason: '$reason #$i type');
        expect(actual[i].index, expected[i].index, reason: '$reason #$i index');
        expect(
          actual[i].joinsPrevious,
          expected[i].joinsPrevious,
          reason: '$reason #$i joinsPrevious',
        );
        expect(
          actual[i].joinsNext,
          expected[i].joinsNext,
          reason: '$reason #$i joinsNext',
        );
      }
    }

    test('覆盖 7/8 节点、2000/2001 阈值、br 变体、空中片、三片双向连接、lightbox/div、实体、注释与单块原文', () {
      // 1. 7 节点（单块返回原 HTML）vs 8 节点（单块阈值）vs 9 节点（在 8 节点处拆块）
      final sevenNodes = List.generate(7, (i) => '<p>p$i</p>').join();
      final exactEightNodes = List.generate(8, (i) => '<p>p$i</p>').join();
      final nineNodes = List.generate(9, (i) => '<p>p$i</p>').join();
      expectMatchesReference(sevenNodes, reason: '7 nodes');
      expect(HtmlChunker.chunk(sevenNodes).length, 1);
      expectMatchesReference(exactEightNodes, reason: '8 nodes exact flush');
      expect(HtmlChunker.chunk(exactEightNodes).length, 1);
      expectMatchesReference(nineNodes, reason: '9 nodes split at 8');
      expect(HtmlChunker.chunk(nineNodes).length, 2);

      // 2. 2000 字符 vs 2001 字符阈值（2 个元素累加）
      final p1990 = '<p>${'a' * 1983}</p>'; // length == 1990
      final p10 = '<p>123</p>'; // length == 10
      final p11 = '<p>1234</p>'; // length == 11
      final exact2000 = '$p1990$p10<p>tail</p>';
      final over2000 = '$p1990$p11<p>tail</p>';
      expectMatchesReference(exact2000, reason: 'threshold 2000');
      expect(HtmlChunker.chunk(exact2000).length, 1);
      expectMatchesReference(over2000, reason: 'threshold 2001');
      expect(HtmlChunker.chunk(over2000).length, 2);

      // 3. 连续 <br>、自闭合 <br/> / <br />、带属性 <br class="keep">
      final brCases = [
        '<span>a</span><br><br><pre><code>x</code></pre><br /><span>b</span>',
        '<span>a</span><br class="keep"><pre><code>x</code></pre><br class="keep"><span>b</span>',
        '<p>inside<br></p><pre><code>x</code></pre><p>next</p>',
      ];
      for (final html in brCases) {
        expectMatchesReference(html, reason: 'br case: $html');
      }

      // 4. 空中片：中间 paragraph chunk 仅剩孤立 <br>，后处理 ① 剥成空串 ''
      final emptyMiddleHtml =
          '${List.generate(8, (i) => '<span>s$i</span>').join()}'
          '<br>'
          '<pre><code>code</code></pre>'
          '<span>after</span>';
      expectMatchesReference(emptyMiddleHtml, reason: 'empty middle chunk');
      final emptyMiddleChunks = HtmlChunker.chunk(emptyMiddleHtml);
      expect(emptyMiddleChunks[1].html, '');
      expect(emptyMiddleChunks[1].joinsPrevious, isFalse);
      expect(emptyMiddleChunks[1].joinsNext, isFalse);

      // 5. 三片双向连接（中间片 joinsPrevious == true && joinsNext == true）
      final threeJoinedHtml = List.generate(
        20,
        (i) => '<span>item$i</span>',
      ).join();
      expectMatchesReference(threeJoinedHtml, reason: 'three-way inline join');
      final threeChunks = HtmlChunker.chunk(threeJoinedHtml);
      expect(threeChunks.length, 3);
      expect(threeChunks[0].joinsPrevious, isFalse);
      expect(threeChunks[0].joinsNext, isTrue);
      expect(threeChunks[1].joinsPrevious, isTrue);
      expect(threeChunks[1].joinsNext, isTrue);
      expect(threeChunks[2].joinsPrevious, isTrue);
      expect(threeChunks[2].joinsNext, isFalse);

      // 6. lightbox-wrapper / lb-spacer 与普通 div
      final lightboxHtml =
          '${List.generate(7, (i) => '<span>t$i</span>').join()}'
          '<div class="lightbox-wrapper"><a class="lightbox"><img src="a.png"></a></div>'
          '<br>'
          '<div class="lightbox-wrapper"><a class="lightbox"><img src="b.png"></a></div>';
      expectMatchesReference(lightboxHtml, reason: 'lightbox + lb-spacer');
      final lbChunks = HtmlChunker.chunk(lightboxHtml);
      expect(lbChunks.length, 2);
      expect(lbChunks[0].joinsNext, isTrue);
      expect(lbChunks[1].joinsPrevious, isTrue);
      expect(lbChunks[1].html.startsWith('<div class="lb-spacer"></div>'), isTrue);

      final plainDivHtml =
          '${List.generate(8, (i) => '<span>t$i</span>').join()}'
          '<div class="plain-box">box</div>';
      expectMatchesReference(plainDivHtml, reason: 'plain div boundary');
      final divChunks = HtmlChunker.chunk(plainDivHtml);
      expect(divChunks.length, 2);
      expect(divChunks[0].joinsNext, isFalse);
      expect(divChunks[1].joinsPrevious, isFalse);

      // 7. 顶层 HTML 实体（&lt;p&gt; 解码裸写回后，后处理 ③ 识别为 <p> 边界而非 inline 流）
      final entityHtml =
          '${List.generate(8, (i) => '<span>t$i</span>').join()}'
          '&lt;p&gt;decoded paragraph&lt;/p&gt;';
      expectMatchesReference(entityHtml, reason: 'top-level HTML entity');
      final entityChunks = HtmlChunker.chunk(entityHtml);
      expect(entityChunks.length, 2);
      expect(entityChunks[0].joinsNext, isFalse);
      expect(entityChunks[1].joinsPrevious, isFalse);

      // 7b. 等长 29 码元 <br... > 替换为 <div class="lb-spacer"></div>（不能用 length 判断变更）
      final equalLenBrHtml = '<pre>x</pre>&lt;br${' ' * 25}&gt;尾';
      expectMatchesReference(
        equalLenBrHtml,
        reason: 'equal-length 29-code-unit br spacer',
      );
      final eqChunks = HtmlChunker.chunk(equalLenBrHtml);
      expect(eqChunks.length, 2);
      expect(eqChunks[1].html, '<div class="lb-spacer"></div>尾');

      final equalLenSelfClosingBrHtml = '<pre>x</pre>&lt;br${' ' * 24}/&gt;尾';
      expectMatchesReference(
        equalLenSelfClosingBrHtml,
        reason: 'equal-length 29-code-unit self-closing br spacer',
      );
      final eqSelfChunks = HtmlChunker.chunk(equalLenSelfClosingBrHtml);
      expect(eqSelfChunks.length, 2);
      expect(eqSelfChunks[1].html, '<div class="lb-spacer"></div>尾');

      // 8. 注释节点 & 单块保留原文
      final commentHtml =
          '<!-- lead -->${List.generate(9, (i) => '<span>c$i</span><!-- mid -->').join()}<!-- end -->';
      expectMatchesReference(commentHtml, reason: 'comments');

      const singleRawHtml = '  <p>Raw &amp; untouched</p>  ';
      expectMatchesReference(singleRawHtml, reason: 'single chunk raw html');
      final singleChunks = HtmlChunker.chunk(singleRawHtml);
      expect(singleChunks.length, 1);
      expect(singleChunks.single.html, singleRawHtml);
    });
  });

  group('P-P2-1: NodeFactory Details 惰性构树与 Callout 等价性', () {
    testWidgets(
      '有预分配 docOrders 时默认关闭 Details 惰性不建正文，展开后挂载、动画期不重建、支持快速反向与主题/节点更新',
      (tester) async {
        var hookFrames = 0;
        FoldShiftHook.onFrame = () => hookFrames++;
        addTearDown(() => FoldShiftHook.onFrame = null);

        var bodyBuildCalls = 0;
        var darkMode = false;
        var detailText = 'Version 1';
        late StateSetter setHostState;

        await tester.pumpWidget(
          StatefulBuilder(
            builder: (context, setState) {
              setHostState = setState;
              final nodes = <BlockNode>[
                DetailsNode(
                  id: 'd1',
                  summary: '点击展开',
                  initiallyOpen: false,
                  children: [
                    OneboxNode(
                      id: 'o1',
                      kind: OneboxKind.defaultKind,
                      title: detailText,
                    ),
                  ],
                ),
              ];
              return MaterialApp(
                theme: darkMode ? ThemeData.dark() : ThemeData.light(),
                home: Scaffold(
                  body: FluxdoRender(
                    cookedHtml: '',
                    parsedNodes: nodes,
                    oneboxBuilder: (ctx, node) {
                      bodyBuildCalls++;
                      final brightness = Theme.of(ctx).brightness;
                      return Text('${node.title}@${brightness.name}');
                    },
                  ),
                ),
              );
            },
          ),
        );

        // 默认关闭：不调用正文 builder
        expect(bodyBuildCalls, 0);
        expect(find.text('Version 1@light'), findsNothing);

        // 点击展开：首次挂载正文
        await tester.tap(find.text('点击展开'));
        await tester.pump();
        expect(bodyBuildCalls, 1);
        expect(find.text('Version 1@light'), findsOneWidget);

        // 200ms 动画推进期间不逐帧重建正文，且 FoldShiftHook 收到帧通知
        await tester.pump(const Duration(milliseconds: 50));
        await tester.pump(const Duration(milliseconds: 50));
        expect(bodyBuildCalls, 1);
        expect(hookFrames, greaterThan(0));

        // 展开中途快速反向点击（收起）再快速点回展开，平滑恢复不崩溃
        await tester.tap(find.text('点击展开'));
        await tester.pump(const Duration(milliseconds: 40));
        await tester.tap(find.text('点击展开'));
        await tester.pumpAndSettle();
        expect(find.text('Version 1@light'), findsOneWidget);

        // 展开状态下更新主题与节点内容：节点立即刷新，主题随 AnimatedTheme 渐变完成后刷新
        setHostState(() {
          darkMode = true;
          detailText = 'Version 2';
        });
        await tester.pump();
        expect(find.textContaining('Version 2'), findsOneWidget);
        await tester.pumpAndSettle();
        expect(find.text('Version 2@dark'), findsOneWidget);

        // 收起至 dismissed 后卸载正文
        await tester.tap(find.text('点击展开'));
        await tester.pumpAndSettle();
        expect(find.text('Version 2@dark'), findsNothing);
      },
    );

    testWidgets('无预分配顺序表工厂保留原构树时序，docOrder 顺序与有表工厂完全一致', (
      tester,
    ) async {
      final before = const ParagraphNode(
        id: 'p0',
        inlines: [TextRun('Before')],
      );
      final inside = const ParagraphNode(
        id: 'p1',
        inlines: [TextRun('Inside')],
      );
      final after = const ParagraphNode(
        id: 'p2',
        inlines: [TextRun('After')],
      );
      final details = DetailsNode(
        id: 'd0',
        summary: 'Summary',
        initiallyOpen: false,
        children: [inside],
      );
      final nodes = <BlockNode>[before, details, after];

      final fallbackFactory = NodeFactory();
      final preassignedFactory = NodeFactory(
        docOrders: assignDocumentOrder(nodes),
      );
      final fallbackController = SelectionController(SelectionRegistry());
      addTearDown(fallbackController.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: SelectionScope(
            controller: fallbackController,
            child: Scaffold(
              body: Builder(
                builder: (context) => Column(
                  children: [
                    for (final n in nodes) fallbackFactory.build(context, n),
                  ],
                ),
              ),
            ),
          ),
        ),
      );

      // 无预分配表工厂在首次 build 时已按深度优先分配 docOrder，
      // 确保 before < inside < after，不会被延迟构建排到 after 之后。
      expect(
        fallbackFactory.docOrderOf(before),
        lessThan(fallbackFactory.docOrderOf(inside)),
      );
      expect(
        fallbackFactory.docOrderOf(inside),
        lessThan(fallbackFactory.docOrderOf(after)),
      );
      expect(
        preassignedFactory.docOrderOf(before),
        lessThan(preassignedFactory.docOrderOf(inside)),
      );
      expect(
        preassignedFactory.docOrderOf(inside),
        lessThan(preassignedFactory.docOrderOf(after)),
      );

      // 展开后全选复制顺序严格为 Before -> Inside -> After
      await tester.tap(find.text('Summary'));
      await tester.pumpAndSettle();
      SelectionNavigator.selectAll(fallbackController);
      final exported = SelectionExporter(
        fallbackController.registry,
      ).export(fallbackController.selection);
      expect(exported?.plainText, 'Before\nInside\nAfter');
    });

    testWidgets('可折叠 Callout 初始关闭前后跨块全选复制顺序与局部状态 100% 保持一致', (
      tester,
    ) async {
      final counterKey = GlobalKey<_StatefulCounterCardState>();
      final nodes = <BlockNode>[
        const ParagraphNode(id: 'p0', inlines: [TextRun('前文')]),
        const CalloutNode(
          id: 'c0',
          kind: CalloutKind.note,
          typeRaw: 'note',
          title: '可折叠提示',
          foldable: false,
          children: [
            ParagraphNode(id: 'cp0', inlines: [TextRun('折叠正文')]),
            OneboxNode(id: 'co0', kind: OneboxKind.defaultKind, title: '卡'),
          ],
        ),
        const ParagraphNode(id: 'p1', inlines: [TextRun('后文')]),
      ];

      final controller = SelectionController(SelectionRegistry());
      addTearDown(controller.dispose);
      final factory = NodeFactory(
        docOrders: assignDocumentOrder(nodes),
        oneboxBuilder: (_, _) => _StatefulCounterCard(key: counterKey),
      );

      await tester.pumpWidget(
        MaterialApp(
          home: SelectionScope(
            controller: controller,
            child: Scaffold(
              body: Builder(
                builder: (context) => Column(
                  children: [for (final n in nodes) factory.build(context, n)],
                ),
              ),
            ),
          ),
        ),
      );

      // 1. 初始关闭态：正文已挂载，跨块全选复制包含折叠正文且顺序正确
      SelectionNavigator.selectAll(controller);
      final beforeOpen = SelectionExporter(
        controller.registry,
      ).export(controller.selection);
      expect(beforeOpen?.plainText, '前文\n折叠正文\n卡\n后文');

      // 2. 内部局部状态在折叠→展开→折叠→展开过程中全程保留
      expect(counterKey.currentState, isNotNull);
      counterKey.currentState!.increment();
      await tester.pump();
      expect(counterKey.currentState!.count, 1);

      await tester.tap(find.text('可折叠提示'));
      await tester.pumpAndSettle();
      expect(counterKey.currentState!.count, 1);

      await tester.tap(find.text('可折叠提示'));
      await tester.pumpAndSettle();
      expect(counterKey.currentState!.count, 1);

      SelectionNavigator.selectAll(controller);
      final afterToggle = SelectionExporter(
        controller.registry,
      ).export(controller.selection);
      expect(afterToggle?.plainText, beforeOpen?.plainText);
    });
  });

  group('L-P2-13: 自有 OverlayEntry.dispose() 与 SelectionMagnifier.dispose()', () {
    testWidgets('CollapsedHandleController 首次 pump 前后 show/hide/重复 hide 均正确 dispose', (
      tester,
    ) async {
      final tracker = _AllocationTracker()..start();
      addTearDown(tracker.stop);

      late BuildContext hostContext;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) {
                hostContext = context;
                return const SizedBox(width: 200, height: 100);
              },
            ),
          ),
        ),
      );

      final handle = CollapsedHandleController(
        context: hostContext,
        tapRegionGroupId: 'test-group',
      );

      // 1. 首次 pump 前 show() + 立刻 hide()（未挂载即移除并 dispose）
      final before1 = tracker.createdOverlays.length;
      handle.show(const Rect.fromLTWH(40, 40, 2, 20));
      expect(handle.isShowing, isTrue);
      final created1 = tracker.createdOverlays.skip(before1).toList();
      expect(created1.length, 1);

      handle.hide();
      expect(handle.isShowing, isFalse);
      expect(tracker.disposedOverlays.contains(created1.single), isTrue);
      // 重复 hide 幂等
      handle.hide();
      await tester.pump();
      expect(find.byKey(kCollapsedHandleKey), findsNothing);

      // 2. 挂载后同帧 hide + show，再终态 hide 释放
      handle.show(const Rect.fromLTWH(50, 50, 2, 20));
      await tester.pump();
      expect(find.byKey(kCollapsedHandleKey), findsOneWidget);

      final before2 = tracker.createdOverlays.length;
      handle.hide();
      handle.show(const Rect.fromLTWH(60, 60, 2, 20));
      await tester.pump();
      expect(find.byKey(kCollapsedHandleKey), findsOneWidget);
      final created2 = tracker.createdOverlays.skip(before2).toList();
      expect(created2.length, 1);

      handle.hide();
      await tester.pump();
      expect(find.byKey(kCollapsedHandleKey), findsNothing);
      expect(tracker.disposedOverlays.contains(created2.single), isTrue);
    });

    testWidgets('FluxdoEditor 浮动幽灵光标 _removeFloatingGhost 正确 dispose OverlayEntry', (
      tester,
    ) async {
      final tracker = _AllocationTracker()..start();
      addTearDown(tracker.stop);

      final state = EditorState.fromTexts(['Hello floating cursor world']);
      addTearDown(state.dispose);
      final pointer = FluxdoEditorVirtualPointer();

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 400,
              height: 240,
              child: FluxdoEditor(
                state: state,
                autofocus: true,
                virtualPointer: pointer,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      state.updateSelection(
        EditorSelection.collapsed(
          EditorPosition(blockId: state.blocks.first.id, offset: 3),
        ),
      );
      await tester.pump();
      await tester.pump();

      // 首次 pump 前 start + 立刻 end
      final createdBeforeQuick = Set<OverlayEntry>.identity()
        ..addAll(tracker.createdOverlays);
      expect(pointer.start(), isTrue);
      final quickCreated = tracker.createdOverlays
          .where((e) => !createdBeforeQuick.contains(e))
          .toList();
      expect(quickCreated.length, 1);
      pointer.end();
      expect(tracker.disposedOverlays.contains(quickCreated.single), isTrue);
      await tester.pump();
      expect(find.byKey(kFloatingCursorGhostKey), findsNothing);

      // 挂载后再 end
      final createdBeforeMount = Set<OverlayEntry>.identity()
        ..addAll(tracker.createdOverlays);
      expect(pointer.start(), isTrue);
      final mountedCreated = tracker.createdOverlays
          .where((e) => !createdBeforeMount.contains(e))
          .toList();
      expect(mountedCreated.length, 1);
      await tester.pump();
      expect(find.byKey(kFloatingCursorGhostKey), findsOneWidget);

      pointer.end();
      await tester.pump();
      expect(find.byKey(kFloatingCursorGhostKey), findsNothing);
      expect(tracker.disposedOverlays.contains(mountedCreated.single), isTrue);
    });

    testWidgets('SelectionMagnifier 桌面平台返回 null 且 dispose 正常释放 _info', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final tracker = _AllocationTracker()..start();
      addTearDown(tracker.stop);

      late BuildContext hostContext;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) {
                hostContext = context;
                return const SizedBox(width: 200, height: 100);
              },
            ),
          ),
        ),
      );

      final beforeInfos = Set<ValueNotifier<MagnifierInfo>>.identity()
        ..addAll(tracker.createdMagnifierInfos);
      final magnifier = SelectionMagnifier(hostContext);
      final createdInfos = tracker.createdMagnifierInfos
          .where((n) => !beforeInfos.contains(n))
          .toList();
      expect(createdInfos.length, 1);

      magnifier.show(
        gestureGlobal: const Offset(100, 100),
        caretRect: const Rect.fromLTWH(100, 90, 0, 20),
        currentLineBoundaries: const Rect.fromLTWH(20, 90, 200, 20),
        fieldBounds: const Rect.fromLTWH(20, 20, 200, 200),
      );
      await tester.pump();
      expect(magnifier.isShowing, isFalse);
      expect(find.byType(TextMagnifier), findsNothing);
      expect(find.byType(CupertinoTextMagnifier), findsNothing);

      magnifier.hide();
      magnifier.dispose();
      magnifier.dispose();
      expect(tracker.disposedMagnifierInfos.contains(createdInfos.single), isTrue);
    });

    testWidgets(
      'SelectionMagnifier Android: 首次 pump 前 show/hide、同帧 hide/show、below 层序与 dispose',
      (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.android;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);
        final tracker = _AllocationTracker()..start();
        addTearDown(tracker.stop);

        late BuildContext hostContext;
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Builder(
                builder: (context) {
                  hostContext = context;
                  return const SizedBox(width: 300, height: 300);
                },
              ),
            ),
          ),
        );

        final beforeInfos = Set<ValueNotifier<MagnifierInfo>>.identity()
          ..addAll(tracker.createdMagnifierInfos);
        final magnifier = SelectionMagnifier(hostContext);
        addTearDown(magnifier.dispose);
        final androidInfos = tracker.createdMagnifierInfos
            .where((n) => !beforeInfos.contains(n))
            .toList();
        expect(androidInfos.length, 1);

        void showAt(double x, {OverlayEntry? below}) {
          magnifier.show(
            gestureGlobal: Offset(x, 120),
            caretRect: Rect.fromLTWH(x, 110, 0, 20),
            currentLineBoundaries: const Rect.fromLTWH(20, 110, 260, 20),
            fieldBounds: const Rect.fromLTWH(20, 20, 260, 260),
            below: below,
          );
        }

        // 首次 pump 前 show + hide
        final beforeQuick = Set<OverlayEntry>.identity()
          ..addAll(tracker.createdOverlays);
        showAt(80);
        expect(magnifier.isShowing, isTrue);
        final quickOverlays = tracker.createdOverlays
            .where((e) => !beforeQuick.contains(e))
            .toList();
        expect(quickOverlays.length, 1);
        magnifier.hide();
        expect(magnifier.isShowing, isFalse);
        expect(tracker.disposedOverlays.contains(quickOverlays.single), isTrue);
        await tester.pump();
        expect(find.byType(TextMagnifier), findsNothing);

        // Android 层序：插入模拟手柄 entry，放大镜插在其 below
        const handleKey = ValueKey('android-mock-handle');
        final handleEntry = OverlayEntry(
          builder: (_) => const Positioned(
            left: 10,
            top: 10,
            child: SizedBox(key: handleKey, width: 20, height: 20),
          ),
        );
        Overlay.of(hostContext, rootOverlay: true).insert(handleEntry);
        var handleDisposed = false;
        addTearDown(() {
          if (!handleDisposed) {
            handleDisposed = true;
            handleEntry.remove();
            handleEntry.dispose();
          }
        });

        showAt(100, below: handleEntry);
        await tester.pump();
        expect(find.byType(TextMagnifier), findsOneWidget);

        // 验证 TextMagnifier 在 Overlay 子树中的绘制序位于 handleEntry 之前（即在其下方）
        final order = <String>[];
        void visit(Element el) {
          if (el.widget is TextMagnifier) order.add('magnifier');
          if (el.widget.key == handleKey) order.add('handle');
          el.visitChildren(visit);
        }

        Overlay.of(hostContext, rootOverlay: true).context
            .visitChildElements(visit);
        expect(order, ['magnifier', 'handle']);

        // 同帧 hide + show
        magnifier.hide();
        showAt(130, below: handleEntry);
        await tester.pump();
        expect(magnifier.isShowing, isTrue);
        expect(find.byType(TextMagnifier), findsOneWidget);

        // 终态 dispose 后迟到 show/hide 被忽略且释放 _info
        magnifier.dispose();
        magnifier.dispose();
        expect(magnifier.isShowing, isFalse);
        expect(
          tracker.disposedMagnifierInfos.contains(androidInfos.single),
          isTrue,
        );
        showAt(150, below: handleEntry);
        magnifier.hide();
        handleDisposed = true;
        handleEntry.remove();
        handleEntry.dispose();
        await tester.pump();
        expect(find.byType(TextMagnifier), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'SelectionMagnifier Android: 尊重 TextMagnifierConfiguration.shouldDisplayHandlesInMagnifier',
      (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.android;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);
        final savedConfig = TextMagnifier.adaptiveMagnifierConfiguration;
        addTearDown(
          () => TextMagnifier.adaptiveMagnifierConfiguration = savedConfig,
        );

        late BuildContext hostContext;
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Builder(
                builder: (context) {
                  hostContext = context;
                  return const SizedBox(width: 300, height: 300);
                },
              ),
            ),
          ),
        );

        const handleKey = ValueKey('android-custom-config-handle');
        final handleEntry = OverlayEntry(
          builder: (_) => const Positioned(
            left: 10,
            top: 10,
            child: SizedBox(key: handleKey, width: 20, height: 20),
          ),
        );
        Overlay.of(hostContext, rootOverlay: true).insert(handleEntry);
        var handleDisposed = false;
        addTearDown(() {
          if (!handleDisposed) {
            handleDisposed = true;
            handleEntry.remove();
            handleEntry.dispose();
          }
        });

        List<String> collectOrder() {
          final order = <String>[];
          void visit(Element el) {
            if (el.widget is TextMagnifier) order.add('magnifier');
            if (el.widget.key == handleKey) order.add('handle');
            el.visitChildren(visit);
          }

          Overlay.of(hostContext, rootOverlay: true).context
              .visitChildElements(visit);
          return order;
        }

        // 1. 覆写全局 adaptiveMagnifierConfiguration.shouldDisplayHandlesInMagnifier = true
        //    即使传入 below: handleEntry，放大镜也插在手柄上方（允许映入手柄）
        TextMagnifier.adaptiveMagnifierConfiguration =
            TextMagnifierConfiguration(
              shouldDisplayHandlesInMagnifier: true,
              magnifierBuilder: savedConfig.magnifierBuilder,
            );
        final adaptiveMag = SelectionMagnifier(hostContext);
        addTearDown(adaptiveMag.dispose);
        adaptiveMag.show(
          gestureGlobal: const Offset(100, 120),
          caretRect: const Rect.fromLTWH(100, 110, 0, 20),
          currentLineBoundaries: const Rect.fromLTWH(20, 110, 260, 20),
          fieldBounds: const Rect.fromLTWH(20, 20, 260, 260),
          below: handleEntry,
        );
        await tester.pump();
        expect(find.byType(TextMagnifier), findsOneWidget);
        expect(collectOrder(), ['handle', 'magnifier']);
        adaptiveMag.dispose();
        await tester.pump();

        // 2. 恢复全局默认配置后，通过构造函数显式注入 configuration 同样生效
        TextMagnifier.adaptiveMagnifierConfiguration = savedConfig;
        final injectedMag = SelectionMagnifier(
          hostContext,
          configuration: TextMagnifierConfiguration(
            shouldDisplayHandlesInMagnifier: true,
            magnifierBuilder: (_, _, info) => TextMagnifier(magnifierInfo: info),
          ),
        );
        addTearDown(injectedMag.dispose);
        injectedMag.show(
          gestureGlobal: const Offset(120, 120),
          caretRect: const Rect.fromLTWH(120, 110, 0, 20),
          currentLineBoundaries: const Rect.fromLTWH(20, 110, 260, 20),
          fieldBounds: const Rect.fromLTWH(20, 20, 260, 260),
          below: handleEntry,
        );
        await tester.pump();
        expect(find.byType(TextMagnifier), findsOneWidget);
        expect(collectOrder(), ['handle', 'magnifier']);
        injectedMag.dispose();

        handleDisposed = true;
        handleEntry.remove();
        handleEntry.dispose();
        await tester.pump();
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'SelectionMagnifier iOS: 首次 pump 前 show/hide、同帧 hide/show、反向动画中途 dispose 与路由 pop',
      (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);
        final tracker = _AllocationTracker()..start();
        addTearDown(tracker.stop);

        late BuildContext pageContext;
        late NavigatorState nav;
        SelectionMagnifier? pageMagnifier;

        await tester.pumpWidget(
          MaterialApp(
            home: Builder(
              builder: (rootCtx) {
                nav = Navigator.of(rootCtx);
                return const Scaffold(body: Text('Root'));
              },
            ),
          ),
        );

        nav.push(
          MaterialPageRoute<void>(
            builder: (_) => _MagnifierHostPage(
              onReady: (ctx, mag) {
                pageContext = ctx;
                pageMagnifier = mag;
              },
            ),
          ),
        );
        await tester.pumpAndSettle();

        final mag = pageMagnifier!;
        void showAt(double x) {
          mag.show(
            gestureGlobal: Offset(x, 120),
            caretRect: Rect.fromLTWH(x, 110, 0, 20),
            currentLineBoundaries: const Rect.fromLTWH(20, 110, 260, 20),
            fieldBounds: const Rect.fromLTWH(20, 20, 260, 260),
          );
        }

        // 1. 首次 pump 前 show + hide
        showAt(80);
        expect(mag.isShowing, isTrue);
        mag.hide();
        expect(mag.isShowing, isFalse);
        await tester.pump();
        expect(find.byType(CupertinoTextMagnifier), findsNothing);

        // 2. 挂载后同帧 hide + show（正常范围内同坐标），推进 200ms 后仍保持完全可见
        showAt(100);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));
        expect(find.byType(CupertinoTextMagnifier), findsOneWidget);
        expect(
          tester
              .widget<RawMagnifier>(find.byType(RawMagnifier))
              .decoration
              .opacity,
          1.0,
        );

        mag.hide();
        showAt(100); // 正常范围内同坐标重显
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));
        expect(mag.isShowing, isTrue);
        expect(find.byType(CupertinoTextMagnifier), findsOneWidget);
        expect(
          tester
              .widget<RawMagnifier>(find.byType(RawMagnifier))
              .decoration
              .opacity,
          1.0,
        );

        // 2b. 手指下拖超过 iOS 48dp 阈值自动隐藏后，同帧同值 hide + show
        //     必须交由 CupertinoTextMagnifier 自主按阈值判定，保持 opacity == 0.0
        void showOutOfBounds() {
          mag.show(
            gestureGlobal: const Offset(100, 180), // caret 行中心 y=120，下方 60dp > 48dp
            caretRect: const Rect.fromLTWH(100, 110, 0, 20),
            currentLineBoundaries: const Rect.fromLTWH(20, 110, 260, 20),
            fieldBounds: const Rect.fromLTWH(20, 20, 260, 260),
          );
        }

        showOutOfBounds();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));
        expect(
          tester
              .widget<RawMagnifier>(find.byType(RawMagnifier))
              .decoration
              .opacity,
          0.0,
        );

        mag.hide();
        showOutOfBounds(); // 同帧同越界坐标重显，绝不误拉显
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));
        expect(
          tester
              .widget<RawMagnifier>(find.byType(RawMagnifier))
              .decoration
              .opacity,
          0.0,
        );

        // 拖回正常范围内可立即恢复可见
        showAt(100);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));
        expect(
          tester
              .widget<RawMagnifier>(find.byType(RawMagnifier))
              .decoration
              .opacity,
          1.0,
        );

        // 3. 反向动画中途（50ms / 150ms）调用独立 SelectionMagnifier.dispose()
        final beforeInfos = Set<ValueNotifier<MagnifierInfo>>.identity()
          ..addAll(tracker.createdMagnifierInfos);
        final reversingMag = SelectionMagnifier(pageContext);
        final revInfos = tracker.createdMagnifierInfos
            .where((n) => !beforeInfos.contains(n))
            .toList();
        expect(revInfos.length, 1);

        reversingMag.show(
          gestureGlobal: const Offset(120, 120),
          caretRect: const Rect.fromLTWH(120, 110, 0, 20),
          currentLineBoundaries: const Rect.fromLTWH(20, 110, 260, 20),
          fieldBounds: const Rect.fromLTWH(20, 20, 260, 260),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));
        // 启动 150ms 反向退场动画
        reversingMag.hide();
        reversingMag.hide(); // 重复 hide 幂等
        await tester.pump(const Duration(milliseconds: 50));
        // 退场动画进行中直接终态 dispose
        reversingMag.dispose();
        reversingMag.dispose();
        expect(reversingMag.isShowing, isFalse);
        expect(tracker.disposedMagnifierInfos.contains(revInfos.single), isTrue);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));
        expect(tester.takeException(), isNull);

        // 4. 带活跃镜体 pop 路由，宿主 dispose 调用 pageMagnifier.dispose()，零残留零异常
        expect(mag.isShowing, isTrue);
        nav.pop();
        await tester.pumpAndSettle();
        expect(mag.isDisposed, isTrue);
        expect(mag.isShowing, isFalse);
        expect(find.byType(CupertinoTextMagnifier), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'SelectionHandlesController.dispose() 与阅读端 SelectionContentLayer controller 替换/卸载释放放大镜与手柄',
      (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);
        final tracker = _AllocationTracker()..start();
        addTearDown(tracker.stop);

        final controllerA = SelectionController(SelectionRegistry());
        final controllerB = SelectionController(SelectionRegistry());
        addTearDown(controllerA.dispose);
        addTearDown(controllerB.dispose);

        var activeController = controllerA;
        var mountedLayer = true;
        late StateSetter setHostState;

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: StatefulBuilder(
                builder: (context, setState) {
                  setHostState = setState;
                  if (!mountedLayer) return const Text('Unmounted');
                  return SelectionScope(
                    controller: activeController,
                    child: SelectionContentLayer(
                      controller: activeController,
                      onQuoteRequest: null,
                      onCopyQuoteRequest: null,
                      onCopyToast: null,
                      child: Padding(
                        padding: const EdgeInsets.all(24),
                        child: SelectableTextBox(
                          key: ValueKey(activeController),
                          projectionGetter: () =>
                              _textProjection('Selectable reading paragraph'),
                          documentOrder: 0,
                          child: const Text.rich(
                            TextSpan(text: 'Selectable reading paragraph'),
                          ),
                        ),
                      ),
                    ),
                  );
                },
              ),
            ),
          ),
        );

        Future<void> triggerTouchSelection() async {
          final center = tester.getCenter(
            find.text('Selectable reading paragraph'),
          );
          final gesture = await tester.startGesture(
            center,
            kind: PointerDeviceKind.touch,
          );
          await tester.pump(const Duration(milliseconds: 600));
          await gesture.up();
          await tester.pumpAndSettle();
        }

        // 1. 触摸长按产生选区与双手柄（内部创建 SelectionMagnifier）
        final infosBeforeA = Set<ValueNotifier<MagnifierInfo>>.identity()
          ..addAll(tracker.createdMagnifierInfos);
        await triggerTouchSelection();
        expect(controllerA.selection, isNotNull);
        final infosA = tracker.createdMagnifierInfos
            .where((n) => !infosBeforeA.contains(n))
            .toList();
        expect(infosA.length, 1);

        // 2. 替换 SelectionContentLayer.controller -> 旧手柄及内部放大镜均被 dispose
        setHostState(() => activeController = controllerB);
        await tester.pumpAndSettle();
        expect(tracker.disposedMagnifierInfos.contains(infosA.single), isTrue);
        expect(tester.takeException(), isNull);

        // 3. 在新 controller 上重新起选并卸载 SelectionContentLayer -> 新手柄及内部放大镜均被 dispose
        final infosBeforeB = Set<ValueNotifier<MagnifierInfo>>.identity()
          ..addAll(tracker.createdMagnifierInfos);
        await triggerTouchSelection();
        expect(controllerB.selection, isNotNull);
        final infosB = tracker.createdMagnifierInfos
            .where((n) => !infosBeforeB.contains(n))
            .toList();
        expect(infosB.length, 1);

        setHostState(() => mountedLayer = false);
        await tester.pumpAndSettle();
        expect(tracker.disposedMagnifierInfos.contains(infosB.single), isTrue);
        expect(tester.takeException(), isNull);

        // 4. 直接测试 SelectionHandlesController.dispose() 幂等与后续调用拦截
        late BuildContext directCtx;
        final directController = SelectionController(SelectionRegistry());
        addTearDown(directController.dispose);
        await tester.pumpWidget(
          MaterialApp(
            home: SelectionScope(
              controller: directController,
              child: Scaffold(
                body: Builder(
                  builder: (ctx) {
                    directCtx = ctx;
                    return SelectableTextBox(
                      projectionGetter: () => _textProjection('Direct'),
                      documentOrder: 0,
                      child: const Text.rich(TextSpan(text: 'Direct')),
                    );
                  },
                ),
              ),
            ),
          ),
        );
        directController.selection = const DocumentSelection(
          base: DocumentPosition(
            blockId: SelectableBlockId(0),
            renderOffset: 0,
          ),
          extent: DocumentPosition(
            blockId: SelectableBlockId(0),
            renderOffset: 6,
          ),
        );
        final infosBeforeDirect = Set<ValueNotifier<MagnifierInfo>>.identity()
          ..addAll(tracker.createdMagnifierInfos);
        final handles = SelectionHandlesController(
          context: directCtx,
          controller: directController,
        );
        final directInfos = tracker.createdMagnifierInfos
            .where((n) => !infosBeforeDirect.contains(n))
            .toList();
        expect(directInfos.length, 1);

        handles.show();
        await tester.pump();
        expect(handles.isShowing, isTrue);

        handles.dispose();
        handles.dispose();
        expect(handles.isShowing, isFalse);
        expect(
          tracker.disposedMagnifierInfos.contains(directInfos.single),
          isTrue,
        );
        // dispose 后迟到 show/update/reapplyDrag 不再生效也不抛异常
        handles.show();
        handles.update(yCompensation: 10);
        handles.reapplyDrag();
        expect(handles.isShowing, isFalse);
        await tester.pump();
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'SelectionHandlesController 与 CollapsedHandleController 拖动中 hide/dispose 触发 onDragCancel 且不触发 onDragEnd',
      (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.android;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);

        final controller = SelectionController(SelectionRegistry());
        addTearDown(controller.dispose);
        late BuildContext hostContext;

        await tester.pumpWidget(
          MaterialApp(
            home: SelectionScope(
              controller: controller,
              child: Scaffold(
                body: Padding(
                  padding: const EdgeInsets.all(60),
                  child: Builder(
                    builder: (ctx) {
                      hostContext = ctx;
                      return SelectableTextBox(
                        projectionGetter: () =>
                            _textProjection('Drag cancel regression text'),
                        documentOrder: 0,
                        child: const Text.rich(
                          TextSpan(text: 'Drag cancel regression text'),
                        ),
                      );
                    },
                  ),
                ),
              ),
            ),
          ),
        );

        controller.selection = const DocumentSelection(
          base: DocumentPosition(
            blockId: SelectableBlockId(0),
            renderOffset: 0,
          ),
          extent: DocumentPosition(
            blockId: SelectableBlockId(0),
            renderOffset: 11,
          ),
        );

        var startCalls = 0;
        var endCalls = 0;
        var cancelCalls = 0;
        const handlesGroupId = 'handles-cancel-test';
        final handles = SelectionHandlesController(
          context: hostContext,
          controller: controller,
          tapRegionGroupId: handlesGroupId,
          onDragStart: () => startCalls++,
          onDragEnd: () => endCalls++,
          onDragCancel: () => cancelCalls++,
        );
        addTearDown(handles.dispose);

        // 1. 非拖动期 hide() 不触发 onDragCancel / onDragEnd
        handles.show();
        await tester.pump();
        handles.hide();
        await tester.pump();
        expect(cancelCalls, 0);
        expect(endCalls, 0);
        expect(handles.isDragging, isFalse);

        // 2. 双手柄拖动进行中被 hide() 中断 -> 精确触发 1 次 onDragCancel，不触发 onDragEnd
        handles.show();
        await tester.pump();
        final endHandleFinder = find
            .descendant(
              of: find.byWidgetPredicate(
                (w) => w is TapRegion && w.groupId == handlesGroupId,
              ),
              matching: find.byType(RawGestureDetector),
            )
            .last;
        final g1 = await tester.startGesture(
          tester.getCenter(endHandleFinder),
          kind: PointerDeviceKind.touch,
        );
        await g1.moveBy(const Offset(30, 0));
        await tester.pump();
        expect(startCalls, 1);
        expect(handles.isDragging, isTrue);

        handles.hide();
        expect(handles.isDragging, isFalse);
        expect(cancelCalls, 1);
        expect(endCalls, 0);
        await g1.up();
        await tester.pump();

        // 3. 双手柄拖动进行中被 dispose() 中断 -> 精确触发 1 次 onDragCancel，重复 dispose 幂等
        handles.show();
        await tester.pump();
        final g2 = await tester.startGesture(
          tester.getCenter(endHandleFinder),
          kind: PointerDeviceKind.touch,
        );
        await g2.moveBy(const Offset(30, 0));
        await tester.pump();
        expect(startCalls, 2);
        expect(handles.isDragging, isTrue);

        handles.dispose();
        handles.dispose();
        expect(handles.isDragging, isFalse);
        expect(cancelCalls, 2);
        expect(endCalls, 0);
        await g2.up();
        await tester.pump();

        // 4. CollapsedHandleController 非拖动期与拖动中断期 hide() 行为一致
        var collapsedStartCalls = 0;
        var collapsedEndCalls = 0;
        var collapsedCancelCalls = 0;
        final collapsed = CollapsedHandleController(
          context: hostContext,
          tapRegionGroupId: 'collapsed-cancel-test',
          onDragStart: () => collapsedStartCalls++,
          onDragEnd: () => collapsedEndCalls++,
          onDragCancel: () => collapsedCancelCalls++,
        );
        addTearDown(collapsed.hide);

        collapsed.show(const Rect.fromLTWH(120, 120, 2, 20));
        await tester.pump();
        collapsed.hide();
        await tester.pump();
        expect(collapsedCancelCalls, 0);
        expect(collapsedEndCalls, 0);

        collapsed.show(const Rect.fromLTWH(120, 120, 2, 20));
        await tester.pump();
        final g3 = await tester.startGesture(
          tester.getCenter(find.byKey(kCollapsedHandleKey)),
          kind: PointerDeviceKind.touch,
        );
        await g3.moveBy(const Offset(30, 0));
        await tester.pump();
        expect(collapsedStartCalls, 1);
        expect(collapsed.isDragging, isTrue);

        collapsed.hide();
        expect(collapsed.isDragging, isFalse);
        expect(collapsedCancelCalls, 1);
        expect(collapsedEndCalls, 0);
        await g3.up();
        await tester.pump();
        expect(tester.takeException(), isNull);
      },
    );
  });
}

class _MagnifierHostPage extends StatefulWidget {
  const _MagnifierHostPage({required this.onReady});

  final void Function(BuildContext context, SelectionMagnifier magnifier)
  onReady;

  @override
  State<_MagnifierHostPage> createState() => _MagnifierHostPageState();
}

class _MagnifierHostPageState extends State<_MagnifierHostPage> {
  late final SelectionMagnifier _magnifier;

  @override
  void initState() {
    super.initState();
    _magnifier = SelectionMagnifier(context);
    widget.onReady(context, _magnifier);
  }

  @override
  void dispose() {
    _magnifier.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return const Scaffold(body: Center(child: Text('Magnifier Host')));
  }
}
