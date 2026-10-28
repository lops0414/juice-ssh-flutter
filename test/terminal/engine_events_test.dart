import 'package:flutter_test/flutter_test.dart';
import 'package:juice_ssh_flutter/terminal/engine/terminal_engine.dart';
import 'package:xterm/xterm.dart';

/// @brief 等引擎 isolate 把事件 / 补丁推回来（真实 await，不走 FakeAsync）。
Future<void> _settle([int ms = 120]) =>
    Future<void>.delayed(Duration(milliseconds: ms));

List<String> _titles(List<EngineEvent> events) => events
    .where((e) => e.kind == EngineEvent.kindTitle)
    .map((e) => e.text)
    .toList();

int _count(List<EngineEvent> events, String kind) =>
    events.where((e) => e.kind == kind).length;

List<MouseMode> _mouseModes(List<EngineEvent> events) => events
    .where((e) => e.kind == EngineEvent.kindMouseMode)
    .map((e) => e.mouseMode)
    .toList();

List<bool> _alts(List<EngineEvent> events) => events
    .where((e) => e.kind == EngineEvent.kindInteractiveProgram)
    .map((e) => e.interactive)
    .toList();

void main() {
  test('title / mouseMode / 备用屏：值变化各发一次，重复值不再发（含初值）', () async {
    final engine = await TerminalEngine.start(cols: 40, rows: 10);
    addTearDown(engine.dispose);
    final events = <EngineEvent>[];
    final sub = engine.events.listen(events.add);
    addTearDown(() => sub.cancel());
    await _settle();

    // 初值：引擎一启动就先发一次"当前模式"，页面不必等第一次切换。
    expect(_mouseModes(events), <MouseMode>[MouseMode.none],
        reason: '初值 mouseMode 要发一次');
    expect(_alts(events), <bool>[false], reason: '初值 interactiveProgram 要发一次');

    // ① title：OSC 0 → 一条；同标题再来 → 不再发。
    engine.write('\x1b]0;MYTITLE\x07');
    await _settle();
    expect(_titles(events), <String>['MYTITLE']);
    engine.write('\x1b]0;MYTITLE\x07');
    await _settle();
    expect(_titles(events), <String>['MYTITLE'], reason: '重复标题不能重复发');

    // ② bell：每次 BEL 都是一次"发生"，不去重（去重会让连响只通知一次）。
    final bells = _count(events, EngineEvent.kindBell);
    engine.write('\x07');
    await _settle();
    expect(_count(events, EngineEvent.kindBell), bells + 1);
    engine.write('\x07');
    await _settle();
    expect(_count(events, EngineEvent.kindBell), bells + 2);

    // ③ mouseMode：1000h → 非 none；重复 1000h 不再发；1000l → 回 none。
    engine.write('\x1b[?1000h');
    await _settle();
    expect(_mouseModes(events).length, 2);
    expect(_mouseModes(events).last, isNot(MouseMode.none));
    engine.write('\x1b[?1000h');
    await _settle();
    expect(_mouseModes(events).length, 2, reason: '重复的 1000h 不能重复发');
    engine.write('\x1b[?1000l');
    await _settle();
    expect(_mouseModes(events).length, 3);
    expect(_mouseModes(events).last, MouseMode.none);

    // ④ 备用屏：1049h → true；重复 → 不再发。
    engine.write('\x1b[?1049h');
    await _settle();
    expect(_alts(events), <bool>[false, true]);
    engine.write('\x1b[?1049h');
    await _settle();
    expect(_alts(events).length, 2, reason: '重复的 1049h 不能重复发');
  });

  test('整段文本请求：与缓冲区一致、宽字符不撕裂、重复请求不污染缓冲', () async {
    final engine = await TerminalEngine.start(cols: 40, rows: 10);
    addTearDown(engine.dispose);
    engine.write('hello\r\n世界 wide 你好\r\n');
    await _settle();

    final text = await engine.wholeSessionText();
    expect(text.trimRight(), 'hello\n世界 wide 你好', reason: '整段文本 = 缓冲区全量');
    expect(text.contains('世界'), isTrue, reason: '宽字符不能被撕成半个');

    final again = await engine.wholeSessionText();
    expect(again.trimRight(), text.trimRight(), reason: '两次请求结果必须一致');
  });
}