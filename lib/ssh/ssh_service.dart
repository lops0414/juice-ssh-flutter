import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';

import '../net/mdns_resolver.dart';

import '../data/juice_database.dart';
import '../data/models.dart';
import '../debug/diag_probe.dart';
import 'interactive_deadline.dart';
import 'password_vault.dart';

/// @brief 主机密钥的确认结果。
///
/// 对应原版「主机密钥已被拒绝 / Host key rejected」这条路径。
enum HostKeyVerdict {
  /// @brief 首次见到该主机密钥，用户或策略选择信任
  accepted,

  /// @brief 用户拒绝，或密钥与已知记录不符
  rejected,
}

/// @brief 主机密钥确认请求。
///
/// 界面层据此弹出确认框。
class HostKeyChallenge {
  /// @brief 构造一次主机密钥确认请求。
  const HostKeyChallenge({
    required this.hostname,
    required this.keyType,
    required this.fingerprint,
    required this.changed,
    this.previousFingerprint,
  });

  /// @brief 该主机密钥所属的主机名，即连接地址。
  final String hostname;

  /// @brief 主机密钥算法类型。
  ///
  /// 例如 ssh-ed25519、ssh-rsa、ecdsa-sha2-nistp256
  final String keyType;

  /// @brief OpenSSH 风格的 SHA256 指纹，形如 `SHA256:AbC...`
  final String fingerprint;

  /// @brief 该主机密钥是否发生了变更。
  ///
  /// true 表示该主机此前记录过密钥，但这次收到的密钥不同 —— 中间人风险。
  final bool changed;

  /// @brief 变更前的指纹，仅在 [changed] 为 true 时有值。
  final String? previousFingerprint;

  /// @brief 是否为「首次见到该主机密钥」。
  ///
  /// 对应原版 DEX 里的 `Got an unseen host key for ` / `Got a host key change for `。
  bool get isUnseen => !changed;
}

/// @brief 已知主机存储的抽象，便于把 SSH 层与数据库解耦。
abstract class HostKeyStore {
  /// @brief 查询某主机已记录的密钥，没有则返回 null。
  Future<KnownHost?> find(String hostname);

  /// @brief 记住某主机的密钥。
  Future<void> remember(KnownHost host);
}

/// @brief 用 SQLite 实现的主机密钥存储。
class DatabaseHostKeyStore implements HostKeyStore {
  /// @brief 用给定的数据库实例构造存储。
  DatabaseHostKeyStore(this._db);

  /// @brief 承载已知主机记录的数据库。
  final JuiceDatabase _db;

  /// @brief 从本地库查询已知主机。
  @override
  Future<KnownHost?> find(String hostname) => _db.knownHost(hostname);

  /// @brief 把主机密钥写入本地库。
  @override
  Future<void> remember(KnownHost host) async {
    await _db.saveKnownHost(host);
  }
}

/// @brief 密码 / 交互式提问的回调。
///
/// 返回 null 表示跳过该认证方式。
typedef CredentialPrompt = Future<String?> Function(String prompt, bool echo);

/// @brief 主机密钥确认回调。
typedef HostKeyConfirm = Future<HostKeyVerdict> Function(HostKeyChallenge challenge);

/// @brief 连接过程中的进度反馈。
///
/// 供界面显示 "connecting.xml" 里的提示文案。
typedef ProgressReport = void Function(String message);

/// @brief 一条已建立 SSH 会话的能力接口。
///
/// 两个实现：
/// * [JuiceSshSession] —— 进程内实现，dartssh2 直接跑在当前 isolate 上；
/// * `IsolateSshSession` —— 后台 isolate 实现，加解密不在 UI 线程上（见
///   `isolated_ssh_session.dart`）。
///
/// 之所以抽这一层：终端会话只关心"收输出、发输入、尺寸、执行命令、关闭"，
/// 与"加解密跑在哪个线程"无关。
abstract class SshSession {
  /// @brief 远端产生的原始字节流（pty 合并了 stdout 与 stderr）。
  Stream<Uint8List> get output;

  /// @brief 会话结束（远端 shell 退出或连接断开）。
  Future<void> get done;

  /// @brief 会话是否已关闭。
  bool get isClosed;

  /// @brief 把用户输入写回远端。
  void write(String data);

  /// @brief 写入任意字节。
  void writeBytes(List<int> bytes);

  /// @brief 通知远端终端尺寸变化。
  void resize(int columns, int rows, {int pixelWidth = 0, int pixelHeight = 0});

