import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdo_render/fluxdo_render.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  const target = 'https://hb.lafi.sh/%F0%9F%A7%A7/card';
  const card =
      '<a href="$target"><picture>'
      '<source type="image/svg+xml" srcset="$target/card.svg 1x">'
      '<img width="90" height="120" alt="红包"></picture></a>';
  final examples = <String, String>{
    '段落': '<p>$card</p>',
    '单图网格': '<div class="d-image-grid">$card</div>',
    '多图网格': '<div class="d-image-grid">$card$card</div>',
    '轮播回退': '<div class="d-image-grid" data-mode="carousel">$card</div>',
    'figure': '<figure>$card<figcaption>红包</figcaption></figure>',
    '列表': '<ul><li>$card</li></ul>',
    '表格': '<table><tr><td>$card</td></tr></table>',
    '引用': '<blockquote><p>$card</p></blockquote>',
  };

  for (final entry in examples.entries) {
    testWidgets('${entry.key} 图片点击保留外层链接并跟随当前回调', (tester) async {
      final opened = <String>[];
      Widget host(String owner) => MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 240,
            child: FluxdoRender(
              cookedHtml: entry.value,
              linkHandler: (_, href) => opened.add('$owner:$href'),
              imageContentBuilder: (context, image, _) => ContentTapTarget(
                onTap: ImageLinkScope.maybeOf(context),
                behavior: HitTestBehavior.opaque,
                child: SizedBox(
                  key: ValueKey(image.indexInPost),
                  width: image.width,
                  height: image.height,
                  child: const ColoredBox(color: Colors.blue),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.pumpWidget(host('old'));
      for (final kind in [PointerDeviceKind.touch, PointerDeviceKind.mouse]) {
        await tester.tap(find.byKey(const ValueKey(0)), kind: kind);
        await tester.pump(const Duration(milliseconds: 400));
      }
      await tester.pumpWidget(host('new'));
      await tester.tap(find.byKey(const ValueKey(0)));
      expect(opened, ['old:$target', 'old:$target', 'new:$target']);
      expect(tester.takeException(), isNull);
    });
  }
}
