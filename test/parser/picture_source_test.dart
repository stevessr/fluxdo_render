import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdo_render/fluxdo_render.dart';

void main() {
  final parser = ParagraphParser();
  const source = 'https://cards.test/live.svg';
  const fallback = 'https://cdn.test/upload-snapshot.svg';
  const picture =
      '<picture><source type="image/svg+xml" srcset="$source 1x">'
      '<img src="$fallback" srcset="$fallback 1x, https://cdn.test/large.svg 2x" '
      'alt="红包卡片" width="300" height="409" data-base62-sha1="snapshotHash"></picture>';

  for (final (name, wrap) in <(String, String Function(String))>[
    ('块级', (html) => html),
    ('段落', (html) => '<p>$html</p>'),
    ('链接', (html) => '<a href="/card">$html</a>'),
    ('figure', (html) => '<figure>$html</figure>'),
    (
      '网格',
      (html) => '<div class="d-image-grid"><a href="/card">$html</a></div>',
    ),
    (
      '轮播',
      (html) =>
          '<div class="d-image-grid" data-mode="carousel"><a href="/card">$html</a></div>',
    ),
  ]) {
    test('$name 优先动态 SVG source，保留尺寸说明，不混入快照的 srcset 和 hash', () {
      final image = collectImageRuns(parser.parse(wrap(picture))).single;
      expect(image.src, source);
      expect(image.srcset.single.url, source);
      expect(image.alt, '红包卡片');
      expect(image.width, 300);
      expect(image.height, 409);
      expect(image.base62Sha1, isNull);
    });
  }

  test('SVG 按 MIME 类型识别，支持无扩展名和空 source 后的有效来源', () {
    final image = collectImageRuns(
      parser.parse(
        '<picture>'
        '<source type="image/svg+xml" srcset=" ">'
        '<source type="image/svg+xml" srcset="https://cards.test/live 1x">'
        '<img src="$fallback"></picture>',
      ),
    ).single;
    expect(image.src, 'https://cards.test/live');
  });

  test('无 type 的 SVG 后缀也可选择，带 media 的来源不被无条件选中', () {
    final images = collectImageRuns(
      parser.parse(
        '<picture>'
        '<source type="image/svg+xml" media="(prefers-color-scheme: dark)" srcset="dark.svg">'
        '<source srcset="$source?v=1 1x"><img src="$fallback"></picture>'
        '<picture><source type="image/svg+xml" media="(min-width: 900px)" srcset="wide.svg">'
        '<img src="$fallback"></picture>',
      ),
    );
    expect(images.map((image) => image.src), ['$source?v=1', fallback]);
  });
}