  /// @brief 在会话中执行一条命令并取得输出。
  Future<String> execute(String command);

  /// @brief 拨通一条到远端 [remoteHost]:[remotePort] 的转发通道（`-L`）。
  Future<SSHForwardChannel> dialForward(
    String remoteHost,
    int remotePort, {
    String localHost = '127.0.0.1',
    int localPort = 0,
  });

  /// @brief 请求远端监听并把连接转回本地（`-R`）。
  Future<SSHRemoteForward?> requestRemoteForward({String? host, int? port});

  /// @brief 启动本地 SOCKS5 代理（`-D`）。
  Future<SSHDynamicForward> startSocksProxy({
    String bindHost = '127.0.0.1',
    int? bindPort,
  });

  /// @brief 关闭会话。
  Future<void> close();
}

/// @brief 一个已建立的 SSH 会话。
///
/// 把 dartssh2 的 `SSHClient` + `SSHSession` 包在一起，因为原版的会话概念
/// 同时包含"连接"和"远端 shell"两层：断开连接时两者都要清理。
class JuiceSshSession implements SshSession {
  /// @brief 私有构造：认证成功、拿到远端 shell 后由连接器创建。
  JuiceSshSession._(this._client, this._session, this._encoder);

  /// @brief 底层 SSH 客户端，负责认证与通道。
  final SSHClient _client;
  /// @brief 远端的 shell 会话通道。
  final SSHSession _session;
  /// @brief 把输入字符串编码成字节的编码器。
  final Converter<String, List<int>> _encoder;

  /// @brief 本端是否已主动关闭该会话。
  bool _closed = false;

  /// @brief 会话是否已关闭（本端关闭或连接断开）。
  @override
  bool get isClosed => _closed || _client.isClosed;

  /// @brief 远端产生的原始字节流（pty 合并了 stdout 与 stderr）。
  @override
  Stream<Uint8List> get output => _session.stdout;

  /// @brief 会话结束（远端 shell 退出或连接断开）。
  @override
  Future<void> get done => _session.done;

  /// @brief 把用户输入写回远端。
  @override
  void write(String data) {
    if (_closed) return;
    final bytes = _encoder.convert(data);
    _session.write(Uint8List.fromList(bytes));
  }

  /// @brief 写入任意字节，供额外键行发送控制序列使用。
  @override
  void writeBytes(List<int> bytes) {
    if (_closed) return;
    _session.write(Uint8List.fromList(bytes));
  }

  /// @brief 通知远端终端尺寸变化。
  ///
  /// 对应原版 `TerminalView.OnResizeListener`。
  @override
  void resize(int columns, int rows, {int pixelWidth = 0, int pixelHeight = 0}) {
    if (_closed) return;
    _session.resizeTerminal(columns, rows, pixelWidth, pixelHeight);
  }

  /// @brief 在会话中执行一条命令并取得输出，用于 Snippet 与公钥安装脚本。
  @override
  Future<String> execute(String command) async {
    if (_closed) throw const SshDisconnected('会话已关闭');
    final session = await _client.execute(command);
    final output = await session.stdout
        .cast<List<int>>()
        .transform(const Utf8Decoder(allowMalformed: true))
        .join();
    session.close();
    return output;
  }

  /// @brief 拨通一条到远端 [remoteHost]:[remotePort] 的转发通道。
  ///
  /// 相当于 `-L` 的单条连接。
  ///
  /// 注意 dartssh2 的 `forwardLocal` 返回的是**一条已建立的转发连接**，
  /// 不是监听套接字。要实现 `-L`，调用方需要自己起本地 `ServerSocket`，
  /// 每来一条连接就调用本方法拨一条通道并把两边对接起来 —— 这也是
  /// dartssh2 自己的 `forwardDynamic` 内部的做法。该逻辑在
  /// `PortForwardService` 里。
  @override
  Future<SSHForwardChannel> dialForward(
    String remoteHost,
    int remotePort, {
    String localHost = '127.0.0.1',
    int localPort = 0,
  }) =>
      _client.forwardLocal(
        remoteHost,
        remotePort,
        localHost: localHost,
        localPort: localPort,
      );

  /// @brief 请求远端监听 [host]:[port] 并把接入的连接转回本地（相当于 `-R`）。
  ///
  /// 返回远端实际分配的端口；失败时返回 null。
  @override
  Future<SSHRemoteForward?> requestRemoteForward({
    String? host,
    int? port,
  }) =>
      _client.forwardRemote(host: host, port: port);

