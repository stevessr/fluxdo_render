import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdo_render/fluxdo_render.dart';
import 'package:fluxdo_render/src/editor/model/island_inline_serializer.dart';

void main() {
  final parser = ParagraphParser();
  const href = 'https://example.com/%F0%9F%A7%A7/card?x=1&y=2';
  const encodedHref = 'https://example.com/%F0%9F%A7%A7/card?x=1&amp;y=2';
  const picture =
      '<picture><source srcset="card.svg 1x, card@2x.svg 2x">'
      '<img width="300" height="400" alt="红包"></picture>';

  for (final (name, wrap) in <(String, String Function(String))>[
    ('网格', (body) => '<div class="d-image-grid">$body</div>'),
    (
      '轮播',
      (body) => '<div class="d-image-grid" data-mode="carousel">$body</div>',
    ),
    ('figure', (body) => '<figure>$body<figcaption>说明</figcaption></figure>'),
  ]) {
    for (final content in [picture, '<img src="photo.png" alt="普通图片">']) {
      test('$name 保留普通链接、原始图片地址和序号', () {
        final nodes = parser.parse(
          '<p><img src="before.png"></p>'
          '${wrap('<a href="  $encodedHref  "><span>$content</span></a>')}'
          '<p><img src="after.png"></p>',
          imageIndexStart: 4,
        );
        final images = collectImageRuns(nodes);
        expect(images.map((image) => image.indexInPost), [4, 5, 6]);
        final image = images[1];
        expect(image.linkHref, href);
        expect(image.lightboxUrl, isNull);
        expect(image.src, content == picture ? 'card.svg' : 'photo.png');
        expect(image.copyWith(alt: '新说明').linkHref, href);
        expect(image.withLightboxMeta(filename: '文件名').linkHref, href);
        expect(serializeImageRun(image), endsWith(']($href)'));
        if (content == picture) {
          expect(image.width, 300);
          expect(image.height, 400);
          expect(image.srcset.map((candidate) => candidate.scale), [1, 2]);
        }
      });
    }

    test('$name 的 lightbox、空链接和裸图不变成普通链接', () {
      final nodes = parser.parse(
        wrap(
          '<a class="lightbox" href="full.jpg"><img src="thumb.jpg"></a>'
          '<a href="  ">$picture</a><img src="bare.jpg">',
        ),
      );
      final images = collectImageRuns(nodes);
      expect(images, hasLength(3));
      expect(images.map((image) => image.linkHref), everyElement(isNull));
      expect(collectLightboxImageRuns(nodes).single.lightboxUrl, 'full.jpg');
    });
  }

  test('原有行内 LinkRun 的图片序列化不重复嵌套链接', () {
    final node =
        parser.parse('<p><a href="/target">$picture</a></p>').single
            as ParagraphNode;
    expect(collectImageRuns([node]).single.linkHref, isNull);
    expect(
      serializeIslandInlines(node.inlines),
      '[![红包|300x400](card.svg)](/target)',
    );
  });

  test('图片链接变化参与节点比较，避免内容缓存沿用旧地址', () {
    const first = ImageRun(src: 'card.svg', linkHref: '/first');
    const second = ImageRun(src: 'card.svg', linkHref: '/second');
    expect(first, isNot(second));
    expect({first, second}, hasLength(2));
  });
}
