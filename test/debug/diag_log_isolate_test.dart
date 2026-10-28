import 'package:flutter_test/flutter_test.dart';
import 'package:juice_ssh_flutter/debug/diag_log_isolate.dart';

/// 日志行的格式是**跨 isolate 协议**：日志 isolate 与单测必须走同一份实现
/// （[formatDiagMessage]），否则测过的格式和线上跑的不是一回事。
///
/// 心跳本身（`hb` / `log_hb`）要在真机上用 `adb cat` 看，见验收步骤；
/// 这里钉住"消息怎么变成一行"，因为事后对账全靠它。
void main() {
  final wall = DateTime(2026, 1, 2, 12, 34, 56, 789);

  test('一行 = 单调时间戳 + 墙钟 + kind + k=v ...', () {
    expect(
      formatDiagMessage(
        <Object?>['hb', 'src', 'pulse', 'n', 7],
        micros: 1234567,
        wall: wall,
      ),
      '+1234.567 12:34:56.789 hb src=pulse n=7',
    );
  });

  test('recv / paint 的字段依次拼出，落单的尾部 key 被忽略', () {
    expect(
      formatDiagMessage(
        <Object?>['recv', 'seq', 9, 'rows', 2, 'lat_us', -1],
        micros: 2000,
        wall: wall,
      ),
      '+2.000 12:34:56.789 recv seq=9 rows=2 lat_us=-1',
    );
    expect(
      formatDiagMessage(
        <Object?>['paint', 'seq', 7, 'us', 300, 'dup', 1, 'orphan'],
        micros: 0,
        wall: wall,
      ),
      '+0.000 12:34:56.789 paint seq=7 us=300 dup=1',
    );
  });

  test('空消息与关闭控制字不产生日志行', () {
    expect(formatDiagMessage(<Object?>[], micros: 0, wall: wall), isNull);
    expect(
      formatDiagMessage(<Object?>[diagCloseCommand], micros: 0, wall: wall),
      isNull,
    );
  });

  test('时间戳格式：毫秒补零、单调毫秒保留 3 位', () {
    expect(diagWallClock(DateTime(2026, 1, 2, 3, 4, 5, 6)), '03:04:05.006');
    expect(diagStamp(0), '+0.000');
    expect(diagStamp(1999), '+1.999');
    expect(diagHeader(1999, DateTime(2026, 1, 2, 3, 4, 5, 6)),
        '+1.999 03:04:05.006');
  });
}