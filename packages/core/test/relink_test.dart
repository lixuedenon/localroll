// packages/core/test/relink_test.dart
import 'dart:async';
import 'dart:io';

import 'package:localroll_core/localroll_core.dart';
import 'package:test/test.dart';

void main() {
  test('a link moves to another address without ever being offline', () async {
    final at = <int, WebSocket>{};
    // Like the PC: a new link of the same device closes the old one first.
    Future<HttpServer> pc() async {
      final s = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      s.listen((r) async {
        final ws = await WebSocketTransformer.upgrade(r);
        for (final old in at.values.toList()) {
          unawaited(old.close(WebSocketStatus.goingAway).then((_) {}, onError: (Object _) {}));
        }
        at
          ..clear()
          ..[s.port] = ws;
        ws.listen((_) {});
      });
      return s;
    }

    final far = await pc(), home = await pc();
    var port = far.port;
    final said = <bool>[];
    final link = LiveLink(deviceId: 'd', onMessage: (_) {}, onConnected: said.add)
      ..target = () async => LiveTarget(host: '127.0.0.1', port: port, token: 't');
    link.start();
    for (var i = 0; i < 100 && !link.connected; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(said, [true]);

    port = home.port;
    expect(await link.relink(), isTrue);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect((link.connected, at.keys.single, said.join(',')), (true, home.port, 'true'));

    // Nothing answers there: the present link stays.
    port = 1;
    expect(await link.relink(), isFalse);
    expect((link.connected, said.join(',')), (true, 'true'));

    await link.stop();
    expect(said, [true, false]);
    await far.close(force: true);
    await home.close(force: true);
  });
}
