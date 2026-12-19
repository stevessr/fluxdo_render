import 'package:flutter/painting.dart';

import '../node/node.dart';

/// 提取表格单元格的纯文本内容（递归遍历块级与行内节点）。
///
/// [normalizeEmojiToChar] 为 true 时将 [EmojiRun] 记为单个全角字，供列宽采样使用；
/// 为 false 时保留 `:name:` 形式，供全屏表格排序、搜索与导出使用。
String extractTableCellPlainText(
  TableCellData cell, {
  bool normalizeEmojiToChar = false,
}) {
  final buf = StringBuffer();
  void scanInlines(List<InlineNode> nodes) {
    for (final n in nodes) {
      switch (n) {
        case TextRun(:final text):
          buf.write(text);
        case EmRun(:final children):
        case StrongRun(:final children):
        case StyledRun(:final children):
        case ColoredRun(:final children):
        case SizedRun(:final children):
        case LinkRun(:final children):
        case SpoilerRun(:final children):
          scanInlines(children);
        case InlineCodeRun(:final text):
          buf.write(text);
        case MentionRun(:final username):
          buf.write('@$username');
        case EmojiRun(:final name):
          if (normalizeEmojiToChar) {
            // Emoji 实际渲染为单枚方形图标(约 1.2em)，用单全角字占位，
            // 避免 `:white_check_mark:` 这类长短码按 ASCII 长度错误撑宽列宽。
            buf.write('汉');
          } else if (name.isNotEmpty) {
            buf.write(':$name:');
          }
        case ChecklistRun(:final markdown):
          buf.write(normalizeEmojiToChar ? '汉' : markdown);
        case LocalDateRun(:final fallbackText):
          buf.write(fallbackText);
        case ClickCountRun(:final count):
          buf.write(count);
        case MathInlineRun(:final latex):
          buf.write(r'$' + latex + r'$');
        case LineBreakRun():
          buf.write('\n');
        case ImageRun() || FootnoteRefRun():
          break;
      }
    }
  }

  void scanBlock(BlockNode b) {
    if (buf.isNotEmpty) buf.write('\n');
    switch (b) {
      case ParagraphNode(:final inlines):
      case HeadingNode(:final inlines):
        scanInlines(inlines);
      case ListNode(:final items):
        for (var i = 0; i < items.length; i++) {
          if (i > 0) buf.write('\n');
          scanInlines(items[i].inlines);
        }
      case BlockquoteNode(:final children):
      case QuoteCardNode(:final children):
      case SpoilerBlockNode(:final children):
      case DetailsNode(:final children):
      case CalloutNode(:final children):
        for (final c in children) {
          scanBlock(c);
        }
      case CodeBlockNode(:final code):
        buf.write(code);
      case _:
        break;
    }
  }

  for (final c in cell.children) {
    scanBlock(c);
  }
  return buf.toString().trim();
}

const double _kTableEmptyColWidth = 16;
const double _kTableCellHorizontalInset = 8;
const double _kTableHeaderTopPadding = 6;
const double _kTableHeaderBottomPadding = 10;
const double _kTableHeaderOnlyVerticalPadding = 4;
const double _kTableBodyVerticalPadding = 10;
const double _kTableCardCellPadding = 8;
const double _kTableFixedMinColWidth = 60;
const double _kTableFixedMaxColWidth = 200;

const _kTableSampleRows = 30;

/// 各分段和空闲预热共享原表的列宽采样。仅保存数值，不持有页面、组件或交互回调。
class TableColumnLayout {
  TableColumnLayout._(
    this._style,
    this._headerStyle,
    this._scaler,
    int count,
    bool isFixedWidth,
  ) : _min = isFixedWidth ? null : List.filled(count, 0),
      _max = List.filled(count, 0);

  static final _cache = Expando<TableColumnLayout>('tableColumnMetrics');
  final TextStyle _style;
  final TextStyle _headerStyle;
  final TextScaler _scaler;
  // 固定限宽只依赖最大内容宽度，跳过分词和额外的最小宽度排版。
  final List<double>? _min;
  final List<double> _max;
  int _row = 0;
  int _column = 0;
  bool _done = false;
  (double?, bool)? _widthKey;
  List<double>? _widths;

