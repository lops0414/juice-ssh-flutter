import 'dart:async';

/// @brief 返回键「否」的收尾顺序：**先让页面退出，再在后台清理**。
///
/// 老终端路径（`TerminalPage._handleBackPressed`）曾经是
/// `_controller.removeListener(...); await SessionHost.instance.close(id);` 之后
/// 才 `Navigator.of(context).pop()`：
///
/// ```dart
/// if (choice == 'no') {
///   _controller.removeListener(_onSessionChanged);
///   await SessionHost.instance.close(widget.connection.id);
/// }
/// if (mounted) Navigator.of(context).pop();
/// ```
///
/// `close()` 要等 SSH 通道断开、会话与端口转发回收，`tree` 刷屏时这一步是
/// **网络 + 回收**级别的耗时（几百毫秒），这段时间里确认框已经消失、终端页却
/// 还没退出 —— 用户原话：「点击了『否』触发返回到主界面不是立即返回，阻塞」。
///
/// 这里只保证两件事，且都必须在同一个同步栈里成立：
/// 1. [pop] 立刻执行（**不** await 任何东西）—— 用户在下一帧就看到主界面；
/// 2. [cleanup] 交给事件循环继续跑，成功/失败都只记一条 [trace]。
///    异常必须自己吞掉：`unawaited` 的 Future 抛错会进未捕获异常区（debug 下红屏、
///    线上崩），而"断连失败"本身不该把已经返回的界面再拖下水。
///
/// 返回 `void`（不是 `Future`）是刻意的：调用方**不可能**不小心 `await` 它，
/// 也就不会有人再把清理重新排到 pop 前面。
void dismissThenCleanup({
  required void Function() pop,
  required Future<void> Function() cleanup,
  void Function(String event, int micros)? trace,
}) {
  final watch = Stopwatch()..start();
  trace?.call('pop', 0);
  pop();

  Future<void> work;
  try {
    work = cleanup();
  } catch (_) {
    // 同步抛（例如会话已经被别人 close 掉）：pop 已经发生，这里只记一笔。
    trace?.call('cleanup_error', watch.elapsedMicroseconds);
    return;
  }
  unawaited(
    work.then<void>(
      (_) => trace?.call('cleanup_done', watch.elapsedMicroseconds),
      onError: (Object error, StackTrace stack) =>
          trace?.call('cleanup_error', watch.elapsedMicroseconds),
    ),
  );
}
