import 'dart:async';

import 'package:flutter/material.dart';
import 'package:xterm/xterm.dart';

import '../../app/settings_controller.dart';
import '../terminal_themes.dart';
import 'terminal_engine.dart';
import 'terminal_screen_view.dart';

/// @brief 鏂版覆鏌撳紩鎿庯紙isolate 瑙ｆ瀽 + 鑷粯 painter锛夌殑鍙鍖栭獙璇侀〉銆?///
/// 鐩殑锛氫笉鎺?SSH 涔熻兘鍦ㄧ湡鏈轰笂**鑲夌溂**纭杩欐潯閾捐矾鏄椿鐨勶細
/// `TerminalEngine.start()` 鈫?`engine.write(script)` 鈫?`engine.patches` 鈫?/// `TerminalScreenController.applyPatch()` 鈫?`TerminalScreenView`锛堣嚜缁橈級銆?///
/// M3a 璧烽〉闈㈣嚜甯︿竴涓?*闅愯棌杈撳叆鎺ユ敹鍣?*锛?脳1 鐨勯€忔槑 `TextField`锛夛紝
/// 鐪熸満杞敭鐩?/ 澶栨帴纭欢閿洏鐨勮緭鍏ョ粡瀹冪炕璇戞垚缁堢瀛楄妭娴佸啀 `engine.write`锛?/// 浠庤€屽湪 demo 椤甸噷灏辫兘楠岃瘉銆屾寜閿?鈫?isolate 瑙ｆ瀽 鈫?琛ヤ竵鍥炴樉銆嶇殑瀹屾暣闂幆銆?///
/// 鑻ヨ缃〉鍏ュ彛娌℃帴涓婏紝鍙复鏃跺湪 `main.dart` 閲?push锛?/// ```dart
/// Navigator.of(context).push(MaterialPageRoute<void>(
///   builder: (_) => const TerminalEngineDemoPage(),
/// ));
/// ```
class TerminalEngineDemoPage extends StatefulWidget {
  /// @brief 鏋勯€犮€?  ///
  /// [inputSink] 浠呬緵娴嬭瘯娉ㄥ叆锛氶潪 null 鏃惰緭鍏ヤ笉璧板紩鎿庯紙鍥犱负 `TerminalEngine`
  /// 娌℃湁鍙浛鎹㈢殑瀹炵幇锛屼笖 isolate 鍦?widget test 閲屼笉鍙潬锛夛紝
  /// 鐩存帴浜ょ粰瀹冨仛鏂█銆傜敓浜ц矾寰勬案杩滀负 null銆?  const TerminalEngineDemoPage({super.key, @visibleForTesting this.inputSink});

  /// @brief 娴嬭瘯鐢ㄧ殑杈撳叆鏃佽矾锛堣绫绘敞閲婏級銆?  @visibleForTesting
  final void Function(String data)? inputSink;

  /// @brief 闅愯棌杈撳叆鎺ユ敹鍣ㄧ殑 key锛坵idget test 鐢ㄦ潵瀹氫綅瀹冿級銆?  static const Key inputReceiverKey = ValueKey<String>('engine-demo-input');

  @override
  State<TerminalEngineDemoPage> createState() => _TerminalEngineDemoPageState();
}

class _TerminalEngineDemoPageState extends State<TerminalEngineDemoPage> {
  /// @brief 寮曟搸 isolate 瀹夸富锛涘惎鍔ㄥ畬鎴愬墠涓?null銆?  TerminalEngine? _engine;

  /// @brief 鑷粯灞忓箷鐨勭姸鎬佹簮锛堝彧鍚冨紩鎿庤ˉ涓侊紝UI 渚ч浂瑙ｆ瀽锛夈€?  final TerminalScreenController _controller = TerminalScreenController();

  /// @brief 琛ヤ竵璁㈤槄銆?  StreamSubscription<ScreenPatch>? _sub;

  /// @brief 鍚姩澶辫触鏃剁殑閿欒锛堢敤浜庢樉绀猴紝鑰屼笉鏄櫧灞忥級銆?  Object? _error;

  /// @brief 銆岀亴 200KB銆嶇殑璁℃椂鍣細鐐瑰嚮 鈫?绗竴甯цˉ涓佸埌杈俱€?  Stopwatch? _floodWatch;

  /// @brief 绛夊緟棣栧抚琛ヤ竵鐨勫畬鎴愬櫒锛涢潪 null 琛ㄧず姝ｅ湪娴嬫椽宄板搷搴斻€?  Completer<int>? _floodWaiter;

