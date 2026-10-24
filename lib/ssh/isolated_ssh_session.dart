import 'dart:async';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';

import '../data/models.dart';
import 'password_vault.dart';
import 'ssh_service.dart';

/// @brief 后台 isolate 里跑 SSH 会话。
///
/// 为什么要有这东西（第 46 轮真机实测）：dartssh2 是纯 Dart 实现，加解密、
/// 拆包、HMAC 全部在**调用它的那个 isolate** 上同步执行。之前它跑在 Flutter 的
/// UI isolate 上，一次 `tree` 规模的输出（约 11MB）就要连续占用十几秒 ——
/// 真机（OnePlus 12 / Android 16）上实测 `9,400,434` 字符要 `13,345ms`，
/// 期间主线程完全没有心跳，系统直接判 ANR（`Input dispatching timed out`）。
///
/// 现在把「连接 + 认证 + 收包 + 加解密」整体放进这个 worker isolate，
/// UI isolate 只负责：把收到的字节喂给终端、把用户输入发回来。
///
/// 协议：两边只传可发送（sendable）的普通对象。
/// * UI → worker：connect / input / inputBytes / resize / execute / close / reply
/// * worker → UI：ready / progress / connected / output / closed / failed /
///   hostKeyRequest / passwordRequest / vaultRequest / knownHostRequest /
///   rememberHost / executeResult
class _Cmd {
  static const String connect = 'connect';
  static const String input = 'input';
  static const String inputBytes = 'inputBytes';
  static const String resize = 'resize';
  static const String execute = 'execute';
  static const String close = 'close';
  static const String reply = 'reply';
}

class _Evt {
  static const String ready = 'ready';
  static const String progress = 'progress';
  static const String connected = 'connected';
  static const String output = 'output';
  static const String closed = 'closed';
  static const String failed = 'failed';
  static const String hostKeyRequest = 'hostKeyRequest';
  static const String passwordRequest = 'passwordRequest';
  static const String vaultRequest = 'vaultRequest';
  static const String knownHostRequest = 'knownHostRequest';
  static const String rememberHost = 'rememberHost';
  static const String executeResult = 'executeResult';
}

/// @brief worker isolate 的入口函数。
void sshWorkerMain(SendPort uiPort) {
  _SshWorker(uiPort).start();
}

/// @brief 在后台 isolate 里持有 SSH 会话、驱动加解密并按协议与 UI 通信。
class _SshWorker {
  _SshWorker(this._ui);

  /// @brief 回到 UI isolate 的发送端口。
  final SendPort _ui;

  /// @brief 接收 UI 命令的端口。
  final ReceivePort _inbox = ReceivePort();

  /// @brief 等待 UI 回复的请求（id → completer）。
  final Map<int, Completer<Object?>> _requests = <int, Completer<Object?>>{};

  int _nextId = 0;
  SshSession? _session;
  StreamSubscription<Uint8List>? _subscription;
  Connection? _connection;
  bool _connectStarted = false;
  bool _closedSent = false;

  /// @brief 启动：先把端口交回 UI，然后开始收命令。
  void start() {
    _ui.send(<String, Object?>{'t': _Evt.ready, 'port': _inbox.sendPort});
    _inbox.listen(_onMessage);
  }

  /// @brief 处理 UI 发来的命令。
  Future<void> _onMessage(Object? message) async {
    if (message is! Map) return;
    switch (message['t']) {
      case _Cmd.connect:
        await _connect(message['config'] as Map);
      case _Cmd.input:
        _session?.write(message['data'] as String);
      case _Cmd.inputBytes:
        _session?.writeBytes((message['data'] as List).cast<int>());
      case _Cmd.resize:
        _session?.resize(
          message['cols'] as int,
          message['rows'] as int,
          pixelWidth: message['px'] as int? ?? 0,
          pixelHeight: message['py'] as int? ?? 0,
        );
      case _Cmd.execute:
        await _execute(message['id'] as int, message['command'] as String);
      case _Cmd.close:
        await _shutdown();
      case _Cmd.reply:
        _complete(message['id'] as int, message['value']);
    }
  }

  /// @brief 向 UI 发一个"请求"，等它回复。
  Future<Object?> _request(Map<String, Object?> payload) {
    final id = ++_nextId;
    final completer = Completer<Object?>();
    _requests[id] = completer;
    payload['id'] = id;
    _ui.send(payload);
    return completer.future;
  }

