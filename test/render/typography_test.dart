import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdo_render/editor.dart';
import 'package:fluxdo_render/fluxdo_render.dart';
import 'package:fluxdo_render/src/render/block_spacing.dart';
import 'package:fluxdo_render/src/render/list_item_layout.dart';

Widget _host(
  Widget child, {
  ThemeData? theme,
  double width = 400,
  bool provideScope = true,
}) => MaterialApp(
  theme: theme,
  themeMode: ThemeMode.light,
  themeAnimationDuration: Duration.zero,
  home: Scaffold(
    body: Align(
      alignment: Alignment.topLeft,
      child: SizedBox(
        width: width,
        child: SingleChildScrollView(
          child: provideScope
              ? FluxdoTypographyScope(
                  spec: FluxdoTypographySpec.forWidth(width),
                  child: child,
                )
              : child,
        ),
      ),
    ),
  ),
);

Finder _block(String text) => find.byWidgetPredicate(
  (widget) =>
      widget is InlineSpanText &&
      widget.inlines.any((run) => run is TextRun && run.text == text),
);

TextStyle _style(WidgetTester tester, String text) =>
    tester.widget<InlineSpanText>(_block(text)).baseStyle;

double _gap(WidgetTester tester, String previous, String next) =>
    tester.getTopLeft(_block(next)).dy -
    tester.getBottomLeft(_block(previous)).dy;

