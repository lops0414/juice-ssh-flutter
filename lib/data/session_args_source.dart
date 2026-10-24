import 'models.dart';

/// @brief 装配会话参数所需的最小数据访问面。
///
/// 抽这层只为两件事：让「首页常用」和「管理连接」共用一份装配逻辑，
/// 并且能在测试里用假实现覆盖"连接关联了哪些身份"这类关键分支
/// （不需要真的起一个 SQLite）。
abstract class SessionArgsSource {
  /// @brief 某条连接关联的身份 id 列表（按关联顺序）。
  Future<List<int>> connectionIdentityIds(int connectionId);

  /// @brief 全部身份。
  Future<List<Identity>> identities();

  /// @brief 全部启动片段。
  Future<List<Snippet>> snippets();

  /// @brief 全部端口转发。
  Future<List<PortForward>> portForwards();
}
