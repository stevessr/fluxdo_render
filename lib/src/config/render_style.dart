import 'package:flutter/foundation.dart' show mapEquals;
import 'package:material_ui/material_ui.dart';

/// 表格视觉风格。
enum FluxdoTableStyle {
  /// 极简横线（默认）：无外框与列竖线，仅以 1px 横线分隔。
  minimal,

  /// 卡片网格：圆角外框、灰底表头与通高列分隔竖线。
  card,
}

/// 表格列宽分配方式。
enum FluxdoTableWidthMode {
  /// 自适应（默认）：按浏览器 `table-layout: auto` 根据内容与视口分配列宽。
  auto,

  /// 固定限宽：单列限制在紧凑宽度范围内，超宽时横向滚动。
  fixed,
}

/// 渲染引擎的排版风格：标题字体、引用块外观、表格风格等随宿主主题变化的版式。
///
/// 宿主通过 `ThemeData.extensions` 注入；未注入时取默认值，外观与引入
/// 本类之前一致。子包只依赖 Flutter，不感知宿主的主题系统。
@immutable
class FluxdoRenderStyle extends ThemeExtension<FluxdoRenderStyle> {
  const FluxdoRenderStyle({
    this.fontWeightAxisMap,
    this.headingFontWeightAxisMap,
    this.headingFontFamily,
    this.headingFontFamilyFallback,
    this.quoteBackground = true,
    this.quoteBarWidth = 3.0,
    this.tableStyle = FluxdoTableStyle.minimal,
    this.tableWidthMode = FluxdoTableWidthMode.auto,
    this.tableScrollPhysics,
  });

  static const FluxdoRenderStyle standard = FluxdoRenderStyle();

  /// 正文字族逻辑字重到可变字体 wght 轴的锚点。主题注入后应保持映射内容不变。
  final Map<int, double>? fontWeightAxisMap;

  /// 独立标题字族（[headingFontFamily] 非空时）的 wght 轴锚点；null 表示使用标准字重。
  final Map<int, double>? headingFontWeightAxisMap;

  /// 映射显式字重，保留调用方指定的轴；锚点之间线性插值，两端取最近值。
  /// 当样式已使用独立 [headingFontFamily] 或 [useHeadingAxis] 为 true 时，
  /// 按 [headingFontWeightAxisMap] 校准（null 表示保留标准字重）。
  TextStyle applyFontWeight(TextStyle style, {bool useHeadingAxis = false}) {
    final isHeading =
        useHeadingAxis ||
        (headingFontFamily != null && style.fontFamily == headingFontFamily);
    return _applyWeightMap(
      style,
      isHeading ? headingFontWeightAxisMap : fontWeightAxisMap,
    );
  }

  static TextStyle _applyWeightMap(
    TextStyle style,
    Map<int, double>? anchors,
  ) {
    if (anchors == null ||
        anchors.isEmpty ||
        (style.fontVariations?.any((variation) => variation.axis == 'wght') ??
            false)) {
      return style;
    }
    final weight = style.fontWeight ?? FontWeight.w400;
    final value = weight.value;
    var axis = anchors[value];
    if (axis == null) {
      int? lower;
      int? upper;
      for (final key in anchors.keys) {
        if (key < value && (lower == null || key > lower)) lower = key;
        if (key > value && (upper == null || key < upper)) upper = key;
      }
      if (lower == null || upper == null) {
        axis = anchors[(lower ?? upper)!]!;
      } else {
        final t = (value - lower) / (upper - lower);
        axis = anchors[lower]! + (anchors[upper]! - anchors[lower]!) * t;
      }
    }
    return style.copyWith(
      fontVariations: [...?style.fontVariations, FontVariation.weight(axis)],
      // 仅在轴值明显较低时抑制合成粗体，其余保留回退字体的语义字重。
      fontWeight: value >= 600 && value - axis >= 200
          ? FontWeight.w400
          : style.fontWeight,
    );
  }

  /// 正文标题（h1–h6）字体，null 跟随正文。
  final String? headingFontFamily;

  /// 标题字体的回退链（补标题字体缺的字），null 跟随正文。
  final List<String>? headingFontFamilyFallback;

  /// 引用块是否带浅色底；关闭时只留左侧竖条。
  final bool quoteBackground;

