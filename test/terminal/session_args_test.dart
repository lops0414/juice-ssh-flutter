import 'package:flutter_test/flutter_test.dart';
import 'package:juice_ssh_flutter/data/models.dart';
import 'package:juice_ssh_flutter/data/session_args_source.dart';
import 'package:juice_ssh_flutter/terminal/session_args.dart';

/// @brief 内存版数据源，用来覆盖"连接关联了哪些身份"这类分支。
class _FakeSource implements SessionArgsSource {
  _FakeSource({
    this.identities_ = const <Identity>[],
    this.linkedIds = const <int>[],
    this.snippets_ = const <Snippet>[],
    this.forwards = const <PortForward>[],
  });

  final List<Identity> identities_;
  final List<int> linkedIds;
  final List<Snippet> snippets_;
  final List<PortForward> forwards;

  @override
  Future<List<int>> connectionIdentityIds(int connectionId) async => linkedIds;

  @override
  Future<List<Identity>> identities() async => identities_;

  @override
  Future<List<Snippet>> snippets() async => snippets_;

  @override
  Future<List<PortForward>> portForwards() async => forwards;
}

const _conn = Connection(
  id: 7,
  nickname: 'pi 主机',
  address: '192.168.3.3',
  port: 22,
  snippetId: 3,
);

const _pi = Identity(id: 11, nickname: 'pi', username: 'pi', password: 'pw');
const _other = Identity(id: 12, nickname: '别的机器', username: 'root');

void main() {
  test('只装配连接自己关联的身份，绝不把无关身份塞进候选列表', () async {
    final args = await loadSessionArgs(
      _FakeSource(
        identities_: const <Identity>[_other, _pi],
        linkedIds: const <int>[11],
      ),
      _conn,
    );
    expect(args.identities.map((i) => i.username), <String>['pi']);
  });

  test('没有关联身份时一个都不给（交给密码提示，而不是拿别的身份去试）', () async {
    final args = await loadSessionArgs(
      _FakeSource(identities_: const <Identity>[_other]),
      _conn,
    );
    expect(args.identities, isEmpty);
  });

  test('Quick Connect 的临时身份排在最前', () async {
    final args = await loadSessionArgs(
      _FakeSource(
        identities_: const <Identity>[_pi],
        linkedIds: const <int>[11],
      ),
      _conn,
      quickConnectUsername: 'juicequick',
    );
    expect(args.identities.first.username, 'juicequick');
    expect(args.identities.length, 2);
  });

  test('片段与端口转发都按连接过滤', () async {
    final args = await loadSessionArgs(
      _FakeSource(
        snippets_: const <Snippet>[
          Snippet(id: 3, name: '启动脚本', content: 'uptime'),
          Snippet(id: 4, name: '别的', content: 'ls'),
        ],
        forwards: const <PortForward>[
          PortForward(
            id: 1,
            name: '本连接',
            mode: PortForwardMode.local,
            connectionId: 7,
            localPort: 8080,
            remotePort: 80,
          ),
          PortForward(
            id: 2,
            name: '别的连接',
            mode: PortForwardMode.local,
            connectionId: 9,
            localPort: 8081,
            remotePort: 80,
          ),
        ],
      ),
      _conn,
    );
    expect(args.snippet?.id, 3);
    expect(args.portForwards.map((f) => f.id), <int>[1]);
  });
}
