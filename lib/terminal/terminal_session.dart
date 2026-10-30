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
import 'escape_characters.dart';
import 'reflow_diag.dart';
import 'terminal_fonts.dart';
import 'terminal_output_pump.dart';
import 'terminal_reflow.dart';
import 'terminal_themes.dart';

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
    if (window.contains('\x1b[?')) {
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
  });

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
  ///
  /// 用 [ReflowingTerminal] 而不是裸 `Terminal`：它的 `resize` 覆写实现了
  /// "快照 → 改尺寸 → 按新列宽逐字符重放"，也就是原版 `UnicodeTranscript`
  /// 在列数变化时走的那条慢速重建路径（详见 `terminal_reflow.dart`）。
  late final ReflowingTerminal terminal = ReflowingTerminal(
    maxLines: scrollbackLines,
    // **不用 xterm 自带的 reflow**：它在环形缓冲上有行序错位与 null 洞的
    // 历史缺陷（AGENTS.md 第 4 条）。上面那个子类走自研的"快照 → 重建 → 重放"。
    reflowEnabled: false,
    platform: TerminalTargetPlatform.android,
    onOutput: _handleTerminalOutput,
    onResize: _handleTerminalResize,
    onBell: _handleBell,
    onTitleChange: _handleTitleChange,
  );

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
  /// @brief xterm **当前可见网格**的列数（退化尺寸也照实记录）。
  ///
  /// 与 [ _ptyCols ] 分开是硬要求：渲染器在退化尺寸下确实按它布局，而 PTY
  /// 那边仍停在上一个可用尺寸 —— 两者在这段时间里**本来就不相等**，
  /// 合成一个字段会让"去重"和"grid==pty"两条判断同时失真。
  int _gridCols = 80;

  /// @brief 已经发给远端的 `window-change` 次数（打点/验收用）。
  int _windowChanges = 0;

  /// @brief 本地接收到的 resize 请求次数（含退化尺寸与会话未就绪的那些）。
  int _resizeApplied = 0;

  /// @brief 本次会话累计的 `window-change` 次数。
  ///
  /// 验收口径：一次用户动作（转屏 / 键盘显隐）= **最多 1 个**。
  /// 重复提示符就是多次 `SIGWINCH` 的指纹，所以这个数是主证据之一。
  int get windowChanges => _windowChanges;

  /// @brief 本地 resize 请求次数（`grid` 结算次数）。
  int get resizeApplied => _resizeApplied;

  /// @brief 当前网格列数。
  int get columns => _gridCols;

  /// @brief 当前网格行数。
  int get rows => _gridRows;

  /// @brief 初始行数。
  ///
  /// 原版 `initializeEmulator(80, 25)`，所以是 25 行而不是常见的 24。
  int _gridRows = 25;

  /// @brief **最后一次真正发给 PTY** 的列数（去重与 `grid==pty` 的唯一依据）。
  int _ptyCols = 80;

  /// @brief **最后一次真正发给 PTY** 的行数。
  int _ptyRows = 25;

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
        columns: _gridCols,
        rows: _gridRows,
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
      // PTY 就是按 `_gridCols x _gridRows` 建起来的（见上面 `columns/rows`），
      // 这里同步基准，否则 `shell opened` 会打出 `pty=80x25 same=false` 这种
      // 自相矛盾的证据（PTY 已经是新尺寸，只是记录没跟上）。
      _ptyCols = _gridCols;
      _ptyRows = _gridRows;

      // 验收 1 的度量口径：**点连接 → 出现提示符**的毫秒数。
      // 'shell opened' 打的是"通道 + shell 都建好"的时刻，紧随其后的就是远端
      // 第一屏输出（提示符）。`windowChanges` 在这里必须是 0 —— 启动阶段任何
      // `SIGWINCH` 都会让 shell 重画提示符，用户看到的就是"提示符出现两次"。
      ReflowDiag.log(
        'shell opened +${ReflowDiag.elapsedMs}ms '
        'cols=${terminal.viewWidth} rows=${terminal.viewHeight} '
        'pty=${_ptyCols}x$_ptyRows '
        'same=${_ptyCols == _gridCols && _ptyRows == _gridRows} '
        'windowChanges=$_windowChanges applied=$_resizeApplied',
      );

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
      terminal.write(pending);
      return;
    }
    terminal.write(pending.substring(0, _outputChunkSize));
    _pendingOutput.write(pending.substring(_outputChunkSize));
    _flushScheduled = true;
    Timer.run(_flushPendingOutput);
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

    session.write(payload);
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

  /// @brief 终端尺寸回调：记住新的列 / 行数并同步给远端 PTY。
  ///
  /// 这里是"一次用户动作最多 1 个 window-change"的**唯一出口**：
  /// xterm 只在 `cols/rows` 真的变化时才回调（`render.dart` 的
  /// `_updateViewportSize` 做等值判断），但焦点/输入框变化会让它重新布局，
  /// 因此这里还要再挡一层"同尺寸重复"。
  ///
  /// 退化尺寸（`<20` 列 / `<5` 行）只更新**网格记录**、不发 window-change：
  /// 那种尺寸下远端 shell 会画出无法阅读的乱行，宁可让 PTY 停留在上一个
  /// 可用尺寸。
  void _handleTerminalResize(
    int width,
    int height,
    int pixelWidth,
    int pixelHeight,
  ) {
    // 网格记录：xterm 确实按这个尺寸布局了，退化也照实记。
    _gridCols = width;
    _gridRows = height;

    if (width < ReflowingTerminal.minColumns ||
        height < ReflowingTerminal.minRows) {
      ReflowDiag.log(
        'resize-degenerate cols=$width rows=$height '
        'grid=${width}x$height pty=${_ptyCols}x$_ptyRows ignored=true',
      );
      return;
    }

    final session = _session;
    if (session == null) {
      // 会话还没建好：尺寸只作为建连参数（`columns/rows`），不产生
      // window-change。PTY 一建立就是这套尺寸，所以这里记为"已同步"。
      ReflowDiag.log(
        'resize-preconnect grid=${width}x$height '
        'pty=${_ptyCols}x$_ptyRows -> adopted (no session yet) '
        'windowChanges=$_windowChanges',
      );
      _ptyCols = width;
      _ptyRows = height;
      return;
    }

    // **同尺寸绝不再发**，而且必须跟"**最后一次真正发给 PTY** 的尺寸"比 ——
    // 不能跟"最后观测到的网格值"比：`87x45(发) → 87x77(退化被忽略) → 87x45`
    // 这种序列里，网格最后又回到 87x45，若拿它当基准就会误判成"没变"或
    // 反过来多发一次，两种都会多一个 SIGWINCH。
    if (width == _ptyCols && height == _ptyRows) {
      ReflowDiag.log(
        'resize-duplicate grid=${width}x$height '
        'pty=${_ptyCols}x$_ptyRows ignored=true',
      );
      return;
    }

    ReflowDiag.log(
      'resize send grid=${width}x$height '
      'before pty=${_ptyCols}x$_ptyRows '
      '(window-change #${_windowChanges + 1})',
    );
    _windowChanges++;
    _resizeApplied++;
    session.resize(width, height,
        pixelWidth: pixelWidth, pixelHeight: pixelHeight);
    _ptyCols = width;
    _ptyRows = height;
    // 真正的对账（不是"刚赋过值"的自证）：PTY 侧记录 vs 网格。
    ReflowDiag.log(
      'after window-change #$_windowChanges pty=${_ptyCols}x$_ptyRows '
      'grid=${_gridCols}x$_gridRows '
      'same=${_ptyCols == _gridCols && _ptyRows == _gridRows}',
    );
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
  String get bufferText => terminal.buffer.getText().trimRight();

  /// @brief 回收会话资源：停端口转发、取消输出订阅、关闭 SSH 会话。
  Future<void> _teardown() async {
    // 先把泵里积压的尾巴写完再拆会话：否则断连时最后几帧的输出会丢。
    _outputPump.flushNow();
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
    terminal.write('\u001bc\u001b[2J\u001b[3J\u001b[H');
    // 本地写入不经过输出泵，得自己通知一次重绘。
    outputTick.value++;
  }

  /// @brief 释放控制器：先断开会话，再交给父类销毁通知机制。
  @override
  Future<void> dispose() async {
    await _teardown();
    super.dispose();
  }
}