  /// @brief UI 回复到达。
  void _complete(int id, Object? value) {
    final completer = _requests.remove(id);
    if (completer != null && !completer.isCompleted) completer.complete(value);
  }

  /// @brief 建立会话：认证、开 shell，然后把输出转发回 UI。
  Future<void> _connect(Map config) async {
    if (_connectStarted) return;
    _connectStarted = true;
    try {
      final connection = _connectionFrom(config['connection'] as Map);
      _connection = connection;
      final identities = (config['identities'] as List)
          .cast<Map>()
          .map(_identityFrom)
          .toList(growable: false);

      final session = await SshConnector.connect(
        connection: connection,
        identities: identities,
        hostKeyStore: _RemoteHostKeyStore(this),
        onHostKey: (challenge) async {
          final accepted = await _request(<String, Object?>{
            't': _Evt.hostKeyRequest,
            'hostname': challenge.hostname,
            'keyType': challenge.keyType,
            'fingerprint': challenge.fingerprint,
            'changed': challenge.changed,
            'previousFingerprint': challenge.previousFingerprint,
          });
          return accepted == true
              ? HostKeyVerdict.accepted
              : HostKeyVerdict.rejected;
        },
        onPassword: (prompt, echo) async {
          final value = await _request(<String, Object?>{
            't': _Evt.passwordRequest,
            'prompt': prompt,
            'echo': echo,
          });
          return value is String ? value : null;
        },
        onProgress: (message) =>
            _ui.send(<String, Object?>{'t': _Evt.progress, 'msg': message}),
        terminalType: config['terminalType'] as String? ?? 'xterm-256color',
        columns: config['columns'] as int? ?? 80,
        rows: config['rows'] as int? ?? 24,
        useUtf8: config['useUtf8'] as bool? ?? true,
        agentForwarding: config['agentForwarding'] as bool? ?? false,
        timeout: Duration(seconds: config['timeoutSeconds'] as int? ?? 30),
        vaultPort: _RemoteVault(this),
      );

      _session = session;
      _subscription = session.output.listen(
        (chunk) => _ui.send(<String, Object?>{
          't': _Evt.output,
          // 零拷贝交接：字节所有权直接转给 UI isolate，不再复制一遍。
          'data': TransferableTypedData.fromList(<Uint8List>[chunk]),
        }),
        onError: (Object error, StackTrace stack) => _fail(error),
        onDone: _sendClosed,
        cancelOnError: true,
      );
      unawaited(session.done.whenComplete(_sendClosed));
      _ui.send(<String, Object?>{'t': _Evt.connected});
    } catch (error) {
      _fail(error);
    }
  }

  /// @brief 执行一条命令并把结果回给 UI。
  Future<void> _execute(int id, String command) async {
    try {
      final output = await _session?.execute(command) ?? '';
      _ui.send(<String, Object?>{
        't': _Evt.executeResult,
        'id': id,
        'ok': true,
        'value': output,
      });
    } catch (error) {
      _ui.send(<String, Object?>{
        't': _Evt.executeResult,
        'id': id,
        'ok': false,
        'value': '$error',
      });
    }
  }

  /// @brief 会话关闭（只通知一次）。
  void _sendClosed() {
    if (_closedSent) return;
    _closedSent = true;
    _ui.send(<String, Object?>{'t': _Evt.closed});
  }

  /// @brief 连接失败：把分类与文案一起回传，UI 侧还原成 SshFailure。
  void _fail(Object error) {
    final connection = _connection;
    final failure = connection == null
        ? SshFailure(SshFailureKind.network, '$error', cause: error)
        : SshFailure.from(error, connection);
    _ui.send(<String, Object?>{
      't': _Evt.failed,
      'kind': failure.kind.name,
      'message': failure.message,
    });
  }

  /// @brief 关闭会话并退出 isolate。
  Future<void> _shutdown() async {
    final subscription = _subscription;
    _subscription = null;
    await subscription?.cancel();
    await _session?.close();
    _sendClosed();
    _inbox.close();
  }
}

/// @brief worker 侧访问已知主机：转成消息请 UI 查数据库。
class _RemoteHostKeyStore implements HostKeyStore {
  _RemoteHostKeyStore(this._worker);

  final _SshWorker _worker;