  /// @brief 娲嘲涓緭鍏ュ欢杩熺殑璁℃椂鍣細`engine.write('x')` 鈫?鍚?x 鐨勮ˉ涓佸埌杈俱€?  Stopwatch? _echoWatch;

  /// @brief 绛夊緟銆屽洖鏄?'x' 鐨勮ˉ涓併€嶇殑瀹屾垚鍣ㄣ€?  Completer<int>? _echoWaiter;

  /// @brief 闅愯棌杈撳叆妗嗙殑鐒︾偣锛堥〉闈㈣繘鍏ユ椂鑷姩鎶㈠埌锛岀偣鍑诲睆骞曚篃浼氶噸鏂版姠锛夈€?  final FocusNode _inputFocus = FocusNode(debugLabel: 'engine-demo-input');

  /// @brief 闅愯棌杈撳叆妗嗙殑缂撳啿銆?  ///
  /// 瀛楁閲?*闀挎湡淇濈暀涓€涓浂瀹界┖鏍煎摠鍏?*锛岃繖鏄蒋閿洏閫€鏍艰兘琚劅鐭ョ殑鍏抽敭锛?  /// 杈撳叆妗嗘案杩滈潪绌猴紝閫€鏍煎繀鐒惰Е鍙?`onChanged`锛坱ext 鍙樼煭 / 鍝ㄥ叺琚垹锛夛紝
  /// 浜庢槸鍗充娇鏌愪簺杈撳叆娉曞彧鍙?`deleteSurroundingText`銆佷笉缁?KeyEvent锛?  /// 閫€鏍间篃涓嶄細涓?鈥斺€?涓?xterm `TerminalView(deleteDetection: true)` 鍚屼竴鎬濊矾銆?  final TextEditingController _inputController =
      TextEditingController(text: _sentinel);

  /// @brief 鍝ㄥ叺瀛楃锛堥浂瀹界┖鏍硷紝涓嶅弬涓庢樉绀猴級銆?  static const String _sentinel = '\u200B';

  /// @brief 鑷鏍囧織锛氱▼搴忓寲鏀瑰啓 controller 鏃舵姂鍒?`onChanged` 閲嶅叆銆?  bool _resettingInput = false;

