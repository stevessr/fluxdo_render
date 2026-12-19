import 'package:material_ui/material_ui.dart';

/// 按正文容器的实际可用宽度选择排版档位。
enum FluxdoTypographyTier { compact, regular, expanded }

@immutable
class FluxdoTypographySpec {
  const FluxdoTypographySpec._({
    required this.tier,
    required this.baseFontSize,
    required this.bodyLineHeight,
    required this.headingScales,
    required double listIndentEm,
    required this.nestedListIndentEm,
    required this.listMarkerGapEm,
  }) : _listIndentEm = listIndentEm;

  static const compact = FluxdoTypographySpec._(
    tier: FluxdoTypographyTier.compact,
    baseFontSize: 15.0,
    bodyLineHeight: 1.60,
    headingScales: [1.42, 1.26, 1.14, 1.04, 0.96, 0.90],
    listIndentEm: 1.45,
    nestedListIndentEm: 1.20,
    listMarkerGapEm: 0.50,
  );

  static const regular = FluxdoTypographySpec._(
    tier: FluxdoTypographyTier.regular,
    baseFontSize: 15.5,
    bodyLineHeight: 1.64,
    headingScales: [1.48, 1.30, 1.16, 1.05, 0.97, 0.91],
    listIndentEm: 1.60,
    nestedListIndentEm: 1.35,
    listMarkerGapEm: 0.50,
  );

  static const expanded = FluxdoTypographySpec._(
    tier: FluxdoTypographyTier.expanded,
    baseFontSize: 16.0,
    bodyLineHeight: 1.68,
    headingScales: [1.52, 1.32, 1.16, 1.05, 0.97, 0.92],
    listIndentEm: 1.75,
    nestedListIndentEm: 1.45,
    listMarkerGapEm: 0.55,
  );

  static FluxdoTypographySpec forWidth(double width) {
    if (!width.isFinite || width < 560) return compact;
    return width < 760 ? regular : expanded;
  }

  final FluxdoTypographyTier tier;
  final double baseFontSize;
  final double bodyLineHeight;
  final List<double> headingScales;
  final double _listIndentEm;
  final double nestedListIndentEm;
  final double listMarkerGapEm;

  double listIndentEm(int depth) =>
      depth < 2 ? _listIndentEm : nestedListIndentEm;

  /// 编辑器把嵌套列表展开为独立项，需要累加各层阅读态缩进。
  double cumulativeListIndentEm(int depth) {
    var indent = 0.0;
    for (var level = 0; level <= depth; level++) {
      indent += listIndentEm(level);
    }
    return indent;
  }

  static const bodyWeight = FontWeight.w400;
  static const emphasisWeight = FontWeight.w600;
  static const headingLineHeights = [1.32, 1.35, 1.38, 1.42, 1.45, 1.45];
  static const headingLetterSpacings = [-0.2, -0.15, 0.0, 0.0, 0.0, 0.15];
  static const headingTopMarginEm = [1.50, 1.35, 1.15, 1.00, 0.90, 0.85];
  static const headingBottomMarginEm = [0.55, 0.50, 0.42, 0.35, 0.30, 0.25];
  static const consecutiveHeadingTopMarginEm = 0.50;

  static const paragraphSpacingEm = 0.75;
  static const compactParagraphSpacingEm = 0.55;
  static const paragraphToListSpacingEm = 0.55;
  static const listToParagraphSpacingEm = 0.85;
  static const blockContainerSpacingEm = 0.85;
  static const horizontalRuleSpacingEm = 1.00;
  static const listItemSpacingEm = 0.35;
  static const listMarkerDotScale = 0.30;

  /// 保留调用方明确提供的字号、行高、字距和基线分布。
  TextStyle resolveBodyStyle(TextStyle base) => base.copyWith(
    fontSize: base.fontSize ?? baseFontSize,
    fontWeight: base.fontWeight ?? bodyWeight,
    letterSpacing: base.letterSpacing ?? 0.0,
    leadingDistribution:
        base.leadingDistribution ?? TextLeadingDistribution.even,
    height: base.height ?? bodyLineHeight,
  );

  /// 默认沿用主题正文的字族与颜色，排版参数由档位决定。
  TextStyle resolveThemedBodyStyle(ThemeData theme, {TextStyle? baseStyle}) {
    final themed = theme.textTheme.bodyMedium;
    final defaults = (themed ?? const TextStyle()).copyWith(
      fontSize: baseFontSize,
      height: bodyLineHeight,
      letterSpacing: 0.0,
      fontWeight: bodyWeight,
      leadingDistribution: TextLeadingDistribution.even,
    );
    return resolveBodyStyle(
      identical(baseStyle, themed) ? defaults : defaults.merge(baseStyle),
    );
  }

  TextStyle headingStyleFor(
    TextStyle base,
    int level, {
    ColorScheme? colorScheme,
  }) {
    final index = level - 1;
    return resolveBodyStyle(base).copyWith(
      fontSize: (base.fontSize ?? baseFontSize) * headingScales[index],
      fontWeight: emphasisWeight,
      height: headingLineHeights[index],
      letterSpacing: headingLetterSpacings[index],
      color: base.color ?? colorScheme?.onSurface,
    );
  }
}

/// 由宿主按正文栏的实际宽度提供排版档位。
class FluxdoTypographyScope extends InheritedWidget {
  const FluxdoTypographyScope({
    super.key,
    required this.spec,
    required super.child,
  });

  final FluxdoTypographySpec spec;

  static FluxdoTypographySpec? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<FluxdoTypographyScope>()?.spec;

  @override
  bool updateShouldNotify(FluxdoTypographyScope oldWidget) =>
      spec != oldWidget.spec;
}