  @override
  Future<KnownHost?> find(String hostname) async {
    final value = await _worker._request(<String, Object?>{
      't': _Evt.knownHostRequest,
      'hostname': hostname,
    });
    if (value is Map) {
      return KnownHost(
        hostname: hostname,
        key: value['key'] as String? ?? '',
        type: value['type'] as String? ?? '',
        fingerprint: value['fingerprint'] as String?,
      );
    }
    return null;
  }

  @override
  Future<void> remember(KnownHost host) async {
    _worker._ui.send(<String, Object?>{
      't': _Evt.rememberHost,
      'hostname': host.hostname,
      'key': host.key,
      'type': host.type,
      'fingerprint': host.fingerprint,
    });
  }
}

/// @brief worker 侧访问密码保险箱：平台通道只能在 UI isolate 用，所以转发。
class _RemoteVault implements PasswordVaultPort {
  _RemoteVault(this._worker);

  final _SshWorker _worker;

  Future<Object?> _call(Map<String, Object?> payload) =>
      _worker._request(<String, Object?>{...payload, 't': _Evt.vaultRequest});

  @override
  Future<String?> read({required String user, required String host}) async {
    final value = await _call(<String, Object?>{
      'op': 'read',
      'user': user,
      'host': host,
    });
    return value is String ? value : null;
  }

  @override
  Future<void> write({
    required String user,
    required String host,
    required String password,
  }) async {
    await _call(<String, Object?>{
      'op': 'write',
      'user': user,
      'host': host,
      'password': password,
    });
  }

  @override
  Future<void> erase({required String user, required String host}) async {
    await _call(<String, Object?>{
      'op': 'erase',
      'user': user,
      'host': host,
    });
  }
}

/// @brief [Connection] → 可发送的 Map。
Map<String, Object?> _connectionToMap(Connection connection) => <String, Object?>{
      'id': connection.id,
      'nickname': connection.nickname,
      'address': connection.address,
      'port': connection.port,
      'type': connection.type.name,
    };

/// @brief 可发送的 Map → [Connection]。
Connection _connectionFrom(Map map) => Connection(
      id: map['id'] as int? ?? 0,
      nickname: map['nickname'] as String? ?? '',
      address: map['address'] as String? ?? '',
      port: map['port'] as int? ?? 22,
      type: ConnectionType.values.firstWhere(
        (value) => value.name == (map['type'] as String? ?? 'ssh'),
        orElse: () => ConnectionType.ssh,
      ),
    );

/// @brief [Identity] → 可发送的 Map（含私钥与口令，只在 isolate 之间传递）。
Map<String, Object?> _identityToMap(Identity identity) => <String, Object?>{
      'id': identity.id,
      'nickname': identity.nickname,
      'username': identity.username,
      'password': identity.password,
      'privateKey': identity.privateKey,
      'privateKeyPassword': identity.privateKeyPassword,
    };

/// @brief 可发送的 Map → [Identity]。
Identity _identityFrom(Map map) => Identity(
      id: map['id'] as int? ?? 0,
      nickname: map['nickname'] as String? ?? '',
      username: map['username'] as String?,
      password: map['password'] as String?,
      privateKey: map['privateKey'] as String?,
      privateKeyPassword: map['privateKeyPassword'] as String?,
    );

/// @brief UI 侧的会话句柄：接口与 [JuiceSshSession] 一致，但加解密在后台 isolate。
class IsolateSshSession implements SshSession {
  IsolateSshSession._(
    this._isolate,
    this._receivePort,
    this._onHostKey,
    this._onPassword,
    this._hostKeyStore,
    this._onProgress,
  ) {
    _receivePort.listen(_handleMessage);
  }