  /// @brief 启动本地 SOCKS5 代理（相当于 `-D`）。
  ///
  /// 原版在中文提示里明确说明：受 Android 安全限制，动态转发**不会**
  /// 成为系统级代理，应用需要手动指向 `127.0.0.1:<port>`。
  @override
  Future<SSHDynamicForward> startSocksProxy({
    String bindHost = '127.0.0.1',
    int? bindPort,
  }) =>
      _client.forwardDynamic(bindHost: bindHost, bindPort: bindPort);

  /// @brief 关闭会话：先关远端 shell，再关整条连接。
  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    try {
      _session.close();
    } catch (_) {
      // 会话可能已被远端关闭，忽略。
    }
    try {
      await _client.close();
    } catch (_) {
      // 同上。
    }
  }
}

/// @brief 建立 SSH 会话。
///
/// 与原版一致的一点：一条连接可以挂多个身份，登录时**按顺序逐个尝试**，
/// 直到某个身份通过认证。dartssh2 在单条连接上只尝试一次密码认证
/// （失败即把 password 方法标记为已穷尽），因此这里对每个候选身份
/// 重新建连来复现该语义。
class SshConnector {
  /// @brief 进程内的密码缓存（键 `user@host`）。
  ///
  /// 第 270 轮用户实测："常用"快速连接第一次
  /// 输了密码进了终端，下一次再连**仍然要求输密码**；预期是记住密码直接进终端。
  /// 只留在内存里（不落 SQLite，避免明文写盘）；服务器改密码时重启应用会重新提示。
  static final Map<String, String> _passwordCache = {};

  /// @brief 私有构造：本类只提供静态方法。
  const SshConnector._();

  /// @brief 客户端标识。
  ///
  /// 原版由原生 libssh 发布，具体字符串静态读不到，
  /// 这里用应用名 + 版本，属**推断值**。
  static const String clientIdent = 'JuiceSSH_3.2.2';

  /// @brief 判断是否为"凭据不对"。
  ///
  /// 只认 [SSHAuthFailError]（所有认证方式都试完仍失败）。
  /// [SSHAuthAbortError] 表示认证因网络等外部原因中断，不该换下一个身份重试。
  static bool _isAuthFailure(Object error) => error is SSHAuthFailError;

