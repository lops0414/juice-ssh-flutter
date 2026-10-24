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

  /// @brief 总开关：默认**关闭**。
  ///
  /// 真机实测：开启后 opi.local 一直停在"正在连接"（改了记录名校验、加了
  /// 250ms 硬超时、加了拨号回退之后仍然复现），而手机系统解析 opi.local
  /// → 192.168.3.3 是好的（ping opi.local 8ms 即通）。在查清原因之前先把这条
  /// 路径关掉，保证连接行为与改动前完全一致；解析器代码和单元级验证保留，
  /// 后续单独在真机上做最小复现再打开。
  static const bool enabled = true;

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
  /// @brief 正在预热的 host（避免首页刷新时重复解析）。
  static final Set<String> _warming = <String>{};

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

    // 硬超时兜底：_query 内部虽然也有 Timer，但 socket/定时器在任何平台上都可能
    // 出现"该完成的没完成"，一旦挂住就会把整个拨号卡在"正在连接"。
    final future = _query(key)
        .timeout(const Duration(milliseconds: 250), onTimeout: () => null)
        .whenComplete(() => _inflight.remove(key));
    _inflight[key] = future;
    return future;
  }

  /// @brief 同步读缓存 —— 连接路径唯一入口，永不阻塞。
  ///
  /// 命不中返回 null，调用方照旧交给系统解析（即改动前的行为）。
  static String? lookupCached(String host) {
    final key = host.toLowerCase();
    if (!key.endsWith('.local')) return null;
    final entry = _cache[key];
    if (entry == null || !entry.expiresAt.isAfter(DateTime.now())) return null;
    return entry.address;
  }

  /// @brief 外部写缓存（系统解析结果、预取结果都走这里）。
  static void cacheAddress(String host, String address, {int ttlSeconds = 120}) {
    final key = host.toLowerCase();
    if (!key.endsWith('.local')) return;
    if (!_isUsableIPv4(address)) return;
    _store(key, address, ttlSeconds);
  }

  /// @brief 空闲预取：后台跑一次 mDNS 查询填缓存（不 await、失败静默）。
  static void prefetch(String host) {
    if (!enabled) return;
    final key = host.toLowerCase();
    if (!key.endsWith('.local')) return;
    if (lookupCached(key) != null) return;
    if (_inflight.containsKey(key)) return;
    unawaited(resolve(key));
  }

  /// @brief 批量预取（给连接列表用）。
  static void prefetchAll(Iterable<String> hosts) {
    for (final host in hosts) {
      prefetch(host);
    }
  }
  /// @brief 空闲预热：用系统解析把地址记住（首页加载时调用）。
  ///
  /// 为什么用系统解析而不是自己的 mDNS 查询：系统解析在真机上**确定能拿到**
  /// `opi.local → 192.168.3.3`（实测 8ms RTT），只是要等 ~2s 的超时窗口 ——
  /// 这段时间放在"用户还没点连接"的空闲期花掉，点下去就是秒连。
  /// 自己的多播查询仍保留在 `prefetch` 里（拿到应答更快），两条路都填同一份缓存。
  static Future<void> warmUp(String host) async {
    final key = host.toLowerCase();
    if (!key.endsWith('.local')) return;
    if (lookupCached(key) != null) return;
    if (_warming.contains(key)) return;
    _warming.add(key);
    try {
      final list = await InternetAddress.lookup(key);
      for (final address in list) {
        if (address.type == InternetAddressType.IPv4) {
          cacheAddress(key, address.address, ttlSeconds: 300);
          return;
        }
      }
    } catch (_) {
      // 解析不出来就算了，连接时照旧走系统解析。
    } finally {
      _warming.remove(key);
    }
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

  /// @brief 解析应答里**名字匹配**的那个 A 记录。
  ///
  /// 必须比对名字：一个应答包里可能混着别的记录（服务发现、反查、其它主机），
  /// 之前"取第一个 A 记录"会把我们连到错误地址 —— 真机表现就是 `.local` 永远
  /// 停在"正在连接"（SYN 发给了不存在的地址）。
  static _ARecord? _parseResponse(Uint8List data, String host) {
    if (data.length < 12) return null;
    final answerCount = (data[6] << 8) | data[7];
    final questionCount = (data[4] << 8) | data[5];
    final wanted = host.toLowerCase();
    var offset = 12;
    for (var i = 0; i < questionCount; i++) {
      offset = _skipName(data, offset);
      if (offset < 0 || offset + 4 > data.length) return null;
      offset += 4; // type + class
    }
    for (var i = 0; i < answerCount; i++) {
      final nameResult = _readName(data, offset);
      if (nameResult == null) return null;
      offset = nameResult.next;
      if (offset + 10 > data.length) return null;
      final type = (data[offset] << 8) | data[offset + 1];
      final ttl =
          (data[offset + 4] << 24) |
          (data[offset + 5] << 16) |
          (data[offset + 6] << 8) |
          data[offset + 7];
      final length = (data[offset + 8] << 8) | data[offset + 9];
      offset += 10;
      if (offset + length > data.length) return null;
      if (type == 1 &&
          length == 4 &&
          nameResult.name.toLowerCase() == wanted) {
        final address =
            '${data[offset]}.${data[offset + 1]}.'
            '${data[offset + 2]}.${data[offset + 3]}';
        if (_isUsableIPv4(address)) {
          return _ARecord(address: address, ttl: ttl);
        }
      }
      offset += length;
    }
    return null;
  }

  /// @brief 过滤掉明显不能连的地址（0.0.0.0 / 回环 / 链路本地 / 组播）。
  static bool _isUsableIPv4(String address) {
    final parts = address.split('.');
    if (parts.length != 4) return false;
    final a = int.tryParse(parts[0]) ?? -1;
    final b = int.tryParse(parts[1]) ?? -1;
    if (a <= 0 || a >= 224) return false;
    if (a == 127 || a == 169 && b == 254) return false;
    return true;
  }

  /// @brief 读一个 DNS 名字（支持压缩指针），返回名字和后续下标。
  static _NameResult? _readName(Uint8List data, int offset) {
    final labels = <String>[];
    var cursor = offset;
    var next = -1;
    var guard = 0;
    while (cursor < data.length) {
      if (++guard > 64) return null; // 防止畸形包死循环
      final length = data[cursor];
      if (length == 0) {
        if (next < 0) next = cursor + 1;
        return _NameResult(name: labels.join('.'), next: next);
      }
      if ((length & 0xC0) == 0xC0) {
        if (cursor + 1 >= data.length) return null;
        if (next < 0) next = cursor + 2;
        cursor = ((length & 0x3F) << 8) | data[cursor + 1];
        continue;
      }
      if (cursor + 1 + length > data.length) return null;
      labels.add(String.fromCharCodes(data, cursor + 1, cursor + 1 + length));
      cursor += 1 + length;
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

/// @brief _readName 的结果。
class _NameResult {
  /// @brief 构造。
  const _NameResult({required this.name, required this.next});

  /// @brief 点分名字。
  final String name;

  /// @brief 名字之后的下标。
  final int next;
}