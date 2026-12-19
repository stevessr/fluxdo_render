/// 表格单元格粘贴解析与自动扩表纯函数模块。
///
/// 职责：
/// - 从剪贴板文本识别标准 Markdown 管道表格与制表符分隔矩阵（TSV）；
/// - 普通单行文本或不含多列/多行表格结构的文本返回 null，避免误拦截常规粘贴；
/// - 以当前编辑单元格为左上角原点计算扩容后的新网格尺寸，补空单元格并保留既有列对齐。
library;

import 'dart:math' as math;
import 'dart:ui' show TextAlign;

import 'package:flutter/foundation.dart' show immutable;

/// 单元格粘贴扩表后的计算结果。
@immutable
class TableExpansionResult {
  const TableExpansionResult({
    required this.cells,
    required this.alignments,
    required this.targetRow,
    required this.targetCol,
    required this.addedRows,
    required this.addedCols,
  });

  /// 扩容并覆写后的完整单元格文本矩阵。
  final List<List<String>> cells;

  /// 扩容后的列对齐列表（原有列保持不变，新增列补 null）。
  final List<TextAlign?> alignments;

  /// 粘贴完成后落点单元格的行索引（粘贴区域右下角）。
  final int targetRow;

  /// 粘贴完成后落点单元格的列索引（粘贴区域右下角）。
  final int targetCol;

  /// 本次粘贴新增的行数。
  final int addedRows;

  /// 本次粘贴新增的列数。
  final int addedCols;

  /// 粘贴完成后落点单元格坐标 `(row, col)`。
  (int, int) get targetCell => (targetRow, targetCol);
}

final RegExp _kMarkdownAlignmentCellRe = RegExp(r'^:?-+:?$');

/// 将剪贴板文本解析为二维表格矩阵；非表格文本返回 `null`。
///
/// 支持两种格式：
/// 1. Markdown 管道表格：自动跳过对齐分隔行（如 `| --- | :---: |`）、
///    正确还原转义管道 `\|`，至少满足 2 行或 2 列；
/// 2. 制表符分隔矩阵（TSV）：支持电子表格导出的 `\t` 分隔数据与双引号包裹单元格
///    （含单元格内换行、制表符及 `""` 转义引号），至少包含 2 列。
///
/// 普通单行无制表符、无外框多列管道的文本始终返回 `null`。
List<List<String>>? parseTabularPaste(String raw) {
  if (raw.isEmpty) return null;
  final normalized = raw.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
  if (normalized.trim().isEmpty && !normalized.contains('\t')) {
    return null;
  }

  // 1) 优先识别带对齐分隔行的标准 Markdown 表格（仅当首行不是以制表符为主分隔时）。
  final markdownWithSeparator = _tryParseMarkdownTable(
    normalized,
    requireSeparator: true,
  );
  if (markdownWithSeparator != null) {
    return markdownWithSeparator;
  }

  // 2) 识别制表符分隔矩阵（TSV）。
  if (normalized.contains('\t')) {
    final tsv = _tryParseTsv(normalized);
    if (tsv != null) {
      return tsv;
    }
  }

  // 3) 识别无对齐分隔行但每行均有外侧管道符 `| ... |` 的多行或多列管道表格。
  return _tryParseMarkdownTable(normalized, requireSeparator: false);
}

