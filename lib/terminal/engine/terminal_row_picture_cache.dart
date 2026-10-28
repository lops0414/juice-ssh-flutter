import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import 'terminal_cell.dart';

/// @brief 逐行绘制缓存：一帧只**重录变过的行**，没变过的直接复用录好的 `Picture`。
///
/// ## 为什么需要（来自真机日志的判读结论）
///
/// 原来 `_ScreenPainter._paintScreen` 每帧把**整屏每一行**重新排版一遍：刷屏时
/// 补丁平均只脏 21–31 行，可每帧仍然要把 24+ 行全量 `TextPainter.layout()` 一遍。
/// `.research/diag2.log` 按 `n=` 重新分段后的数字：
///
/// * `paint us` 最大 25049µs（25ms），`heavy`（脏行 > 8 或单帧 > 8ms）占
///   **332/572 = 58%**，第 2 段更是 115/132 = 87%；
/// * `hb` 同段内最大间隔只有 117.7ms（标称 100ms）、`back at=enter` 之前
///   也没有长间隔 —— 也就是说 **UI 线程没被堵死**，慢的是"每一帧要干的活"。
///
/// 逐行缓存之后，一帧的成本只跟"这一帧真变了几行"成正比：整屏 24 行里只脏 1 行
/// 时，重录 1 行、复用 23 行（见 `test/terminal/terminal_row_picture_cache_test.dart`）。
///
/// ## 失效口径（只有这几种会让某一行重录）
///
/// * **行对象换了**：`TerminalScreenController.applyPatch` 只给脏行换新
///   `CellRow` / 新字符串，没变的行沿用同一个对象，所以 `identical` 就是最便宜、
///   也最准的"这行变没变"；
/// * **该行的选区区间变了**：选区是叠在行上的高亮层，不换行对象；
/// * **几何/样式变了**（格子尺寸、列数、行数、padding、字号、字体、主题色）：
///   用 [obtain] 的 `signature` 一个整数概括，变了就整片作废。
///
/// 缓存挂在 [Expando] 上而不是给 controller 加字段：宿主持有的
/// `PaintDiagCounters` 是"跨帧不变、且随屏幕一起销毁"的那个对象，用它当 key
/// 既不用改 controller，也不会在屏幕销毁后留下悬空缓存。
class TerminalRowPictureCache {
  TerminalRowPictureCache._();

  static final Expando<TerminalRowPictureCache> _perOwner =
      Expando<TerminalRowPictureCache>('terminal-row-picture-cache');

  /// @brief 取 [owner] 名下的缓存（没有就建一个）。
  static TerminalRowPictureCache of(Object owner) =>
      _perOwner[owner] ??= TerminalRowPictureCache._();

  final Map<int, _CachedRowPicture> _rows = <int, _CachedRowPicture>{};

  int _signature = 0;
  bool _hasSignature = false;

  /// @brief 累计**重新录制**的行数（= 真正做了排版的行数）。
  int regenerated = 0;

  /// @brief 累计**直接复用**的行数。
  int reused = 0;

  /// @brief 当前缓存着多少行（测试与诊断用）。
  int get cachedRows => _rows.length;

  /// @brief 取第 [y] 行这一帧要画的画面。
  ///
  /// 命中缓存时**不调用** [paint]（省掉这一行的全部排版与绘制指令）；未命中时
  /// 用 [paint] 在一个新的 `PictureRecorder` 上重录一行，并顶掉旧的那一行。
  ui.Picture obtain({
    required int y,
    required String text,
    required CellRow? cells,
    required int selectionStart,
    required int selectionEnd,
    required int signature,
    required void Function(Canvas canvas) paint,
  }) {
    if (!_hasSignature || signature != _signature) {
      _hasSignature = true;
      _signature = signature;
      clear();
    }

    final cached = _rows[y];
    if (cached != null &&
        identical(cached.text, text) &&
        identical(cached.cells, cells) &&
        cached.selectionStart == selectionStart &&
        cached.selectionEnd == selectionEnd) {
      reused++;
      return cached.picture;
    }

    final recorder = ui.PictureRecorder();
    paint(Canvas(recorder));
    final picture = recorder.endRecording();
    // 顶掉旧行时必须 dispose：刷屏时每行每秒要重录十来次，不释放会一路
    // 涨原生内存。上一帧已经光栅化完，这里的 Picture 不会再被用到。
    cached?.picture.dispose();
    _rows[y] = _CachedRowPicture(
      text,
      cells,
      selectionStart,
      selectionEnd,
      picture,
    );
    regenerated++;
    return picture;
  }

  /// @brief 作废全部缓存（几何/样式变了、屏幕重建时用）。
  void clear() {
    for (final entry in _rows.values) {
      entry.picture.dispose();
    }
    _rows.clear();
  }
}

/// @brief 一行缓存：命中判定要用的四个量 + 录好的画面。
class _CachedRowPicture {
  _CachedRowPicture(
    this.text,
    this.cells,
    this.selectionStart,
    this.selectionEnd,
    this.picture,
  );

  final String text;
  final CellRow? cells;
  final int selectionStart;
  final int selectionEnd;
  final ui.Picture picture;
}