  /// 引用块左侧竖条宽度。
  final double quoteBarWidth;

  /// 表格视觉风格。
  final FluxdoTableStyle tableStyle;

  /// 表格列宽分配方式。
  final FluxdoTableWidthMode tableWidthMode;

  /// 宿主的表格横向滚动策略。未提供时沿用平台默认手势和惯性。
  final ScrollPhysics? tableScrollPhysics;

  /// [theme] 注入的排版风格，未注入时为 [standard]。
  static FluxdoRenderStyle of(ThemeData theme) =>
      theme.extension<FluxdoRenderStyle>() ?? standard;

  /// 给标题样式套上标题字体，独立字族时按 [headingFontWeightAxisMap] 校准。
  TextStyle applyHeading(TextStyle style) {
    final family = headingFontFamily;
    if (family == null) return applyFontWeight(style);
    return _applyWeightMap(
      style.copyWith(
        fontFamily: family,
        fontFamilyFallback: [
          ...?headingFontFamilyFallback,
          ?style.fontFamily,
          ...?style.fontFamilyFallback,
        ],
      ),
      headingFontWeightAxisMap,
    );
  }

  @override
  FluxdoRenderStyle copyWith({
    Map<int, double>? fontWeightAxisMap,
    Map<int, double>? headingFontWeightAxisMap,
    String? headingFontFamily,
    List<String>? headingFontFamilyFallback,
    bool? quoteBackground,
    double? quoteBarWidth,
    FluxdoTableStyle? tableStyle,
    FluxdoTableWidthMode? tableWidthMode,
    ScrollPhysics? tableScrollPhysics,
  }) => FluxdoRenderStyle(
    fontWeightAxisMap: fontWeightAxisMap ?? this.fontWeightAxisMap,
    headingFontWeightAxisMap:
        headingFontWeightAxisMap ?? this.headingFontWeightAxisMap,
    headingFontFamily: headingFontFamily ?? this.headingFontFamily,
    headingFontFamilyFallback:
        headingFontFamilyFallback ?? this.headingFontFamilyFallback,
    quoteBackground: quoteBackground ?? this.quoteBackground,
    quoteBarWidth: quoteBarWidth ?? this.quoteBarWidth,
    tableStyle: tableStyle ?? this.tableStyle,
    tableWidthMode: tableWidthMode ?? this.tableWidthMode,
    tableScrollPhysics: tableScrollPhysics ?? this.tableScrollPhysics,
  );

  /// 版式是离散选择，主题切换时整体换档。
  @override
  FluxdoRenderStyle lerp(covariant FluxdoRenderStyle? other, double t) =>
      other == null || t < 0.5 ? this : other;

  @override
  bool operator ==(Object other) =>
      other is FluxdoRenderStyle &&
      mapEquals(fontWeightAxisMap, other.fontWeightAxisMap) &&
      mapEquals(headingFontWeightAxisMap, other.headingFontWeightAxisMap) &&
      other.headingFontFamily == headingFontFamily &&
      _listEquals(other.headingFontFamilyFallback, headingFontFamilyFallback) &&
      other.quoteBackground == quoteBackground &&
      other.quoteBarWidth == quoteBarWidth &&
      other.tableStyle == tableStyle &&
      other.tableWidthMode == tableWidthMode &&
      other.tableScrollPhysics == tableScrollPhysics;

  @override
  int get hashCode => Object.hash(
    fontWeightAxisMapHash(fontWeightAxisMap),
    fontWeightAxisMapHash(headingFontWeightAxisMap),
    headingFontFamily,
    headingFontFamilyFallback == null
        ? null
        : Object.hashAll(headingFontFamilyFallback!),
    quoteBackground,
    quoteBarWidth,
    tableStyle,
    tableWidthMode,
    tableScrollPhysics,
  );

  static bool _listEquals(List<String>? a, List<String>? b) {
    if (identical(a, b)) return true;
    if (a == null || b == null || a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }
}

/// 主题和文字缓存共用按内容、与锚点顺序无关的哈希。
int? fontWeightAxisMapHash(Map<int, double>? map) => map == null
    ? null
    : Object.hashAllUnordered(
        map.entries.map((e) => Object.hash(e.key, e.value)),
      );
