import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:xterm/xterm.dart';

import '../app/settings_controller.dart';
import '../data/models.dart';
import '../debug/diag_probe.dart';
import '../net/mdns_resolver.dart';
import '../ssh/isolated_ssh_session.dart';
import '../ssh/port_forward_registry.dart';
import '../ssh/port_forward_service.dart';
import '../ssh/ssh_service.dart';
import 'engine/terminal_engine.dart';
import 'engine/terminal_screen_view.dart';
import 'escape_characters.dart';
import 'terminal_fonts.dart';
import 'terminal_output_pump.dart';
import 'terminal_themes.dart';

/// @brief M3c 开关：把真实终端页接到 isolate 里的引擎上（自绘补丁渲染）。
///
/// **默认 false**：正式包仍走 xterm `TerminalView` 那条路，行为与 M3b 完全一致。
/// 打开方式：`flutter build apk --dart-define=NEW_TERMINAL=true`。
const bool newTerminal = bool.fromEnvironment(
  'NEW_TERMINAL',
  defaultValue: false,
);

/// @brief 引擎宿主依赖的最小接口（真机实现是 [TerminalEngine]，测试可注入替身）。
///
/// 为什么不直接依赖 [TerminalEngine]：它的构造函数私有、只能靠 `Isolate.spawn`
/// 起来，单测里没法断言"输入有没有被写进引擎"这类时序。抽一个接口之后，
/// `test/terminal/new_terminal_wiring_test.dart` 用一个假端点就能覆盖开关语义。
abstract class TerminalEngineEndpoint {
  /// @brief 屏幕补丁流（引擎 isolate → UI）。
  Stream<ScreenPatch> get patches;

  /// @brief 把远端输出交给引擎解析。
  void write(String data);

  /// @brief 尺寸变化（旋转 / 键盘起落）。
  void resize(int cols, int rows);

  /// @brief 滚动回看：请求从绝对行号 [fromLine] 开始的历史窗口。
  void scrollTo({required int fromLine, int count = 0});

  /// @brief 滚动回看：回到实时跟随（底部）。
  void scrollToBottom();

  /// @brief 会话事件流（title / bell / mouseMode / 交互式程序）。
  Stream<EngineEvent> get events;

  /// @brief 向引擎要整段 scrollback 文本（复制整段会话 / 存 transcript）。
  Future<String> wholeSessionText();

  /// @brief 停止引擎（真机上是 kill isolate）。
  void dispose();
}

/// @brief [TerminalEngine] → [TerminalEngineEndpoint] 的适配器。
class _IsolateEngineEndpoint implements TerminalEngineEndpoint {
  /// @brief 包一个已经起来的引擎。
  _IsolateEngineEndpoint(this._engine);

  /// @brief 真正的引擎宿主。
  final TerminalEngine _engine;

  @override
  Stream<ScreenPatch> get patches => _engine.patches;

  @override
  void write(String data) => _engine.write(data);

  @override
  void resize(int cols, int rows) => _engine.resize(cols, rows);

  @override
  void scrollTo({required int fromLine, int count = 0}) =>
      _engine.scrollTo(fromLine: fromLine, count: count);

  @override
  void scrollToBottom() => _engine.scrollToBottom();

  @override
  Stream<EngineEvent> get events => _engine.events;

  @override
  Future<String> wholeSessionText() => _engine.wholeSessionText();

  @override
  void dispose() => _engine.dispose();
}

/// @brief M3c：新终端引擎在会话里的宿主（isolate 生命周期 + 屏幕补丁 → controller）。
///
/// 这里同时是**新旧两条路径的唯一分叉点**，两个方向必须分清：
///
/// * 远端回显（服务端输出）→ [writeRemote] → 引擎解析，UI 只收 `ScreenPatch`；
/// * 本地输入（按键 / 粘贴 / 片段）→ [sendInput] → **SSH 会话**，绝不写进引擎。
///   搞反的话屏幕上会出现一份本地"回显"，与远端的 echo 叠成两遍。
///
/// 开关关闭时 [start] 是空操作：**不会创建 isolate**，其余方法全部直接返回，
/// 旧路径一个字节都不受影响。
class TerminalEngineHost {
  /// @brief 构造。
  ///
  /// [enabled] 默认取编译期开关 [newTerminal]；[startEngine] 与 [sendToSession]
  /// 是测试注入口（默认分别走 `TerminalEngine.start` 与"什么都不做"）。
  TerminalEngineHost({
    this.enabled = newTerminal,
    Future<TerminalEngineEndpoint> Function(int cols, int rows)? startEngine,
    void Function(String data)? sendToSession,
    this.onUnavailable,
  }) : _startEngine = startEngine ?? _startIsolate,
       _sendToSession = sendToSession ?? ((_) {});

  /// @brief 是否启用（编译期开关；测试可显式指定）。
  final bool enabled;

  /// @brief 引擎启动器（默认起一个真 isolate）。
  final Future<TerminalEngineEndpoint> Function(int cols, int rows) _startEngine;

  /// @brief 本地输入的唯一出口：SSH 会话。
  final void Function(String data) _sendToSession;

  /// @brief 引擎不可用（启动失败 / 补丁流中断）时的回调，页面据此回退旧路径。
  VoidCallback? onUnavailable;

  /// @brief 引擎端点；没启用或已停止时为 null。
  TerminalEngineEndpoint? _endpoint;

  /// @brief 补丁订阅。
  StreamSubscription<ScreenPatch>? _subscription;

  /// @brief 会话事件订阅。
  StreamSubscription<EngineEvent>? _eventSubscription;

  /// @brief 会话事件流（单订阅 + 缓存：页面订阅之前到达的初值事件不会丢）。
  final StreamController<EngineEvent> _events = StreamController<EngineEvent>();

  /// @brief 补丁驱动的屏幕状态。
  TerminalScreenController? _screen;

  /// @brief 引擎是否已经失败过（失败后 [active] 恒为 false）。
  bool _failed = false;

  /// @brief 宿主是否已销毁：销毁后才起来的引擎要立刻回收。
  bool _disposed = false;

  /// @brief 远端输出写进引擎的次数（测试用：确认输入没有从这里进来）。
  int _writeCount = 0;

  /// @brief 引擎是否正在驱动画面（页面据此选渲染路径 / 是否回退）。
  bool get active =>
      enabled && !_failed && _endpoint != null && _screen != null;

  /// @brief 引擎屏幕状态；引擎没在跑时为 null。
  TerminalScreenController? get screen => active ? _screen : null;

  /// @brief 引擎是否已经失败（启动失败或补丁流中断）。
  bool get failed => _failed;

  /// @brief 远端输出进引擎的次数（只增在 [writeRemote] 里）。
  int get writeCount => _writeCount;

