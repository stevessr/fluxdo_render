import 'package:material_ui/material_ui.dart';

import '../config/typography_spec.dart';

/// 编辑端与阅读端共同使用标题字号、行高和字重。
TextStyle headingStyleFor(
  TextStyle base,
  int level, {
  FluxdoTypographySpec typographySpec = FluxdoTypographySpec.compact,
  ColorScheme? colorScheme,
}) => typographySpec.headingStyleFor(base, level, colorScheme: colorScheme);
