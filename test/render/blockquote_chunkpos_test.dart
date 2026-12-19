/// 验证 blockquote「装饰下放」位置感知:首/中/尾片的内边距与圆角,
/// 确保拆片后堆叠视觉连续(左条+背景每片都画,仅首尾留内边距/圆角)。
library;

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdo_render/src/node/node.dart';
import 'package:fluxdo_render/src/render/node_factory.dart';

void main() {
  Future<Container> bqContainer(
    WidgetTester tester,
    BlockquoteChunkPos pos,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (ctx) => NodeFactory().buildBlockquote(
              ctx,
              BlockquoteNode(
                id: 'b',
                chunkPos: pos,
                children: const [
                  ParagraphNode(id: 'p', inlines: [TextRun('引用')]),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    return tester.widget<Container>(find.byType(Container).first);
  }

  ({double tr, double br}) corners(WidgetTester tester, Container c) {
    final r =
        tester
                .widget<ClipRSuperellipse>(
                  find
                      .ancestor(
                        of: find.byWidget(c),
                        matching: find.byType(ClipRSuperellipse),
                      )
                      .first,
                )
                .borderRadius
            as BorderRadius;
    return (tr: r.topRight.x, br: r.bottomRight.x);
  }

  testWidgets('whole:上下都有内边距和圆角', (tester) async {
    final c = await bqContainer(tester, BlockquoteChunkPos.whole);
    expect(c.margin, isNull);
    expect(c.padding, const EdgeInsets.fromLTRB(14, 10, 14, 10));
    expect(corners(tester, c), (tr: 4.0, br: 4.0));
  });

  testWidgets('first:仅上内边距 + 上圆角(无下圆角,接 mid)', (tester) async {
    final c = await bqContainer(tester, BlockquoteChunkPos.first);
    expect(c.margin, isNull);
    expect(c.padding, const EdgeInsets.fromLTRB(14, 10, 14, 0));
    expect(corners(tester, c), (tr: 4.0, br: 0.0));
  });

  testWidgets('mid:无上下内边距及圆角(上下无缝拼接)', (tester) async {
    final c = await bqContainer(tester, BlockquoteChunkPos.mid);
    expect(c.margin, isNull);
    expect(c.padding, const EdgeInsets.fromLTRB(14, 0, 14, 0));
    expect(corners(tester, c), (tr: 0.0, br: 0.0));
  });

  testWidgets('last:仅下内边距 + 下圆角(无上圆角,接 mid)', (tester) async {
    final c = await bqContainer(tester, BlockquoteChunkPos.last);
    expect(c.margin, isNull);
    expect(c.padding, const EdgeInsets.fromLTRB(14, 0, 14, 10));
    expect(corners(tester, c), (tr: 0.0, br: 4.0));
  });

  testWidgets('各片左条 + 背景一致(连续)', (tester) async {
    for (final pos in BlockquoteChunkPos.values) {
      final c = await bqContainer(tester, pos);
      final d = c.decoration! as BoxDecoration;
      // 每片都有左 3px 竖条 + 半透明背景 → 堆叠连续。
      expect((d.border! as Border).left.width, 3);
      expect(d.color, isNotNull);
    }
  });
}