  /// @brief 启动引擎；开关关闭时是空操作。
  ///
  /// 启动失败只记日志并置 [failed]（随后 [onUnavailable] 通知页面回退），
  /// **不会**把异常抛给建连流程 —— 引擎坏了不应该连 SSH 都连不上。
  Future<bool> start({required int cols, required int rows}) async {
    if (!enabled || _endpoint != null) return active;
    _failed = false;
    try {
      final endpoint = await _startEngine(cols, rows);
      if (_disposed) {
        endpoint.dispose();
        return false;
      }
      final screen = TerminalScreenController();
      _endpoint = endpoint;
      _screen = screen;
      _subscription = endpoint.patches.listen(
        screen.applyPatch,
        onError: (Object error) => _fail('补丁流中断：$error'),
        onDone: () => _fail('补丁流结束'),
      );
      // 事件通道单独订阅：它断了不算引擎死（补丁流才决定画面），所以只忽略错误。
      _eventSubscription = endpoint.events.listen(
        _events.add,
        onError: (Object _) {},
      );
      return true;
    } catch (error) {
      _fail('引擎启动失败：$error');
      return false;
    }
  }

  /// @brief 停止引擎并释放补丁订阅（断连 / 重连时用，可再次 [start]）。
  Future<void> stop() async {
    await _stopEndpoint();
  }

  /// @brief 标记不可用：打日志、回收引擎、通知页面回退旧 `TerminalView`。
  void _fail(String reason) {
    if (_failed) return;
    _failed = true;
    // 不能白屏：页面收到通知后会切回旧 `TerminalView`（至少是空屏 + 光标，
    // 而不是一片没有画家的空白）。
    debugPrint('[M3c] 新终端引擎不可用，回退旧 TerminalView：$reason');
    unawaited(_stopEndpoint());
    onUnavailable?.call();
  }

  /// @brief 停引擎（不改变 [failed]）。
  Future<void> _stopEndpoint() async {
    final subscription = _subscription;
    final eventSubscription = _eventSubscription;
    _subscription = null;
    _eventSubscription = null;
    final endpoint = _endpoint;
    _endpoint = null;
    _screen = null;
    await subscription?.cancel();
    await eventSubscription?.cancel();
    endpoint?.dispose();
  }

  /// @brief 远端回显 → 引擎解析；引擎没在跑时返回 false（调用方走旧路径）。
  bool writeRemote(String data) {
    final endpoint = _endpoint;
    if (!active || endpoint == null) return false;
    _writeCount++;
    endpoint.write(data);
    return true;
  }

  /// @brief 尺寸变化 → 引擎重排（引擎侧自己丢弃退化尺寸）。
  void resize(int cols, int rows) {
    if (!active) return;
    _endpoint?.resize(cols, rows);
  }

  /// @brief 滚动回看。
  void scrollTo({required int fromLine, int count = 0}) {
    if (!active) return;
    _endpoint?.scrollTo(fromLine: fromLine, count: count);
  }

  /// @brief 回到实时跟随（底部）。
  void scrollToBottom() {
    if (!active) return;
    _endpoint?.scrollToBottom();
  }

  /// @brief 会话事件流（页面把它接到与老路径相同的那批消费点上）。
  Stream<EngineEvent> get events => _events.stream;

  /// @brief 整段 scrollback 文本（引擎没在跑时返回空串，调用方自己回退）。
  Future<String> wholeSessionText() async {
    final endpoint = _endpoint;
    if (!active || endpoint == null) return '';
    return endpoint.wholeSessionText();
  }

  /// @brief 本地输入 → **SSH 会话**。
  ///
  /// 这是本类唯一处理输入的方法，而且它碰不到引擎 —— M3c 最容易搞反的一条：
  /// 按键必须发给 SSH，由远端回显回来；引擎只解析回显。
  void sendInput(String data) {
    if (data.isEmpty) return;
    _sendToSession(data);
  }

  /// @brief 回收引擎与订阅。
  Future<void> dispose() async {
    _disposed = true;
    onUnavailable = null;
    await _stopEndpoint();
    unawaited(_events.close());
  }

  /// @brief 默认启动器：起一个真 isolate 的引擎。
  static Future<TerminalEngineEndpoint> _startIsolate(
    int cols,
    int rows,
  ) async => _IsolateEngineEndpoint(
    await TerminalEngine.start(
      cols: cols,
      rows: rows,
      maxLines: TerminalSessionController.scrollbackLines,
    ),
  );
}

/// @brief 会话所处的阶段。
///
/// 对应原版 `connecting.xml` 展示连接进度、
/// 以及连接成功后切换到终端视图的过程。
enum TerminalSessionState {
  /// @brief 正在建连 / 认证
  connecting,

  /// @brief 终端可用
  connected,

  /// @brief 远端 shell 正常退出
  closed,

  /// @brief 连接失败
  failed,
}

/// @brief 单个终端会话。
///
/// 负责三件事：
/// 1. **状态机** —— 连接中 / 已连接 / 已断开 / 失败；
/// 2. **字节泵** —— 远端输出喂给 [Terminal]，终端产生的输入写回远端；
/// 3. **修饰键语义** —— 还原原版 Ctrl / Alt 的行为。
class TerminalSessionController extends ChangeNotifier {
  /// @brief 交互式程序（htop/vim 等）是否正在跑。
  ///
  /// 判定完全来自**入站数据**里的私有模式，且**只认备用屏**：
  /// `ESC[?1049h` = 切备用屏（`ESC[?47h` 是它的旧写法），对应的 `...l` 复位。
  /// 鼠标上报模式 `1000h/1002h/1003h` **不算** —— 普通 shell 自己就会开，
  /// 详见下方 `_interactiveOn` 的说明（第 38 轮回归）。
  ///
  /// 用途（第 274/275 轮）：用户实测"进 htop 不能滑（很好），但旋转到横屏又能滑了，
  /// 转回竖屏还能滑"。根因是旋转让**视口变矮**，主屏回滚缓冲立刻出现滚动余量
  /// （`maxScrollExtent > 0`）；xterm 的 `simulateScroll` 只作用于**备用屏**，
  /// 所以只能在这里识别"有交互式程序在跑"，再由页面禁掉手指拖动滚动。
  final ValueNotifier<bool> interactiveProgram = ValueNotifier<bool>(false);

  /// @brief 每次终端输出都自增。
  ///
  /// 让终端那层的 `ScrollConfiguration`（拖动设备集合）能在
  /// **备用屏进出时立刻重算**，而不是等下一次无关的重建。
  ///
  /// 没有它会出这个错：进入 htop/vim 后没有新的重建，页面仍保留"允许拖动"的旧配置，
  /// 于是一边跑全屏程序一边还能滑动主屏回滚 —— 用户实测「交互界面又可以滑动了」。
  /// 备用屏切换序列本身就会产生一次输出，htop 之类持续重绘更是每帧都会命中。
  final ValueNotifier<int> outputTick = ValueNotifier<int>(0);

