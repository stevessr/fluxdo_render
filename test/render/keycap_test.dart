import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdo_render/editor.dart';
import 'package:fluxdo_render/fluxdo_render.dart';
import 'package:fluxdo_render/src/render/inline_code_painter.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  const style = TextStyle(fontSize: 16, height: 1.6);

  InlineCodeBackgroundPainter painterFor(WidgetTester tester) => tester
      .widgetList<CustomPaint>(find.byType(CustomPaint))
      .map((w) => w.painter)
      .whereType<InlineCodeBackgroundPainter>()
      .single;

  List<RSuperellipse> paintedShapes(InlineCodeBackgroundPainter painter) {
    final canvas = TestRecordingCanvas();
    painter.paint(canvas, painter.paragraphGetter()!.size);
    return [
      for (final call in canvas.invocations)
        if (call.invocation.memberName == #drawRSuperellipse)
          call.invocation.positionalArguments.first as RSuperellipse,
    ];
  }

  test('正文和编辑态按标签分键，嵌套格式不拆键，选区不带排版字符', () {
    const html =
        '<p>按<kbd>Ctrl</kbd><kbd><strong>Sh</strong>ift</kbd>'
        '<kbd>.</kbd>或<kbd>回车</kbd><kbd></kbd>结束</p>';
    final p = ParagraphParser().parse(html).single as ParagraphNode;
    final content = EditableTextContent.fromInlines(p.inlines);
    for (final nodes in [p.inlines, content.toInlines(forEditing: true)]) {
      final result = const InlineFlattener().flatten(nodes, style);
      final projection = result.projection;
      expect(projection.renderLength, result.span.toPlainText().length);
      expect(projection.projectAll(), '按CtrlShift.或回车结束');
      expect(
        projection.keycaps.map((r) => projection.project(r.start, r.end)),
        ['Ctrl', 'Shift', '.', '回车'],
      );
      expect(
        projection.project(
          projection.renderOffsetForContent(2),
          projection.renderEndForContent(7),
          forCopy: true,
        ),
        'trlSh',
      );
      for (var i = 0; i <= content.length; i++) {
        final rendered = projection.renderOffsetForContent(i);
        expect(projection.contentOffsetForRender(rendered), i);
      }
    }
  });

  test('组合键只画内层单键，普通等宽标签不画按键', () {
    const html =
        '<p><kbd><kbd>Ctrl</kbd> + <kbd>C</kbd></kbd>'
        '<samp>text</samp><tt>text</tt></p>';
    final p = ParagraphParser().parse(html).single as ParagraphNode;
    final content = EditableTextContent.fromInlines(p.inlines);
    for (final nodes in [p.inlines, content.toInlines(forEditing: true)]) {
      final projection = const InlineFlattener()
          .flatten(nodes, style)
          .projection;
      expect(
        projection.keycaps.map((r) => projection.project(r.start, r.end)),
        ['Ctrl', 'C'],
      );
      expect(projection.projectAll(), 'Ctrl + Ctexttext');
    }
  });

  testWidgets('纯按键段落有背景，窄屏中文键名整体换行，链接可点击', (tester) async {
    String? tapped;
    final theme = ThemeData(
      brightness: Brightness.dark,
      extensions: const [FluxdoRenderShapes(scale: 0.5)],
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: theme,
        home: Scaffold(
          body: SizedBox(
            width: 90,
            child: FluxdoRender(
              cookedHtml: '<p><kbd>Tab</kbd><a href="/x"><kbd>回车</kbd></a></p>',
              baseTextStyle: style,
              linkHandler: (_, href) => tapped = href,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final painter = painterFor(tester);
    expect(painter.keycapBorder, theme.colorScheme.outlineVariant);
    expect(painter.keycapRadius, FluxdoRenderShapes.of(theme).radius(4));
    final paragraph = painter.paragraphGetter()!;
    final keys = painter.projectionGetter().keycaps;
    expect(keys, hasLength(2));
    final rows = [
      for (final range in keys)
        paragraph
            .getBoxesForSelection(
              TextSelection(baseOffset: range.start, extentOffset: range.end),
            )
            .where((b) => b.right > b.left)
            .map((b) => b.toRect())
            .toList(),
    ];
    expect(rows.last.first.top, greaterThanOrEqualTo(rows.first.first.bottom));
    expect(rows.last.map((b) => b.top).toSet(), hasLength(1));
    // 整键换行时，上一行的零宽断点不能让下一行丢掉左边框。
    final shapes = paintedShapes(painter);
    expect(shapes, hasLength(4));
    for (final shape in shapes) {
      expect(shape.tlRadius, isNot(Radius.zero));
      expect(shape.trRadius, isNot(Radius.zero));
    }
    await tester.tapAt(paragraph.localToGlobal(rows.last.first.center));
    expect(tapped, '/x');
  });

  for (final (name, label) in const [
    ('超长键名自动折行', 'ABCDEFGHIJKLMNOPQRSTUVWXYZ1234567890'),
    ('键内显式换行', 'Ctrl<br>Shift<br>Enter'),
  ]) {
    testWidgets('$name只在整个键的首尾画侧边框', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 124,
              child: FluxdoRender(
                cookedHtml: '<p><kbd>$label</kbd></p>',
                baseTextStyle: style,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final painter = painterFor(tester);
      expect(painter.projectionGetter().keycaps, hasLength(1));
      final shapes = paintedShapes(painter);
      expect(shapes.length, greaterThanOrEqualTo(6));
      for (var i = 0; i < shapes.length; i += 2) {
        final edge = shapes[i];
        final face = shapes[i + 1];
        final first = i == 0;
        final last = i + 2 == shapes.length;
        expect(edge.tlRadius, first ? painter.keycapRadius : Radius.zero);
        expect(edge.trRadius, last ? painter.keycapRadius : Radius.zero);
        expect(face.left > edge.left, first);
        expect(face.right < edge.right, last);
      }
    });
  }
}
