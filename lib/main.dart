import 'dart:async';

import 'package:flutter/material.dart';

import 'app/app.dart';
import 'app/app_resources.dart';
import 'app/i18n.dart';
import 'app/juice_colors.dart';
import 'app/juice_theme.dart';
import 'app/settings_controller.dart';
import 'app/system_ui.dart';
import 'data/juice_database.dart';
import 'debug/diag_probe.dart';
import 'debug/input_diag.dart';
import 'terminal/engine/terminal_engine_demo_page.dart';

/// @brief 编译期开关：直接启动到「新终端引擎」demo 页。
///
/// 用途只有一个：在模拟器/真机上取键盘链路的实测证据（`dumpsys input_method`
/// 里的 `mInputShown` / `mIsInputViewShown`）。设置页入口在模拟器上要用手点，
/// 而 Flutter 界面在 AVD 上盲点不可靠（`adb shell input tap` 后还是原页面），
/// 所以留一条**不需要任何点击**的直达通路：
///
/// ```
/// flutter build apk --release --dart-define=DEMO_START=true
/// ```
///
/// 默认 `false`：不带 `--dart-define` 的正式包走的还是原来的
/// `JuiceBootstrap → JuiceApp → MainScreen` 完整启动链，本开关不产生任何影响。
const bool demoStart = bool.fromEnvironment('DEMO_START', defaultValue: false);

/// @brief 应用入口。
///
/// **首帧不等初始化**。初始化里有一笔固定开销：首次异步平台调用
/// （`getDatabasesPath()` 或紧随其后的第一个文件系统调用）实测占 500~800ms，
/// 而 `openDatabase` 本身只要 11~34ms —— 见 `JuiceDatabase.open` 里的埋点。
/// 以前这些步骤全部串行等在 `runApp` 之前，用户就要对着启动图多等这一整段。
/// 现在立刻出首帧（纯白，与原生 `launch_background` 同色，切换看不出跳变），
/// 初始化完成后再切到真正的应用。
///
/// 初始化链本身在 `demoStart` 下也照跑（demo 页要读 `terminal:theme` 配色，
/// 那需要已载入的 [SettingsController]）；只是初始化完成后挂的根 widget 从
/// `JuiceApp` 换成 [_DemoShell]，直接落在 demo 页上。
Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // 原版首页顶部是整片 `#F0D235`（状态栏与标题栏同色、连成一片）。Android 主题里
  // `android:statusBarColor` 取的是更暗的 `colorPrimaryDark(#D5BA31)`，所以这里
  // 在首帧之前显式覆盖一次，冷启动就是沉浸的。
  unawaited(JuiceSystemUi.setStatusBar(JuiceFixedColors.homeStatusBar));

  // 输入/回显/补丁/返回键埋点：只有 `--dart-define=INPUT_DIAG=true` 才生效。
  // 提前打开日志文件（只写文件，绝不写进终端画面），用户还没连接也能确认
  // `/sdcard/Android/data/<pkg>/files/input_diag.log` 已经建好。
  unawaited(InputDiag.init());

  runApp(const JuiceBootstrap());
}

/// @brief 初始化期间显示的引导壳：加载完成前是纯色屏，完成后是 `JuiceApp`。
class JuiceBootstrap extends StatefulWidget {
  /// @brief 创建引导壳 widget。
  const JuiceBootstrap({super.key});

  /// @brief 创建引导壳对应的 State。
  @override
  State<JuiceBootstrap> createState() => _JuiceBootstrapState();
}

/// @brief 引导壳的状态：初始化完成后把四项依赖交给 `JuiceApp`。
class _JuiceBootstrapState extends State<JuiceBootstrap> {

  /// @brief 已打开的数据库连接。
  JuiceDatabase? _database;
  /// @brief 已载入的应用设置。
  SettingsController? _settings;
  /// @brief 已载入的原版资源表（arrays / colors / dimens / manifest）。
  AppResources? _resources;
  /// @brief 已载入的界面文案。
  JuiceStrings? _strings;

  /// @brief 启动初始化流程，不阻塞首帧。
  @override
  void initState() {
    super.initState();
    unawaited(_initialize());
  }

  /// @brief 与原版的初始化链一致（原版由 `ApplicationClass` 建库）：
  ///
  /// 开库 → 载入 `config` 设置 → 载入打包资源（对应 `res/values/arrays.xml`）
  /// → 载入文案（对应 `strings.xml` 与 `values-zh`）。
  Future<void> _initialize() async {
    final database = await JuiceDatabase.open();

    // 诊断探针：只在 `--dart-define=PERF_PROBE=true` 的构建里生效，
    // 正常发版这里两行都是空操作（见 lib/debug/diag_probe.dart）。
    DiagProbe.startWatchdog();
    DiagProbe.startFrameTimings();
    await DiagProbe.seedConnection(database);

    // 三者互不依赖（只有设置需要数据库），并发加载：总耗时取最慢的一项，
    // 而不是三者之和。
    final loaded = await Future.wait<Object>([
      SettingsController.load(database),
      AppResources.load(),
      JuiceStrings.load(WidgetsBinding.instance.platformDispatcher.locale),
    ]);


    if (!mounted) return;
    setState(() {
      _database = database;
      _settings = loaded[0] as SettingsController;
      _resources = loaded[1] as AppResources;
      _strings = loaded[2] as JuiceStrings;
    });
  }

  /// @brief 初始化完成前显示纯色启动屏，完成后渲染 `JuiceApp`。
  @override
  Widget build(BuildContext context) {
    final database = _database;
    final settings = _settings;
    final resources = _resources;
    final strings = _strings;
    if (database == null ||
        settings == null ||
        resources == null ||
        strings == null) {
      // 与 `launch_background.xml` 的 `@android:color/white` 同色。
      return const ColoredBox(color: Color(0xFFFFFFFF));
    }
    // `--dart-define=DEMO_START=true` 的构建：初始化完成后直接进 demo 页。
    // demo 页**不走** `JuiceApp`，所以应用锁（`PinLockScreen`）不会压上来，
    // `adb shell am start` 之后屏幕上就只有键盘链路本身，没有别的干扰。
    if (demoStart) {
      return _DemoShell(settings: settings);
    }
    return JuiceApp(
      database: database,
      settings: settings,
      resources: resources,
      strings: strings,
    );
  }
}

/// @brief `demoStart` 构建的根 widget：给 demo 页套一层主题壳。
///
/// demo 页只需要两样东西：`MaterialApp`（`Scaffold` / `AppBar` / `SnackBar`）与
/// 已初始化的 [SettingsController]（读 `terminal:theme` 配色索引；它自身还有
/// `StateError` 兜底退回索引 2）。所以这里只注入主题，不注入数据库/资源/文案。
class _DemoShell extends StatelessWidget {
  /// @brief 构造。
  const _DemoShell({required this.settings});

  /// @brief 已载入的应用设置（只用到 `themeMode`）。
  final SettingsController settings;

  /// @brief 主题跟随 `theme:dark` 设置，与 `JuiceApp` 保持同一套。
  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'JuiceSSH demo',
      debugShowCheckedModeBanner: false,
      theme: JuiceTheme.light,
      darkTheme: JuiceTheme.dark,
      themeMode: settings.themeMode.themeMode,
      home: const TerminalEngineDemoPage(),
    );
  }
}