  /// @brief 入站数据的**滚动尾巴**（最近 24 个字符）。
  ///
  /// 必须要有它：实测（第 281 轮）交互式私有模式会被**分块**送达 —— 现场注入
  /// `ESC[?1000h` 时，服务端回显把 `\x1b`、`[`、`?`、`1`、`0`、`0`、`0`、`h`
  /// 拆进了不同的数据块，只看单块的 `data.contains('\x1b[?')` 永远匹配不上，
  /// 于是第 275 轮那条"识别交互式程序 → 禁手指拖动"的链路对分块序列完全失效。
  /// 拼接"尾巴 + 本块"再扫描，就能跨块命中；尾巴只保留 24 字符，不会误伤。
  String _interactiveTail = '';

  /// @brief 只有**备用屏**才算"有交互式全屏程序在跑"。
  ///
  /// 锐边（第 38 轮，用户报的回归）：早先这里把鼠标上报模式
  /// `1000/1002/1003` 也算了进来，但**普通 shell 自己就会开这些模式**
  /// （readline 的鼠标支持等），于是日常敲命令时标志为真、`dragDevices` 被置空，
  /// 手指滑动彻底失效 —— 表现就是"普通模式下不能滑屏滚动"。
  /// 备用屏 `1049`（htop/vim/less 用它）才是可靠的全屏信号；`47` 是它的旧写法。
  static final RegExp _interactiveOn = RegExp(r'\x1b\[\?(?:1049|47)h');
  /// @brief 备用屏**退出**序列的匹配式，与 `_interactiveOn` 成对使用。
  static final RegExp _interactiveOff = RegExp(r'\x1b\[\?(?:1049|47)l');

  /// @brief 入站数据的唯一入口。
  ///
  /// 先把"滚动尾巴 + 本块"拼起来扫私有模式，再交给终端渲染。
  void _writeToTerminal(String data) {
    final window = _interactiveTail + data;
    // 新路径下这条启发式要让位给引擎事件：备用屏是 xterm 解析出来的事实，两条都
    // 写会把 `interactiveProgram` 拖回正则猜测的结果。老路径（引擎没跑）一字不变。
    if (!_engineHost.active && window.contains('\x1b[?')) {
      // 以窗口里**最后**一个匹配为准（第 282 轮记录的锐边：窗口尾巴里还留着上一个
      // `h` 时，`leaves && !enters` 会把紧随其后的 `l` 当成"又来了一个进入"，
      // 于是退出序列被漏掉、标志永远不复位）。
      final ons = _interactiveOn.allMatches(window).toList();
      final offs = _interactiveOff.allMatches(window).toList();
      final onAt = ons.isEmpty ? -1 : ons.last.start;
      final offAt = offs.isEmpty ? -1 : offs.last.start;
      final leaving = offAt > onAt;
      if (leaving) {
        if (interactiveProgram.value) interactiveProgram.value = false;
      } else if (!interactiveProgram.value) {
        interactiveProgram.value = true;
      }
    }
    _interactiveTail =
        window.length > 24 ? window.substring(window.length - 24) : window;
    // 不在这里同步渲染：只登记到泵里，由泵按帧合并、每帧最多写一截。
    // 远端灌大流量时（`tree` 之类）原来的"每块都 write + 每块都通知重建"
    // 会把主 isolate 拆成上千次小任务，真机上直接表现为卡死（ANR）。
    _outputPump.add(data);
  }

  /// @brief 输出泵：按帧合并 + 限量排空。
  ///
  /// `onWrite` 走 `terminal.write`，`onChanged` 自增 [outputTick] 触发页面重绘 ——
  /// 两者都变成"每帧最多一次"，渲染工作量因此有了上界。
  late final TerminalOutputPump _outputPump = TerminalOutputPump(
    // 诊断构建里顺带量一次写入耗时（正常发版 DiagProbe.enabled 恒为 false，
    // 只多一次常量判断）。
    onWrite: (text) {
      if (!DiagProbe.enabled) {
        _queueWrite(text);
        return;
      }
      final watch = Stopwatch()..start();
      _queueWrite(text);
      watch.stop();
      DiagProbe.logFlush(text.length, watch.elapsed);
    },
    // 写完再自增：此时 `terminal.isUsingAltBuffer` 已是新值，页面据此重算拖动设备。
    onChanged: () => outputTick.value++,
  );

  /// @brief 构造会话控制器；连接所需的数据与交互回调全部由参数注入。
  ///
  /// 创建时不会自动连接，要由调用方显式调用 [connect]。
  TerminalSessionController({
    required this.connection,
    required this.identities,
    required this.hostKeyStore,
    required this.settings,
    this.onHostKeyChallenge,
    this.onPasswordPrompt,
    this.portForwards = const <PortForward>[],
    this.onBell,
  }) {
    // 引擎挂了（启动失败 / 补丁流中断）要立刻通知页面切回旧 `TerminalView`。
    _engineHost.onUnavailable = () {
      if (_disposed) return;
      notifyListeners();
    };
    // 引擎 → 页面的会话回调通道（清单 5.1–5.4）：老路径这些回调挂在 `terminal`
    // 上，新路径的远端输出只进 isolate，所以必须同样接住这一条。
    _engineEventSub = _engineHost.events.listen(
      _handleEngineEvent,
      onError: (Object _) {},
    );
  }

  /// @brief 本会话对应的连接配置（地址、端口、昵称等）。
  final Connection connection;
  /// @brief 认证可用的私钥/身份列表。
  final List<Identity> identities;
  /// @brief 主机密钥仓库，用于连接时的已知主机校验。
  final HostKeyStore hostKeyStore;
  /// @brief 应用设置，字号、终端类型、响铃模式等都从这里读。
  final SettingsController settings;
  /// @brief 主机密钥质询回调。
  ///
  /// 交互式回调归「当前附着在会话上的终端页」所有。
  ///
  /// 会话可能在没有界面的时候继续跑（原版靠前台 Service，本项目靠
  /// `SessionHost`），此时没有页面可以弹窗，两个回调为 null：
  /// 主机密钥校验按拒绝处理，密码提示返回 null。
  HostKeyConfirm? onHostKeyChallenge;
  /// @brief 密码/口令提示回调；没有界面附着时为 null，此时返回 null。
  CredentialPrompt? onPasswordPrompt;

  /// @brief 端口转发通知上「停止」动作的文案（原版 `@string/disconnect`）。
  ///
  /// 本地化要 `BuildContext`，所以由界面层注入，默认英文。
  String disconnectLabel = 'Disconnect';

  /// @brief 挂在 [connection] 上的端口转发。
  ///
  /// 会话建立后自动启动，断开时回收 ——
  /// 对应原版把转发绑在连接上（`portforward.connection`）的行为。
  final List<PortForward> portForwards;

  /// @brief 终端响铃回调。
  ///
  /// 原版按 `terminal:bell_mode` 决定震动 / 通知 / 忽略。
  void Function()? onBell;

  /// @brief 回滚缓冲行数。
  ///
  /// 依据：原版 `TermSession` 的 `TRANSCRIPT_ROWS = 0x2710`，即 **10000 行**。
  static const int scrollbackLines = 10000;