  /// 空闲预算耗尽时保留已测列，挂载时只补剩余部分。
  static TableColumnLayout measure(
    TableNode table,
    TextStyle style,
    TextStyle headerStyle,
    TextScaler scaler, {
    bool isFixedWidth = false,
    bool Function()? shouldYield,
  }) {
    final node = table.wholeTable;
    var layout = _cache[node];
    if (layout == null ||
        (layout._min == null) != isFixedWidth ||
        layout._style != style ||
        layout._headerStyle != headerStyle ||
        layout._scaler != scaler) {
      layout = TableColumnLayout._(
        style,
        headerStyle,
        scaler,
        node.columnCount,
        isFixedWidth,
      );
      _cache[node] = layout;
    }
    if (!layout._done) layout._sample(node, shouldYield);
    return layout;
  }

  bool get isComplete => _done;

  void _sample(TableNode node, bool Function()? shouldYield) {
    final minimums = _min;
    final limit = node.rows.length.clamp(0, _kTableSampleRows);
    // 表头和正文分开复用相同文本、词和汉字的测量，只在本次采样内持有字符串。
    final samples = <(bool, String), double>{};
    double measureText(bool header, String text) {
      final key = (header, text);
      final cached = samples[key];
      if (cached != null) return cached;
      final painter = TextPainter(
        text: TextSpan(text: text, style: header ? _headerStyle : _style),
        textDirection: TextDirection.ltr,
        textScaler: _scaler,
      )..layout();
      final width = painter.maxIntrinsicWidth;
      painter.dispose();
      return samples[key] = width;
    }

    for (; _row < limit; _row++) {
      final row = node.rows[_row];
      for (; _column < row.length && _column < node.columnCount; _column++) {
        if (shouldYield?.call() ?? false) return;
        // 不计内边距也已达到上限时，本列后续行不会再影响固定列宽。
        if (minimums == null && _max[_column] >= _kTableFixedMaxColWidth) {
          continue;
        }
        final cell = row[_column];
        final text = _cellText(cell);
        final imageWidth = _cellMaxImageWidth(cell) ?? 0;
        var min = imageWidth;
        var max = imageWidth;
        if (text.isNotEmpty) {
          final header = cell.isHeader || (node.hasHeader && _row == 0);
          final maxW = measureText(header, text);
          if (minimums != null) {
            final minW = _measureBrowserMinContentWidth(
              text,
              header,
              measureText,
              maxW,
            );
            if (minW > min) min = minW;
          }
          if (maxW > max) max = maxW;
        }
        if (minimums != null && min > minimums[_column]) {
          minimums[_column] = min;
        }
        if (max > _max[_column]) _max[_column] = max;
      }
      _column = 0;
    }
    _done = true;
  }

  List<double> widthsFor(double? availableWidth, {required bool isCard}) {
    assert(_done);
    final key = (_min == null ? null : availableWidth, isCard);
    if (key == _widthKey) return _widths!;
    final widths = _resolve(availableWidth, isCard);
    _widthKey = key;
    return _widths = List.unmodifiable(widths);
  }

  List<double> _resolve(double? availableWidth, bool isCard) {
    final count = _max.length;
    final minimums = _min;
    if (minimums == null) {
      return [
        for (var col = 0; col < count; col++)
          (_max[col] + _cellHorizontalPadding(col, count, isCard: isCard))
              .clamp(_kTableFixedMinColWidth, _kTableFixedMaxColWidth),
      ];
    }
    final minWidths = List<double>.filled(count, 0);
    final maxWidths = List<double>.filled(count, 0);
    for (var col = 0; col < count; col++) {
      final pad = _cellHorizontalPadding(col, count, isCard: isCard);
      final minW = minimums[col] > 0
          ? minimums[col] + pad
          : (pad > _kTableEmptyColWidth ? pad : _kTableEmptyColWidth);
      final maxW = _max[col] > 0 ? _max[col] + pad : minW;
      minWidths[col] = minW;
      maxWidths[col] = maxW < minW ? minW : maxW;
    }

    final inner = availableWidth == null
        ? null
        : (availableWidth - (isCard ? tableBorderWidth * 2 : 0)).clamp(
            0.0,
            double.infinity,
          );
    return _resolveColumnWidths(minWidths, maxWidths, inner);
  }

