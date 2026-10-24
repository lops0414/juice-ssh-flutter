import '../data/session_args_source.dart';
import '../data/models.dart';

/// @brief 进入终端页所需的会话参数（身份、启动片段、端口转发）。
class SessionArgs {
  /// @brief 构造一份会话参数。
  const SessionArgs({
    required this.identities,
    required this.snippet,
    required this.portForwards,
  });

  /// @brief 按优先级排好的待尝试身份。
  final List<Identity> identities;

  /// @brief 连接关联的启动片段，没有则为 null。
  final Snippet? snippet;

  /// @brief 随会话一起启动的端口转发。
  final List<PortForward> portForwards;
}

/// @brief 从数据库装配某条连接的会话参数。
///
/// **首页「常用」和「管理连接」必须走同一套装配**。这两条路径以前各写一份，
/// 首页那份多了一条"把与本连接无关的身份排在后面兜底"的逻辑，于是：
///
/// * 从「管理连接」进：只尝试连接自己关联的身份；没关联身份时直接弹密码框，
///   用户输一次密码就连上了；
/// * 从「常用」进：没有关联身份时会把**别的身份**（比如另一台机器的用户名/密码）
///   排在前面先试，服务端按错误身份认证后整次连接就被判成
///   「认证失败：无法使用提供的身份登录 …」，连密码框都轮不到。
///
/// 真机实测就是这样：同一个 192.168.3.3，从「常用」点必然失败、从「管理连接」点能连。
/// 原版只有一套逻辑 —— 连接自己关联的身份（外加 Quick Connect 的临时身份），
/// 没有就询问密码。这里照原版收敛成一份，两个入口共用。
Future<SessionArgs> loadSessionArgs(
  SessionArgsSource db,
  Connection connection, {
  String? quickConnectUsername,
}) async {
  // Quick Connect 的用户名挂在临时身份上（transient、不入库），只用于这一次会话。
  // 它必须排在最前面：`ssh_service` 取用户名用的是"第一个非空"。
  final identities = <Identity>[];
  if (quickConnectUsername != null && quickConnectUsername.isNotEmpty) {
    identities.add(
      Identity(nickname: quickConnectUsername, username: quickConnectUsername),
    );
  }

  if (connection.id != 0) {
    final linkedIds = await db.connectionIdentityIds(connection.id);
    if (linkedIds.isNotEmpty) {
      final all = await db.identities();
      for (final id in linkedIds) {
        for (final identity in all) {
          if (identity.id == id) identities.add(identity);
        }
      }
    }
  }

  Snippet? snippet;
  if (connection.snippetId != null) {
    for (final item in await db.snippets()) {
      if (item.id == connection.snippetId) snippet = item;
    }
  }

  final forwards = <PortForward>[];
  if (connection.id != 0) {
    for (final forward in await db.portForwards()) {
      if (forward.connectionId == connection.id) forwards.add(forward);
    }
  }

  return SessionArgs(
    identities: identities,
    snippet: snippet,
    portForwards: forwards,
  );
}