  /// @brief 启动一个 worker，并在其中建立会话。
  ///
  /// 参数语义与 [SshConnector.connect] 完全一致。
  static Future<IsolateSshSession> open({
    required Connection connection,
    required List<Identity> identities,
    required HostKeyStore hostKeyStore,
    required HostKeyConfirm onHostKey,
    required CredentialPrompt onPassword,
    ProgressReport? onProgress,
    String terminalType = 'xterm-256color',
    int columns = 80,
    int rows = 24,
    bool useUtf8 = true,
    bool agentForwarding = false,
    Duration timeout = const Duration(seconds: 30),
  }) async {
    final receivePort = ReceivePort();
    final isolate = await Isolate.spawn<SendPort>(
      sshWorkerMain,
      receivePort.sendPort,
      debugName: 'juice-ssh-worker',
    );
    final session = IsolateSshSession._(
      isolate,
      receivePort,
      onHostKey,
      onPassword,
      hostKeyStore,
      onProgress,
    );
    await session._connect(
      <String, Object?>{
        'connection': _connectionToMap(connection),
        'identities': identities.map(_identityToMap).toList(growable: false),
        'terminalType': terminalType,
        'columns': columns,
        'rows': rows,
        'useUtf8': useUtf8,
        'agentForwarding': agentForwarding,
        'timeoutSeconds': timeout.inSeconds,
      },
    );
    return session;
  }

  final Isolate _isolate;
  final ReceivePort _receivePort;
  final HostKeyConfirm _onHostKey;
  final CredentialPrompt _onPassword;
  final HostKeyStore _hostKeyStore;
  final ProgressReport? _onProgress;

  final StreamController<Uint8List> _output =
      StreamController<Uint8List>.broadcast();
  final Completer<void> _done = Completer<void>();
  final Completer<void> _connected = Completer<void>();
  final Completer<SendPort> _ready = Completer<SendPort>();
  final Map<int, Completer<String>> _executions = <int, Completer<String>>{};

  SendPort? _toWorker;
  bool _closed = false;
  int _nextExecuteId = 0;

  /// @brief 远端产生的原始字节流。
  @override
  Stream<Uint8List> get output => _output.stream;

  /// @brief 会话结束。
  @override
  Future<void> get done => _done.future;

  /// @brief 是否已关闭。
  @override
  bool get isClosed => _closed;

  /// @brief 把用户输入发回 worker，再由它写进 SSH 通道。
  @override
  void write(String data) {
    if (_closed) return;
    _toWorker?.send(<String, Object?>{'t': _Cmd.input, 'data': data});
  }

  /// @brief 写入任意字节。
  @override
  void writeBytes(List<int> bytes) {
    if (_closed) return;
    _toWorker?.send(<String, Object?>{'t': _Cmd.inputBytes, 'data': bytes});
  }

  /// @brief 通知远端尺寸变化。
  @override
  void resize(int columns, int rows, {int pixelWidth = 0, int pixelHeight = 0}) {
    if (_closed) return;
    _toWorker?.send(<String, Object?>{
      't': _Cmd.resize,
      'cols': columns,
      'rows': rows,
      'px': pixelWidth,
      'py': pixelHeight,
    });
  }

  /// @brief 在会话中执行命令并取回输出。
  @override
  Future<String> execute(String command) {
    if (_closed) throw const SshDisconnected('会话已关闭');
    final toWorker = _toWorker;
    if (toWorker == null) throw const SshDisconnected('会话尚未就绪');
    final id = ++_nextExecuteId;
    final completer = Completer<String>();
    _executions[id] = completer;
    toWorker.send(<String, Object?>{
      't': _Cmd.execute,
      'id': id,
      'command': command,
    });
    return completer.future;
  }

  /// @brief 端口转发暂不支持后台 isolate（会话需要把本地监听搬过去）。
  @override
  Future<SSHForwardChannel> dialForward(
    String remoteHost,
    int remotePort, {
    String localHost = '127.0.0.1',
    int localPort = 0,
  }) =>
      throw UnsupportedError('后台 isolate 会话暂不支持端口转发');

  /// @inheritdoc
  @override
  Future<SSHRemoteForward?> requestRemoteForward({String? host, int? port}) =>
      throw UnsupportedError('后台 isolate 会话暂不支持端口转发');

  /// @inheritdoc
  @override
  Future<SSHDynamicForward> startSocksProxy({
    String bindHost = '127.0.0.1',
    int? bindPort,
  }) =>
      throw UnsupportedError('后台 isolate 会话暂不支持端口转发');

