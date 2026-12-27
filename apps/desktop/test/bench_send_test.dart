// apps/desktop/test/bench_send_test.dart
//
// How fast PC → PC sending is on this machine (only with KEEPNEAR_BENCH=1).
@Timeout(Duration(minutes: 15))
library;

import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:localroll_desktop/services/fast_hash.dart';
import 'package:localroll_desktop/services/peers.dart';
import 'package:localroll_desktop/services/settings.dart';

import 'support/harness.dart';

void main() {
  test('speed', () async {
    if (Platform.environment['KEEPNEAR_BENCH'] != '1') return;
    useWindowsHash();
    TestPc.free = 100 * 1024 * 1024 * 1024;
    final a = await TestPc.start(), b = await TestPc.start();
    const token = 'token-a-at-b-0123456789abcdefghijklmnop';
    await b.settings.update((s) => s.trusted[a.settings.deviceId] =
        TrustedDevice(id: a.settings.deviceId, name: 'PC A', platform: 'windows', token: token, pairedMs: 1, secure: true));
    final to = PeerPc(
        id: b.settings.deviceId, name: 'PC B', hosts: const ['127.0.0.1'], port: b.port, token: token, pairedMs: 1, fingerprint: b.tls.fingerprint);
    await a.settings.update((s) => s.peers[to.id] = to);
    final sender = PeerSender(settings: a.settings, peers: PeerDirectory(settings: a.settings, server: a.server));
    final src = await Directory.systemTemp.createTemp('lr_bench');
    final r = Random(1);
    final block = List.generate(1024 * 1024, (_) => r.nextInt(256));

    Future<void> go(String what, List<SendFile> files) async {
      final clock = Stopwatch()..start();
      final j = sender.add(to, files, what);
      await eventually(() => j.over, within: const Duration(minutes: 6));
      final mb = j.totalBytes / 1024 / 1024, s = clock.elapsedMilliseconds / 1000;
      // ignore: avoid_print
      print('BENCH $what: ${j.state.name}, ${mb.toStringAsFixed(0)} MB in ${s.toStringAsFixed(1)} s = ${(mb / s).toStringAsFixed(1)} MB/s');
    }

    final big = File('${src.path}/big.bin');
    final out = await big.open(mode: FileMode.write);
    for (var i = 0; i < 600; i++) {
      block[0] = i & 255;
      await out.writeFrom(block);
    }
    await out.close();
    await go('one big file', [SendFile.plain(big, 'big.bin')!]);
    final small = <SendFile>[];
    for (var i = 0; i < 400; i++) {
      final f = File('${src.path}/s$i.bin');
      block[1] = i & 255;
      await f.writeAsBytes(block.sublist(0, 200 * 1024));
      small.add(SendFile.plain(f, 'many/s$i.bin')!);
    }
    await go('400 small files', small);
    sender.dispose();
    await a.close();
    await b.close();
    await src.delete(recursive: true);
  });
}