  /// @brief `terminal:font_size` 到 Flutter 逻辑字号的换算系数。
  ///
  /// **1.0 = 原版口径**：设置值就是 dp，原版在
  /// `EmulatorView.setTextSize(int)` 里做的是
  /// `mTextSize = (int)(textSize * mDensity)`（反汇编见
  /// `.research/dex/emulatorview_dump.txt`：`int-to-float` → `iget mDensity`
  /// → `mul-float`），默认值 8 → 本机 dpr 3.0 下 **24 px** 字形。
  /// Flutter 的 `fontSize` 单位就是逻辑像素（dp），所以原值直接用即可。
  ///
  /// 曾经写成 1.75（8 → 14dp → 42px 字形），实测行距 51px，
  /// 比原版大一倍多 —— 用户要求"字体大小和原版一致"，故改回 1.0。
  static const double fontSizeScale = 1.0;

  /// @brief 底层 xterm 终端实例，承载回滚缓冲与转义序列解析。
  late final Terminal terminal = Terminal(
    maxLines: scrollbackLines,
    // **不重排**：原版终端是 Android Terminal Emulator 的 emulatorview，
    // `TerminalEmulator.setScreenSize()` 只把每行按新宽度裁/补，**从不重新折行**。
    // xterm 默认会 reflow（合并被换行的行、再按新宽度重折），旋转时本地网格与
    // 远端 shell 的重绘对不齐，历史行就被覆盖 —— 用户实测"转回竖屏 pwd 没了"。
    // 关掉 reflow 后行为与原版一致：内容永不因旋转而丢失。
    reflowEnabled: false,
    platform: TerminalTargetPlatform.android,
    onOutput: _handleTerminalOutput,
    onResize: _handleTerminalResize,
    onBell: _handleBell,
    onTitleChange: _handleTitleChange,
  );

  /// @brief M3c：新终端引擎宿主（开关关闭时**不会**创建 isolate）。
  ///
  /// 远端输出只进引擎（UI 收脏行补丁），本地输入只进 SSH 会话 —— 见
  /// [TerminalEngineHost] 的类文档。
  late final TerminalEngineHost _engineHost = TerminalEngineHost(
    enabled: newTerminal,
    sendToSession: (data) => _session?.write(data),
  );

  /// @brief 是否已经销毁（销毁后引擎回调不能再 `notifyListeners`）。
  bool _disposed = false;

  /// @brief 引擎会话事件订阅（新路径专用，构造时就挂上）。
  StreamSubscription<EngineEvent>? _engineEventSub;

  /// @brief 引擎当前的鼠标上报模式（老路径读 `terminal.mouseMode`）。
  MouseMode _engineMouseMode = MouseMode.none;

  /// @brief 引擎当前是否在备用屏（老路径读 `terminal.isUsingAltBuffer`）。
  bool _engineAltScreen = false;

  /// @brief 底层 SSH 会话，未连接或已断开时为 null。
  SshSession? _session;
  /// @brief 远端输出流的订阅，断开时取消。
  StreamSubscription<String>? _outputSubscription;

  /// @brief 本次会话的端口转发运行时，会话建立后创建、断开时回收。
  PortForwardControl? _forwardService;

  /// @brief 当前会话状态，初始为 [TerminalSessionState.connecting]。
  TerminalSessionState _state = TerminalSessionState.connecting;
  /// @brief 连接进度文案，显示在连接页上。
  String _progress = '正在连接';
  /// @brief 连接失败的原因，失败时非 null。
  SshFailure? _failure;
  /// @brief 远端通过转义序列设置的窗口标题，可能为 null。
  String? _terminalTitle;
  /// @brief 当前终端列数，随 [Terminal] 的 resize 回调更新。
  int _columns = 80;

  /// @brief 初始行数。
  ///
  /// 原版 `initializeEmulator(80, 25)`，所以是 25 行而不是常见的 24。
  int _rows = 25;

  /// @brief Ctrl 待生效标志。
  ///
  /// 原版按下 Ctrl 后按钮保持高亮，作用于**下一个字符**。
  bool _ctrlArmed = false;

  /// @brief Alt 待生效标志。原版按下 Alt 会**立刻发送一个 ESC**，并保持高亮。
  bool _altArmed = false;

  /// @brief 用户按音量键临时调整的字号；为 null 时用设置里的值。
  int? _fontSizeOverride;

  /// @brief 当前会话状态。
  ///
  /// 页面用 [ChangeNotifier] 的通知机制监听它的变化。
  TerminalSessionState get state => _state;
  /// @brief 连接进度文案，连接过程中会被不断更新。
  String get progress => _progress;

  /// @brief 连接过程中的握手日志（滚动追加，底部逐行显示）。
  ///
  /// 原版连接中那一屏底部的 libssh 文本**不是静态文案**：它是 libssh 的
  /// SSH_OPTIONS_LOG 实时输出（ssh_connect / kex / hostkeys / auth ... 一行行往下
  /// 滚）。我们照同一口径把每个阶段记成一行，英文输出。
  List<String> get connectLog => _connectLog;
  final List<String> _connectLog = <String>[];

  /// @brief 阶段文案 → 英文日志行（与原版 libssh 行同样的 ssh_connect: 前缀）。
  static String _logLine(String message) {
    const map = <String, String>{
      '正在解析主机名': 'resolving host name',
      '正在建立 TCP 连接': 'opening TCP connection',
      '正在进行主机密钥交换': 'kex: exchanging host keys',
      '正在打开终端': 'channel: requesting pty and shell',
    };
    if (message.startsWith('已解析 ')) {
      return 'ssh_connect: resolved ${message.substring(4)}';
    }
    if (message.startsWith('正在连接 ')) {
      return 'ssh_connect: connecting to ${message.substring(5)}';
    }
    final mapped = map[message];
    if (mapped != null) return 'ssh_connect: $mapped';
    final ascii = message.codeUnits.every((c) => c < 128);
    return 'ssh_connect: ${ascii ? message : 'working'}';
  }
  /// @brief 失败原因，未失败时为 null。
  SshFailure? get failure => _failure;

  /// @brief 会话标题。
  ///
  /// 优先用远端通过转义序列设置的标题，否则用连接昵称。
  String get title =>
      (_terminalTitle == null || _terminalTitle!.isEmpty)
          ? connection.nickname
          : _terminalTitle!;

  /// @brief Ctrl 是否处于待生效（高亮）状态。
  bool get ctrlArmed => _ctrlArmed;
  /// @brief Alt 是否处于待生效（高亮）状态。
  bool get altArmed => _altArmed;

  /// @brief 当前字号（逻辑像素）。
  ///
  /// 由设置里的原始值乘 [fontSizeScale] 换算而来。
  double get fontSize {
    final raw = _fontSizeOverride ?? settings.terminalFontSize;
    return raw * fontSizeScale;
  }

