import 'dart:async';

/// @brief 会**暂停计时**的连接超时闸门。
///
/// 原来的写法是 `client.authenticated.timeout(30s)`，把整个握手（含认证）都算在
/// 一起。但握手里有**等用户**的环节：主机密钥确认对话框、密码输入框、两步验证码。
/// 用户盯着对话框多犹豫十几秒，计时器照样在走，于是出现"服务端日志显示认证成功、
/// 客户端却报连接超时"的怪现象（第 2 轮在模拟器上稳定复现：晾 18 秒再点 ACCEPT
/// → 界面 `Connection Failed / 连接超时`，而夹具日志已经打印 `认证成功`）。
///
/// 这个闸门只统计"没人等你"的时间：调用 [run] 包住的用户交互期间计时暂停，
/// 交互返回后继续；超过 [limit] 才判超时。
class InteractiveDeadline {
  /// @brief 构造闸门；[limit] 是**纯等待**（不含用户交互）的上限。
  InteractiveDeadline(this.limit);

  /// @brief 允许的最长非交互耗时。
  final Duration limit;

  /// @brief 挂钟，只在没有暂停时走动。
  final Stopwatch _clock = Stopwatch();

  /// @brief 当前嵌套了几层暂停（对话框里还能再弹对话框）。
  int _pauses = 0;

  /// @brief 已经消耗掉多少"非交互"时间。
  Duration get elapsed => _clock.elapsed;

  /// @brief 现在是否处于暂停（有人在等用户输入）。
  bool get isPaused => _pauses > 0;

  /// @brief 开始计时。
  void start() {
    if (!_clock.isRunning && _pauses == 0) _clock.start();
  }

  /// @brief 暂停计时（用户交互开始）。
  void pause() {
    _pauses++;
    if (_clock.isRunning) _clock.stop();
  }

  /// @brief 恢复计时（用户交互结束）；嵌套调用要成对。
  void resume() {
    if (_pauses == 0) return;
    _pauses--;
    if (_pauses == 0 && !_clock.isRunning) _clock.start();
  }

  /// @brief 在 [body] 执行期间暂停计时，结束后恢复。
  ///
  /// 任何异常都会先恢复计时再抛出 —— 否则一次被取消的对话框会让闸门永久停摆。
  Future<T> run<T>(Future<T> Function() body) async {
    pause();
    try {
      return await body();
    } finally {
      resume();
    }
  }

  /// @brief 给 [future] 加超时，但只统计非交互时间。
  ///
  /// 不引入额外定时器：每 [pollInterval] 检查一次，暂停期间自然不判超时。
  Future<T> guard<T>(
    Future<T> future, {
    Duration pollInterval = const Duration(milliseconds: 100),
  }) {
    start();
    final completer = Completer<T>();
    late final Timer ticker;
    var finished = false;

    void finish(void Function() action) {
      if (finished) return;
      finished = true;
      ticker.cancel();
      // 闸门已经出结果，停止计时：既省掉空转，也让"结束后耗时不再增长"可断言。
      _clock.stop();
      action();
    }

    ticker = Timer.periodic(pollInterval, (_) {
      if (isPaused) return;
      if (_clock.elapsed > limit) {
        finish(() => completer.completeError(
              TimeoutException('连接超时（已等待 ${_clock.elapsed.inSeconds}s）',
                  limit),
            ));
      }
    });

    future.then(
      (value) => finish(() => completer.complete(value)),
      onError: (Object error, StackTrace stack) =>
          finish(() => completer.completeError(error, stack)),
    );

    return completer.future;
  }

  /// @brief 停止计时并丢弃状态（连接结束后不再需要）。
  void dispose() {
    _clock.stop();
    _pauses = 0;
  }
}
