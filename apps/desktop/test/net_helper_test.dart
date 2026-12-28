// apps/desktop/test/net_helper_test.dart
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:localroll_desktop/services/net_helper.dart';

/// A stand-in for keepnear-net.exe: answers every call, notes each start.
const _program = r'''
import 'dart:convert';
import 'dart:io';
const v = String.fromEnvironment('V');
void main(List<String> a) async {
  if (a.contains('--version')) return print(v);
  File('starts.txt').writeAsStringSync('$v\n', mode: FileMode.append);
  await for (final l in stdin.transform(utf8.decoder).transform(const LineSplitter())) {
    final q = jsonDecode(l) as Map;
    final offer = File('offer.txt');
    print(jsonEncode({'id': q['id'], 'ok': true, 'version': v, 'items': [],
      if (q['op'] == 'update' && v == '1.0.0' && offer.existsSync()) 'self': {'version': '1.1.0', 'zip': offer.readAsStringSync()}}));
  }
  exit(0);
}
''';

void main() {
  final sep = Platform.pathSeparator;
  late Directory made; // the two versions, built once
  late Directory data;
  late NetHelper net;

  setUpAll(() async {
    made = await Directory.systemTemp.createTemp('lr_net_made');
    final src = File('${made.path}${sep}p.dart')..writeAsStringSync(_program);
    final cache = Directory('${Platform.environment['FLUTTER_ROOT']}${sep}bin${sep}cache${sep}dart-sdk${sep}bin');
    final dart = '${cache.path}${sep}dart${Platform.isWindows ? '.exe' : ''}';
    for (final v in ['1.0.0', '1.1.0']) {
      final d = Directory('${made.path}$sep$v')..createSync();
      final r = await Process.run(dart, ['compile', 'exe', '-DV=$v', src.path, '-o', '${d.path}${sep}keepnear-net.exe']);
      expect(r.exitCode, 0, reason: '${r.stdout}${r.stderr}');
      File('${d.path}${sep}README.md').writeAsStringSync(v);
    }
    File('${made.path}${sep}1.1.0${sep}zz-new.txt').writeAsStringSync('new');
    final t = await Process.run('tar', ['-cf', 'new.zip', '-C', '1.1.0', '.'], workingDirectory: made.path);
    expect(t.exitCode, 0, reason: '${t.stderr}');
  });
  tearDownAll(() => made.delete(recursive: true));

  setUp(() async {
    data = await Directory.systemTemp.createTemp('lr_net_data');
    net = NetHelper(data);
    net.dir.createSync();
    for (final f in Directory('${made.path}${sep}1.0.0').listSync().whereType<File>()) {
      f.copySync('${net.dir.path}$sep${f.path.split(sep).last}');
    }
  });
  tearDown(() async {
    await net.uninstall();
    net.dispose();
    try {
      await data.delete(recursive: true);
    } catch (_) {}
  });

  String text(String name) => File('${net.dir.path}$sep$name').readAsStringSync();

  test('asked by several at the same moment: one is started', () async {
    await Future.wait([for (var i = 0; i < 5; i++) net.call('hello')]);
    expect(net.runningCount, 1);
    expect(text('starts.txt'), '1.0.0\n');
    // Stopped while it starts: none is left behind.
    await net.stop();
    final c = net.call('hello');
    final ended = expectLater(c, throwsA(anything));
    await net.stop();
    if (net.runningCount == 0) await ended.timeout(const Duration(seconds: 5), onTimeout: () {});
    expect(net.runningCount, lessThanOrEqualTo(1));
  });

  test('a new version goes in although another helper runs from the same file', () async {
    File('${net.dir.path}${sep}offer.txt').writeAsStringSync('${made.path}${sep}new.zip');
    // As left behind by beta.232: nobody knows of it.
    final lost = await Process.start(net.exe.path, const [], workingDirectory: net.dir.path);
    try {
      // Others keep asking meanwhile.
      final busy = Future.wait([net.call('hello'), net.call('log')]);
      final changed = await net.checkNow();
      await busy;
      for (var i = 0; i < 100 && net.version != '1.1.0'; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      expect(net.version, '1.1.0', reason: '$changed ${net.notIn}');
      expect(net.notIn, isNull);
      expect(text('README.md'), '1.1.0');
      expect(text('zz-new.txt'), 'new');
      expect(net.runningCount, 1);
      if (Platform.isWindows) await lost.exitCode.timeout(const Duration(seconds: 5));
    } finally {
      lost.kill();
    }
  });

  test('Windows: a file cannot be replaced: all as before, said why, not taken for a bad version', () async {
    File('${net.dir.path}${sep}offer.txt').writeAsStringSync('${made.path}${sep}new.zip');
    final held = '${net.dir.path}${sep}README.md';
    final hold = await Process.start('powershell', ['-NoProfile', '-Command', "\$f=[IO.File]::Open('$held','Open','Read','Read'); 'held'; Start-Sleep 60"]);
    await hold.stdout.first;
    try {
      expect(await net.checkNow(), isEmpty);
      expect(net.notIn?.version, '1.1.0');
      expect(net.notIn?.why, isNotNull);
      expect(net.version, '1.0.0');
      expect(text('README.md'), '1.0.0');
      expect(File('${net.dir.path}${sep}bad').existsSync(), isFalse);
    } finally {
      hold.kill();
      await hold.exitCode;
    }
    expect(await net.checkNow(), ['keepnear-net 1.1.0']);
    expect(net.version, '1.1.0');
    expect(net.notIn, isNull);
  }, skip: !Platform.isWindows, timeout: const Timeout(Duration(minutes: 2)));
}