void main() {
  test('按约束宽选择三档排版，无界和 NaN 使用紧凑档', () {
    final widths = <double, FluxdoTypographySpec>{
      559: FluxdoTypographySpec.compact,
      560: FluxdoTypographySpec.regular,
      759: FluxdoTypographySpec.regular,
      760: FluxdoTypographySpec.expanded,
      double.infinity: FluxdoTypographySpec.compact,
      double.nan: FluxdoTypographySpec.compact,
    };
    for (final entry in widths.entries) {
      expect(FluxdoTypographySpec.forWidth(entry.key), same(entry.value));
    }
    expect(FluxdoTypographySpec.compact.baseFontSize, 15);
    expect(FluxdoTypographySpec.regular.baseFontSize, 15.5);
    expect(FluxdoTypographySpec.expanded.baseFontSize, 16);
    expect(FluxdoTypographySpec.compact.bodyLineHeight, 1.60);
    expect(FluxdoTypographySpec.regular.bodyLineHeight, 1.64);
    expect(FluxdoTypographySpec.expanded.bodyLineHeight, 1.68);
  });

  test('正文保留显式排版，标题按级别使用字号、行高、字距并跟随正文色', () {
    const spec = FluxdoTypographySpec.regular;
    const base = TextStyle(fontSize: 20, height: 1.8, letterSpacing: 0.2);
    final body = spec.resolveBodyStyle(base);
    expect(body.fontWeight, FontWeight.w400);
    expect(body.height, 1.8);
    expect(body.letterSpacing, 0.2);
    expect(body.leadingDistribution, TextLeadingDistribution.even);
    final scheme = ColorScheme.fromSeed(seedColor: Colors.blue);
    final themed = ThemeData(colorScheme: scheme);
    final defaultBody = spec.resolveThemedBodyStyle(
      themed,
      baseStyle: themed.textTheme.bodyMedium,
    );
    expect(defaultBody.letterSpacing, 0);
    expect(defaultBody.height, 1.64);
    for (var i = 0; i < spec.headingScales.length; i++) {
      final heading = spec.headingStyleFor(base, i + 1, colorScheme: scheme);
      expect(heading.fontSize, base.fontSize! * spec.headingScales[i]);
      expect(heading.height, FluxdoTypographySpec.headingLineHeights[i]);
      expect(
        heading.letterSpacing,
        FluxdoTypographySpec.headingLetterSpacings[i],
      );
      expect(heading.fontWeight, FontWeight.w600);
      expect(heading.color, scheme.onSurface);
      expect(
        FluxdoTypographySpec.headingTopMarginEm[i],
        greaterThan(FluxdoTypographySpec.headingBottomMarginEm[i]),
      );
    }
  });

  test('字重轴插值、端点与防假粗阈值均保留其他显式轴', () {
    const style = FluxdoRenderStyle(fontWeightAxisMap: {600: 520, 400: 330});
    const base = TextStyle(fontVariations: [FontVariation('wdth', 90)]);
    expect(FluxdoRenderStyle.standard.applyFontWeight(base), same(base));
    for (final (weight, axis, fallback) in [
      (300, 330.0, 300),
      (400, 330.0, 400),
      (500, 425.0, 500),
      (600, 520.0, 600),
      (719, 520.0, 719),
      (720, 520.0, 400),
    ]) {
      final mapped = style.applyFontWeight(
        base.copyWith(fontWeight: FontWeight(weight)),
      );
      expect(mapped.fontVariations, [
        const FontVariation('wdth', 90),
        FontVariation.weight(axis),
      ]);
      expect(mapped.fontWeight, FontWeight(fallback));
    }
    const explicit = TextStyle(
      fontWeight: FontWeight.w700,
      fontVariations: [FontVariation.weight(380)],
    );
    expect(style.applyFontWeight(explicit), same(explicit));
    final sameMap = style.copyWith(fontWeightAxisMap: {400: 330, 600: 520});
    expect(sameMap, style);
    expect(sameMap.hashCode, style.hashCode);
    FlattenThemeKey key(FluxdoRenderStyle style) =>
        FlattenThemeKey.fromTheme(ThemeData(extensions: [style]));
    expect(key(style), key(sameMap));
    expect(key(style).hashCode, key(sameMap).hashCode);
    expect(
      key(style),
      isNot(key(style.copyWith(fontWeightAxisMap: {400: 330, 600: 530}))),
    );
  });

  testWidgets('同一正文切换主题时，正文、强调、标题、表头和术语分别使用各自的轴值', (tester) async {
    const render = FluxdoRender(
      cookedHtml:
          '<p>Body<strong>bold</strong></p><blockquote><h1>Title</h1></blockquote>'
          '<dl><dt>Term</dt><dd>Def</dd></dl><table><tr><th>Header</th></tr></table>',
    );
    final old = InlineSpanText.debugForceRichText;
    InlineSpanText.debugForceRichText = true;
    addTearDown(() => InlineSpanText.debugForceRichText = old);
    for (final emphasis in [520.0, 540.0]) {
      await tester.pumpWidget(
        _host(
          render,
          theme: ThemeData(
            extensions: [
              FluxdoRenderStyle(fontWeightAxisMap: {400: 330, 600: emphasis}),
            ],
          ),
        ),
      );
      expect(_style(tester, 'Body').fontVariations, [
        const FontVariation.weight(330),
      ]);
      for (final label in ['Title', 'Header', 'Term']) {
        expect(_style(tester, label).fontVariations, [
          FontVariation.weight(emphasis),
        ], reason: label);
      }
      final rich = tester.widget<RichText>(
        find.descendant(of: _block('Body'), matching: find.byType(RichText)),
      );
      final root = (rich.text as TextSpan).children!.single as TextSpan;
      expect(root.children!.last.style?.fontVariations, [
        FontVariation.weight(emphasis),
      ]);
      expect(root.children!.last.style?.fontWeight, FontWeight.w600);
    }
  });

  test('只有后一条聊天记录标记为续接才去掉块间距', () {
    const first = ChatTranscriptNode(id: 'a', username: 'one');
    const chained = ChatTranscriptNode(
      id: 'b',
      username: 'one',
      isChained: true,
    );
    const paragraph = ParagraphNode(id: 'p', inlines: []);
    for (final compact in [false, true]) {
      expect(blockGapEm(first, chained, compact: compact), 0);
      expect(blockGapEm(chained, first, compact: compact), greaterThan(0));
      expect(blockGapEm(paragraph, chained, compact: compact), greaterThan(0));
    }
  });

  testWidgets('单块正文的标题、分割线、列表均无首尾外边距', (tester) async {
    for (final html in ['<h1>Only</h1>', '<ul><li>Only</li></ul>', '<hr>']) {
      await tester.pumpWidget(_host(FluxdoRender(cookedHtml: html)));
      final height = tester.getSize(find.byType(FluxdoRender)).height;
      expect(
        height,
        html == '<hr>' ? 1.0 : tester.getSize(_block('Only')).height,
      );
    }
  });

  testWidgets('根正文在固有尺寸父级下按窗口档位排版', (tester) async {
    for (final width in [true, false]) {
      const render = FluxdoRender(cookedHtml: '<p>Body</p>');
      await tester.pumpWidget(
        _host(
          Align(
            alignment: Alignment.topLeft,
            child: width
                ? const IntrinsicWidth(child: render)
                : const IntrinsicHeight(child: render),
          ),
          provideScope: false,
        ),
      );
      expect(tester.takeException(), isNull);
      expect(
        _style(tester, 'Body').fontSize,
        FluxdoTypographySpec.expanded.baseFontSize,
      );
      expect(tester.getSize(_block('Body')).width, greaterThan(0));
    }
  });

  testWidgets('宽度只在跨档时重建块树，显式档位优先', (tester) async {
    var builds = 0;
    Widget? math(BuildContext _, MathBlockNode _) {
      builds++;
      return const SizedBox(height: 20);
    }

    Future<void> pump(double width, {FluxdoTypographySpec? spec}) =>
        tester.pumpWidget(
          _host(
            FluxdoRender(
              cookedHtml: '<p>Body</p>',
              parsedNodes: _cacheNodes,
              mathBlockBuilder: math,
              typographySpec: spec,
              selectionEnabled: false,
            ),
            width: width,
          ),
        );

    await pump(559);
    expect(_style(tester, 'Body').fontSize, 15);
    final firstBuilds = builds;
    expect(firstBuilds, 1);
    await pump(558);
    expect(builds, firstBuilds);
    await pump(560);
    expect(_style(tester, 'Body').fontSize, 15.5);
    expect(builds, firstBuilds + 1);
    await pump(760);
    expect(_style(tester, 'Body').fontSize, 16);
    expect(builds, firstBuilds + 2);
    await pump(760, spec: FluxdoTypographySpec.compact);
    expect(_style(tester, 'Body').fontSize, 15);
  });

  testWidgets('收缩宽度仍继承正文栏档位，显式工厂的档位优先', (tester) async {
    Future<void> pump({NodeFactory? factory, FluxdoTypographySpec? spec}) =>
        tester.pumpWidget(
          _host(
            FluxdoRender(
              cookedHtml: '<p>Body</p>',
              shrinkWrapWidth: true,
              typographySpec: spec,
              factory: factory,
            ),
            width: 620,
          ),
        );
    await pump();
    expect(
      _style(tester, 'Body').fontSize,
      FluxdoTypographySpec.regular.baseFontSize,
    );
    await pump(
      factory: NodeFactory(typographySpec: FluxdoTypographySpec.expanded),
      spec: FluxdoTypographySpec.compact,
    );
    expect(
      _style(tester, 'Body').fontSize,
      FluxdoTypographySpec.expanded.baseFontSize,
    );
  });

  testWidgets('收缩宽度的正文使用紧凑档且保留内容宽度', (tester) async {
    await tester.pumpWidget(
      _host(
        const Align(
          alignment: Alignment.topLeft,
          child: FluxdoRender(
            cookedHtml: '<p>Short</p>',
            shrinkWrapWidth: true,
            selectionEnabled: false,
          ),
        ),
        width: 780,
        provideScope: false,
      ),
    );
    expect(tester.getSize(find.byType(FluxdoRender)).width, lessThan(120));
    expect(_style(tester, 'Short').fontSize, 15);
  });

  testWidgets('正文块按相邻类型只添加一次间距', (tester) async {
    await tester.pumpWidget(
      _host(
        const FluxdoRender(
          cookedHtml:
              '<p>A</p><p>B</p><ul><li>C</li><li>D</li></ul><p>E</p>'
              '<h1>F</h1><h2>G</h2><p>H</p><blockquote><p>I</p></blockquote>',
        ),
      ),
    );
    expect(_gap(tester, 'A', 'B'), closeTo(15 * 0.75, 0.01));
    expect(_gap(tester, 'B', 'C'), closeTo(15 * 0.55, 0.01));
    expect(_gap(tester, 'C', 'D'), closeTo(15 * 0.35, 0.01));
    expect(_gap(tester, 'D', 'E'), closeTo(15 * 0.85, 0.01));
    expect(_gap(tester, 'E', 'F'), closeTo(15 * 1.50, 0.01));
    expect(_gap(tester, 'F', 'G'), closeTo(15 * 0.50, 0.01));
    expect(_gap(tester, 'G', 'H'), closeTo(15 * 0.50, 0.01));
    final quote = find.byWidgetPredicate(
      (widget) =>
          widget is Container &&
          widget.decoration is BoxDecoration &&
          (widget.decoration! as BoxDecoration).border is Border &&
          ((widget.decoration! as BoxDecoration).border! as Border)
                  .left
                  .width ==
              3,
    );
    expect(
      tester.getTopLeft(quote).dy - tester.getBottomLeft(_block('H')).dy,
      closeTo(15 * 0.85, 0.01),
    );
  });

  testWidgets('宽屏阅读和编辑标题字号、字重及相邻边距一致', (tester) async {
    final state = EditorState(
      blocks: [
        for (final (index, label) in [(1, 'Top'), (2, 'Next')])
          TextBlock(
            id: '$index',
            content: EditableTextContent(text: label),
            kind: TextBlockKind.heading,
            headingLevel: index,
          ),
      ],
    );
    addTearDown(state.dispose);
    await tester.pumpWidget(
      _host(
        const FluxdoRender(cookedHtml: '<h1>Top</h1><h2>Next</h2>'),
        width: 620,
      ),
    );
    final topStyle = _style(tester, 'Top');
    final nextStyle = _style(tester, 'Next');
    final readingGap = _gap(tester, 'Top', 'Next');

    await tester.pumpWidget(_host(FluxdoEditor(state: state), width: 620));
    Finder editorText(String text) => find.byWidgetPredicate(
      (widget) => widget is RichText && widget.text.toPlainText() == text,
    );
    final top = editorText('Top');
    final next = editorText('Next');
    expect(
      tester.getTopLeft(next).dy - tester.getBottomLeft(top).dy,
      closeTo(readingGap, 0.01),
    );
    for (final (finder, readingStyle) in [(top, topStyle), (next, nextStyle)]) {
      final span = tester.widget<RichText>(finder).text as TextSpan;
      final editingStyle = span.children!.single.style;
      expect(editingStyle?.fontSize, readingStyle.fontSize);
      expect(editingStyle?.fontWeight, readingStyle.fontWeight);
      expect(editingStyle?.height, readingStyle.height);
      expect(editingStyle?.letterSpacing, readingStyle.letterSpacing);
    }
  });

  testWidgets('编辑器原地切换标题、撤销、重做同步刷新两侧段距', (tester) async {
    final state = EditorState(
      blocks: [
        for (final label in ['First', 'Middle', 'Last'])
          TextBlock(
            id: label,
            content: EditableTextContent(text: label),
          ),
      ],
    );
    addTearDown(state.dispose);
    state.updateSelection(
      const EditorSelection.collapsed(
        EditorPosition(blockId: 'Middle', offset: 1),
      ),
    );
    await tester.pumpWidget(
      _host(
        FluxdoEditor(
          state: state,
          typographySpec: FluxdoTypographySpec.compact,
        ),
      ),
    );
    Finder rich(String label) => find.byWidgetPredicate(
      (w) => w is RichText && w.text.toPlainText() == label,
    );
    void gaps(double before, double after) {
      expect(
        tester.getTopLeft(rich('Middle')).dy -
            tester.getBottomLeft(rich('First')).dy,
        closeTo(before, 0.01),
      );
      expect(
        tester.getTopLeft(rich('Last')).dy -
            tester.getBottomLeft(rich('Middle')).dy,
        closeTo(after, 0.01),
      );
    }

    gaps(8, 8);
    state.setHeading(1);
    await tester.pump();
    gaps(15 * 1.5, 15 * 0.55);
    state.undo();
    await tester.pump();
    gaps(8, 8);
    state.redo();
    await tester.pump();
    gaps(15 * 1.5, 15 * 0.55);
  });

  testWidgets('编辑态有序与无序列表累加各层缩进，marker 按档位留距', (tester) async {
    const spec = FluxdoTypographySpec.expanded;
    final state = EditorState(
      blocks: [
        for (var depth = 0; depth < 3; depth++)
          TextBlock(
            id: 'list_$depth',
            kind: TextBlockKind.listItem,
            depth: depth,
            ordered: depth == 1,
            content: EditableTextContent(text: 'Item$depth'),
          ),
      ],
    );
    addTearDown(state.dispose);
    await tester.pumpWidget(
      _host(FluxdoEditor(state: state, typographySpec: spec)),
    );
    var indent = 0.0;
    final origin = tester.getTopLeft(find.byType(FluxdoEditor)).dx;
    for (var depth = 0; depth < 3; depth++) {
      indent += spec.baseFontSize * spec.listIndentEm(depth);
      final item = find.byType(HtmlListItem).at(depth);
      expect(tester.getTopLeft(item).dx - origin, closeTo(indent, 0.01));
      expect(
        tester.widget<HtmlListItem>(item).markerGap,
        spec.baseFontSize * spec.listMarkerGapEm,
      );
    }
  });

  testWidgets('分割线两侧各使用一个 em，包括紧邻一级标题时', (tester) async {
    await tester.pumpWidget(
      _host(const FluxdoRender(cookedHtml: '<p>A</p><hr><h1>B</h1>')),
    );
    expect(_gap(tester, 'A', 'B'), closeTo(31, 0.01));
  });

  testWidgets('引用和 Callout 首尾无额外块边距，显式次要色与行高传给正文', (tester) async {
    final scheme = ColorScheme.fromSeed(seedColor: Colors.green);
    await tester.pumpWidget(
      _host(
        FluxdoRender(
          cookedHtml:
              '<blockquote><h1>A</h1><p>B</p><p>C</p><h2>D</h2></blockquote>'
              '<blockquote><p>[!note] Note</p><h1>E</h1><p>F</p><p>G</p><h2>H</h2></blockquote>',
          baseTextStyle: TextStyle(
            fontSize: 16,
            height: 1.9,
            color: scheme.onSurface,
          ),
        ),
        theme: ThemeData(colorScheme: scheme),
      ),
    );
    for (final text in ['A', 'B', 'C', 'D', 'E', 'F', 'G', 'H']) {
      expect(_style(tester, text).color, scheme.onSurfaceVariant);
    }
    expect(_style(tester, 'B').height, 1.9);
    expect(_style(tester, 'F').height, 1.9);
    expect(_gap(tester, 'B', 'C'), closeTo(16 * 0.55, 0.01));
    expect(_gap(tester, 'F', 'G'), closeTo(16 * 0.55, 0.01));
    expect(tester.getTopLeft(_block('A')).dy, closeTo(10, 0.01));
    final title = _block('Note');
    expect(
      tester.getTopLeft(_block('E')).dy - tester.getBottomLeft(title).dy,
      closeTo(8, 0.01),
    );
    expect(
      tester.getBottomLeft(find.byType(FluxdoRender)).dy -
          tester.getBottomLeft(_block('H')).dy,
      closeTo(12, 0.01),
    );
  });

  testWidgets('块级列表项、定义释义、详情与表格按同一紧凑段距排版', (tester) async {
    await tester.pumpWidget(
      _host(
        const FluxdoRender(
          cookedHtml:
              '<ul><li><h1>A</h1><p>B</p><p>C</p></li></ul>'
              '<dl><dt>D</dt><dd><p>E</p><p>F</p></dd></dl>'
              '<details open><summary>Title</summary><p>G</p><p>H</p></details>'
              '<table><tr><th><p>I</p><p>J</p></th></tr></table>',
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(_block('A')).dy, 0);
    for (final (previous, next) in [
      ('B', 'C'),
      ('E', 'F'),
      ('G', 'H'),
      ('I', 'J'),
    ]) {
      expect(_gap(tester, previous, next), closeTo(15 * 0.55, 0.01));
    }
    for (final text in ['D', 'I', 'J']) {
      expect(_style(tester, text).fontWeight, FontWeight.w600);
    }
    expect(_style(tester, 'E').height, 1.60);
  });

  testWidgets('列表各层缩进、marker 间距、尺寸、颜色和行高跟随正文', (tester) async {
    final scheme = ColorScheme.fromSeed(seedColor: Colors.teal);
    await tester.pumpWidget(
      _host(
        FluxdoRender(
          cookedHtml:
              '<p>A</p><ul><li>B<ul><li>C<ul><li>D</li></ul></li></ul></li></ul>'
              '<ol start="9"><li>E</li><li>F</li></ol>',
          typographySpec: FluxdoTypographySpec.expanded,
          baseTextStyle: const TextStyle(fontSize: 20, height: 1.95),
        ),
        theme: ThemeData(colorScheme: scheme),
      ),
    );
    final spec = FluxdoTypographySpec.expanded;
    for (final (depth, previous, next) in [
      (0, 'A', 'B'),
      (1, 'B', 'C'),
      (2, 'C', 'D'),
    ]) {
      expect(
        tester.getTopLeft(_block(next)).dx -
            tester.getTopLeft(_block(previous)).dx,
        closeTo(20 * spec.listIndentEm(depth), 0.01),
      );
      expect(_style(tester, next).height, 1.95);
    }
    for (final item in tester.widgetList<HtmlListItem>(
      find.byType(HtmlListItem),
    )) {
      expect(item.markerGap, closeTo(20 * spec.listMarkerGapEm, 0.01));
    }
    final markers = find.byType(ListMarkerDot);
    expect(tester.getSize(markers.first).width, closeTo(20 * 0.30, 0.01));
    final expectedMarkerColor = _style(tester, 'A').color ?? scheme.onSurface;
    expect(
      tester.widget<ListMarkerDot>(markers.first).color,
      expectedMarkerColor,
    );
    final ordered = tester.widget<Text>(find.text('9.'));
    expect(ordered.style?.fontFeatures, const [FontFeature.tabularFigures()]);
    expect(ordered.style?.color, expectedMarkerColor);
    expect(ordered.style?.height, 1.95);
  });

  testWidgets('行内代码跟随正文或标题字号，链接色与深浅主题高光生效', (tester) async {
    const flattener = InlineFlattener();
    for (final brightness in Brightness.values) {
      final theme = ThemeData(brightness: brightness);
      late BuildContext context;
      await tester.pumpWidget(
        _host(
          Builder(
            builder: (value) {
              context = value;
              return const SizedBox.shrink();
            },
          ),
          theme: theme,
        ),
      );
      for (final size in [15.0, 24.0]) {
        final result = flattener.flatten(
          const [
            LinkRun(
              href: 'https://example.com',
              children: [InlineCodeRun('code')],
            ),
            StyledRun(kind: InlineStyleKind.mark, children: [TextRun('mark')]),
          ],
          TextStyle(fontSize: size),
          context: context,
        );
        final spans = result.span.children!;
        final link = spans.first as TextSpan;
        final inlineCode = link.children!.single as TextSpan;
        final leaf = inlineCode.children![1] as TextSpan;
        expect(leaf.style!.fontSize, size * 0.88);
        expect(leaf.style!.color, Theme.of(context).colorScheme.primary);
        expect(leaf.recognizer, isNotNull);
        final mark = spans.last as TextSpan;
        expect(mark.style!.color, isNull);
        expect(
          mark.style!.backgroundColor,
          brightness == Brightness.dark
              ? const Color(0x40FACC15)
              : const Color(0x55FACC15),
        );
        for (final recognizer in result.recognizers) {
          recognizer.dispose();
        }
      }
    }
  });

  testWidgets('脚注点击保留，脚注编号不撑高所在行', (tester) async {
    String? tapped;
    await tester.pumpWidget(
      _host(
        FluxdoRender(
          cookedHtml: '',
          parsedNodes: const [
            ParagraphNode(id: 'a', inlines: [TextRun('Plain')]),
            ParagraphNode(
              id: 'b',
              inlines: [
                TextRun('With footnote'),
                FootnoteRefRun(number: '1', fnId: 'fn:a'),
              ],
            ),
          ],
          footnoteTapHandler: (_, id, _) => tapped = id,
        ),
      ),
    );
    expect(
      tester.getSize(_block('With footnote')).height,
      closeTo(tester.getSize(_block('Plain')).height, 0.01),
    );
    expect(tester.widget<Text>(find.text('[1]')).style?.fontSize, 15 * 0.75);
    await tester.tap(find.text('[1]'));
    expect(tapped, 'fn:a');
  });

  testWidgets('真实混合块边界和连续标题在分块前后位置一致', (tester) async {
    final parser = ParagraphParser();
    final nodes = parser.parse(
      '<p>A</p><p>B</p><ul><li>C</li></ul><p>D</p>'
      '<h1>E</h1><h2>F</h2><hr><p>G</p>',
    );
    await tester.pumpWidget(
      _host(FluxdoRender(cookedHtml: '', parsedNodes: nodes)),
    );
    final texts = ['A', 'B', 'C', 'D', 'E', 'F', 'G'];
    final positions = [
      for (final text in texts) tester.getTopLeft(_block(text)).dy,
    ];

    await tester.pumpWidget(
      _host(
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (var i = 0; i < nodes.length; i++)
              FluxdoRender(
                cookedHtml: '',
                parsedNodes: [nodes[i]],
                chunkIndex: i,
                chunkCount: nodes.length,
                previousBlock: i > 0 ? nodes[i - 1] : null,
                nextBlock: i < nodes.length - 1 ? nodes[i + 1] : null,
              ),
          ],
        ),
      ),
    );
    for (var i = 0; i < texts.length; i++) {
      expect(
        tester.getTopLeft(_block(texts[i])).dy,
        closeTo(positions[i], 0.01),
      );
    }
  });

  testWidgets('分块续片照常调用工厂公开的引用与 Callout 覆盖点', (tester) async {
    final factory = _SeamFactory();
    for (final callout in [false, true]) {
      const before = ParagraphNode(id: 'a', inlines: []);
      const after = ParagraphNode(id: 'c', inlines: []);
      BlockNode piece(BlockquoteChunkPos pos, BlockNode child) => callout
          ? CalloutNode(
              id: pos.name,
              kind: CalloutKind.note,
              typeRaw: 'note',
              chunkPos: pos,
              children: [child],
            )
          : BlockquoteNode(id: pos.name, chunkPos: pos, children: [child]);
      await tester.pumpWidget(
        _host(
          FluxdoRender(
            cookedHtml: '',
            factory: factory,
            parsedNodes: [
              piece(
                BlockquoteChunkPos.mid,
                const ParagraphNode(id: 'b', inlines: []),
              ),
            ],
            previousBlock: piece(BlockquoteChunkPos.first, before),
            nextBlock: piece(BlockquoteChunkPos.last, after),
            trimTopMargin: true,
          ),
        ),
      );
      expect(
        find.text('${callout ? 'callout' : 'quote'} a c true false'),
        findsOneWidget,
      );
    }
  });

  testWidgets('普通分块保留半段距，同段续片裁边', (tester) async {
    Future<void> pump(bool join) => tester.pumpWidget(
      _host(
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            FluxdoRender(
              cookedHtml: '<p>A</p>',
              chunkCount: 2,
              trimBottomMargin: join,
            ),
            FluxdoRender(
              cookedHtml: '<p>B</p>',
              chunkIndex: 1,
              chunkCount: 2,
              trimTopMargin: join,
            ),
          ],
        ),
      ),
    );
    await pump(false);
    expect(_gap(tester, 'A', 'B'), closeTo(15 * 0.75, 0.01));
    await pump(true);
    expect(_gap(tester, 'A', 'B'), 0);
  });

  for (final callout in [false, true]) {
    testWidgets('${callout ? 'Callout' : '引用'}分片装饰连续且保留内部折叠间距', (tester) async {
      final parser = ParagraphParser();
      final title = callout ? '<p>[!note] Note</p>' : '';
      final nodes = [
        parser
            .parse(
              '<blockquote data-fxd-pos="first">$title<p>A</p></blockquote>',
            )
            .single,
        parser
            .parse(
              '<blockquote data-fxd-pos="mid" ${callout ? 'data-fxd-callout="note"' : ''}>'
              '<h1>B</h1></blockquote>',
            )
            .single,
        parser
            .parse(
              '<blockquote data-fxd-pos="last" ${callout ? 'data-fxd-callout="note"' : ''}>'
              '<p>C</p></blockquote>',
            )
            .single,
      ];
      await tester.pumpWidget(
        _host(
          FluxdoRender(
            cookedHtml:
                '<blockquote>$title<p>A</p><h1>B</h1><p>C</p></blockquote>',
          ),
        ),
      );
      final whole = tester.getSize(find.byType(FluxdoRender)).height;
      final distances = [_gap(tester, 'A', 'B'), _gap(tester, 'B', 'C')];
      await tester.pumpWidget(
        _host(
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (var i = 0; i < nodes.length; i++)
                FluxdoRender(
                  cookedHtml: '',
                  parsedNodes: [nodes[i]],
                  chunkIndex: i,
                  chunkCount: nodes.length,
                  previousBlock: i > 0 ? nodes[i - 1] : null,
                  nextBlock: i < nodes.length - 1 ? nodes[i + 1] : null,
                ),
            ],
          ),
        ),
      );
      final renders = find.byType(FluxdoRender);
      for (var i = 1; i < nodes.length; i++) {
        expect(
          tester.getTopLeft(renders.at(i)).dy,
          closeTo(tester.getBottomLeft(renders.at(i - 1)).dy, 0.01),
        );
      }
      expect(
        tester.getBottomLeft(renders.last).dy -
            tester.getTopLeft(renders.first).dy,
        closeTo(whole, 0.01),
      );
      expect(_gap(tester, 'A', 'B'), closeTo(distances[0], 0.01));
      expect(_gap(tester, 'B', 'C'), closeTo(distances[1], 0.01));
    });
  }

  testWidgets('独立标题字族使用 headingFontWeightAxisMap，不误套正文字重轴', (
    tester,
  ) async {
    const bodyMap = {400: 330.0, 600: 520.0};
    const serifMap = {400: 400.0, 600: 600.0};
    InlineSpanText.debugForceRichText = true;
    addTearDown(() => InlineSpanText.debugForceRichText = false);

    TextSpan richRoot(String prefix) {
      final outer =
          tester
                  .widget<RichText>(
                    find.descendant(
                      of: _block(prefix),
                      matching: find.byType(RichText),
                    ),
                  )
                  .text
              as TextSpan;
      return outer.children!.single as TextSpan;
    }

    await tester.pumpWidget(
      _host(
        const FluxdoRender(
          cookedHtml: '<p>Body</p><h1>Head <strong>Strong</strong></h1>',
        ),
        theme: ThemeData(
          extensions: const [
            FluxdoRenderStyle(
              fontWeightAxisMap: bodyMap,
              headingFontFamily: 'Source Han Serif SC',
              headingFontWeightAxisMap: serifMap,
            ),
          ],
        ),
      ),
    );
    expect(_style(tester, 'Body').fontVariations, [
      const FontVariation.weight(330),
    ]);
    final headingSpan = richRoot('Head ');
    expect(headingSpan.style?.fontFamily, 'Source Han Serif SC');
    expect(headingSpan.style?.fontVariations, [
      const FontVariation.weight(600),
    ]);
    final strongInHeading = headingSpan.children!
        .whereType<TextSpan>()
        .firstWhere((span) => span.toPlainText() == 'Strong');
    expect(strongInHeading.style?.fontVariations, [
      const FontVariation.weight(600),
    ]);

    // 独立静态标题字族无轴映射时保留标准字重，不继承正文 MiSans 轴。
    await tester.pumpWidget(
      _host(
        const FluxdoRender(
          cookedHtml: '<p>Body</p><h1>Static <strong>Bold</strong></h1>',
        ),
        theme: ThemeData(
          extensions: const [
            FluxdoRenderStyle(
              fontWeightAxisMap: bodyMap,
              headingFontFamily: 'LXGW WenKai',
            ),
          ],
        ),
      ),
    );
    expect(_style(tester, 'Body').fontVariations, [
      const FontVariation.weight(330),
    ]);
    final staticHeading = richRoot('Static ');
    expect(staticHeading.style?.fontFamily, 'LXGW WenKai');
    expect(staticHeading.style?.fontVariations, isNull);
    final staticStrong = staticHeading.children!
        .whereType<TextSpan>()
        .firstWhere((span) => span.toPlainText() == 'Bold');
    expect(staticStrong.style?.fontVariations, isNull);
  });

  testWidgets('行内本地日期回调通过 DefaultTextStyle 获取所在段落实际字号', (
    tester,
  ) async {
    double? seenFontSize;
    await tester.pumpWidget(
      _host(
        FluxdoRender(
          cookedHtml:
              '<p>At <span class="discourse-local-date" data-date="2026-05-01">May 1</span></p>',
          baseTextStyle: const TextStyle(fontSize: 21),
          localDateBuilder: (context, node) {
            seenFontSize = DefaultTextStyle.of(context).style.fontSize;
            return Text(node.fallbackText);
          },
        ),
      ),
    );
    expect(seenFontSize, 21);
  });
}

const _cacheNodes = [
  ParagraphNode(id: 'body', inlines: [TextRun('Body')]),
  MathBlockNode(id: 'math', latex: 'x'),
];

class _SeamFactory extends NodeFactory {
  @override
  Widget buildBlockquote(
    BuildContext context,
    BlockquoteNode node, {
    BlockNode? previous,
    BlockNode? next,
    bool trimTop = false,
    bool trimBottom = false,
  }) => Text('quote ${previous?.id} ${next?.id} $trimTop $trimBottom');

  @override
  Widget buildCallout(
    BuildContext context,
    CalloutNode node, {
    BlockNode? previous,
    BlockNode? next,
    bool trimTop = false,
    bool trimBottom = false,
  }) => Text('callout ${previous?.id} ${next?.id} $trimTop $trimBottom');
}
