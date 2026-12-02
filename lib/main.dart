import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';

import 'app/app.dart';
import 'app/app_resources.dart';
import 'app/i18n.dart';
import 'app/juice_colors.dart';
import 'app/settings_controller.dart';
import 'app/system_ui.dart';
import 'data/juice_database.dart';
import 'debug/diag_probe.dart';

/// @brief 诊断构建强制开启语义树时持有的句柄。
///
/// `ensureSemantics()` 返回的句柄一旦被释放，引擎就会停止构建语义树；
/// 所以必须留一个全局引用，让它活到进程结束（只在诊断构建里赋值）。
// ignore: unused_element
SemanticsHandle? _semanticsHandle;

/// @brief 应用入口。
///
/// **首帧不等初始化**。初始化里有一笔固定开销：首次异步平台调用
/// （`getDatabasesPath()` 或紧随其后的第一个文件系统调用）实测占 500~800ms，
/// 而 `openDatabase` 本身只要 11~34ms —— 见 `JuiceDatabase.open` 里的埋点。
/// 以前这些步骤全部串行等在 `runApp` 之前，用户就要对着启动图多等这一整段。
/// 现在立刻出首帧（纯白，与原生 `launch_background` 同色，切换看不出跳变），
/// 初始化完成后再切到真正的应用。
Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // 诊断构建（`--dart-define=SEMANTICS=true`）：强制构建语义树。
  //
  // 没有它时 `adb shell uiautomator dump` 只能看到一个空的 `android.view.View`，
  // 自动化只能靠截图像素估坐标，点不准（键位条 ⌨、连接条目都踩过）。开启后每个
  // 可点击控件都会出现在无障碍树里（文本在 `content-desc`），
  // 用 `bounds` 精确点击即可。正式发版不带这个开关，零开销。
  if (const bool.fromEnvironment('SEMANTICS')) {
    _semanticsHandle = SemanticsBinding.instance.ensureSemantics();
  }
  // 原版首页顶部是整片 `#F0D235`（状态栏与标题栏同色、连成一片）。Android 主题里
  // `android:statusBarColor` 取的是更暗的 `colorPrimaryDark(#D5BA31)`，所以这里
  // 在首帧之前显式覆盖一次，冷启动就是沉浸的。
  unawaited(JuiceSystemUi.setStatusBar(JuiceFixedColors.homeStatusBar));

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
      AppResources.load(
        locale: WidgetsBinding.instance.platformDispatcher.locale,
      ),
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
    return JuiceApp(
      database: database,
      settings: settings,
      resources: resources,
      strings: strings,
    );
  }
}