  /// @brief 当前字号对应的原始设置值，用于设置页回显。
  int get fontSizeSetting => _fontSizeOverride ?? settings.terminalFontSize;

  /// @brief 新终端引擎是否正在驱动画面（页面据此选渲染路径 / 回退）。
  bool get newTerminalActive => _engineHost.active;

  /// @brief 新终端引擎是否启用（编译期开关 [newTerminal]）。
  bool get newTerminalEnabled => _engineHost.enabled;

  /// @brief 引擎驱动的屏幕状态；引擎没在跑时为 null。
  TerminalScreenController? get newTerminalScreen => _engineHost.screen;

  /// @brief 当前鼠标上报模式（清单 5.3）。
  ///
  /// 新路径读引擎事件（旧 `Terminal` 根本没被喂）；老路径仍读 `terminal.mouseMode`，
  /// 行为与改动前一字不差。
  MouseMode get mouseMode =>
      newTerminalActive ? _engineMouseMode : terminal.mouseMode;

  /// @brief 是否在备用屏（清单 5.4）。
  ///
  /// 新路径读引擎事件（xterm 解析出来的**事实**）；老路径读旧 `Terminal`。
  bool get usingAltScreen =>
      newTerminalActive ? _engineAltScreen : terminal.isUsingAltBuffer;

  /// @brief 引擎滚动回看：请求从绝对行号 [fromLine] 开始的历史窗口。
  void scrollEngineTo({required int fromLine, int count = 0}) =>
      _engineHost.scrollTo(fromLine: fromLine, count: count);

  /// @brief 引擎滚动回看：回到实时跟随（底部）。
  void scrollEngineToBottom() => _engineHost.scrollToBottom();

  /// @brief 新引擎渲染路径下的尺寸同步（旧路径由 `TerminalView` 自己 resize）。
  ///
  /// 新路径没有 `TerminalView` 帮忙，行列数得由页面按网格算出来交给这里：
  /// `terminal.resize` 会触发 [Terminal.onResize] → [_handleTerminalResize]，
  /// 在那里把引擎与远端 PTY 一起同步（退化尺寸由引擎侧丢弃）。
  void resizeFromLayout(
    int cols,
    int rows, {
    int pixelWidth = 0,
    int pixelHeight = 0,
  }) {
    if (cols < 1 || rows < 1) return;
    if (cols == _columns && rows == _rows) return;
    terminal.resize(cols, rows, pixelWidth, pixelHeight);
  }

  /// @brief 传给 [Terminal] 的字体样式（字号与字体族）。
  TerminalStyle get textStyle => TerminalStyle(
        fontSize: fontSize,
        fontFamily: TerminalFonts.familyOf(settings.terminalFont),
        fontFamilyFallback: TerminalFonts.fallback,
      );

  /// @brief 终端原始配色主题，供菜单、失败页等使用。
  TerminalTheme get theme => JuiceTerminalThemes.build(settings.terminalThemeIndex);

  /// @brief 终端**画布**用的配色：底色额外叠一层白色（原版实测 12%）。
  ///
  /// `TerminalView` 自己会画底色，所以必须把叠加写进传给它的主题里；
  /// [theme] 保持原始值，供菜单/失败页等其它地方使用。
  TerminalTheme get surfaceTheme => JuiceTerminalThemes.build(
        settings.terminalThemeIndex,
        surfaceOverlay: JuiceTerminalThemes.surfaceOverlay,
      );

  /// @brief 快捷键栏底色。
  ///
  /// 原版比画布略暗，见 [JuiceTerminalThemes.keyBarOverlay]。
  Color get keyBarBackground => JuiceTerminalThemes.blendWithForeground(
        settings.terminalThemeIndex,
        JuiceTerminalThemes.keyBarOverlay,
      );

  /// @brief 等交互回调贴上（最多 5 秒，每 50ms 查一次）。
  ///
  /// 消除 `SessionHost.acquire` 与 `terminal_page` 之间"先建会话、后挂回调"的竞态：
  /// 首次连接新主机时，主机密钥质询会早于回调到达。
  Future<T?> _awaitHandler<T>(T? Function() read) async {
    var value = read();
    for (var i = 0; i < 100 && value == null; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
      value = read();
    }
    return value;
  }

  /// @brief 建立连接。
  Future<void> connect() async {
    _state = TerminalSessionState.connecting;
    _failure = null;
    _progress = '正在连接 ${connection.address}:${connection.port}';
    notifyListeners();

    try {
      // M3c：开关打开时先把引擎 isolate 起来（关闭时是空操作）。
      // 启动失败只记日志并通知页面回退旧 `TerminalView`，**不影响建连**。
      await _engineHost.start(cols: _columns, rows: _rows);
      DiagProbe.mark('ssh connect begin');
      // 页面附着与会话开始连接之间存在竞态：`SessionHost.acquire` 先构造控制器
      // （`connect()` 随即开始），`terminal_page` 之后才
      // `_controller.onHostKeyChallenge = …`。首次连接**新主机**时，主机密钥质询
      // 会早于回调到达；若此时立刻拒绝，"全新安装后第一次连接任何新主机"必然
      // 失败，界面还只显示误导性的"连接超时"（第 26 轮定位到）。
      // 所以这里**短暂等待**回调贴上；确实没有页面附着（后台会话）才拒绝。
      Future<HostKeyVerdict> confirmHostKey(HostKeyChallenge challenge) async {
        final handler = await _awaitHandler(() => onHostKeyChallenge);
        if (handler == null) return HostKeyVerdict.rejected;
        return handler(challenge);
      }

      // 口令提示同理：早到一步就拿不到页面回调，直接放弃会表现成认证失败。
      Future<String?> askPassword(String prompt, bool echo) async {
        final handler = await _awaitHandler(() => onPasswordPrompt);
        if (handler == null) return null;
        return handler(prompt, echo);
      }

      /// 原版连接中底部是 libssh 实时握手日志（一行行往下滚），不是静态文案；
      /// 这里按同样口径追加：ssh_connect: <阶段>，只留最近 8 行。
      void appendLog(String line) {
        if (_connectLog.isNotEmpty && _connectLog.last == line) return;
        _connectLog.add(line);
        if (_connectLog.length > 8) _connectLog.removeAt(0);
      }

      void reportProgress(String message) {
        _progress = message;
        appendLog(_logLine(message));
        notifyListeners();
      }

      final IsolateSshSession session;
      session = await IsolateSshSession.open(
        connection: connection,
        identities: identities,
        hostKeyStore: hostKeyStore,
        onHostKey: confirmHostKey,
        onPassword: askPassword,
        onProgress: reportProgress,
        terminalType: settings.terminalType,
        columns: _columns,
        rows: _rows,
        useUtf8: settings.terminalUtf8,
        agentForwarding: settings.sshAgentForwarding,
        portForwards: portForwards,
        disconnectLabel: disconnectLabel,
        // SSH 跑在独立 isolate 里，UI 侧解析好的地址必须显式传过去。
        mdnsAddress: MdnsResolver.lookupCached(connection.address),
      );
      DiagProbe.mark('ssh connect returned');

      _session = session;
      _state = TerminalSessionState.connected;

      // 端口转发：真正的监听与拨通道都在 worker isolate 里完成，
      // 这里只把控制端登记到注册表，供转发列表页的开关使用。
      if (portForwards.isNotEmpty) {
        final control = session.portForwardControl;
        _forwardService = control;
        if (connection.id != 0) {
          PortForwardRegistry.instance.register(connection.id, control);
        }
      }

      // 远端输出按 UTF-8 流式解码：用 StreamTransformer 形式可以正确处理
      // 被切分到两个数据块里的多字节字符（直接对每块 decode 会出现乱码）。
      final decoded = session.output
          .cast<List<int>>()
          .transform(settings.terminalUtf8
              ? const Utf8Decoder(allowMalformed: true)
              : const Latin1Decoder());
      _outputSubscription = decoded.listen(
        _writeToTerminal,
        onDone: _handleRemoteClosed,
        onError: (Object error) {
          _fail(SshFailure.from(error, connection));
        },
      );

      notifyListeners();
    } catch (error) {
      _fail(error is SshFailure ? error : SshFailure.from(error, connection));
    }
  }

