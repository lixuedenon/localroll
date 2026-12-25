// apps/desktop/test/lan_finder_test.dart
import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:localroll_desktop/services/lan_finder.dart';

void main() {
  tearDown(LanFinder.instance.close);

  final here = [InternetAddress.loopbackIPv4];

  test('a PC with Keepnear answers with its port; others get nothing', () async {
    await LanFinder.instance.open(() => 45253, at: const [0]);
    final at = LanFinder.instance.openAt!;
    final got = await LanFinder.ask(to: here, at: [at], wait: const Duration(milliseconds: 500));
    expect(got, {('127.0.0.1', 45253)});

    // Anything but the question: silence.
    final s = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
    var heard = 0;
    s.listen((e) {
      if (e == RawSocketEvent.read && s.receive() != null) heard++;
    });
    s.send('hello'.codeUnits, here.first, at);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(heard, 0);
    s.close();
  });

  test('Keepnear not receiving, or nobody there: nobody answers', () async {
    await LanFinder.instance.open(() => 0, at: const [0]);
    final at = LanFinder.instance.openAt!;
    expect(await LanFinder.ask(to: here, at: [at], wait: const Duration(milliseconds: 300)), isEmpty);
    LanFinder.instance.close();
    expect(await LanFinder.ask(to: here, at: [at], wait: const Duration(milliseconds: 300)), isEmpty);
  });
}