  static const double tableBorderWidth = 1;
  static double _cellHorizontalPadding(
    int col,
    int columnCount, {
    required bool isCard,
  }) {
    if (isCard) return _kTableCardCellPadding * 2;
    if (columnCount <= 1) return 0;
    final left = col == 0 ? 0.0 : _kTableCellHorizontalInset;
    final right = col == columnCount - 1 ? 0.0 : _kTableCellHorizontalInset;
    return left + right;
  }

  static EdgeInsets cellPadding({
    required int col,
    required int columnCount,
    required bool isCard,
    required bool isHeader,
    required bool hasBody,
  }) {
    if (isCard) {
      return const EdgeInsets.all(_kTableCardCellPadding);
    }
    final left = col == 0 ? 0.0 : _kTableCellHorizontalInset;
    final right = col == columnCount - 1 ? 0.0 : _kTableCellHorizontalInset;
    if (isHeader) {
      if (!hasBody) {
        return EdgeInsets.fromLTRB(
          left,
          _kTableHeaderOnlyVerticalPadding,
          right,
          _kTableHeaderOnlyVerticalPadding,
        );
      }
      return EdgeInsets.fromLTRB(
        left,
        _kTableHeaderTopPadding,
        right,
        _kTableHeaderBottomPadding,
      );
    }
    return EdgeInsets.fromLTRB(
      left,
      _kTableBodyVerticalPadding,
      right,
      _kTableBodyVerticalPadding,
    );
  }

  /// 按浏览器 UAX#14 断行语义测量单元格文本的真实 `min-content` 宽度。
  ///
  /// 不能直接信任 `TextPainter.minIntrinsicWidth`：Skia SkParagraph 在纯中文、
  /// 无标点/空格的长句（如「只能由管理员手动晋升」或 30 字纯汉字）上会把整句
  /// 当作单个不可断词，返回整句全宽而非单字宽，导致整列把其它列全部挤出屏幕。
  ///
  /// 这里按浏览器软断点（空白、CJK/全角字符、`/` 与 `-` 后）拆出最长不可断
  /// 非 CJK 词，与单个 CJK 字宽取最大值，并受 [maxContentWidth] 封顶。
  static double _measureBrowserMinContentWidth(
    String text,
    bool header,
    double Function(bool, String) measureText,
    double maxContentWidth,
  ) {
    var hasCjk = false;
    var bestStart = -1;
    var bestLen = 0;
    var runStart = -1;

    void finishRun(int end) {
      if (runStart < 0) return;
      final len = end - runStart;
      if (len > bestLen) {
        bestStart = runStart;
        bestLen = len;
      }
      runStart = -1;
    }

    for (var i = 0; i < text.length; i++) {
      final c = text.codeUnitAt(i);
      if (c <= 0x20 || c == 0x00A0 || c == 0x3000) {
        finishRun(i);
      } else if (c >= 0x2E80) {
        // CJK 汉字/假名/韩文/全角标点可自由折行，单独按单字宽计量。
        hasCjk = true;
        finishRun(i);
      } else if (c == 0x2F /* / */ || c == 0x2D /* - */ ) {
        // 浏览器允许在 `/` 与 `-` 后折行（符号留在前段末尾）。
        if (runStart < 0) runStart = i;
        finishRun(i + 1);
      } else {
        if (runStart < 0) runStart = i;
      }
    }
    finishRun(text.length);
    // 数字或不可断的整词已经按同一份样式和缩放量测过全宽。
    if (bestStart == 0 && bestLen == text.length) return maxContentWidth;

    var minW = hasCjk ? measureText(header, '汉') : 0.0;
    if (bestStart >= 0 && bestLen > 0) {
      final token = text.substring(bestStart, bestStart + bestLen);
      final tokenWidth = measureText(header, token);
      if (tokenWidth > minW) minW = tokenWidth;
    }
    if (minW == 0 && maxContentWidth > 0) {
      return maxContentWidth;
    }
    return minW < maxContentWidth ? minW : maxContentWidth;
  }

