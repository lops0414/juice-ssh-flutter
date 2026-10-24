import 'package:flutter/material.dart';

import '../terminal/keep_alive.dart';
import 'juice_alert_dialog.dart';

/// @brief 本次运行是否已经提示过「放行后台」，避免每次连接都弹一次。
bool _hintShown = false;

/// @brief 按需弹出「让会话稳定跑在后台」的说明对话框。
///
/// 作用与原版 JuiceSSH 在后台运行前的说明对话框一致：先讲清楚"系统省电会杀掉会话"，
/// 再让用户一键去系统里放行（ColorOS 里就是「完全允许后台行为」）。
/// 已经放行过、或本次运行提示过，就不打扰。
Future<void> maybeShowKeepAliveHint(BuildContext context) async {
  if (_hintShown) return;
  if (await TerminalKeepAlive.isIgnoringBatteryOptimizations()) {
    _hintShown = true;
    return;
  }
  if (!context.mounted) return;
  _hintShown = true;
  final navigator = Navigator.of(context);
  await showDialog<void>(
    context: context,
    builder: (dialogContext) => JuiceAlertDialog(
      title: '让会话在后台继续跑',
      contentPadding: const EdgeInsets.fromLTRB(24, 16, 24, 8),
      content: const Text(
        '本应用的会话已经交给前台服务保活，并显示一条常驻通知。\n\n'
        '但系统默认的「智能优化后台运行」仍可能在息屏后结束它。'
        '若希望像原版一样长时间保持连接，请在系统设置里把本应用的'
        '后台行为改成「完全允许后台行为」。',
        style: TextStyle(fontSize: 14, height: 1.4),
      ),
      actions: [
        JuiceDialogAction(
          label: '稍后',
          onPressed: () => Navigator.of(dialogContext).pop(),
        ),
        JuiceDialogAction(
          label: '去设置',
          onPressed: () async {
            Navigator.of(dialogContext).pop();
            // 先走系统的「允许后台运行」授权；这台机器没有该入口时退回到
            // 应用详情页，让用户自己把电池策略改成「完全允许后台行为」。
            final granted =
                await TerminalKeepAlive.requestIgnoreBatteryOptimizations();
            if (!granted) {
              await TerminalKeepAlive.openBatterySettings();
            }
            if (navigator.mounted) navigator.pop();
          },
        ),
      ],
    ),
  );
}