  /// @brief 褰撳墠缁堢閰嶈壊锛堜笌绾夸笂浼氳瘽鍚屼竴浠戒富棰樻瀯寤洪€昏緫锛夈€?  ///
  /// 璁剧疆鏈垵濮嬪寲鏃讹紙widget test / 鐙珛璋冭瘯鍏ュ彛锛夐€€鍥為粯璁ょ储寮?2锛?  /// 涓?`settings_controller.dart` 閲?`terminal:theme` 鐨?fallback 涓€鑷淬€?  TerminalTheme get _theme {
    var index = 2;
    try {
      index = SettingsController.instance.terminalThemeIndex;
    } on StateError {
      index = 2;
    }
    return JuiceTerminalThemes.build(
      index,
      surfaceOverlay: JuiceTerminalThemes.surfaceOverlay,
    );
  }

  @override
  void initState() {
    super.initState();
    unawaited(_boot());
    // 杩涘叆椤甸潰鍗虫姠鐒︾偣骞跺脊杞敭鐩橈細鐢遍殣钘?TextField 鐨?TextInputConnection
    // 鑷劧瀹屾垚锛堣繖閲屽彧璐熻矗 requestFocus + 鏄惧紡 show锛岀湡鏈轰笂鎵嶅脊寰楀嚭鏉ワ級銆?    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _inputFocus.requestFocus();
      unawaited(
        SystemChannels.textInput.invokeMethod<void>('TextInput.show'),
      );
    });
  }

  /// @brief 鍚姩寮曟搸銆佽闃呰ˉ涓侊紝鐒跺悗鐏屽叆鍥哄畾鑴氭湰銆?  Future<void> _boot() async {
    try {
      final engine = await TerminalEngine.start(cols: 51, rows: 24);
      if (!mounted) {
        engine.dispose();
        return;
      }
      _engine = engine;
      _sub = engine.patches.listen(_onPatch);
      engine.write(_script());
      setState(() {});
    } catch (error) {
      if (!mounted) return;
      setState(() => _error = error);
    }
  }

  /// @brief 姣忎唤琛ヤ竵閮藉厛杩?controller锛涙祴閲忎腑鐨勮瘽椤轰究缁撶畻棣栧抚鑰楁椂銆?  void _onPatch(ScreenPatch patch) {
    _controller.applyPatch(patch);

    // 娲嘲涓緭鍏ュ欢杩燂細绛夐偅浠?*甯?'x' 鍥炴樉**鐨勮ˉ涓侊紙200KB 鍏ㄦ槸 'a'锛?    // 婕旂ず鑴氭湰閲屼篃娌℃湁 x锛屾墍浠ヨ繖鏄敮涓€鍒ゆ嵁锛夈€?    final echo = _echoWaiter;
    if (echo != null &&
        !echo.isCompleted &&
        patch.dirtyRows.any((row) => row.contains('x'))) {
      _echoWaiter = null;
      _echoWatch?.stop();
      echo.complete(_echoWatch?.elapsedMilliseconds ?? 0);
    }

    final waiter = _floodWaiter;
    if (waiter != null && !waiter.isCompleted) {
      _floodWaiter = null;
      _floodWatch?.stop();
      waiter.complete(_floodWatch?.elapsedMilliseconds ?? 0);
    }
  }

  /// @brief 娲嘲鍐欏叆锛氱害 200KB锛?00B 脳 1000 琛岋級锛屾祴棣栧抚琛ヤ竵寤惰繜 + 娲嘲杈撳叆寤惰繜銆?  Future<void> _flood() async {
    final engine = _engine;
    if (engine == null) return;

    final firstPatch = Completer<int>();
    final echoPatch = Completer<int>();
    _floodWaiter = firstPatch;
    _floodWatch = Stopwatch()..start();
    _echoWaiter = echoPatch;
    _echoWatch = Stopwatch();

    final chunk = '${'a' * 200}\r\n';
    for (var i = 0; i < 1000; i++) {
      engine.write(chunk);
    }

    // 鐏屽畬绔嬪埢鎵撲竴涓瓧绗︼細浠庤繖娆″啓鍏ュ埌瀵瑰簲琛ヤ竵鍒拌揪鐨勬绉掓暟锛?    // 灏辨槸銆屾椽宄颁腑鎸夐敭澶氫箙鎵嶅洖鏄俱€嶁€斺€斾篃灏辨槸鐢ㄦ埛鑳芥劅鐭ョ殑杈撳叆寤惰繜銆?    _echoWatch!.start();
    engine.write('x');

    final firstMs = await firstPatch.future.timeout(
      const Duration(seconds: 20),
      onTimeout: () => -1,
    );
    final echoMs = await echoPatch.future.timeout(
      const Duration(seconds: 20),
      onTimeout: () => -1,
    );
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('鐏?200KB锛氶甯цˉ涓?${firstMs}ms锛屾椽宄颁腑杈撳叆寤惰繜 ${echoMs}ms'),
      ),
    );
  }

  /// @brief 杈撳叆瀛楄妭娴佺殑缁熶竴鍑哄彛锛氭祴璇曟梺璺紭鍏堬紝鍚﹀垯鍐欒繘寮曟搸銆?  void _writeInput(String data) {
    if (data.isEmpty) return;
    final sink = widget.inputSink;
    if (sink != null) {
      sink(data);
      return;
    }
    _engine?.write(data);
    // Ctrl 缁勫悎閿紙\x01-\x1a銆乗x1b 甯︿慨楗帮級鐣欏緟 M3b锛氶渶瑕佸尯鍒?    // Ctrl+C锛圽x03锛屼腑鏂級涓?Ctrl+Shift+C锛堝鍒讹級锛屽緱鍏堟湁淇グ閿姸鎬併€?    // TODO(m3b): 鎺?HardwareKeyboard 淇グ閿紝鏄犲皠 Ctrl 缁勫悎鍒版帶鍒跺瓧绗︺€?  }

  /// @brief 闅愯棌杈撳叆妗嗗唴瀹瑰彉鍖?鈫?缁堢瀛楄妭娴併€?  ///
  /// 鍙仛銆屽唴瀹瑰樊鍒嗐€嶏紝涓嶄緷璧栦换浣?KeyEvent锛岃繖鏍疯蒋閿洏锛堟枃鏈€氶亾锛夊拰
  /// 纭欢閿洏锛圞eyEvent 閫氶亾锛夐兘鑳借鐩栵細
  /// * 澶氬嚭鏉ョ殑瀛楃 鈫?鍘熸牱鍐欏叆锛坄\n` 褰掍竴鎴?`\r`锛岃 `_writeTyped`锛夛紱
  /// * 鏂囨湰鍙樼煭 / 鍝ㄥ叺琚垹 鈫?姣忓垹涓€涓瓧绗﹀彂涓€涓?`\x7f`锛圖EL锛夈€?  void _onInputChanged(String value) {
    if (_resettingInput) return;

    final stripped = value.startsWith(_sentinel)
        ? value.substring(_sentinel.length)
        : value;

    if (value.isEmpty) {
      // 閫€鏍兼妸鍝ㄥ叺鏈韩鍒犳帀浜嗭細绛変环涓€娆?DEL銆?      _writeInput('\x7f');
    } else if (stripped.isNotEmpty) {
      _writeTyped(stripped);
    }

    // 澶嶄綅鎴愩€屽彧鏈夊摠鍏点€嶅苟鎶婂厜鏍囨斁鍒版湯灏撅紝涓嬩竴娆¤緭鍏ョ収鏍锋槸鍐呭宸垎銆?    _resetInputBuffer();
  }

  /// @brief 鏅€氬瓧绗﹀啓鍏ワ紙`\n` 鈫?`\r`锛岀粓绔噷鍥炶溅鏄?CR 涓嶆槸 LF锛夈€?  void _writeTyped(String text) {
    _writeInput(text.replaceAll('\n', '\r'));
  }

  /// @brief 鎶婇殣钘忚緭鍏ユ澶嶄綅鍒板摠鍏电姸鎬侊紙骞舵姂鍒堕噸鍏ワ級銆?  void _resetInputBuffer() {
    _resettingInput = true;
    _inputController.value = const TextEditingValue(
      text: _sentinel,
      selection: TextSelection.collapsed(offset: 1),
    );
    _resettingInput = false;
  }

  /// @brief 纭欢閿洏鐨勭壒娈婇敭 鈫?缁堢杞箟搴忓垪銆?  ///
  /// 娉ㄦ剰锛歚TextField` 鍐呴儴鐨?`Shortcuts`/`EditableText` 鎺掑湪鐒︾偣閾?*鏇磋繎**鐨勪綅缃紝
  /// 鏂瑰悜閿?Home/End 鏈夌浉褰撲竴閮ㄥ垎浼氳瀹冨厛鍚冩帀锛堣〃鐜颁负鍏夋爣鍦ㄩ殣钘忔閲岀┖绉伙級锛?  /// 鎵€浠ヨ繖鏉¤矾鍙兘鍏滀綇娌¤鍚冩帀鐨勯敭锛涜蒋閿洏鏈潵涔熸病鏈夎繖浜涢敭銆?  /// TODO(m3b): 鎯宠澶栨帴閿洏 100% 鍙敤锛岄渶瑕佷竴灞傝嚜寤?`TextInputClient`
  /// 锛堝儚 xterm 鐨?`TerminalView` 閭ｆ牱鐩存帴鎺ョ鎸夐敭锛夛紝鑰屼笉鏄鐢?`TextField`銆?  KeyEventResult _onKeyEvent(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    final key = event.logicalKey;
    String? sequence;
    if (key == LogicalKeyboardKey.backspace ||
        key == LogicalKeyboardKey.delete) {
      sequence = '\x7f';
    } else if (key == LogicalKeyboardKey.arrowUp) {
      sequence = '\x1b[A';
    } else if (key == LogicalKeyboardKey.arrowDown) {
      sequence = '\x1b[B';
    } else if (key == LogicalKeyboardKey.arrowRight) {
      sequence = '\x1b[C';
    } else if (key == LogicalKeyboardKey.arrowLeft) {
      sequence = '\x1b[D';
    } else if (key == LogicalKeyboardKey.home) {
      sequence = '\x1b[H';
    } else if (key == LogicalKeyboardKey.end) {
      sequence = '\x1b[F';
    }
    if (sequence == null) return KeyEventResult.ignored;
    _writeInput(sequence);
    _resetInputBuffer();
    return KeyEventResult.handled;
  }

  /// @brief 闅愯棌鐨勮緭鍏ユ帴鏀跺櫒锛?脳1銆佸嚑涔庡叏閫忔槑锛屼絾鐪熷疄鍙備笌甯冨眬鎵€浠ヨ兘鏀惰緭鍏ャ€?  ///
  /// 鐢?`Opacity(0.01)` 鑰屼笉鏄?`Offstage`/`Visibility`锛氬悗鑰呬笉鍙備笌甯冨眬
  /// 锛堟垨鐩存帴涓嶅缓 `RenderEditable`锛夛紝杞敭鐩樻嬁涓嶅埌 `TextInputConnection`銆?  Widget _buildInputReceiver() {
    return Focus(
      canRequestFocus: false,
      onKeyEvent: _onKeyEvent,
      child: Opacity(
        opacity: 0.01,
        child: TextField(
          key: TerminalEngineDemoPage.inputReceiverKey,
          controller: _inputController,
          focusNode: _inputFocus,
          autofocus: true,
          autocorrect: false,
          enableSuggestions: false,
          enableInteractiveSelection: false,
          showCursor: false,
          maxLines: 1,
          keyboardType: TextInputType.text,
          textInputAction: TextInputAction.done,
          style: const TextStyle(fontSize: 10, color: Colors.transparent),
          cursorColor: Colors.transparent,
          decoration: const InputDecoration.collapsed(hintText: ''),
          onChanged: _onInputChanged,
          // 鍥炶溅锛氳蒋閿洏鐨勩€屽畬鎴愩€嶇敱 TextInputAction.done 钀藉埌杩欓噷锛?          // 纭欢閿洏鍦ㄥ崟琛屾閲屼篃浼氳蛋 onSubmitted銆傛墍浠ヨ繖閲屼笉鍐嶉噸澶嶅鐞?KeyEvent 鐨?Enter銆?          onSubmitted: (_) {
            _writeInput('\r');
            _resetInputBuffer();
          },
        ),
      ),
    );
  }

  @override
  void dispose() {
    unawaited(_sub?.cancel());
    _engine?.dispose();
    _controller.dispose();
    _inputFocus.dispose();
    _inputController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('鏂扮粓绔紩鎿庯紙瀹為獙锛?),
        actions: <Widget>[
          TextButton(
            onPressed: _engine == null ? null : _flood,
            child: const Text('鐏?200KB'),
          ),
        ],
      ),
      body: _error != null
          ? Center(child: Text('寮曟搸鍚姩澶辫触锛?_error'))
          : GestureDetector(
              behavior: HitTestBehavior.opaque,
              // 鐐瑰睆骞曚换浣曞湴鏂归兘鎶婄劍鐐规姠鍥為殣钘忚緭鍏ユ锛堢湡鏈轰笂绛変簬閲嶆柊寮归敭鐩橈級銆?              onTap: _inputFocus.requestFocus,
              child: Stack(
                children: <Widget>[
                  Positioned.fill(
                    child: TerminalScreenView(
                      controller: _controller,
                      theme: _theme,
                      padding: const EdgeInsets.all(4),
                    ),
                  ),
                  Positioned(
                    left: 0,
                    top: 0,
                    width: 1,
                    height: 1,
                    child: _buildInputReceiver(),
                  ),
                ],
              ),
            ),
    );
  }
}