  /// @brief 关闭会话并回收 isolate。
  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _toWorker?.send(<String, Object?>{'t': _Cmd.close});
    try {
      await _done.future.timeout(const Duration(seconds: 3));
    } catch (_) {
      // 远端不响应也要能收尾。
    }
    if (!_done.isCompleted) _done.complete();
    await _output.close();
    _receivePort.close();
    _isolate.kill(priority: Isolate.immediate);
  }

  /// @brief 发送连接命令并等待 worker 建好会话。
  Future<void> _connect(Map<String, Object?> config) async {
    final port = await _ready.future;
    _toWorker = port;
    port.send(<String, Object?>{'t': _Cmd.connect, 'config': config});
    await _connected.future;
  }

  /// @brief 处理 worker 发来的事件。
  Future<void> _handleMessage(Object? message) async {
    if (message is! Map) return;
    switch (message['t']) {
      case _Evt.ready:
        if (!_ready.isCompleted) _ready.complete(message['port'] as SendPort);
      case _Evt.progress:
        _onProgress?.call(message['msg'] as String? ?? '');

      case _Evt.connected:
        if (!_connected.isCompleted) _connected.complete();

      case _Evt.output:
        final data = message['data'] as TransferableTypedData;
        if (!_output.isClosed) _output.add(data.materialize().asUint8List());

      case _Evt.closed:
        if (!_done.isCompleted) _done.complete();
        if (!_output.isClosed) await _output.close();
        if (!_connected.isCompleted) {
          _connected.completeError(const SshDisconnected('连接已断开'));
        }

      case _Evt.failed:
        final failure = SshFailure(
          SshFailureKind.values.firstWhere(
            (value) => value.name == (message['kind'] as String? ?? 'network'),
            orElse: () => SshFailureKind.network,
          ),
          message['message'] as String? ?? '连接失败',
        );
        if (!_connected.isCompleted) _connected.completeError(failure);
        if (!_output.isClosed) {
          _output.addError(failure);
          await _output.close();
        }
        if (!_done.isCompleted) _done.complete();

      case _Evt.hostKeyRequest:
        final verdict = await _onHostKey(HostKeyChallenge(
          hostname: message['hostname'] as String? ?? '',
          keyType: message['keyType'] as String? ?? '',
          fingerprint: message['fingerprint'] as String? ?? '',
          changed: message['changed'] as bool? ?? false,
          previousFingerprint: message['previousFingerprint'] as String?,
        ));
        _reply(message['id'] as int, verdict == HostKeyVerdict.accepted);

      case _Evt.passwordRequest:
        final value = await _onPassword(
          message['prompt'] as String? ?? '',
          message['echo'] as bool? ?? false,
        );
        _reply(message['id'] as int, value);

      case _Evt.vaultRequest:
        _reply(message['id'] as int, await _handleVault(message));

      case _Evt.knownHostRequest:
        final known = await _hostKeyStore
            .find(message['hostname'] as String? ?? '')
            .catchError((Object _) => null);
        _reply(
          message['id'] as int,
          known == null
              ? null
              : <String, Object?>{
                  'key': known.key,
                  'type': known.type,
                  'fingerprint': known.fingerprint,
                },
        );

      case _Evt.rememberHost:
        try {
          await _hostKeyStore.remember(KnownHost(
            hostname: message['hostname'] as String? ?? '',
            key: message['key'] as String? ?? '',
            type: message['type'] as String? ?? '',
            fingerprint: message['fingerprint'] as String?,
          ));
        } catch (_) {
          // 记住主机密钥失败不该影响会话。
        }

      case _Evt.executeResult:
        final completer = _executions.remove(message['id'] as int);
        if (completer != null && !completer.isCompleted) {
          if (message['ok'] == true) {
            completer.complete(message['value'] as String? ?? '');
          } else {
            completer.completeError(
              SshDisconnected(message['value'] as String? ?? '命令执行失败'),
            );
          }
        }
    }
  }

  /// @brief 处理 worker 发来的保险箱请求（真实存储在 UI isolate 上）。
  Future<Object?> _handleVault(Map message) async {
    const vault = KeystorePasswordVault();
    final user = message['user'] as String? ?? '';
    final host = message['host'] as String? ?? '';
    switch (message['op']) {
      case 'read':
        return vault.read(user: user, host: host);
      case 'write':
        await vault.write(
          user: user,
          host: host,
          password: message['password'] as String? ?? '',
        );
        return null;
      case 'erase':
        await vault.erase(user: user, host: host);
        return null;
    }
    return null;
  }

  /// @brief 回复 worker 的一个请求。
  void _reply(int? id, Object? value) {
    if (id == null) return;
    _toWorker?.send(<String, Object?>{'t': _Cmd.reply, 'id': id, 'value': value});
  }
}