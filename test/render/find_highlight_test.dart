import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdo_render/fluxdo_render.dart';
import 'package:fluxdo_render/src/render/find_highlight.dart';
import 'package:fluxdo_render/src/selection/projection.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  RenderTextProjection projection(List<(ProjectionKind, String, int)> parts) {
    var start = 0;
    return RenderTextProjection([
      for (final (kind, text, len) in parts)
        ProjectionEntry(
          renderStart: (start += len) - len,
          renderLen: len,
          logicalText: text,
          kind: kind,
        ),
    ]);
  }

  test('不区分大小写，按渲染偏移给出每一处', () {
    final p = projection([(ProjectionKind.text, '用 Fedora 和 fedora', 17)]);
    expect(findHighlightRanges(p, ['FEDORA']), [
      const TextRange(start: 2, end: 8),
      const TextRange(start: 11, end: 17),
    ]);
  });

  test('占位不参与匹配，下标仍与渲染偏移对齐', () {
    final p = projection([
      (ProjectionKind.text, 'a', 1),
      (ProjectionKind.emoji, ':fedora:', 1),
      (ProjectionKind.inlineCode, 'fedora', 6),
    ]);
    expect(findHighlightRanges(p, ['fedora']), [
      const TextRange(start: 2, end: 8),
    ]);
  });

  test('命中能跨文本样式，不能跨过剧透占位', () {
    final p = projection([
      (ProjectionKind.text, '蓝', 1),
      (ProjectionKind.text, '牙', 1),
      (ProjectionKind.spoiler, '隐藏', 1),
      (ProjectionKind.mentionText, '@Lee', 4),
    ]);
    expect(findHighlightRanges(p, ['蓝牙', '隐藏', 'lee', '牙\uFFFC@']), [
      const TextRange(start: 0, end: 2),
      const TextRange(start: 4, end: 7),
    ]);
  });

  test('多个词的命中交叠时合并', () {
    final p = projection([(ProjectionKind.text, '礼品卡退款', 5)]);
    expect(findHighlightRanges(p, ['礼品卡', '卡退']), [
      const TextRange(start: 0, end: 4),
    ]);
  });

  Future<void> pump(WidgetTester tester, List<String> terms) =>
      tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: FluxdoFindHighlight(
              terms: terms,
              color: Colors.amber,
              child: const FluxdoRender(
                cookedHtml: '<p>一直用 Fedora</p><p>别的段落</p>',
              ),
            ),
          ),
        ),
      );

  Iterable<FindHighlightPainter> painters(WidgetTester tester) => tester
      .widgetList<CustomPaint>(find.byType(CustomPaint))
      .map((w) => w.painter)
      .whereType<FindHighlightPainter>();

  testWidgets('有查找词时正文块挂上底色层，去掉后撤下', (tester) async {
    await pump(tester, ['fedora']);
    expect(painters(tester), isNotEmpty);
    await pump(tester, const []);
    expect(painters(tester), isEmpty);
  });
}