/// 以 `(anchorRow, anchorCol)` 为左上角原点将 [matrix] 写入现有表格，
/// 超出边界时自动扩充行与列（新单元格补空串，新增列对齐补 `null`）。
TableExpansionResult applyTabularPasteToCells({
  required List<List<String>> cells,
  required List<TextAlign?> alignments,
  required int anchorRow,
  required int anchorCol,
  required List<List<String>> matrix,
}) {
  final origRows = cells.length;
  final origCols = cells.fold<int>(
    alignments.length,
    (maxCols, row) => math.max(maxCols, row.length),
  );
  final startRow = anchorRow < 0 ? 0 : anchorRow;
  final startCol = anchorCol < 0 ? 0 : anchorCol;

  final pasteRows = matrix.length;
  final pasteCols = matrix.fold<int>(
    0,
    (maxCols, row) => math.max(maxCols, row.length),
  );

  if (pasteRows == 0 || pasteCols == 0) {
    final copiedCells = [
      for (final row in cells)
        [
          for (var c = 0; c < origCols; c++) c < row.length ? row[c] : '',
        ],
    ];
    final copiedAlignments = List<TextAlign?>.generate(
      origCols,
      (c) => c < alignments.length ? alignments[c] : null,
    );
    return TableExpansionResult(
      cells: copiedCells,
      alignments: copiedAlignments,
      targetRow: origRows > 0 ? startRow.clamp(0, origRows - 1) : 0,
      targetCol: origCols > 0 ? startCol.clamp(0, origCols - 1) : 0,
      addedRows: 0,
      addedCols: 0,
    );
  }

  final newRows = math.max(origRows, startRow + pasteRows);
  final newCols = math.max(origCols, startCol + pasteCols);

  final nextCells = List<List<String>>.generate(newRows, (r) {
    final sourceRow = r < origRows ? cells[r] : null;
    return List<String>.generate(
      newCols,
      (c) => (sourceRow != null && c < sourceRow.length) ? sourceRow[c] : '',
    );
  });

  final nextAlignments = List<TextAlign?>.generate(
    newCols,
    (c) => c < alignments.length ? alignments[c] : null,
  );

  for (var r = 0; r < pasteRows; r++) {
    final incomingRow = matrix[r];
    for (var c = 0; c < incomingRow.length; c++) {
      nextCells[startRow + r][startCol + c] = incomingRow[c];
    }
  }

  return TableExpansionResult(
    cells: nextCells,
    alignments: nextAlignments,
    targetRow: startRow + pasteRows - 1,
    targetCol: startCol + pasteCols - 1,
    addedRows: math.max(0, newRows - origRows),
    addedCols: math.max(0, newCols - origCols),
  );
}

// ---------------------------------------------------------------------------
// Markdown 管道表格解析
// ---------------------------------------------------------------------------

List<List<String>>? _tryParseMarkdownTable(
  String normalized, {
  required bool requireSeparator,
}) {
  final rawLines = normalized.split('\n');
  var start = 0;
  var end = rawLines.length;
  while (start < end && rawLines[start].trim().isEmpty) {
    start++;
  }
  while (end > start && rawLines[end - 1].trim().isEmpty) {
    end--;
  }
  if (start >= end) return null;

  final lines = rawLines.sublist(start, end);
  // 表格行之间不应出现纯空行，否则视为混合文本而非单个表格。
  for (final line in lines) {
    if (line.trim().isEmpty) return null;
  }

  if (requireSeparator) {
    if (lines.length < 2) return null;
    // 若首行包含制表符且没有外侧管道符，优先交给 TSV 解析器。
    final firstTrimmed = lines.first.trim();
    if (firstTrimmed.contains('\t') && !_hasOuterPipes(firstTrimmed)) {
      return null;
    }
  }

  final parsedRows = <List<String>>[];
  var hasSeparatorRow = false;

  for (var i = 0; i < lines.length; i++) {
    final trimmed = lines[i].trim();
    if (!_containsUnescapedPipe(trimmed)) {
      return null;
    }
    if (!requireSeparator && !_hasOuterPipes(trimmed)) {
      return null;
    }
    final row = _splitMarkdownPipeRow(trimmed);
    if (row.isEmpty) return null;

    if (i == 1 && _isMarkdownSeparatorRow(row)) {
      hasSeparatorRow = true;
      continue;
    }
    parsedRows.add(row);
  }

  if (requireSeparator && !hasSeparatorRow) {
    return null;
  }
  if (parsedRows.isEmpty) return null;
  if (!requireSeparator && parsedRows.every(_isMarkdownSeparatorRow)) {
    return null;
  }

  final maxCols = parsedRows.fold<int>(
    0,
    (maxVal, row) => math.max(maxVal, row.length),
  );
  // 至少满足 2 行或 2 列；仅 1 行 1 列视为普通文本。
  if (parsedRows.length < 2 && maxCols < 2) {
    return null;
  }
  if (maxCols == 0) return null;

  return _normalizeMatrix(parsedRows, maxCols);
}

bool _containsUnescapedPipe(String line) {
  var backslashes = 0;
  for (var i = 0; i < line.length; i++) {
    final unit = line.codeUnitAt(i);
    if (unit == 0x5C /* \ */ ) {
      backslashes++;
    } else {
      if (unit == 0x7C /* | */ && backslashes.isEven) {
        return true;
      }
      backslashes = 0;
    }
  }
  return false;
}

bool _hasOuterPipes(String trimmed) {
  if (trimmed.length < 2 || !trimmed.startsWith('|')) return false;
  if (!trimmed.endsWith('|')) return false;
  // 校验末尾 `|` 不是被转义的 `\|`。
  var backslashes = 0;
  for (var i = trimmed.length - 2; i >= 0 && trimmed.codeUnitAt(i) == 0x5C; i--) {
    backslashes++;
  }
  return backslashes.isEven;
}

