// apps/desktop/lib/services/lan_finder.dart
import 'dart:async';
import 'dart:io';

import 'package:localroll_core/localroll_core.dart';

import 'network.dart';

/// "Who here is Keepnear?" (beta.219): one question to everyone on this
/// network, answered by the PCs that run Keepnear with their port. Finds a
/// paired PC again after both moved to another Wi-Fi or a hotspot, without
/// knocking on every address (a hotel could take that for an attack).
///
/// Neither side says who it is: the answer is a port only. Who is there is
/// then asked and checked as always (id, certificate). Home addresses only.
class LanFinder {
  LanFinder._();
  static final LanFinder instance = LanFinder._();

  /// The second one when Windows keeps the first for itself.
  static const ports = [53531, 41531];
  static const _question = 'KEEPNEAR?1';
  static const _answer = 'KEEPNEAR!1 ';

  RawDatagramSocket? _door;
  int Function()? _port;
  Timer? _again;

  /// Where questions are heard (null: not open).
  int? get openAt => _door?.port;

  /// Answers questions from now on; [port]: where Keepnear listens.
  Future<void> open(int Function() port, {List<int> at = ports}) async {
    _port = port;
    if (_door != null) return;
    for (final p in at) {
      try {
        final d = await RawDatagramSocket.bind(InternetAddress.anyIPv4, p);
        _door = d;
        var second = 0;
        var said = 0;
        d.listen(
          (e) {
            if (e != RawSocketEvent.read) return;
            final g = d.receive();
            if (g == null || g.data.length > 64 || !isLanAddress(g.address)) return;
            if (String.fromCharCodes(g.data) != _question) return;
            // Never a flood of answers.
            final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
            if (now != second) {
              second = now;
              said = 0;
            }
            if (++said > 20) return;
            final mine = _port?.call() ?? 0;
            if (mine <= 0) return;
            try {
              d.send('$_answer$mine'.codeUnits, g.address, g.port);
            } catch (_) {}
          },
          // Windows reports "the asker has gone" here: not our end.
          onError: (Object _) {},
          onDone: () {
            if (_door != d) return;
            _door = null;
            _again?.cancel();
            _again = Timer(const Duration(seconds: 10), () => unawaited(open(_port!, at: at)));
          },
        );
        return;
      } catch (e) {
        DiagLog.log('net', 'finder: port $p not free ($e)');
      }
    }
  }

  void close() {
    _again?.cancel();
    final d = _door;
    _door = null;
    d?.close();
  }

  /// Asks everyone on this PC's networks (or just [to], for tests); who
  /// answered within [wait]: (address, port).
  static Future<Set<(String, int)>> ask({
    Duration wait = const Duration(milliseconds: 1500),
    List<InternetAddress>? to,
    List<int> at = ports,
  }) async {
    final got = <(String, int)>{};
    final socks = <RawDatagramSocket>[];
    final mine = to != null ? const <String>[] : await localIPv4Addresses();
    Future<void> from(InternetAddress own, List<InternetAddress> targets) async {
      try {
        final s = await RawDatagramSocket.bind(own, 0);
        socks.add(s);
        s.broadcastEnabled = true;
        s.listen(
          (e) {
            if (e != RawSocketEvent.read) return;
            final g = s.receive();
            if (g == null || g.data.length > 64 || !isLanAddress(g.address)) return;
            final t = String.fromCharCodes(g.data);
            if (!t.startsWith(_answer)) return;
            final p = int.tryParse(t.substring(_answer.length).trim());
            if (p == null || p <= 0 || p > 65535) return;
            if (!mine.contains(g.address.address) && got.length < 40) got.add((g.address.address, p));
          },
          onError: (Object _) {},
        );
        // Twice: a lost packet is common on Wi-Fi.
        for (var i = 0; i < 2; i++) {
          if (i > 0) await Future<void>.delayed(const Duration(milliseconds: 300));
          for (final t in targets) {
            for (final p in at) {
              try {
                s.send(_question.codeUnits, t, p);
              } catch (_) {}
            }
          }
        }
      } catch (_) {}
    }

    if (to != null) {
      await from(InternetAddress.anyIPv4, to);
    } else {
      // From each address by itself: otherwise Windows picks one network.
      await Future.wait([
        for (final ip in mine.take(4))
          from(InternetAddress(ip), [
            InternetAddress('255.255.255.255'),
            InternetAddress('${ip.substring(0, ip.lastIndexOf('.'))}.255'),
          ]),
      ]);
    }
    await Future<void>.delayed(wait);
    for (final s in socks) {
      s.close();
    }
    return got;
  }
}
