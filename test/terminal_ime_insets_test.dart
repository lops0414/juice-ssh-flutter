import 'package:flutter_test/flutter_test.dart';
import 'package:juice_ssh_flutter/terminal/terminal_ime_insets.dart';

/// @brief bug1 回归：**峰值不是终值**。
///
/// 真机实测的 `viewInsets.bottom` 序列是
/// `14.5 → 144.8 → … → 336.0（峰值）→ 312.4（稳定）`：
/// Android 的输入法动画会先冲过头再回落。旧实现把 `_maxObserved`（336.0）当终值，
/// 于是几何按 336 算网格，比真实可用高度少 23.6dp —— 用户看到"键盘上方多一条空白"。
///
/// 这里用**同一串真实序列**断言：动画停下后终值必须是 312.4（= 最后一帧 raw），
/// 落盘也必须是 312，不能是 336。
void main() {
  group('TerminalImeInsets 终值口径', () {
    test('冷启动（无缓存）：动画停下的 raw 才是终值，不是峰值', () async {
      final saved = <String, double>{};
      var resolved = 0;
      final model = TerminalImeInsets(
        readCached: ({required bool landscape}) => null,
        saveCached: ({required bool landscape, required double height}) {
          saved[landscape ? 'land' : 'port'] = height;
        },
      );
      addTearDown(model.dispose);
      model.onColdResolved = () => resolved++;

      model.predict(landscape: false);
      expect(model.height, 0, reason: '没有缓存时不能凭空预测键盘高度');

      // 实测序列：先冲过头（336.0），再回落到 312.4。
      for (final raw in <double>[14.5, 144.8, 250.0, 320.0, 336.0, 312.4]) {
        model.observe(landscape: false, raw: raw);
      }
      // 动画期间几何必须恒定在 0（还没有终值）——「不跟着中间帧走」。
      expect(model.height, 0);
      expect(resolved, 0);

      // 等"动画停下"（coldSettleDelay = 140ms）触发结算。
      await Future<void>.delayed(const Duration(milliseconds: 250));

      expect(model.height, closeTo(312.4, 0.01),
          reason: '终值必须是稳定值 312.4，不能是峰值 336.0');
      expect(saved['port'], closeTo(312.4, 0.01),
          reason: '落盘必须精确到 0.1dp（旧实现写峰值 336）');
      expect(resolved, 1, reason: '学到终值后只重排一次');
    });

    test('启动残帧 insets=7.2 不许被当成"键盘弹过又收起"', () async {
      final saved = <String, double>{};
      final model = TerminalImeInsets(
        readCached: ({required bool landscape}) => 312,
        saveCached: ({required bool landscape, required double height}) {
          saved['port'] = height;
        },
      );
      addTearDown(model.dispose);
      model.predict(landscape: false);
      expect(model.height, 312);

      // 实测启动序列：先来一帧 7.2（残帧），下一帧回到 0.0 —— 键盘其实还没弹。
      expect(model.observe(landscape: false, raw: 7.2), 312,
          reason: '残帧不能撤掉预测（否则先改一次网格再改回来 = 2 个 window-change）');
      expect(model.observe(landscape: false, raw: 0), 312,
          reason: '残帧之后的 0 也不能被当成"收起"');
      expect(saved, isEmpty, reason: '残帧不许污染 config 里的高度缓存');

      // 真动画上来，终值与缓存一致 → 一次 resize 都不该有。
      var resolved = 0;
      model.onColdResolved = () => resolved++;
      for (final raw in <double>[336.4, 323.4, 109.3, 144.8, 287.6, 336.0, 312.4]) {
        expect(model.observe(landscape: false, raw: raw), 312);
      }
      await Future<void>.delayed(const Duration(milliseconds: 250));
      // 终值 312.4 精确进几何（不再被整数缓存压成 312）；行数不变 → 不发 window-change。
      expect(model.height, closeTo(312.4, 0.01),
          reason: '终值要精确，否则 imeTop 比键盘上沿多 0.4dp');
      expect(resolved, 1, reason: '只允许一次精度修正通知');
      expect(saved['port'], closeTo(312.4, 0.01));
    });

    test('过渡期 insets 抖动（336.4→262.5→14.5→193.9）不许被当成收起', () async {
      final saved = <String, double>{};
      var resolved = 0;
      final model = TerminalImeInsets(
        readCached: ({required bool landscape}) => 312,
        saveCached: ({required bool landscape, required double height}) {
          saved['port'] = height;
        },
        // 系统说：输入法一直可见（实测那一刻确实是开着的）。
        probeImeVisible: () async => true,
      );
      addTearDown(model.dispose);
      model.onColdResolved = () => resolved++;
      model.predict(landscape: false);

      const frames = <double>[336.4, 262.5, 14.5, 193.9, 288.4, 318.1, 332.2, 336.0, 312.4];
      for (final raw in frames) {
        expect(model.observe(landscape: false, raw: raw), 312,
            reason: '抖动帧 raw=$raw 不许改几何');
      }
      await Future<void>.delayed(const Duration(milliseconds: 250));

      expect(model.height, closeTo(312.4, 0.01),
          reason: '抖动结束后的稳定值 312.4 才是终值');
      expect(resolved, 1, reason: '只允许一次精度修正通知');
      expect(saved['port'], closeTo(312.4, 0.01));
    });

    test('insets 归零但系统说键盘还在 → 不许收起', () async {
      final model = TerminalImeInsets(
        readCached: ({required bool landscape}) => 312,
        saveCached: ({required bool landscape, required double height}) {},
        probeImeVisible: () async => true,
      );
      addTearDown(model.dispose);
      model.predict(landscape: false);
      model.observe(landscape: false, raw: 312.4);
      // 抖动帧 14.5：低于 kImeVisibleMin → 按 0 处理 → 触发"收起确认"。
      expect(model.observe(landscape: false, raw: 14.5), 312,
          reason: '确认之前几何保持键盘终值');
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(model.height, 312, reason: '系统说可见 → 不做收起');
    });

    test('insets 归零且系统说键盘不可见 → 真收起（几何回 0）', () async {
      var resolved = 0;
      final model = TerminalImeInsets(
        readCached: ({required bool landscape}) => 312,
        saveCached: ({required bool landscape, required double height}) {},
        probeImeVisible: () async => false,
      );
      addTearDown(model.dispose);
      model.predict(landscape: false);
      model.observe(landscape: false, raw: 312.4);
      model.onColdResolved = () => resolved++;
      expect(model.observe(landscape: false, raw: 0), 312);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(model.height, 0, reason: '系统确认不可见 → 收起');
      expect(resolved, 1, reason: '收起要通知页面重排一次');
    });

    test('热路径（缓存正确）：动画期间不重排、不落盘、不发多余 resize', () async {
      final saved = <String, double>{};
      var resolved = 0;
      final model = TerminalImeInsets(
        readCached: ({required bool landscape}) => 312,
        saveCached: ({required bool landscape, required double height}) {
          saved[landscape ? 'land' : 'port'] = height;
        },
      );
      addTearDown(model.dispose);
      model.onColdResolved = () => resolved++;

      model.predict(landscape: false);
      expect(model.height, 312);

      for (final raw in <double>[5.3, 40, 96, 180, 260, 320, 336, 312.4]) {
        expect(model.observe(landscape: false, raw: raw), 312,
            reason: '动画中间帧一律不参与几何 raw=$raw');
      }
      await Future<void>.delayed(const Duration(milliseconds: 250));

      expect(model.height, closeTo(312.4, 0.01),
          reason: '终值精确进几何（行数不变 → 不发 window-change）');
      expect(resolved, 1, reason: '只有这一次精度修正通知');
      expect(saved['port'], closeTo(312.4, 0.01), reason: '缓存升级成 0.1dp 精度');
    });

    test('热路径（缓存是旧的峰值）：结算时校正到稳定值，只重排一次', () async {
      final saved = <String, double>{};
      var resolved = 0;
      final model = TerminalImeInsets(
        readCached: ({required bool landscape}) => 336,
        saveCached: ({required bool landscape, required double height}) {
          saved[landscape ? 'land' : 'port'] = height;
        },
      );
      addTearDown(model.dispose);
      model.onColdResolved = () => resolved++;

      model.predict(landscape: false);
      expect(model.height, 336);

      for (final raw in <double>[144.8, 250.0, 320.0, 336.0, 312.4]) {
        model.observe(landscape: false, raw: raw);
      }
      await Future<void>.delayed(const Duration(milliseconds: 250));

      expect(model.height, closeTo(312.4, 0.01),
          reason: '旧版本落盘过峰值 336 → 这次必须自愈到 312.4');
      expect(saved['port'], closeTo(312.4, 0.01));
      expect(resolved, 1, reason: '自愈只允许 1 次重排');
    });

    test('收起时落盘的是稳定值，不是峰值', () async {
      final saved = <String, double>{};
      final model = TerminalImeInsets(
        readCached: ({required bool landscape}) => null,
        saveCached: ({required bool landscape, required double height}) {
          saved['port'] = height;
        },
      );
      addTearDown(model.dispose);

      for (final raw in <double>[144.8, 320.0, 336.0, 312.4]) {
        model.observe(landscape: false, raw: raw);
      }
      await Future<void>.delayed(const Duration(milliseconds: 250));
      expect(model.height, closeTo(312.4, 0.01));

      // 键盘收起：raw 回到 0，几何回到"无键盘"，落盘保持稳定值。
      expect(model.observe(landscape: false, raw: 0), 0);
      expect(saved['port'], closeTo(312.4, 0.01),
          reason: '收起草稿落盘的必须是 312.4（旧实现写峰值 336）');
    });
  });
}
