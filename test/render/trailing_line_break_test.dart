import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:fluxdo_render/editor.dart';
import 'package:fluxdo_render/fluxdo_render.dart';
import 'package:fluxdo_render/src/editor/widget/editable_paragraph.dart';
import 'package:fluxdo_render/src/flatten/soft_break.dart';

void main() {
  group('阅读态段尾换行转为底部留白(零合成字符)', () {
    testWidgets('列表项 lightbox 图片后双 <br> 不在图下拉出整张图片高度空白', (tester) async {
      const html = '''
<ol>
<li>第 1 项<br>
<div class="lightbox-wrapper"><a class="lightbox" href="https://example.com/orig.png"><img src="https://example.com/opt.png" width="300" height="300"></a></div><br>
<br>
</li>
<li>第 2 项</li>
</ol>
''';
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: SizedBox(
                width: 390,
                child: FluxdoRender(
                  cookedHtml: html,
                  baseTextStyle: const TextStyle(fontSize: 15, height: 1.5),
                  imageContentBuilder: (_, image, _) => SizedBox(
                    key: const ValueKey('lightbox_img'),
                    width: image.width ?? 300,
                    height: image.height ?? 300,
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final imgBottom =
          tester.getBottomLeft(find.byKey(const ValueKey('lightbox_img'))).dy;
      final richTexts = tester
          .renderObjectList<RenderParagraph>(find.byType(RichText))
          .toList();
      final item1Para = richTexts.firstWhere(
        (rp) => rp.text.toPlainText().contains('第 1 项'),
      );
      final item1Plain = item1Para.text.toPlainText();
      // 零合成字符、无尾随换行符
      expect(item1Plain, isNot(contains(kSoftBreakChar)));
      expect(item1Plain.endsWith('\n'), isFalse);

      final nextItemTop = richTexts
          .firstWhere((rp) => rp.text.toPlainText() == '2.')
          .localToGlobal(Offset.zero)
          .dy;
      final gap = nextItemTop - imgBottom;
      // 图下 padding(4) + 1 行正文空隙(22.5) + 列表项间距(8) ≈ 34.5dp，远小于图片自身 300dp。
      expect(gap, greaterThan(25));
      expect(gap, lessThan(50));
    });

    testWidgets('图片后 1 个与 2 个末尾 LineBreakRun 分别增加 1 行和 2 行正文留白',
        (tester) async {
      const style = TextStyle(fontSize: 15, height: 1.5);
      Widget buildCase(Key key, List<InlineNode> inlines) => SizedBox(
            width: 320,
            child: InlineSpanText(
              key: key,
              inlines: inlines,
              baseStyle: style,
              imageContentBuilder: (_, _, _) =>
                  const SizedBox(width: 300, height: 300),
            ),
          );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  buildCase(const ValueKey('br_0'), const [
                    TextRun('说明'),
                    LineBreakRun(),
                    ImageRun(src: 'x.png', width: 300, height: 300),
                  ]),
                  buildCase(const ValueKey('br_1'), const [
                    TextRun('说明'),
                    LineBreakRun(),
                    ImageRun(src: 'x.png', width: 300, height: 300),
                    LineBreakRun(),
                  ]),
                  buildCase(const ValueKey('br_2'), const [
                    TextRun('说明'),
                    LineBreakRun(),
                    ImageRun(src: 'x.png', width: 300, height: 300),
                    LineBreakRun(),
                    LineBreakRun(),
                  ]),
                ],
              ),
            ),
          ),
        ),
      );

      final h0 = tester.getSize(find.byKey(const ValueKey('br_0'))).height;
      final h1 = tester.getSize(find.byKey(const ValueKey('br_1'))).height;
      final h2 = tester.getSize(find.byKey(const ValueKey('br_2'))).height;
      expect(h1 - h0, closeTo(22.5, 1.0));
      expect(h2 - h0, closeTo(45.0, 1.0));
    });

    testWidgets('嵌套在 SizedRun/StrongRun 末尾的 LineBreakRun 按正文基准行高留白',
        (tester) async {
      const style = TextStyle(fontSize: 15, height: 1.5);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: const [
                  SizedBox(
                    width: 320,
                    child: InlineSpanText(
                      key: ValueKey('big_0'),
                      inlines: [
                        SizedRun(
                          scale: 4.0,
                          children: [
                            StrongRun(children: [TextRun('Big')]),
                          ],
                        ),
                      ],
                      baseStyle: style,
                    ),
                  ),
                  SizedBox(
                    width: 320,
                    child: InlineSpanText(
                      key: ValueKey('big_1'),
                      inlines: [
                        SizedRun(
                          scale: 4.0,
                          children: [
                            StrongRun(children: [TextRun('Big'), LineBreakRun()]),
                          ],
                        ),
                      ],
                      baseStyle: style,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );

      final h0 = tester.getSize(find.byKey(const ValueKey('big_0'))).height;
      final h1 = tester.getSize(find.byKey(const ValueKey('big_1'))).height;
      // 4 倍大字行高 ~90dp，段尾换行留白应是正文 1 行高(22.5dp)而非 90dp。
      expect(h1 - h0, closeTo(22.5, 1.0));
    });

    testWidgets('maxLines + ellipsis 下段尾 LineBreakRun 不触发省略号也不增高',
        (tester) async {
      const style = TextStyle(fontSize: 15, height: 1.5);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: const [
                SizedBox(
                  width: 320,
                  child: InlineSpanText(
                    key: ValueKey('clip_0'),
                    inlines: [TextRun('短标题')],
                    baseStyle: style,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                SizedBox(
                  width: 320,
                  child: InlineSpanText(
                    key: ValueKey('clip_1'),
                    inlines: [TextRun('短标题'), LineBreakRun()],
                    baseStyle: style,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
            ),
          ),
        ),
      );

      final h0 = tester.getSize(find.byKey(const ValueKey('clip_0'))).height;
      final h1 = tester.getSize(find.byKey(const ValueKey('clip_1'))).height;
      expect(h1, h0);
      final rp = tester.renderObject<RenderParagraph>(
        find.descendant(
          of: find.byKey(const ValueKey('clip_1')),
          matching: find.byType(RichText),
        ),
      );
      expect(rp.didExceedMaxLines, isFalse);
      expect(rp.text.toPlainText(), '短标题');
    });
  });

  group('编辑态段尾空行虚高裁剪(零合成字符)', () {
    const style = TextStyle(fontSize: 15, height: 1.5);
    const bigImg = ImageRun(src: 'x.png', width: 300, height: 300);

    testWidgets('图片原子后 Shift+Enter 裁剪虚高，继续输入文字高度零跳动', (tester) async {
      final emptyTrailing = TextBlock(
        id: 'e_0',
        content: EditableTextContent.fromInlines(const [
          bigImg,
          LineBreakRun(),
        ]),
      );
      final afterTyped = TextBlock(
        id: 'e_1',
        content: EditableTextContent.fromInlines(const [
          bigImg,
          LineBreakRun(),
          TextRun('a'),
        ]),
      );

      Widget buildBlock(Key key, TextBlock block) => SizedBox(
            width: 320,
            child: EditableParagraph(
              key: key,
              block: block,
              documentOrder: 0,
              baseStyle: style,
              imageContentBuilder: (_, _, _) =>
                  const SizedBox(width: 300, height: 300),
            ),
          );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  buildBlock(const ValueKey('edit_empty'), emptyTrailing),
                  buildBlock(const ValueKey('edit_typed'), afterTyped),
                ],
              ),
            ),
          ),
        ),
      );

      final hEmpty =
          tester.getSize(find.byKey(const ValueKey('edit_empty'))).height;
      final hTyped =
          tester.getSize(find.byKey(const ValueKey('edit_typed'))).height;
      // 裁剪后约 325dp（图片 ~302 + 单行 ~22.5），不再出现 604dp 的双倍图高。
      expect(hEmpty, lessThan(360));
      expect(hEmpty, closeTo(hTyped, 2.0));

      // 确认 RenderParagraph 中无任何合成零宽字符
      final rp = tester.renderObject<RenderParagraph>(
        find.descendant(
          of: find.byKey(const ValueKey('edit_empty')),
          matching: find.byType(RichText),
        ),
      );
      expect(
        rp.text.toPlainText(includePlaceholders: true),
        isNot(contains(kSoftBreakChar)),
      );
    });

    testWidgets('FluxdoEditor 中图片+软换行块后紧接文字块：无大块空白、点击命中互不干扰',
        (tester) async {
      final state = EditorState(
        blocks: [
          TextBlock(
            id: 'b0',
            content: EditableTextContent.fromInlines(const [
              bigImg,
              LineBreakRun(),
            ]),
          ),
          TextBlock(
            id: 'b1',
            content: EditableTextContent(text: '下一段正文'),
          ),
        ],
      );
      addTearDown(state.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 390,
              height: 600,
              child: FluxdoEditor(
                state: state,
                baseTextStyle: style,
                nodeFactory: NodeFactory(
                  imageContentBuilder: (_, _, _) => const SizedBox(
                    key: ValueKey('editor_img'),
                    width: 300,
                    height: 300,
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final imgBottom =
          tester.getBottomLeft(find.byKey(const ValueKey('editor_img'))).dy;
      final secondBlockRect = tester.getRect(find.text('下一段正文'));
      final gap = secondBlockRect.top - imgBottom;
      // 空尾行 1 行(~22.5) + 块间距，远小于 300dp 图片虚高。
      expect(gap, greaterThan(15));
      expect(gap, lessThan(60));

      // 点击空尾行区域 -> 光标落在 b0 末尾(offset=2)
      await tester.tapAt(Offset(secondBlockRect.left + 8, imgBottom + 10));
      await tester.pumpAndSettle();
      expect(
        state.selection,
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'b0', offset: 2),
        ),
      );

      // 点击下一块 -> 正常聚焦到 b1（不被 b0 隐藏的 RenderParagraph 拦截）
      await tester.tapAt(secondBlockRect.center);
      await tester.pumpAndSettle();
      expect(state.selection?.extent.blockId, 'b1');
    });

    testWidgets('段尾软换行后 Ctrl+← 回到当前段词首而非提前跨块', (tester) async {
      final state = EditorState(
        blocks: [
          TextBlock(id: 'b0', content: EditableTextContent(text: 'first')),
          TextBlock(
            id: 'b1',
            content: EditableTextContent(text: 'hello\n'),
          ),
        ],
      );
      addTearDown(state.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 390,
              height: 400,
              child: FluxdoEditor(state: state, baseTextStyle: style),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 聚焦到 b1 末尾（hello\n|）
      await tester.tap(find.textContaining('hello'));
      await tester.pumpAndSettle();
      state.updateSelection(
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'b1', offset: 6),
        ),
      );
      await tester.pump();

      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.arrowLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.arrowLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();

      expect(
        state.selection,
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'b1', offset: 0),
        ),
      );
    }, variant: TargetPlatformVariant.only(TargetPlatform.windows));
  });
}
