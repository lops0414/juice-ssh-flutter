import 'dart:async';
import 'dart:io';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/foundation.dart';

import '../data/models.dart';
import 'forward_notifications.dart';
import 'ssh_service.dart';

/// @brief 转发通知的接收方。
///
/// 原生通知走平台通道，只能在 UI isolate 上调用；后台 isolate 里的转发运行时
/// 需要挂通知时，通过这个端口把请求转发回 UI（见 `isolated_ssh_session.dart`）。
abstract class ForwardNotificationSink {
  /// @brief 挂一条转发的常驻通知。
  Future<void> show(
    PortForward forward, {
    required String disconnectLabel,
    required String text,
    required void Function() onStop,
  });

  /// @brief 撤掉一条转发的通知。
  Future<void> cancel(int forwardId);
}

/// @brief 默认实现：直接用原生通知。
class PlatformForwardNotificationSink implements ForwardNotificationSink {
  /// @brief 构造一个直连原生通知的接收方。
  const PlatformForwardNotificationSink();

  @override
  Future<void> show(
    PortForward forward, {
    required String disconnectLabel,
    required String text,
    required void Function() onStop,
  }) =>
      ForwardNotifications.show(
        forward,
        disconnectLabel: disconnectLabel,
        text: text,
        onStop: onStop,
      );

  @override
  Future<void> cancel(int forwardId) => ForwardNotifications.cancel(forwardId);
}

/// @brief 端口转发控制器的接口。
///
/// 两个实现：
/// * [PortForwardService] —— 进程内，转发通道与监听都在当前 isolate；
/// * `IsolatedPortForwardControl` —— 后台 isolate 会话的控制端，把命令变成消息，
///   由 worker 里的 [PortForwardService] 真正执行。
///
/// 界面层（转发列表页的开关）只依赖这个接口。
abstract class PortForwardControl extends ChangeNotifier {
  /// @brief 是否已关闭（关闭后不能再起转发）。
  bool get isClosed;

  /// @brief 当前处于活动状态的转发。
  List<PortForward> get active;

  /// @brief 这一条是否正在转发。
  bool isActive(PortForward forward);

  /// @brief 启动一条转发，成功返回 true。
  Future<bool> start(PortForward forward);

  /// @brief 停掉一条正在转发的项。
  Future<void> stop(PortForward forward);

  /// @brief 开关：正在转发就停掉，否则启动。
  Future<bool> toggle(PortForward forward);

  /// @brief 批量启动，返回成功条数。
  Future<int> startAll(Iterable<PortForward> forwards);

  /// @brief 关闭所有转发。
  Future<void> close();
}

/// @brief 一条转发占用的运行时资源。
class _RunningForward {
  /// @brief 为一条转发创建运行时资源容器。
  _RunningForward(this.forward);

  /// @brief 这条运行时资源对应的转发配置。
  final PortForward forward;
  /// @brief 该转发挂上的所有订阅，关闭时逐个取消。
  final List<StreamSubscription<Object?>> subscriptions =
      <StreamSubscription<Object?>>[];
  /// @brief `-L` 模式下本机监听的 ServerSocket。
  final List<ServerSocket> listeners = <ServerSocket>[];
  /// @brief `-R` 模式下远端返回的转发句柄。
  final List<SSHRemoteForward> remoteForwards = <SSHRemoteForward>[];
  /// @brief `-D` 模式下启动的 SOCKS5 代理句柄。
  final List<SSHDynamicForward> socksForwards = <SSHDynamicForward>[];

  /// @brief 释放这条转发占用的全部资源。
  Future<void> close() async {
    final subs = List<StreamSubscription<Object?>>.of(subscriptions);
    subscriptions.clear();
    for (final sub in subs) {
      await sub.cancel();
    }
    final sockets = List<ServerSocket>.of(listeners);
    listeners.clear();
    for (final socket in sockets) {
      await socket.close();
    }
    for (final forward in remoteForwards) {
      forward.close();
    }
    remoteForwards.clear();
    for (final forward in socksForwards) {
      await forward.close();
    }
    socksForwards.clear();
  }
}

