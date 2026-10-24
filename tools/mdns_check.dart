// ignore_for_file: avoid_print
import 'dart:io';
import 'package:juice_ssh_flutter/net/mdns_resolver.dart';

Future<void> main(List<String> args) async {
  final host = args.isEmpty ? 'opi.local' : args.first;
  for (var i = 0; i < 3; i++) {
    MdnsResolver.clearCache();
    final sw = Stopwatch()..start();
    final ip = await MdnsResolver.resolve(host);
    sw.stop();
    print('  ${host} -> ${ip ?? "(未解析)"}  ${sw.elapsedMilliseconds}ms  (第 ${i + 1} 次, 已清缓存)');
  }
  final sw2 = Stopwatch()..start();
  await MdnsResolver.resolve(host);
  print('  再解析一次（命中缓存）: ${sw2.elapsedMicroseconds}us');
  exit(0);
}