  /// @brief 主动断开当前会话。
  ///
  /// 由终端页在「返回键 → 否」这条路径上调用，对应原版
  /// `BackgroundPrompt` 选择「否」时执行的断连分支。
  Future<void> disconnect() async {
    await _teardown();
    if (_state != TerminalSessionState.failed) {
      _state = TerminalSessionState.closed;
    }
    notifyListeners();
  }

  /// @brief 断开并重新连接。
  Future<void> reconnect() async {
    await _teardown();
    await connect();
  }

  /// @brief 把会话置为失败态并广播原因。
  void _fail(SshFailure failure) {
    _failure = failure;
    _state = TerminalSessionState.failed;
    notifyListeners();
  }

  /// @brief 远端输出流正常结束（shell 退出）时的收尾处理。
  void _handleRemoteClosed() {
    // shell 退出前可能还有一帧积压，先同步写完再置为关闭，避免尾部输出丢失。
    _outputPump.flushNow();
    if (_state == TerminalSessionState.connected) {
      _state = TerminalSessionState.closed;
      notifyListeners();
    }
  }

  // ---------------------------------------------------------- 终端回调 --

  /// @brief 设备属性（DA）应答：`ESC[?1;2c` / `ESC[>0;276;0c` 这类。
  ///
  /// xterm 会替终端回答设备属性查询（`ESC[c` → `ESC[?1;2c`），但它自己的解析器把
  /// **任何**以 `c` 结尾的 CSI 都当查询 —— 分不清自己那条应答和查询的区别。于是
  /// 远端 pty 只要处于回显状态（shell 提示符下、vi 启动早期等），应答被回显回来就
  /// **再触发一次应答**，形成无限 ping-pong。设备实测（`tools/_sshd.py --alt-screen`，
  /// 服务端日志里刷满 `收到 7 字节: b'\x1b[?1;2c'`）：vi 拿到的是这串垃圾当输入，
  /// 这正是用户报的"vi 不能输入、屏幕上出现字面 `^[[?1;2c`、按 `:` 也进不了命令模式"。
  ///
  /// 所以把这类应答**整条丢掉**，循环两个方向都断掉（我们不回答 → 远端没得回显；
  /// 万一远端回显过来，xterm 再生成的应答同样被丢掉）。原版 JuiceSSH 的老终端也不做
  /// 这套应答，丢掉反而更接近 1:1。
  static final RegExp _deviceAttributesAnswer =
      RegExp(r'^\x1b\[[>?][0-9;]*c$');

  /// @brief 待写入终端的远端输出缓冲。
  ///
  /// `tree` / `yes` 这类命令会以极高的频率产生小块输出，逐块 `terminal.write` 会把
  /// UI 线程占满，返回手势/按键都要排队 —— 用户实测"back 不能立刻退出终端"。
  /// 这里把同一轮事件循环内的输出合并成一次写入，交互永远是优先的。
  final StringBuffer _pendingOutput = StringBuffer();
  bool _flushScheduled = false;

  /// @brief 把一段远端输出排进缓冲，下一轮事件循环统一写入。
  void _queueWrite(String text) {
    _pendingOutput.write(text);
    // 洪峰保护：远端一次刷出几十万字符时，若让解析把事件循环喂满，
    // 返回键/滑动就要排在后面（原版靠后台线程解析，我们没有那条线程）。
    // 超过上限时保留**尾部**（用户真正需要看到的是最后几屏），丢掉中间——
    // 保证交互事件永远能在下一帧被处理。
    if (_pendingOutput.length > _maxPendingChars) {
      final all = _pendingOutput.toString();
      final tail = all.substring(all.length - _keepTailChars);
      _pendingOutput.clear();
      _pendingOutput.write(tail);
    }
    if (_flushScheduled) return;
    _flushScheduled = true;
    Timer.run(_flushPendingOutput);
  }

  /// @brief 单轮事件循环最多喂给终端多少**字符**（不是字节）。
  ///
  /// 定这个数的目的不是吞吐，而是**交互优先级**：xterm 的解析是同步的，
  /// 一次性 `write` 几十万字符会让 UI 线程连续几帧都回不来，返回键/滑动只能排队
  /// （用户实测"退出终端要卡一下"）。改成每轮只吃一小块，块与块之间把事件循环
  /// 让回去，输入事件永远能在毫秒级被处理 —— 效果等同于"交互线程优先"。
  /// 转义序列被切断是安全的：xterm 的解析器本身就是增量状态机。
  static const int _outputChunkSize = 4096;

  /// @brief 未解析输出超过这个字符数就丢弃中间部分（交互优先）。
  static const int _maxPendingChars = 512 * 1024;

  /// @brief 洪峰丢弃时保留的尾部字符数。
  static const int _keepTailChars = 64 * 1024;


  /// @brief 把缓冲按小块喂进终端，剩下的下一轮继续。
  void _flushPendingOutput() {
    _flushScheduled = false;
    if (_pendingOutput.isEmpty) return;
    final pending = _pendingOutput.toString();
    _pendingOutput.clear();
    if (pending.length <= _outputChunkSize) {
      _writeRemote(pending);
      return;
    }
    _writeRemote(pending.substring(0, _outputChunkSize));
    _pendingOutput.write(pending.substring(_outputChunkSize));
    _flushScheduled = true;
    Timer.run(_flushPendingOutput);
  }

  /// @brief 远端输出的一小块往哪写：新引擎（开关打开）或旧 [Terminal]。
  ///
  /// 这是 M3c 的数据流分叉点。引擎在跑时只进引擎，旧 `Terminal` 不再解析远端
  /// 输出（否则 UI isolate 又要把解析成本背回来）；引擎没在跑时与原来一字不差。
  void _writeRemote(String text) {
    if (_engineHost.writeRemote(text)) return;
    terminal.write(text);
  }

