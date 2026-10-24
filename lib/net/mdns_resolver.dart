import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

/// @brief 自己实现的最小 mDNS（`.local`）解析器。
///
/// 为什么不用系统解析：真机实测（OnePlus 12 / Android 16）
/// `ping opi.local` 稳定 **2052–2070 ms**，`ping 192.168.3.3` 只要 **20–27 ms**，
/// 而且三次几乎一模一样 —— 说明 Android 的 `getaddrinfo` 每次都发一遍多播查询
/// 并等自己的超时窗口结束才返回，**不缓存应答**。Windows 之所以"秒连"，是因为
/// mDNSResponder 常驻并缓存了应答。
///
/// 这里按同样思路做三件事：
/// 1. 直接向 `224.0.0.251:5353` 发一条 A 记录查询，局域网内应答通常几毫秒；
/// 2. 按记录 TTL 缓存结果（夹在 30s–300s 之间）；
/// 3. 同一主机的并发查询合并成一次（单航班），避免同时开多个会话时重复查询。
/// 查询失败（超时/无应答/非 mDNS 名字）返回 null，调用方回退系统解析。
class MdnsResolver {
  /// @brief 私有构造：全部是静态方法。
  MdnsResolver._();

  /// @brief mDNS 多播组地址。
  static const String _multicastGroup = '224.0.0.251';

  /// @brief mDNS 端口。
  static const int _mdnsPort = 5353;

  /// @brief 单次查询等待应答的时长。
  ///
  /// 局域网应答是毫秒级的；120ms 已经足够，超过就说明这台机器没在应答，
  /// 继续等只是拖慢界面（系统解析器就是吃了这个亏）。
  static const Duration _queryTimeout = Duration(milliseconds: 120);

  /// @brief 缓存：host → (地址, 过期时间)。
  static final Map<String, _CacheEntry> _cache = <String, _CacheEntry>{};

  /// @brief 正在进行的查询（单航班去重）。
  static final Map<String, Future<String?>> _inflight =
      <String, Future<String?>>{};

  /// @brief 解析一个 `.local` 主机名，返回点分 IPv4 地址；不适用时返回 null。
  ///
  /// 非 `.local` 名字直接返回 null（调用方照常走系统解析）。
  static Future<String?> resolve(String host) async {
    final key = host.toLowerCase();
    if (!key.endsWith('.local')) return null;

    final cached = _cache[key];
    if (cached != null && cached.expiresAt.isAfter(DateTime.now())) {
      return cached.address;
    }

    final pending = _inflight[key];
    if (pending != null) return pending;

    final future = _query(key).whenComplete(() => _inflight.remove(key));
    _inflight[key] = future;
    return future;
  }

  /// @brief 清空缓存（测试用）。
  // 测试用。
  static void clearCache() {
    _cache.clear();
    _inflight.clear();
  }

  /// @brief 发一条 A 记录查询并解析首个应答（超时/无应答返回 null）。
  static Future<String?> _query(String host) async {
    RawDatagramSocket? socket;
    try {
      socket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
      final completer = Completer<String?>();
      late StreamSubscription<RawSocketEvent> subscription;

      // 收尾只做一次：写缓存、完成 future、关 socket。
      // 注意**不要 await subscription.cancel()** —— RawDatagramSocket 的 cancel
      // 可能要等到 socket 关闭才完成，await 它会把自己锁死（实测测试直接挂 30s）。
      void finish(String? address, {int ttl = 0}) {
        if (!completer.isCompleted) {
          if (address != null) _store(host, address, ttl);
          completer.complete(address);
        }
        unawaited(subscription.cancel());
        socket?.close();
      }

      subscription = socket.listen(
        (event) {
          if (event != RawSocketEvent.read) return;
          final datagram = socket?.receive();
          if (datagram == null) return;
          final parsed = _parseResponse(datagram.data, host);
          if (parsed != null) finish(parsed.address, ttl: parsed.ttl);
        },
        onError: (_) => finish(null),
        onDone: () => finish(null),
        cancelOnError: true,
      );
      socket.send(_buildQuery(host), InternetAddress(_multicastGroup), _mdnsPort);
      Timer(_queryTimeout, () => finish(null));
      return await completer.future;
    } catch (_) {
      socket?.close();
      return null;
    }
  }
  /// @brief 写缓存，TTL 夹在 30s–300s。
  static void _store(String host, String address, int ttlSeconds) {
    final ttl = ttlSeconds.clamp(30, 300);
    _cache[host] = _CacheEntry(
      address: address,
      expiresAt: DateTime.now().add(Duration(seconds: ttl)),
    );
  }

  /// @brief 构造 A 记录查询报文（id=0、flags=0、1 个问题）。
  static Uint8List _buildQuery(String host) {
    final builder = BytesBuilder();
    builder.add(<int>[0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0]);
    for (final label in host.split('.')) {
      final bytes = label.codeUnits;
      builder.addByte(bytes.length);
      builder.add(bytes);
    }
    builder.addByte(0); // 名字结束
    // type=A、class=IN **带 QU 位**（0x8001）：请求应答方**单播**回我们的临时端口。
    // 不带 QU 时应答按 mDNS 规范组播到 224.0.0.251:5353，而 Android 上没有
    // WifiManager MulticastLock 的应用收不到组播（查询只会白等到超时）。
    builder.add(<int>[0, 1, 0x80, 0x01]);
    return builder.toBytes();
  }

  /// @brief 解析应答中的第一个 A 记录。
  static _ARecord? _parseResponse(Uint8List data, String host) {
    if (data.length < 12) return null;
    final answerCount = (data[6] << 8) | data[7];
    final questionCount = (data[4] << 8) | data[5];
    var offset = 12;
    for (var i = 0; i < questionCount; i++) {
      offset = _skipName(data, offset);
      if (offset < 0 || offset + 4 > data.length) return null;
      offset += 4; // type + class
    }
    for (var i = 0; i < answerCount; i++) {
      offset = _skipName(data, offset);
      if (offset < 0 || offset + 10 > data.length) return null;
      final type = (data[offset] << 8) | data[offset + 1];
      final ttl =
          (data[offset + 4] << 24) |
          (data[offset + 5] << 16) |
          (data[offset + 6] << 8) |
          data[offset + 7];
      final length = (data[offset + 8] << 8) | data[offset + 9];
      offset += 10;
      if (offset + length > data.length) return null;
      if (type == 1 && length == 4) {
        final address =
            '${data[offset]}.${data[offset + 1]}.'
            '${data[offset + 2]}.${data[offset + 3]}';
        return _ARecord(address: address, ttl: ttl);
      }
      offset += length;
    }
    return null;
  }

  /// @brief 跳过 DNS 名字（支持压缩指针），返回名字之后的下标。
  static int _skipName(Uint8List data, int offset) {
    while (offset < data.length) {
      final length = data[offset];
      if (length == 0) return offset + 1;
      if ((length & 0xC0) == 0xC0) return offset + 2; // 压缩指针
      offset += 1 + length;
    }
    return -1;
  }
}

/// @brief 缓存项。
class _CacheEntry {
  /// @brief 构造。
  const _CacheEntry({required this.address, required this.expiresAt});

  /// @brief 点分 IPv4。
  final String address;

  /// @brief 过期时间。
  final DateTime expiresAt;
}

/// @brief 解析出的 A 记录。
class _ARecord {
  /// @brief 构造。
  const _ARecord({required this.address, required this.ttl});

  /// @brief 点分 IPv4。
  final String address;

  /// @brief 记录 TTL（秒）。
  final int ttl;
}
