// packages/core/lib/src/connect_back.dart
import 'dart:async';
import 'dart:io';

import 'join_sockets.dart';
import 'protocol.dart';

/// A PC asked over the live link ("rev", [id]) to be connected back to,
/// because it cannot reach this device itself: a signed-in connection to it
/// is opened over [http] and handed over there; what the PC then sends goes
/// to [entry] on this device (its own receiver, whose TLS ends here — the
/// PC checks its certificate). Runs until that connection is over.
Future<void> connectBack({
  required HttpClient http,
  required String host,
  required int port,
  required String id,
  required String deviceId,
  required String token,
  required int entry,
}) async {
  final req = await http
      .postUrl(Uri(scheme: 'https', host: host, port: port, path: LrProtocol.pathReverse, queryParameters: {'id': id}))
      .timeout(const Duration(seconds: 12));
  req.headers
    ..set(LrProtocol.headerDeviceId, deviceId)
    ..set(LrProtocol.headerToken, token)
    ..set(HttpHeaders.connectionHeader, 'Upgrade')
    ..set(HttpHeaders.upgradeHeader, 'keepnear-reverse');
  req.contentLength = 0;
  final res = await req.close().timeout(const Duration(seconds: 12));
  if (res.statusCode != HttpStatus.switchingProtocols) {
    await res.drain<void>();
    throw HttpException('HTTP ${res.statusCode}');
  }
  final up = await res.detachSocket();
  final Socket local;
  try {
    local = await Socket.connect(InternetAddress.loopbackIPv4, entry, timeout: const Duration(seconds: 3));
  } catch (_) {
    up.destroy();
    rethrow;
  }
  await joinSockets(up, local);
}