  /// @brief 尝试用 [identities]（按给定顺序）建立到 [connection] 的会话。
  ///
  /// * [onHostKey] 负责确认主机密钥；返回 [HostKeyVerdict.rejected] 会中止连接。
  /// * [onPassword] 在没有可用身份、或服务端只接受密码时被调用，
  ///   用于现场询问密码。
  /// * [onProgress] 用于把连接阶段反馈给界面。
  static Future<JuiceSshSession> connect({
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
    bool disableHostKeyVerification = false,
    Duration timeout = const Duration(seconds: 30),
    bool agentForwarding = false,
    PasswordVaultPort? vaultPort,
  }) async {
    // 密码的加密存储是可注入的：后台 isolate 里没有平台通道，由 UI isolate
    // 代劳读写（详见 password_vault.dart 的 PasswordVaultPort）。
    final vault = vaultPort ?? const KeystorePasswordVault();
    // 候选凭据顺序：先是带私钥的身份（公钥认证），再是带密码的身份。
    // 原版也是先试密钥再试密码。
    final ordered = <Identity>[
      ...identities.where((identity) => identity.hasPrivateKey),
      ...identities.where((identity) => !identity.hasPrivateKey && identity.hasPassword),
    ];

    Object? lastError;

    /// @brief 用一组凭据建立一次连接，并开好远端 shell。
    Future<JuiceSshSession> attempt({
      // 调用方传进来的就是 dartssh2 的 `SSHKeyPair`（见下方 `SSHKeyPair.fromPem`），
      // 这里如实收窄类型，好把它直接交给 `SSHKeyPairAgent` 做 agent 转发。
      List<SSHKeyPair> keys = const [],
      String? password,
      String? usernameOverride,
      // 服务端可能拒绝 `auth-agent-req@openssh.com`（例如 `AllowAgentForwarding no`），
      // 此时 dartssh2 会抛错中止**整次连接**。转发只是锦上添花，会话不该因此失败，
      // 所以调用方被拒后会带着 `forwardAgent: false` 重试一次。
      bool forwardAgent = true,
    }) async {
      final username = usernameOverride ??
          ordered
              .map((identity) => identity.username)
              .firstWhere((value) => (value ?? '').isNotEmpty,
                  orElse: () => null) ??
          // 兜底：没有任何带凭据的身份时，仍要从 [identities] 里取用户名。
          // Quick Connect 输入的 `user@host` 就是这种情况——原版把用户名挂在一个
          // 临时身份（`Connection.temporaryQuickConnectIdentity`）上带进来。
          // 少了这一步会话会用空用户名认证，永远连不上。
          identities
              .map((identity) => identity.username)
              .firstWhere((value) => (value ?? '').isNotEmpty,
                  orElse: () => null) ??
          '';

      onProgress?.call('正在连接 ${connection.address}:${connection.port}');

      // `.local` 只读缓存（同步、零等待）：命中就直接连 IP，命不中照旧交给系统
      // 解析 —— 即改动前的行为。缓存由两处填充：首页空闲时的 mDNS 预取，以及
      // 首次连上之后后台跑一次系统解析并记住结果。
      // 注意：SSH 跑在**独立 isolate** 里，UI isolate 写的静态缓存这里看不到 ——
      // 所以解析结果必须由调用方**显式传进来**（resolvedAddress）。本 isolate 里
      // 自己的缓存只作为兜底。
      final cachedAddress =
          resolvedAddress ?? MdnsResolver.lookupCached(connection.address);
      if (cachedAddress != null) {
        onProgress?.call('已解析 to $cachedAddress');
      }
      SSHSocket socket;
      try {
        socket = await SSHSocket.connect(
          cachedAddress ?? connection.address,
          connection.port,
          timeout: timeout,
        );
      } catch (_) {
        if (cachedAddress == null) rethrow;
        // 缓存过期/地址已变：回退按主机名连，绝不让缓存把能连的机器连不上。
        socket = await SSHSocket.connect(
          connection.address,
          connection.port,
          timeout: timeout,
        );
      }
      if (cachedAddress == null) {
        // 首次（或缓存过期后）：连上之后在后台记住解析结果，下一次就是秒连。
        unawaited(MdnsResolver.warmUp(connection.address));
      }
      String? passwordUsed = password;

      // 连接超时闸门：只统计"没人等你"的时间。主机密钥确认、密码、两步验证码
      // 这些对话框的等待期间计时暂停 —— 否则用户多犹豫几秒，就会在服务端已
      // 认证成功的情况下收到"连接超时"（第 2 轮在模拟器上稳定复现）。
      final deadline = InteractiveDeadline(timeout)..start();

      final client = SSHClient(
        socket,
        username: username,
        identities: keys.isEmpty ? null : keys,
        // `ssh:agent`：原版把本机身份"转发"给服务端使用 —— 服务端之后可以通过
        // `auth-agent@openssh.com` 通道向客户端索取公钥列表和签名。
        // dartssh2 只在 `agentHandler != null` 时才发出 `auth-agent-req@openssh.com`
        // 通道请求，并用这个 handler 应答服务端的 identities / sign 请求。
        // `forwardAgent` 为 false 时保持 `agentHandler` 为空：dartssh2 就不会发出
        // 转发请求，服务端拒绝过的路径也不会再被走一遍。
        agentHandler: forwardAgent && agentForwarding && keys.isNotEmpty
            ? SSHKeyPairAgent(keys, comment: 'JuiceSSH')
            : null,
        ident: clientIdent,
        disableHostkeyVerification: disableHostKeyVerification,
        onVerifyHostKey: (type, fingerprintBytes) async {
          if (disableHostKeyVerification) return true;
          final fingerprint = utf8.decode(fingerprintBytes, allowMalformed: true);
          // 已知主机查询也加超时：本地库一旦卡住，后面 `authenticated` 会等到 30 秒
          // 才失败，界面上显示成"连接超时"，把排查引向网络 —— 实际是本地存储。
          KnownHost? known;
          try {
            known = await hostKeyStore
                .find(connection.address)
                .timeout(const Duration(seconds: 3));
          } catch (error) {
            // ignore: avoid_print
            print('JuiceSsh: 查询已知主机失败（按未知处理）：$error');
            known = null;
          }
          if (known != null && known.fingerprint == fingerprint) {
            return true;
          }
          final challenge = HostKeyChallenge(
            hostname: connection.address,
            keyType: type,
            fingerprint: fingerprint,
            changed: known != null,
            previousFingerprint: known?.fingerprint,
          );
          final verdict = await deadline.run(() => onHostKey(challenge));
          if (verdict == HostKeyVerdict.rejected) return false;
          // **记住主机密钥是尽力而为的**：它只是本地持久化，绝不能让一次数据库抖动
          // 卡住整个握手。曾经的表现是"弹窗已返回接受，随后却报连接超时"。
          try {
            await hostKeyStore
                .remember(
                  KnownHost(
                    id: known?.id ?? 0,
                    hostname: connection.address,
                    key: '',
                    type: type,
                    fingerprint: fingerprint,
                  ),
                )
                .timeout(const Duration(seconds: 3));
          } catch (error) {
            // ignore: avoid_print
            print('JuiceSsh: 记录主机密钥失败（已忽略，不影响本次连接）：$error');
          }
          return true;
        },
        onPasswordRequest: () async {
          if (passwordUsed != null) {
            final value = passwordUsed;
            passwordUsed = null;
            return value;
          }
          // 密码来源优先级：本进程内存缓存 → **加密持久化**（跨重启记住）→ 弹窗问用户。
          // 用户第 2 条要求："重启也记住，再做一个（加密）持久化"。
          final cacheKey = '$username@${connection.address}';
          // `#vault` 这个"影子键"复用同一张表当标记位：记录"上一次给出去的密码来自
          // 加密存储"。同一次连接里如果服务端**再次**索要密码，就说明那条记录是错的，
          // 此时把它从加密存储里删掉并改为询问用户 —— 否则错误的密码会被反复复用，
          // 用户改了服务器密码后就永远连不上（这是必须避免的坑）。
          final vaultKey = '$cacheKey#vault';
          if (_passwordCache.containsKey(vaultKey)) {
            _passwordCache.remove(vaultKey);
            _passwordCache.remove(cacheKey);
            await vault.erase(
                user: username, host: connection.address);
          } else {
            final cached = _passwordCache[cacheKey];
            if (cached != null) return cached;
            final stored = await vault.read(
                user: username, host: connection.address);
            if (stored != null) {
              _passwordCache[vaultKey] = stored;
              return stored;
            }
          }
          final answer = await deadline.run(() => onPassword(
              '请输入 $username@${connection.address} 的密码', false));
          if (answer != null && answer.isNotEmpty) {
            _passwordCache[cacheKey] = answer;
            await vault.write(
                user: username, host: connection.address, password: answer);
          }
          return answer;
        },
        onUserInfoRequest: (request) async {
          // 键盘交互式认证，原版用它支持两步验证（Google Authenticator 等）。
          // 提示语优先用服务端给的 instruction，为空时退回单条 prompt 文本，
          // 这样两步验证的提示能原样呈现。
          final answers = <String>[];
          for (final prompt in request.prompts) {
            final label = request.instruction.trim().isNotEmpty &&
                    request.prompts.length == 1
                ? request.instruction
                : prompt.promptText;
            final answer = await deadline.run(() => onPassword(label, prompt.echo));
            if (answer == null) return null;
            answers.add(answer);
          }
          return answers;
        },
      );

      onProgress?.call('正在进行主机密钥交换');
      // 用"可暂停"的闸门替代裸 `.timeout()`：对话框上的等待不该算作超时。
      await deadline.guard(client.authenticated);

      onProgress?.call('正在打开终端');
      final session = await client.shell(
        pty: SSHPtyConfig(
          type: terminalType,
          width: columns,
          height: rows,
        ),
      );

      if (agentForwarding) {
        // 真正的转发由上面构造 `SSHClient` 时的 `agentHandler` 安装：
        // dartssh2 会发出 `auth-agent-req@openssh.com`，并在服务端打开
        // `auth-agent@openssh.com` 通道时代入 handler 应答。
        onProgress?.call('已请求 SSH Agent 转发');
      }

      return JuiceSshSession._(
        client,
        session,
        useUtf8 ? const Utf8Encoder() : const Latin1Encoder(),
      );
    }

    // 没有任何身份时，直接用密码认证（原版会弹出密码框）。
    if (ordered.isEmpty) {
      try {
        return await attempt(usernameOverride: null);
      } catch (error) {
        throw SshFailure.from(error, connection);
      }
    }

    for (final identity in ordered) {
      DiagProbe.log('auth try id=${identity.id} user=${identity.username} '
          'pass=${identity.password != null} key=${identity.hasPrivateKey}');
      try {
        if (identity.hasPrivateKey) {
          final pairs = SSHKeyPair.fromPem(
            identity.privateKey!,
            (identity.privateKeyPassword ?? '').isEmpty
                ? null
                : identity.privateKeyPassword,
          );
          try {
            return await attempt(
              keys: pairs,
              usernameOverride: identity.username,
            );
          } catch (error) {
            // 只针对"服务端拒绝 agent 转发"这一种情况降级重试，其它错误原样抛给外层，
            // 交给 `_isAuthFailure` / `SshFailure` 的既有分类逻辑处理。
            final text = '$error'.toLowerCase();
            if (error is! SSHChannelRequestError ||
                !text.contains('agent') ||
                !text.contains('forward')) {
              rethrow;
            }
            onProgress?.call('服务端拒绝了 SSH Agent 转发，改为不转发重试');
            return await attempt(
              keys: pairs,
              usernameOverride: identity.username,
              forwardAgent: false,
            );
          }
        }
        return await attempt(
          password: identity.password,
          usernameOverride: identity.username,
        );
      } catch (error) {
        if (_isAuthFailure(error)) {
          lastError = error;
          DiagProbe.log('auth fail id=${identity.id}: '
              '${error.runtimeType} $error');
          onProgress?.call('身份「${identity.nickname}」认证被拒绝，尝试下一个');
          continue;
        }
        throw SshFailure.from(error, connection);
      }
    }

    // 所有身份都失败：给最后一次机会，现场询问密码。
    // 这也对应原版在密钥认证失败后回退到密码提示的行为。
    try {
      return await attempt();
    } catch (error) {
      throw SshFailure.from(lastError ?? error, connection);
    }
  }
}