  /// @brief 终端要往远端发送数据。
  void _handleTerminalOutput(String data) {
    final session = _session;
    if (session == null || _state != TerminalSessionState.connected) return;

    if (_deviceAttributesAnswer.hasMatch(data)) {
      return;
    }

    var payload = data;

    // Ctrl 待生效：把下一个字符转成控制字符，然后解除待生效状态。
    // 这正是原版 `EmulatorView.sendControlKey()` 的行为。
    if (_ctrlArmed && payload.length == 1) {
      final converted = _controlCharacter(payload.codeUnitAt(0));
      if (converted != null) {
        payload = String.fromCharCode(converted);
        _setCtrlArmed(false);
      }
    }

    // 输入**只**发往 SSH 会话（引擎只解析远端回显）：`sendInput` 的实现里
    // 根本没有引擎写入路径，搞反会让屏幕出现两份回显。
    _engineHost.sendInput(payload);
  }

  /// @brief 字符 → 控制字符。
  ///
  /// 与原版 emulator 的换算一致：
  /// `a`–`z` 映射到 1–26，`@`–`_`（含 `[ \ ] ^ _`）映射到 0–31，`?` 映射到 127。
  static int? _controlCharacter(int code) {
    if (code >= 0x61 && code <= 0x7A) return code - 0x60; // a-z → ^A..^Z
    if (code >= 0x40 && code <= 0x5F) return code - 0x40; // @A-Z[\]^_ → 0..31
    if (code == 0x3F) return 0x7F; // ? → DEL
    return null;
  }

  /// @brief 终端尺寸回调：记住新的列 / 行数，同步引擎与远端 PTY。
  ///
  /// 旧路径由 `TerminalView` 在布局里触发；新路径由页面算好网格后调
  /// [resizeFromLayout] 触发，两条路最终都落到这里，所以引擎/PTY 都不会漏。
  void _handleTerminalResize(
    int width,
    int height,
    int pixelWidth,
    int pixelHeight,
  ) {
    _columns = width;
    _rows = height;
    _engineHost.resize(width, height);
    _session?.resize(width, height, pixelWidth: pixelWidth, pixelHeight: pixelHeight);
  }

  /// @brief 响铃回调，按设置里的响铃模式决定震动 / 通知 / 忽略。
  void _handleBell() {
    // "终端确实收到了 \a" 的直接证据（release 构建也会打到 logcat 的 flutter 标签）。
    // 没有这行时，"模式 1 下没有通知"既可能是走了震动分支，也可能是铃压根没响。
    switch (settings.terminalBellMode) {
      case 1:
        // 震动
        HapticFeedback.vibrate();
      case 2:
        onBell?.call();
      default:
        break;
    }
  }

  /// @brief 窗口标题变化回调（远端通过转义序列设置）。
  void _handleTitleChange(String title) {
    _terminalTitle = title;
    notifyListeners();
  }

  /// @brief 引擎会话事件：分派到与老路径**完全相同**的消费点。
  ///
  /// 老路径是 xterm `Terminal` 直接回调 `_handleBell` / `_handleTitleChange`、
  /// 页面直接读 `terminal.mouseMode` / `interactiveProgram`；新路径的远端输出只进
  /// 引擎 isolate，事件从那边过端口来，这里再把它们落到同一批字段/通知器上。
  void _handleEngineEvent(EngineEvent event) {
    if (_disposed) return;
    switch (event.kind) {
      case EngineEvent.kindTitle:
        _handleTitleChange(event.text);
      case EngineEvent.kindBell:
        _handleBell();
      case EngineEvent.kindMouseMode:
        if (_engineMouseMode == event.mouseMode) return;
        _engineMouseMode = event.mouseMode;
        // 手势语义（滚轮转发 / 禁止拖动）要在下一次构建前重算。
        notifyListeners();
      case EngineEvent.kindInteractiveProgram:
        if (_engineAltScreen == event.interactive) return;
        _engineAltScreen = event.interactive;
        if (interactiveProgram.value != event.interactive) {
          interactiveProgram.value = event.interactive;
        }
        notifyListeners();
    }
  }

  // ------------------------------------------------------------ 按键 --

  /// @brief 处理额外键行抛出的 tag。
  ///
  /// 正数 tag 是 Android `KeyEvent` 键码，映射到 xterm 的 [TerminalKey]，
  /// 这样连 `DECCKM`（应用方向键模式）都能像原版一样被正确响应 ——
  /// 原版正是把按键交回系统分发、由终端模拟器生成序列的。
  void handleKeyTag(int tag) {
    final session = _session;

    switch (tag) {
      case KeyTag.pipe:
      case KeyTag.minus:
      case KeyTag.slash:
        // 这三个键面是**可打印字符**（`|` `-` `/`）。原版把它们当按键交给系统分发、
        // 由终端模拟器翻译成字符；但 xterm 的默认输入处理器里**没有**
        // `TerminalKey.minus` / `TerminalKey.slash` 分支（整个包里这两个名字只出现在
        // `qt_keyname.dart` / `input_map.dart` 的映射表里），`keyInput` 会返回 false
        // 且什么都不发 —— 用户实测"按了 `/` 和 `-` 没有输入任何字符"正是如此。
        // 所以和 `|` 走同一条路：直接写字符。
        terminal.textInput(switch (tag) {
          KeyTag.minus => '-',
          KeyTag.slash => '/',
          _ => '|',
        });
        return;

      case KeyTag.ctrl:
        _setCtrlArmed(!_ctrlArmed);
        return;

      case KeyTag.alt:
        // 原版：立刻写入一个 ESC 作为 meta 前缀，同时切换高亮。
        _setAltArmed(!_altArmed);
        session?.writeBytes(const [0x1b]);
        return;

      case KeyTag.fn:
      case KeyTag.backToMain:
      case KeyTag.toggleKeyboard:
        // 这三个由界面层处理（翻页 / 切换软键盘），此处不产生终端输入。
        return;
    }

    // F1–F12：序列随终端类型变化。
    final functionNumber = KeyTag.functionKeyNumber(tag);
    if (functionNumber > 0) {
      final sequence =
          EscapeCharacters(settings.terminalType).functionKey(functionNumber);
      // 原版 vt100 的 F11/F12 是空串，按下不发送任何内容。
      if (sequence.isNotEmpty) session?.write(sequence);
      return;
    }

    final key = _terminalKeyForAndroidKeyCode(tag);
    if (key == null) return;
    terminal.keyInput(key, ctrl: _ctrlArmed, alt: _altArmed);

    // 原版 `keyboardPress` 在走完按键分发后调用 `n()`，会**把 Ctrl 与 Alt
    // 两个锁定状态一起清掉** —— 也就是说它们只作用于紧接的一个按键。
    if (_ctrlArmed || _altArmed) {
      _ctrlArmed = false;
      _altArmed = false;
      notifyListeners();
    }
  }

