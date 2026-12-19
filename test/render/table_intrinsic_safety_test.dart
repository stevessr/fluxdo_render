import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdo_render/src/config/render_style.dart';
import 'package:fluxdo_render/src/node/node.dart';
import 'package:fluxdo_render/src/render/inline_span_text.dart';
import 'package:fluxdo_render/src/render/node_factory.dart';
import 'package:fluxdo_render/src/render/table_content_row.dart';

/// 表格布局与渲染回归测试:
/// 1. cell 内含 LayoutBuilder / ListView 不触发固有尺寸异常;
/// 2. 网页横线表风格(无外框灰底、表头加粗生效、分隔线挂在 tbody 上);
/// 3. 自适应列宽(单列/少列长文按需利用富余宽度、短表紧凑、多列宽表受 200dp 约束、
///    无界水平约束安全退化)。
void main() {
  Future<void> pump(WidgetTester tester, Widget child) =>
      tester.pumpWidget(MaterialApp(home: Scaffold(body: child)));

  testWidgets('cell 内含 LayoutBuilder(SVG 主项目注入结构) 不抛异常', (tester) async {
    // 主项目 _svgBuilder 的结构:LayoutBuilder 按可用宽度等比算高。
    // LayoutBuilder 不支持固有尺寸测量。
    final factory = NodeFactory(
      svgBuilder: (ctx, node) => LayoutBuilder(
        builder: (context, constraints) => SizedBox(
          width: constraints.maxWidth.isFinite ? constraints.maxWidth : 100,
          height: 40,
          child: const Text('SVG_BOX'),
        ),
      ),
    );
    const table = TableNode(
      id: 't_0',
      columnCount: 2,
      hasHeader: true,
      rows: [
        [
          TableCellData(isHeader: true, children: [
            ParagraphNode(id: 'h_0', inlines: [TextRun('H1')]),
          ]),
          TableCellData(isHeader: true, children: [
            ParagraphNode(id: 'h_1', inlines: [TextRun('H2')]),
          ]),
        ],
        [
          TableCellData(children: [
            ParagraphNode(id: 'c_0', inlines: [TextRun('plain')]),
          ]),
          TableCellData(children: [
            SvgNode(id: 's_0', svgSource: '<svg viewBox="0 0 1 1"/>'),
          ]),
        ],
      ],
    );

    await pump(tester, Builder(builder: (c) => factory.build(c, table)));

    expect(tester.takeException(), isNull);
    // 表格骨架(横向滚动视口)正常渲染;cell 文本是自绘段落,树内无 Text,
    // 只断言注入的 SVG 内容(SVG_BOX 是真 Text widget)与骨架存在。
    expect(find.byType(SingleChildScrollView), findsOneWidget);
    expect(find.text('SVG_BOX'), findsOneWidget);
  });

  testWidgets('cell 内嵌套 >30 行表格(内部 ListView) 不抛异常', (tester) async {
    // 嵌套表格行数超过 _kTableVirtualizeThreshold(30) → 内部走
    // ListView.builder(RenderViewport) —— 同样不支持固有尺寸测量。
    final factory = NodeFactory();
    final innerRows = [
      for (var i = 0; i < 35; i++)
        [
          TableCellData(children: [
            ParagraphNode(id: 'ir_$i', inlines: [TextRun('r$i')]),
          ]),
        ],
    ];
    final table = TableNode(
      id: 't_1',
      columnCount: 1,
      rows: [
        [
          TableCellData(children: [
            TableNode(id: 'inner', columnCount: 1, rows: innerRows),
          ]),
        ],
      ],
    );

    await pump(tester, Builder(builder: (c) => factory.build(c, table)));

    expect(tester.takeException(), isNull);
  });

  testWidgets('普通文本表格:网页横线风格 + 表头使用半粗字重', (tester) async {
    final factory = NodeFactory();
    const table = TableNode(
      id: 't_2',
      columnCount: 2,
      hasHeader: true,
      rows: [
        [
          TableCellData(isHeader: true, children: [
            ParagraphNode(id: 'h_0', inlines: [TextRun('H1')]),
          ]),
          TableCellData(isHeader: true, children: [
            ParagraphNode(id: 'h_1', inlines: [TextRun('H2')]),
          ]),
        ],
        [
          TableCellData(children: [
            ParagraphNode(id: 'c_0', inlines: [TextRun('a')]),
          ]),
          TableCellData(children: [
            ParagraphNode(id: 'c_1', inlines: [TextRun('b')]),
          ]),
        ],
      ],
    );

    await pump(
      tester,
      SizedBox(
        width: 400,
        child: Builder(builder: (c) => factory.build(c, table)),
      ),
    );

    expect(tester.takeException(), isNull);
    expect(find.byType(SingleChildScrollView), findsOneWidget);

    // 表头段落真正拿到 FontWeight.w600,表体保持默认字重。
    final spans = tester
        .widgetList<InlineSpanText>(find.byType(InlineSpanText))
        .toList();
    expect(spans, hasLength(4));
    expect(spans[0].baseStyle.fontWeight, FontWeight.w600);
    expect(spans[1].baseStyle.fontWeight, FontWeight.w600);
    expect(spans[2].baseStyle.fontWeight, isNot(FontWeight.w600));
    expect(spans[3].baseStyle.fontWeight, isNot(FontWeight.w600));

    // 短表格(各列 <= 200)保持紧凑,不被强行拉满 400px。
    final tableSizedBox = tester.widgetList<SizedBox>(find.byType(SizedBox))
        .where((w) => w.width != null && w.width! > 0 && w.width! < 400);
    expect(tableSizedBox, isNotEmpty);
  });

  testWidgets('单列纯表头长文本表格:按视口宽铺满且无分隔线', (tester) async {
    final factory = NodeFactory();
    const longText =
        '这是一段非常长的单列表头文本，在网页端会自动按正文容器宽度铺满换行，'
        '并且因为没有 tbody，不会画任何外框、灰底或分隔横线。';
    const table = TableNode(
      id: 't_header_only',
      columnCount: 1,
      hasHeader: true,
      rows: [
        [
          TableCellData(isHeader: true, children: [
            ParagraphNode(id: 'h_0', inlines: [TextRun(longText)]),
          ]),
        ],
      ],
    );

    await pump(
      tester,
      SizedBox(
        width: 360,
        child: Builder(builder: (c) => factory.build(c, table)),
      ),
    );

    expect(tester.takeException(), isNull);
    // 单列长文本左右顶格铺满容器宽 360(无外侧缩进),不再卡在 200。
    final spanSize = tester.getSize(find.byType(InlineSpanText));
    expect(spanSize.width, moreOrLessEquals(360, epsilon: 1));
    // 无 tbody → 不存在带边框的 DecoratedBox。
    expect(find.byType(DecoratedBox), findsNothing);
    // 表头文字使用半粗字重。
    final span = tester.widget<InlineSpanText>(find.byType(InlineSpanText));
    expect(span.baseStyle.fontWeight, FontWeight.w600);
  });

  testWidgets('2 列短键+长值表格:短列不拉伸,长列吃满视口剩余宽度', (tester) async {
    final factory = NodeFactory();
    const longDesc =
        '这是一段远超 200dp 的详细描述文本，应该充分利用右侧剩余空间而不是被死卡在 200dp 内折行。';
    const table = TableNode(
      id: 't_2col_asym',
      columnCount: 2,
      hasHeader: true,
      rows: [
        [
          TableCellData(isHeader: true, children: [
            ParagraphNode(id: 'h_0', inlines: [TextRun('键')]),
          ]),
          TableCellData(isHeader: true, children: [
            ParagraphNode(id: 'h_1', inlines: [TextRun('说明')]),
          ]),
        ],
        [
          TableCellData(children: [
            ParagraphNode(id: 'c_0', inlines: [TextRun('k')]),
          ]),
          TableCellData(children: [
            ParagraphNode(id: 'c_1', inlines: [TextRun(longDesc)]),
          ]),
        ],
      ],
    );

    await pump(
      tester,
      SizedBox(
        width: 360,
        child: Builder(builder: (c) => factory.build(c, table)),
      ),
    );

    expect(tester.takeException(), isNull);
    final spans = tester
        .widgetList<InlineSpanText>(find.byType(InlineSpanText))
        .toList();
    // 纯浏览器策略：第 1 列仅含单字(min == max)，不浪费空间；第 2 列拿满其余全部宽度。
    final col0Width = tester.getSize(find.byWidget(spans[0])).width;
    final col1Width = tester.getSize(find.byWidget(spans[1])).width;
    expect(col0Width, lessThan(40));
    expect(col0Width + col1Width + 16, moreOrLessEquals(360, epsilon: 1));
  });

  testWidgets('3 列中文长文本表格:在 360dp 视口内弹性折行一屏装下,不出横向滚动', (
    tester,
  ) async {
    final factory = NodeFactory();
    const table = TableNode(
      id: 't_fit_3col_cjk',
      columnCount: 3,
      hasHeader: true,
      rows: [
        [
          TableCellData(isHeader: true, children: [
            ParagraphNode(id: 'h_0', inlines: [TextRun('行为')]),
          ]),
          TableCellData(isHeader: true, children: [
            ParagraphNode(id: 'h_1', inlines: [TextRun('获得分数')]),
          ]),
          TableCellData(isHeader: true, children: [
            ParagraphNode(id: 'h_2', inlines: [TextRun('备注说明')]),
          ]),
        ],
        [
          TableCellData(children: [
            ParagraphNode(id: 'c_0', inlines: [TextRun('帖子被标记为解决方案')]),
          ]),
          TableCellData(children: [
            ParagraphNode(id: 'c_1', inlines: [TextRun('+10')]),
          ]),
          TableCellData(children: [
            ParagraphNode(
              id: 'c_2',
              inlines: [TextRun('每天登录论坛并且有效活跃可以获得十分奖励说明文案')],
            ),
          ]),
        ],
      ],
    );

    await pump(
      tester,
      SizedBox(
        width: 360,
        child: Builder(builder: (c) => factory.build(c, table)),
      ),
    );

    expect(tester.takeException(), isNull);
    final hScrollable = tester
        .stateList<ScrollableState>(find.byType(Scrollable))
        .firstWhere(
          (s) => axisDirectionToAxis(s.axisDirection) == Axis.horizontal,
        );
    expect(
      hScrollable.position.maxScrollExtent,
      lessThanOrEqualTo(0.5),
      reason: '3 列中文表最小可读宽之和 <= 360dp，应弹性压缩折行铺满一屏而不横滚',
    );
  });

  testWidgets('4 列和 5 列「长表头+✓短数据」信任等级表:一屏全部展示不把右列挤出屏幕', (
    tester,
  ) async {
    final factory = NodeFactory();
    TableNode buildMatrix(int levelCount) => TableNode(
          id: 't_matrix_$levelCount',
          columnCount: 1 + levelCount,
          hasHeader: true,
          rows: [
            [
              const TableCellData(isHeader: true, children: [
                ParagraphNode(id: 'mh_0', inlines: [TextRun('提升条件')]),
              ]),
              for (var l = 1; l <= levelCount; l++)
                TableCellData(isHeader: true, children: [
                  ParagraphNode(
                    id: 'mh_$l',
                    inlines: [TextRun('信任等级 $l（基本用户名称）')],
                  ),
                ]),
            ],
            [
              const TableCellData(children: [
                ParagraphNode(
                  id: 'mc_0',
                  inlines: [TextRun('必须至少访问了50%的天数（过去100天内）')],
                ),
              ]),
              for (var l = 1; l <= levelCount; l++)
                TableCellData(children: [
                  ParagraphNode(id: 'mc_$l', inlines: const [TextRun('✓')]),
                ]),
            ],
            // 回归防护：无标点无空格的纯中文长句在 SkParagraph 中 minIntrinsicWidth
            // 会异常返回整句全宽，不能把右侧列挤出屏幕。
            [
              const TableCellData(children: [
                ParagraphNode(
                  id: 'mc_cjk_long',
                  inlines: [
                    TextRun('只能由管理员手动晋升并且需要经过社区长期活跃贡献综合评估审核通过'),
                  ],
                ),
              ]),
              for (var l = 1; l <= levelCount; l++)
                TableCellData(children: [
                  ParagraphNode(
                    id: 'mc_cjk_$l',
                    inlines: [TextRun(l == levelCount ? '✓' : '')],
                  ),
                ]),
            ],
          ],
        );

    for (final levels in [3, 4]) {
      await pump(
        tester,
        SizedBox(
          width: 358,
          child: Builder(builder: (c) => factory.build(c, buildMatrix(levels))),
        ),
      );
      expect(tester.takeException(), isNull);
      final hScrollable = tester
          .stateList<ScrollableState>(find.byType(Scrollable))
          .firstWhere(
            (s) => axisDirectionToAxis(s.axisDirection) == Axis.horizontal,
          );
      expect(
        hScrollable.position.maxScrollExtent,
        lessThanOrEqualTo(0.5),
        reason: '${1 + levels} 列长表头短数据矩阵表应在 358dp 一屏内完整展示不横滚',
      );
      // 第 1 列（长条件列）宽度应明显宽于后面的 ✓ 列，不被长表头抢占空间。
      final spans = tester
          .widgetList<InlineSpanText>(find.byType(InlineSpanText))
          .toList();
      final condWidth = tester.getSize(find.byWidget(spans[0])).width;
      final lv1Width = tester.getSize(find.byWidget(spans[1])).width;
      expect(
        condWidth,
        greaterThan(lv1Width),
        reason: '长内容列应分得比「长表头+✓」列更宽的空间',
      );
    }
  });

  testWidgets('不可断长英文/标识符多列表:min-content 之和超视口时横向滚动', (tester) async {
    final factory = NodeFactory();
    const longToken = 'super_long_unbreakable_endpoint_identifier_12345';
    const table = TableNode(
      id: 't_wide_unbreakable_3col',
      columnCount: 3,
      rows: [
        [
          TableCellData(children: [
            ParagraphNode(id: 'u_0', inlines: [TextRun(longToken)]),
          ]),
          TableCellData(children: [
            ParagraphNode(id: 'u_1', inlines: [TextRun(longToken)]),
          ]),
          TableCellData(children: [
            ParagraphNode(id: 'u_2', inlines: [TextRun(longToken)]),
          ]),
        ],
      ],
    );

    await pump(
      tester,
      SizedBox(
        width: 360,
        child: Builder(builder: (c) => factory.build(c, table)),
      ),
    );

    expect(tester.takeException(), isNull);
    final hScrollable = tester
        .stateList<ScrollableState>(find.byType(Scrollable))
        .firstWhere(
          (s) => axisDirectionToAxis(s.axisDirection) == Axis.horizontal,
        );
    expect(
      hScrollable.position.maxScrollExtent,
      greaterThan(200),
      reason: 'min-content 之和超过视口宽时应触发横向滚动',
    );
  });

  testWidgets('无界水平约束下不抛异常,按 max-content 展示', (tester) async {
    final factory = NodeFactory();
    const longText = '这是一段在无界水平滚动容器内渲染的超长单列表格文本内容验证不会崩溃';
    const table = TableNode(
      id: 't_unbounded',
      columnCount: 1,
      rows: [
        [
          TableCellData(children: [
            ParagraphNode(id: 'c_0', inlines: [TextRun(longText)]),
          ]),
        ],
      ],
    );

    await pump(
      tester,
      SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Builder(builder: (c) => factory.build(c, table)),
      ),
    );

    expect(tester.takeException(), isNull);
    final spanSize = tester.getSize(find.byType(InlineSpanText));
    expect(spanSize.width, greaterThan(200));
  });

  testWidgets('图片 cell 参与列宽采样:<img width=229> 在宽屏按原宽展示(不缩成 44px)',
      (tester) async {
    // 对齐浏览器 table 布局:列宽按内容自然撑开。
    // 宽屏(800px)有富余空间时,图片列扩展至自然宽 229+16=245,图片按原宽 229 展示。
    final factory = NodeFactory(
      imageContentBuilder: (ctx, image, _) => SizedBox(
        key: const ValueKey('imgBox'),
        width: image.width,
        height: image.height,
      ),
    );
    const table = TableNode(
      id: 't_3',
      columnCount: 2,
      rows: [
        [
          TableCellData(children: [
            ParagraphNode(id: 'c_0', inlines: [TextRun('x')]),
          ]),
          TableCellData(children: [
            ParagraphNode(id: 'c_1', inlines: [
              ImageRun(src: 'https://cdn.x/y.jpeg', width: 229, height: 500),
            ]),
          ]),
        ],
      ],
    );

    await pump(tester, Builder(builder: (c) => factory.build(c, table)));

    expect(tester.takeException(), isNull);
    final imgSize = tester.getSize(find.byKey(const ValueKey('imgBox')));
    expect(imgSize.width, moreOrLessEquals(229, epsilon: 1));
  });

  testWidgets('EmojiRun 按单字宽计量,不被长短码名称撑宽列宽', (tester) async {
    final factory = NodeFactory();
    const table = TableNode(
      id: 't_emoji',
      columnCount: 2,
      hasHeader: true,
      rows: [
        [
          TableCellData(isHeader: true, children: [
            ParagraphNode(id: 'eh0', inlines: [TextRun('项')]),
          ]),
          TableCellData(isHeader: true, children: [
            ParagraphNode(id: 'eh1', inlines: [TextRun('状态')]),
          ]),
        ],
        [
          TableCellData(children: [
            ParagraphNode(id: 'eb0', inlines: [TextRun('A')]),
          ]),
          TableCellData(children: [
            ParagraphNode(id: 'eb1', inlines: [
              EmojiRun(name: 'white_check_mark', url: ''),
            ]),
          ]),
        ],
      ],
    );

    await pump(
      tester,
      SizedBox(
        width: 360,
        child: Builder(builder: (c) => factory.build(c, table)),
      ),
    );

    expect(tester.takeException(), isNull);
    // `:white_check_mark:` 有 18 个字符(约 >140px);按单字宽计量后整表应非常紧凑(<120px)
    final rowWidth = tester.getSize(find.byType(TableContentRow).first).width;
    expect(rowWidth, lessThan(120));
  });

  testWidgets('MediaQuery.textScaler 变化会同步影响表格列宽并区分缓存', (tester) async {
    final factory = NodeFactory();
    const table = TableNode(
      id: 't_scaler',
      columnCount: 2,
      rows: [
        [
          TableCellData(children: [
            ParagraphNode(id: 's0', inlines: [TextRun('HelloWorld')]),
          ]),
          TableCellData(children: [
            ParagraphNode(id: 's1', inlines: [TextRun('Value12345')]),
          ]),
        ],
      ],
    );

    Future<double> pumpAndMeasure(double scale) async {
      await tester.pumpWidget(
        MaterialApp(
          home: MediaQuery(
            data: MediaQueryData(textScaler: TextScaler.linear(scale)),
            child: Scaffold(
              body: SizedBox(
                width: 600,
                child: Builder(builder: (c) => factory.build(c, table)),
              ),
            ),
          ),
        ),
      );
      return tester.getSize(find.byType(TableContentRow).first).width;
    }

    final width1x = await pumpAndMeasure(1.0);
    final width15x = await pumpAndMeasure(1.5);
    expect(width15x, greaterThan(width1x * 1.25));
  });

  testWidgets('FluxdoTableStyle.card 渲染圆角外框、灰底表头与列竖线', (tester) async {
    final factory = NodeFactory();
    const table = TableNode(
      id: 't_card',
      columnCount: 2,
      hasHeader: true,
      rows: [
        [
          TableCellData(isHeader: true, children: [
            ParagraphNode(id: 'ch0', inlines: [TextRun('列一')]),
          ]),
          TableCellData(isHeader: true, children: [
            ParagraphNode(id: 'ch1', inlines: [TextRun('列二')]),
          ]),
        ],
        [
          TableCellData(children: [
            ParagraphNode(id: 'cb0', inlines: [TextRun('值1')]),
          ]),
          TableCellData(children: [
            ParagraphNode(id: 'cb1', inlines: [TextRun('值2')]),
          ]),
        ],
      ],
    );

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(
          extensions: const [
            FluxdoRenderStyle(tableStyle: FluxdoTableStyle.card),
          ],
        ),
        home: Scaffold(
          body: SizedBox(
            width: 360,
            child: Builder(builder: (c) => factory.build(c, table)),
          ),
        ),
      ),
    );

    expect(tester.takeException(), isNull);
    expect(find.byType(ClipRSuperellipse), findsOneWidget);
    // 卡片模式下表头行带有 surfaceContainerHighest 背景色
    final theme = Theme.of(tester.element(find.byType(ClipRSuperellipse)));
    final headerBgBoxes = tester
        .widgetList<DecoratedBox>(find.byType(DecoratedBox))
        .where((b) {
          final dec = b.decoration;
          return dec is BoxDecoration &&
              dec.color == theme.colorScheme.surfaceContainerHighest;
        });
    expect(headerBgBoxes, isNotEmpty);
  });

  testWidgets('FluxdoTableWidthMode.fixed 限制每列宽度在 60..200dp', (tester) async {
    final factory = NodeFactory();
    const table = TableNode(
      id: 't_fixed',
      columnCount: 2,
      hasHeader: true,
      rows: [
        [
          TableCellData(isHeader: true, children: [
            ParagraphNode(id: 'fh0', inlines: [TextRun('A')]),
          ]),
          TableCellData(isHeader: true, children: [
            ParagraphNode(id: 'fh1', inlines: [
              TextRun('这是一段很长很长很长很长很长很长很长很长的说明文本用于触发上限'),
            ]),
          ]),
        ],
      ],
    );

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(
          extensions: const [
            FluxdoRenderStyle(
              tableStyle: FluxdoTableStyle.minimal,
              tableWidthMode: FluxdoTableWidthMode.fixed,
            ),
          ],
        ),
        home: Scaffold(
          body: SizedBox(
            width: 500,
            child: Builder(builder: (c) => factory.build(c, table)),
          ),
        ),
      ),
    );

    expect(tester.takeException(), isNull);
    // 第一列被下限抬到 60dp，第二列被上限封在 200dp，总宽恰好 260dp
    final rowWidth = tester.getSize(find.byType(TableContentRow).first).width;
    expect(rowWidth, moreOrLessEquals(260, epsilon: 1));
  });

  testWidgets('注入 onOpenTableFullscreen 时右上角显示入口按钮并可触发回调，截图模式隐藏',
      (tester) async {
    TableNode? openedNode;
    NodeFactory? openedFactory;
    const table = TableNode(
      id: 't_fullscreen',
      columnCount: 2,
      hasHeader: true,
      rows: [
        [
          TableCellData(isHeader: true, children: [
            ParagraphNode(id: 'fsh0', inlines: [TextRun('项')]),
          ]),
          TableCellData(isHeader: true, children: [
            ParagraphNode(id: 'fsh1', inlines: [TextRun('值')]),
          ]),
        ],
        [
          TableCellData(children: [
            ParagraphNode(id: 'fsb0', inlines: [TextRun('A')]),
          ]),
          TableCellData(children: [
            ParagraphNode(id: 'fsb1', inlines: [TextRun('1')]),
          ]),
        ],
      ],
    );

    final factory = NodeFactory(
      onOpenTableFullscreen: (ctx, node, cellFactory) {
        openedNode = node;
        openedFactory = cellFactory;
      },
    );
    await pump(
      tester,
      SizedBox(
        width: 360,
        child: Builder(builder: (c) => factory.build(c, table)),
      ),
    );

    final btn = find.byIcon(Icons.open_in_full_rounded);
    expect(btn, findsOneWidget);
    await tester.tap(btn);
    await tester.pump();
    expect(openedNode, same(table));
    // 传入全屏页的 cellFactory 不再携带全屏回调，防止嵌套表格套娃
    expect(openedFactory?.onOpenTableFullscreen, isNull);

    // 截图模式下自动隐藏按钮
    final screenshotFactory = NodeFactory(
      screenshotMode: true,
      onOpenTableFullscreen: (_, _, _) {},
    );
    await pump(
      tester,
      SizedBox(
        width: 360,
        child: Builder(builder: (c) => screenshotFactory.build(c, table)),
      ),
    );
    expect(find.byIcon(Icons.open_in_full_rounded), findsNothing);

    // 超过 8 行的长表在表头上方和表尾共显示 2 个无底色极轻入口，点击顶部入口亦可触发
    final longTable = TableNode(
      id: 't_long_fullscreen',
      columnCount: 2,
      hasHeader: true,
      rows: [
        for (var i = 0; i < 10; i++)
          [
            TableCellData(
              isHeader: i == 0,
              children: [
                ParagraphNode(id: 'l_${i}_0', inlines: [TextRun('行$i')]),
              ],
            ),
            TableCellData(
              isHeader: i == 0,
              children: [
                ParagraphNode(id: 'l_${i}_1', inlines: [TextRun('值$i')]),
              ],
            ),
          ],
      ],
    );
    openedNode = null;
    await pump(
      tester,
      SizedBox(
        width: 360,
        child: Builder(builder: (c) => factory.build(c, longTable)),
      ),
    );
    final longBtns = find.byIcon(Icons.open_in_full_rounded);
    expect(longBtns, findsNWidgets(2));
    await tester.tap(longBtns.first);
    await tester.pump();
    expect(openedNode, same(longTable));
  });
}