/// @brief 面向界面的连接失败信息。
///
/// 原版在 DEX 里有几条固定文案：`Got an unseen host key for `、
/// `Got a host key change for `、`Failed saving host key`，
/// 以及中文的「主机密钥已被拒绝」。这里把底层异常归类到它们。
class SshFailure implements Exception {
  /// @brief 构造一条连接失败信息。
  const SshFailure(this.kind, this.message, {this.cause});

  /// @brief 失败分类，决定界面文案与后续处理方式。
  final SshFailureKind kind;
  /// @brief 直接给用户看的失败文案。
  final String message;
  /// @brief 触发本次失败的底层异常，便于排查。
  final Object? cause;

  /// @brief 把底层异常归类成界面可用的失败信息。
  factory SshFailure.from(Object error, Connection connection) {
    // dartssh2 在 onVerifyHostKey 返回 false 时抛 SSHHostkeyError，
    // 对应原版的中文文案「主机密钥已被拒绝」。
    if (error is SSHHostkeyError || error is HostKeyRejected) {
      return SshFailure(
        SshFailureKind.hostKeyRejected,
        '主机密钥已被拒绝',
        cause: error,
      );
    }
    if (error is SSHAuthFailError || error is SSHAuthAbortError) {
      return SshFailure(
        SshFailureKind.authentication,
        '认证失败：无法使用提供的身份登录 ${connection.address}',
        cause: error,
      );
    }
    if (error is TimeoutException) {
      return SshFailure(
        SshFailureKind.timeout,
        '连接超时：${connection.address}:${connection.port}',
        cause: error,
      );
    }
    return SshFailure(
      SshFailureKind.network,
      '无法连接到 ${connection.address}:${connection.port}（$error）',
      cause: error,
    );
  }

  /// @brief 直接返回给用户看的文案。
  @override
  String toString() => message;
}

/// @brief 连接失败的分类，决定界面文案与后续处理方式。
///
/// 取值含义（原版 DEX 里对应的几条固定路径）：
/// * hostKeyRejected —— 主机密钥被拒绝，或与已记录的不符；
/// * authentication —— 所有候选身份都试完仍认证失败；
/// * timeout —— 建连或认证超时；
/// * network —— 其它网络层错误。
enum SshFailureKind { hostKeyRejected, authentication, timeout, network }

/// @brief 会话已关闭时执行操作。
class SshDisconnected implements Exception {
  /// @brief 用提示文案构造异常。
  const SshDisconnected(this.message);

  /// @brief 异常携带的提示文案。
  final String message;

  /// @brief 直接返回给用户看的文案。
  @override
  String toString() => message;
}

/// @brief 主机密钥被拒绝。
class HostKeyRejected implements Exception {
  /// @brief 用被拒绝的主机名构造异常。
  const HostKeyRejected(this.hostname);

  /// @brief 被拒绝的那台主机名。
  final String hostname;

  /// @brief 返回带主机名的提示文案。
  @override
  String toString() => '主机密钥已被拒绝：$hostname';
}