  /// @brief Android `KeyEvent` 键码 → xterm 按键；无对应项时返回 null。
  static TerminalKey? _terminalKeyForAndroidKeyCode(int keyCode) {
    switch (keyCode) {
      case KeyTag.dpadUp:
        return TerminalKey.arrowUp;
      case KeyTag.dpadDown:
        return TerminalKey.arrowDown;
      case KeyTag.dpadLeft:
        return TerminalKey.arrowLeft;
      case KeyTag.dpadRight:
        return TerminalKey.arrowRight;
      case KeyTag.tab:
        return TerminalKey.tab;
      case KeyTag.minus:
        return TerminalKey.minus;
      case KeyTag.slash:
        return TerminalKey.slash;
      case KeyTag.pageUp:
        return TerminalKey.pageUp;
      case KeyTag.pageDown:
        return TerminalKey.pageDown;
      case KeyTag.escape:
        return TerminalKey.escape;
      case KeyTag.moveHome:
        return TerminalKey.home;
      case KeyTag.moveEnd:
        return TerminalKey.end;
      default:
        return null;
    }
  }

  /// @brief 翻转 Ctrl 待生效状态（新路径键位条直接调它，清单 1.6）。
  ///
  /// 老路径由 `handleKeyTag(KeyTag.ctrl)` 翻转；新路径的键位条不再经过旧
  /// `Terminal`，所以把同样的翻转暴露出来，状态仍然只有这一份。
  void toggleCtrl() => _setCtrlArmed(!_ctrlArmed);

  /// @brief 翻转 Alt 待生效状态（新路径键位条直接调它，清单 1.6）。
  void toggleAlt() => _setAltArmed(!_altArmed);

  /// @brief 设置 Ctrl 待生效状态并刷新界面高亮。
  void _setCtrlArmed(bool value) {
    _ctrlArmed = value;
    notifyListeners();
  }

  /// @brief 设置 Alt 待生效状态并刷新界面高亮。
  void _setAltArmed(bool value) {
    _altArmed = value;
    notifyListeners();
  }

  /// @brief 解除两个修饰键的待生效状态（例如点开菜单时）。
  void clearModifiers() {
    if (!_ctrlArmed && !_altArmed) return;
    _ctrlArmed = false;
    _altArmed = false;
    notifyListeners();
  }

  // ---------------------------------------------------------- 字号 --

  /// @brief 在会话中调整字号。原版支持用音量键操作。
  void adjustFontSize(int delta) {
    final next = (fontSizeSetting + delta).clamp(1, 30);
    if (next == fontSizeSetting) return;
    _fontSizeOverride = next;
    // 原版用 `Config.h("terminal:font_size", …)` 持久化，所以音量键改过的字号
    // 下次连接仍然生效（规范里 `terminal:font_size` 那一行）。
    SettingsController.instance.setTerminalFontSize(next);
    notifyListeners();
  }

  // ---------------------------------------------------------- 输入 --

  /// @brief 粘贴文本。走 [Terminal.paste] 以便遵循远端的 bracketed paste 设置。
  void paste(String text) => terminal.paste(text);

  /// @brief 直接在会话里执行一条命令（用于 Snippet）。
  ///
  /// 原版行为是把命令内容写入终端（而不是另开 exec 通道），
  /// 这样用户能看见命令回显，也符合"在会话里跑脚本"的预期。
  void runSnippet(String content) {
    if (content.isEmpty) return;
    _session?.write(content.endsWith('\n') ? content : '$content\n');
  }

  /// @brief 往会话写入原始字节（例如 Ctrl+C）。
  void sendBytes(List<int> bytes) => _session?.writeBytes(bytes);

  /// @brief 往会话写入文本。
  void sendText(String text) => _session?.write(text);

  /// @brief 取当前会话的可见文本，用于 "Copy (whole session)"。
  ///
  /// 新引擎路径下旧 `Terminal` 不再解析远端输出（缓冲是空的），所以从这里
  /// 回落到引擎屏幕的可见窗口文本 —— 引擎协议目前只吐可见窗口，见风险说明。
  String get bufferText {
    final screen = _engineHost.screen;
    if (screen != null) return screen.rows.join('\n').trimRight();
    return terminal.buffer.getText().trimRight();
  }

  /// @brief 取整段会话文本（"Copy (whole session)" / 存 / 分享 transcript，清单 4.6）。
  ///
  /// 新路径必须问引擎要：local `Terminal` 的缓冲在 new 模式下**根本没被喂**，
  /// 用 [bufferText] 只会拿到空或陈旧内容。请求走 requestId 的请求/响应，
  /// 不把整段文本塞进每帧补丁。
  Future<String> wholeSessionText() async {
    if (!_engineHost.active) return terminal.buffer.getText().trimRight();
    final text = await _engineHost.wholeSessionText();
    if (text.isNotEmpty) return text.trimRight();
    // 引擎没回（超时 / 正好在重连）：退回可见窗口，至少不是空字符串。
    final screen = _engineHost.screen;
    return (screen?.rows.join('\n') ?? '').trimRight();
  }

  /// @brief 回收会话资源：停端口转发、取消输出订阅、关闭 SSH 会话。
  Future<void> _teardown() async {
    // 先把泵里积压的尾巴写完再拆会话：否则断连时最后几帧的输出会丢。
    _outputPump.flushNow();
    // 引擎跟着这条会话走：断连后重连要拿一块干净的屏幕，避免旧内容残留。
    await _engineHost.stop();
    final forwardService = _forwardService;
    _forwardService = null;
    if (forwardService != null) {
      if (connection.id != 0) {
        PortForwardRegistry.instance.unregister(connection.id, forwardService);
      }
      await forwardService.close();
    }
    await _outputSubscription?.cancel();
    _outputSubscription = null;
    await _session?.close();
    _session = null;
  }

  /// @brief 本地清屏：RIS + 清屏 + 清回滚 + 光标归位。
  ///
  /// 只作用于本地终端模型，绝不把控制序列当输入发给远端 —— 否则远端 shell 的
  /// 行编辑缓冲里会残留 `ESC[H` 之类的垃圾（见 `terminal_page.dart` 的 clear 分支）。
  void clearScreen() {
    const sequence = '\u001bc\u001b[2J\u001b[3J\u001b[H';
    // 新引擎路径下旧 Terminal 的缓冲是空的，清屏要发到引擎那边。
    if (!_engineHost.writeRemote(sequence)) terminal.write(sequence);
    // 本地写入不经过输出泵，得自己通知一次重绘。
    outputTick.value++;
  }

  /// @brief 释放控制器：先断开会话（含引擎 isolate），再交给父类销毁通知机制。
  @override
  Future<void> dispose() async {
    _disposed = true;
    await _engineEventSub?.cancel();
    _engineEventSub = null;
    await _teardown();
    await _engineHost.dispose();
    super.dispose();
  }
}