/// @brief 端口转发的运行时。
///
/// 原版把转发挂在连接上（`portforward.connection`），连接建立后由
/// `PortForwardListAdapter$c` 这个开关做真实的建立/断开；会话断开时统一回收。
/// 这里实现同一件事：会话建立后按 [PortForward.mode] 起本地监听（`-L`）、
/// 远端监听（`-R`）或 SOCKS5（`-D`），并且**每条转发都能单独启停**，
/// 供列表页那个开关使用。
///
/// 三种模式的字段约定（与 `PortForward.t(Context)` 的文案一致）：
///
/// * [PortForwardMode.local] —— 在本机 `127.0.0.1:localPort` 监听，
///   每条接入的连接经 SSH 服务器连到 `host:remotePort`；
/// * [PortForwardMode.remote] —— 请求服务器在 `host:remotePort` 监听，
///   接入的连接转回本机 `127.0.0.1:localPort`；
/// * [PortForwardMode.dynamic] —— 在本机 `127.0.0.1:localPort` 起 SOCKS5。
///
/// 原版接受 Android 的安全限制，动态转发不会注册成系统级代理，调用方需要
/// 自己把代理指向 `127.0.0.1:<port>`。
class PortForwardService extends PortForwardControl {
  /// @brief 为一个已建立的会话创建转发运行时。
  PortForwardService({
    required this.session,
    required this.connection,
    this.disconnectLabel = 'Disconnect',
    this.notifications = const PlatformForwardNotificationSink(),
  });

  /// @brief 已经建立的 SSH 会话；转发通道都从它上面拨。
  final SshSession session;

  /// @brief 转发通知的接收方（后台 isolate 里会转发回 UI）。
  final ForwardNotificationSink notifications;

  /// @brief 转发所属的连接，`host` 缺省时用它自己的地址。
  final Connection connection;

  /// @brief 通知上「停止」动作的文案（原版是 `@string/disconnect`）。
  ///
  /// 由界面层注入（只有那里拿得到本地化文案），默认英文。
  String disconnectLabel;

  /// @brief 正在转发的条目，**按主键**索引。
  ///
  /// 不能用 `Map<PortForward, _>`：列表页的实例是从数据库重新读出来的，
  /// 与这里持有的实例不是同一个对象，而 `Map` 默认按对象标识比较 ——
  /// 那样「这条转发现在通没通」永远查不到，开关会一直显示关闭。
  final Map<int, _RunningForward> _running = <int, _RunningForward>{};

  /// @brief 服务是否已随会话关闭。
  var _closed = false;

  @override
  bool get isClosed => _closed;

  /// @brief 当前处于活动状态的转发，用于列表页的开关状态。
  @override
  List<PortForward> get active =>
      List<PortForward>.unmodifiable(_running.values.map((r) => r.forward));

  /// @brief 这一条是否正在转发。
  @override
  bool isActive(PortForward forward) => _running.containsKey(forward.id);

  /// @brief 启动一条转发，成功返回 true。
  @override
  Future<bool> start(PortForward forward) async {
    if (_closed || _running.containsKey(forward.id)) return false;
    final running = _RunningForward(forward);
    try {
      final started = switch (forward.mode) {
        PortForwardMode.local => await _startLocal(forward, running),
        PortForwardMode.remote => await _startRemote(forward, running),
        PortForwardMode.dynamic => await _startDynamic(forward, running),
      };
      if (!started) {
        await running.close();
        return false;
      }
      _running[forward.id] = running;
      _publishNotification(forward);
      notifyListeners();
      return true;
    } catch (_) {
      // 端口被占用、服务器拒绝等都属于"这条转发起不来"，不影响会话本身。
      await running.close();
      return false;
    }
  }

  /// @brief 停掉一条正在转发的项。
  @override
  Future<void> stop(PortForward forward) async {
    final running = _running.remove(forward.id);
    if (running == null) return;
    await running.close();
    unawaited(notifications.cancel(forward.id));
    notifyListeners();
  }

  /// @brief 开关：正在转发就停掉，否则启动。返回操作后是否处于转发状态。
  @override
  Future<bool> toggle(PortForward forward) async {
    if (isActive(forward)) {
      await stop(forward);
      return false;
    }
    return start(forward);
  }

  /// @brief 批量启动，返回成功条数。
  @override
  Future<int> startAll(Iterable<PortForward> forwards) async {
    var started = 0;
    for (final forward in forwards) {
      if (await start(forward)) started++;
    }
    return started;
  }

  /// @brief 关闭所有转发。会话断开时必须调用。
  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;