/// 按未转义 `|` 切分一行 Markdown 表格，并还原 `\|` 为字面 `|`。
List<String> _splitMarkdownPipeRow(String trimmed) {
  var start = 0;
  var end = trimmed.length;
  if (start < end && trimmed.codeUnitAt(start) == 0x7C /* | */ ) {
    start++;
  }
  if (end > start && trimmed.codeUnitAt(end - 1) == 0x7C /* | */ ) {
    var backslashes = 0;
    for (var i = end - 2; i >= start && trimmed.codeUnitAt(i) == 0x5C; i--) {
      backslashes++;
    }
    if (backslashes.isEven) {
      end--;
    }
  }

  final cells = <String>[];
  final buf = StringBuffer();
  var i = start;
  while (i < end) {
    final unit = trimmed.codeUnitAt(i);
    if (unit == 0x5C /* \ */ && i + 1 < end) {
      final next = trimmed.codeUnitAt(i + 1);
      if (next == 0x7C /* | */ ) {
        buf.write('|');
        i += 2;
        continue;
      }
      if (next == 0x5C /* \ */ ) {
        buf.write(r'\\');
        i += 2;
        continue;
      }
    }
    if (unit == 0x7C /* | */ ) {
      cells.add(buf.toString().trim());
      buf.clear();
      i++;
      continue;
    }
    buf.writeCharCode(unit);
    i++;
  }
  cells.add(buf.toString().trim());
  return cells;
}

bool _isMarkdownSeparatorRow(List<String> cells) {
  if (cells.isEmpty) return false;
  for (final cell in cells) {
    final t = cell.trim();
    if (t.isEmpty || !t.contains('-') || !_kMarkdownAlignmentCellRe.hasMatch(t)) {
      return false;
    }
  }
  return true;
}

// ---------------------------------------------------------------------------
// 制表符分隔矩阵（TSV）解析（支持双引号包裹单元格）
// ---------------------------------------------------------------------------

List<List<String>>? _tryParseTsv(String normalized) {
  final rows = <List<String>>[];
  var currentRow = <String>[];
  final buf = StringBuffer();
  var inQuotes = false;
  var atFieldStart = true;

  var i = 0;
  final len = normalized.length;
  while (i < len) {
    final ch = normalized[i];
    if (inQuotes) {
      if (ch == '"') {
        if (i + 1 < len && normalized[i + 1] == '"') {
          buf.write('"');
          i += 2;
        } else {
          inQuotes = false;
          i++;
        }
      } else {
        buf.write(ch);
        i++;
      }
      continue;
    }

    if (atFieldStart && ch == '"') {
      inQuotes = true;
      atFieldStart = false;
      i++;
      continue;
    }

    if (ch == '\t') {
      currentRow.add(buf.toString());
      buf.clear();
      atFieldStart = true;
      i++;
      continue;
    }

    if (ch == '\n') {
      currentRow.add(buf.toString());
      buf.clear();
      rows.add(currentRow);
      currentRow = <String>[];
      atFieldStart = true;
      i++;
      continue;
    }

    buf.write(ch);
    atFieldStart = false;
    i++;
  }

  // 收尾最后一行（若末尾不是孤立尾随换行）。
  if (currentRow.isNotEmpty || buf.isNotEmpty || !atFieldStart) {
    currentRow.add(buf.toString());
    rows.add(currentRow);
  }

  // 裁掉首尾由复制选区附带的纯空行（仅 1 列且为空串）。
  while (rows.isNotEmpty && rows.first.length == 1 && rows.first.first.isEmpty) {
    rows.removeAt(0);
  }
  while (rows.isNotEmpty && rows.last.length == 1 && rows.last.last.isEmpty) {
    rows.removeLast();
  }

  if (rows.isEmpty) return null;

  final maxCols = rows.fold<int>(
    0,
    (maxVal, row) => math.max(maxVal, row.length),
  );
  // TSV 必须至少被制表符切出 2 列（避免仅引号内含 \t 的单格文本被误认）。
  if (maxCols < 2) return null;

  return _normalizeMatrix(rows, maxCols);
}

List<List<String>> _normalizeMatrix(List<List<String>> rows, int cols) => [
  for (final row in rows)
    [for (var c = 0; c < cols; c++) c < row.length ? row[c] : ''],
];
