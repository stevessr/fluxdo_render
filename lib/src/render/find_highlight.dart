/// 查找词高亮:在正文里标出查找命中的词。
///
/// 宿主在帖子正文外包一层 [FluxdoFindHighlight] 给出查找词,
/// SelectableTextBox 读到后在文字底下逐块画底色 —— 不改 span、不动
/// flatten/段落布局缓存,查找词变化只触发重绘。命中按渲染文本匹配:
/// 只认文字类区间(正文、行内代码、mention 文本),emoji/图片等占位与
/// 折叠中的剧透不参与。
library;

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

import '../config/render_shapes.dart';
import '../selection/block_text_geometry.dart';
import '../selection/projection.dart';
import '../selection/selection_highlight_painter.dart'
    show mergeSelectionBoxesByLine;

/// 给子树里的正文提供查找词。
class FluxdoFindHighlight extends InheritedWidget {
  const FluxdoFindHighlight({
    super.key,
    required this.terms,
    required this.color,
    required super.child,
  });

  /// 要标出的词(不区分大小写);空列表 = 不标。
  final List<String> terms;

  /// 底色(宿主按主题给)。
  final Color color;

  static FluxdoFindHighlight? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<FluxdoFindHighlight>();

  @override
  bool updateShouldNotify(FluxdoFindHighlight oldWidget) =>
      oldWidget.color != color || !listEquals(oldWidget.terms, terms);
}

/// 块内所有命中的渲染偏移区间 `[start, end)`,按位置升序、互不重叠。
@visibleForTesting
List<TextRange> findHighlightRanges(
  RenderTextProjection projection,
  List<String> terms,
) {
  if (terms.isEmpty || projection.renderLength == 0) return const [];
  // 渲染文本:文字类区间取原文,其余按渲染宽度填占位,保证下标与
  // RenderParagraph 的渲染偏移一一对应。
  final buffer = StringBuffer();
  for (final entry in projection.entries) {
    final text = entry.logicalText;
    final textual = !entry.isAtomic && text.length == entry.renderLen;
    buffer.write(textual ? text : '\uFFFC' * entry.renderLen);
  }
  final raw = buffer.toString();
  // 少数字符转小写后长度会变,这时退回区分大小写,下标才对得上。
  final lower = raw.toLowerCase();
  final haystack = lower.length == raw.length ? lower : raw;

  final hits = <TextRange>[];
  for (final term in terms) {
    final needle = haystack == lower ? term.toLowerCase() : term;
    if (needle.isEmpty || needle.contains('\uFFFC')) continue;
    var from = 0;
    while (true) {
      final i = haystack.indexOf(needle, from);
      if (i < 0) break;
      hits.add(TextRange(start: i, end: i + needle.length));
      from = i + needle.length;
    }
  }
  if (hits.length < 2) return hits;
  // 多个词的命中可能交叠(「礼品卡」与「卡」),合并后再画
  hits.sort((a, b) => a.start.compareTo(b.start));
  final merged = <TextRange>[hits.first];
  for (final hit in hits.skip(1)) {
    final last = merged.last;
    if (hit.start <= last.end) {
      if (hit.end > last.end) {
        merged[merged.length - 1] = TextRange(start: last.start, end: hit.end);
      }
    } else {
      merged.add(hit);
    }
  }
  return merged;
}

/// 画在文字底下的命中底色。
class FindHighlightPainter extends CustomPainter {
  FindHighlightPainter({
    required this.geometryGetter,
    required this.projectionGetter,
    required this.terms,
    required this.color,
  });

  final BlockTextGeometry? Function() geometryGetter;
  final RenderTextProjection Function() projectionGetter;
  final List<String> terms;
  final Color color;

  /// 同一 (投影, 词) 下命中区间不变;选区拖动等连带重绘时免去重复匹配。
  RenderTextProjection? _cacheProjection;
  List<TextRange> _cacheRanges = const [];

  @override
  void paint(Canvas canvas, Size size) {
    final projection = projectionGetter();
    if (!identical(projection, _cacheProjection)) {
      _cacheProjection = projection;
      _cacheRanges = findHighlightRanges(projection, terms);
    }
    if (_cacheRanges.isEmpty) return;
    final geometry = geometryGetter();
    if (geometry == null) return;
    canvas.save();
    canvas.clipRect(Offset.zero & size, doAntiAlias: false);
    final paint = Paint()
      ..style = PaintingStyle.fill
      ..color = color;
    final radius = FluxdoRenderShapes.current.radius(3);
    for (final range in _cacheRanges) {
      final boxes = geometry.getBoxesForSelection(
        TextSelection(baseOffset: range.start, extentOffset: range.end),
      );
      for (final rect in mergeSelectionBoxesByLine(boxes)) {
        canvas.drawRSuperellipse(
          RSuperellipse.fromRectAndRadius(rect.inflate(1), radius),
          paint,
        );
      }
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(FindHighlightPainter oldDelegate) =>
      oldDelegate.color != color || !listEquals(oldDelegate.terms, terms);
}