    final all = List<_RunningForward>.of(_running.values);
    _running.clear();
    for (final running in all) {
      await running.close();
      unawaited(notifications.cancel(running.forward.id));
    }
    notifyListeners();
  }

  /// @brief 为一条转发挂上常驻通知。
  ///
  /// 原版每条活动转发都挂一个常驻通知：带计时器 + 一个停止动作
  /// （`gi0.smali`）。通知的 `contentIntent` 由 `openInBrowser` 决定。
  void _publishNotification(PortForward forward) {
    unawaited(
      notifications.show(
        forward,
        disconnectLabel: disconnectLabel,
        text: _describe(forward),
        onStop: () => unawaited(stop(forward)),
      ),
    );
  }

  /// @brief 通知副标题：把这条转发在做什么写清楚。
  String _describe(PortForward forward) {
    final local = 'localhost:${forward.localPort ?? 0}';
    final remote = '${_effectiveHost(forward)}:${forward.remotePort ?? 0}';
    return switch (forward.mode) {
      PortForwardMode.local => '$local → $remote',
      PortForwardMode.remote => '$remote → $local',
      PortForwardMode.dynamic => 'SOCKS5 $local',
    };
  }

  // ------------------------------------------------------------ 三种模式 --

  /// @brief `-L`：本机监听，接入即经服务器拨到 `host:remotePort`。
  Future<bool> _startLocal(
    PortForward forward,
    _RunningForward running,
  ) async {
    final localPort = forward.localPort ?? 0;
    final remotePort = forward.remotePort ?? 0;
    if (localPort <= 0 || remotePort <= 0) return false;
    if (_running.values
        .any((other) => other.listeners.any((s) => s.port == localPort))) {
      return false;
    }

    final host = _effectiveHost(forward);
    final listener = await ServerSocket.bind(
      InternetAddress.loopbackIPv4,
      localPort,
    );
    running.listeners.add(listener);
    running.subscriptions.add(
      listener.listen(
        (Socket socket) {
          socket.setOption(SocketOption.tcpNoDelay, true);
          unawaited(_pumpLocal(socket, host, remotePort, running));
        },
        onError: (Object _) {},
        cancelOnError: false,
      ),
    );
    return true;
  }

  /// @brief 把一条本地接入的 socket 与一条转发通道对接起来。
  Future<void> _pumpLocal(
    Socket socket,
    String host,
    int port,
    _RunningForward running,
  ) async {
    SSHForwardChannel channel;
    try {
      channel = await session.dialForward(host, port);
    } catch (_) {
      socket.destroy();
      return;
    }
    _bridge(socket, channel, running);
  }

  /// @brief `-R`：请服务器监听，接入的连接转回本机 `localPort`。
  Future<bool> _startRemote(
    PortForward forward,
    _RunningForward running,
  ) async {
    final remotePort = forward.remotePort ?? 0;
    final localPort = forward.localPort ?? 0;
    if (remotePort <= 0 || localPort <= 0) return false;

    final host = _effectiveHost(forward);
    final bound = await session.requestRemoteForward(
      host: host,
      port: remotePort,
    );
    if (bound == null) return false;

    running.remoteForwards.add(bound);
    running.subscriptions.add(
      bound.connections.listen(
        (SSHForwardChannel channel) {
          unawaited(_pumpRemote(channel, localPort, running));
        },
        onError: (Object _) {},
        cancelOnError: false,
      ),
    );
    return true;
  }

  /// @brief 把服务器转回来的一条通道接到本机 `localPort` 上的服务。
  Future<void> _pumpRemote(
    SSHForwardChannel channel,
    int localPort,
    _RunningForward running,
  ) async {
    Socket socket;
    try {
      socket = await Socket.connect(InternetAddress.loopbackIPv4, localPort);
    } catch (_) {
      channel.destroy();
      return;
    }
    _bridge(socket, channel, running);
  }

  /// @brief `-D`：本机 SOCKS5，由 dartssh2 自己接管。
  Future<bool> _startDynamic(
    PortForward forward,
    _RunningForward running,
  ) async {
    final localPort = forward.localPort ?? 0;
    final socks = await session.startSocksProxy(
      bindPort: localPort > 0 ? localPort : null,
    );
    running.socksForwards.add(socks);
    return true;
  }

  // -------------------------------------------------------------- 工具 --

  /// @brief 双向对拷。任一侧结束就关掉另一侧，避免留下半开连接。
  void _bridge(
    Socket socket,
    SSHForwardChannel channel,
    _RunningForward running,
  ) {
    running.subscriptions.add(
      socket.listen(
        (List<int> data) => channel.sink.add(data),
        // 这里必须关 **sink** 而不是 `channel.close()`：
        // `SSHForwardChannel.sink` 是 StreamController，数据是异步流进底层通道的，
        // 直接关通道会让"还在排队"的字节丢掉。`echo x | nc` 这类发完就关的
        // 客户端每次都会踩到这一点（现象是通道建起来了但一个字节都不过去）。
        onDone: () => unawaited(channel.sink.close()),
        onError: (Object _) => channel.destroy(),
        cancelOnError: true,
      ),
    );
    running.subscriptions.add(
      channel.stream.listen(
        (Uint8List data) => socket.add(data),
        onDone: () => socket.destroy(),
        onError: (Object _) => socket.destroy(),
        cancelOnError: true,
      ),
    );
  }

  /// @brief 与 `PortForward.t(Context)` 一致：`host` 为空时用连接自身的地址。
  String _effectiveHost(PortForward forward) {
    final host = forward.host ?? '';
    return host.isNotEmpty ? host : connection.address;
  }
}