/// @brief 鍥哄畾婕旂ず鑴氭湰锛氳鐩栭鑹?灞炴€?涓枃/鏍戝舰杈撳嚭锛屾柟渚夸竴鐪肩湅鍑?painter 鏄惁鐢熸晥銆?String _script() {
  final b = StringBuffer();
  b.write('鏂扮粓绔紩鎿庢紨绀?isolate + 鑷粯 painter\r\n');
  b.write('鏅€氭枃鏈?normal text 0123456789\r\n');
  b.write('\x1b[31m绾㈣壊 red\x1b[0m\r\n');
  b.write('\x1b[1;32m绮椾綋缁?bold green\x1b[0m\r\n');
  b.write('\x1b[4m涓嬪垝绾?underline\x1b[0m\r\n');
  b.write('\x1b[7m鍙嶆樉 reverse\x1b[0m\r\n');
  b.write('\x1b[38;5;196m256 鑹茬孩 color 196\x1b[0m\r\n');
  b.write('涓枃娴嬭瘯 涓枃娴嬭瘯\r\n');
  b.write('project/\r\n');
  const entries = <String>[
    'src/main.dart',
    'src/app.dart',
    'src/terminal/engine/terminal_engine.dart',
    'src/terminal/engine/terminal_screen_view.dart',
    'test/types/rows/001/row',
    'test/types/rows/002/row',
    'a/b/c/d/e/f/g.txt',
    'aaaaaaaaaaaaaaaaaaaaaaaa/bbbbbbbbbbbbbbbbbbbb',
  ];
  for (var i = 0; i < 20; i++) {
    b.write('鈹溾攢鈹€ ${entries[i % entries.length]}\r\n');
  }
  b.write('\x1b[32m婕旂ず缁撴潫\x1b[0m\r\n');
  return b.toString();
}