  /// 纯浏览器 CSS `table-layout: auto` 列宽分配:
  /// 1. 无界约束或 `sum(max) <= W`:直接按 `maxWidths` 紧凑展示;
  /// 2. `sum(min) >= W`:按 `minWidths` 撑开,由外层横向滚动容器承载;
  /// 3. `sum(min) < W < sum(max)`:总宽锁定为 `W`,按 `(max - min)` 比例分配余量,
  ///    数学上严格满足 `min[i] <= width[i] <= max[i]` 且总宽精确等于 `W`。
  static List<double> _resolveColumnWidths(
    List<double> minWidths,
    List<double> maxWidths,
    double? maxAvailableWidth,
  ) {
    final count = maxWidths.length;
    if (count == 0 ||
        maxAvailableWidth == null ||
        !maxAvailableWidth.isFinite) {
      return List<double>.of(maxWidths);
    }

    var minTotal = 0.0;
    var maxTotal = 0.0;
    for (var i = 0; i < count; i++) {
      minTotal += minWidths[i];
      maxTotal += maxWidths[i];
    }
    if (maxTotal <= maxAvailableWidth) {
      return List<double>.of(maxWidths);
    }
    if (minTotal >= maxAvailableWidth) {
      return List<double>.of(minWidths);
    }

    final totalFlex = maxTotal - minTotal;
    final ratio = (maxAvailableWidth - minTotal) / totalFlex;
    final widths = List<double>.generate(
      count,
      (i) => minWidths[i] + (maxWidths[i] - minWidths[i]) * ratio,
    );

    // 消除浮点累积误差,避免总宽超出视口亚像素触发无意义横滑或右缘渐隐。
    var resolvedTotal = 0.0;
    var widestFlex = -1;
    for (var i = 0; i < count; i++) {
      resolvedTotal += widths[i];
      if (widths[i] > minWidths[i] &&
          (widestFlex < 0 || widths[i] > widths[widestFlex])) {
        widestFlex = i;
      }
    }
    if (resolvedTotal > maxAvailableWidth && widestFlex >= 0) {
      widths[widestFlex] =
          (widths[widestFlex] - (resolvedTotal - maxAvailableWidth)).clamp(
            minWidths[widestFlex],
            double.infinity,
          );
    }
    return widths;
  }

  /// cell 内图片声明的显示宽(`<img width>`)最大值,用于列宽采样。
  /// 无图片或未声明宽度返回 null;递归范围与 [_cellText] 一致。
  static double? _cellMaxImageWidth(TableCellData cell) {
    double? maxW;
    void visit(double? w) {
      if (w != null && w > 0 && (maxW == null || w > maxW!)) maxW = w;
    }

    void scanInlines(List<InlineNode> nodes) {
      for (final n in nodes) {
        switch (n) {
          case ImageRun(:final width):
            visit(width);
          case EmRun(:final children):
          case StrongRun(:final children):
          case StyledRun(:final children):
          case ColoredRun(:final children):
          case SizedRun(:final children):
          case LinkRun(:final children):
          case SpoilerRun(:final children):
            scanInlines(children);
          default:
            break;
        }
      }
    }

    void scanBlock(BlockNode b) {
      switch (b) {
        case ParagraphNode(:final inlines):
        case HeadingNode(:final inlines):
          scanInlines(inlines);
        case ListNode(:final items):
          for (final item in items) {
            scanInlines(item.inlines);
          }
        case BlockquoteNode(:final children):
        case QuoteCardNode(:final children):
        case SpoilerBlockNode(:final children):
        case DetailsNode(:final children):
        case CalloutNode(:final children):
          for (final c in children) {
            scanBlock(c);
          }
        case ImageGridNode(:final images):
          for (final img in images) {
            visit(img.width);
          }
        default:
          break;
      }
    }

    for (final c in cell.children) {
      scanBlock(c);
    }
    return maxW;
  }

  /// 从 cell.children 提纯文本(用于列宽测量,不参与实际渲染)
  static String _cellText(TableCellData cell) =>
      extractTableCellPlainText(cell, normalizeEmojiToChar: true);
}
