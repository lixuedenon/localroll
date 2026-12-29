// packages/core/lib/src/live.dart
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'models.dart';
import 'protocol.dart';
import 'tls.dart';

/// Live presence: one long-lived WebSocket from a device to each paired PC
/// (`/api/v1/live`, signed in like any other request).
///
/// While the connection is open both sides know the other is there. When an
/// app ends — closed, swiped away, crashed — its system closes the
/// connection, so the other side knows at once; a lost Wi-Fi is noticed by
/// the ping/pong every few seconds. No polling.
///
/// Messages (JSON, PC → device):
///   {"t":"hello","family":bool,"online":[OnlineDevice…]}  right after connecting
///   {"t":"up","d":OnlineDevice}   another paired device came online
///   {"t":"down","id":"…"}         … went offline
///   {"t":"you","family":bool,"access":"view"}  this device's place changed (family group, library access)
///   {"t":"changed"}               photos were deleted here: ask for /changes now
class LiveMessage {
  const LiveMessage(this.type, this.json);

  final String type;
  final Map<String, dynamic> json;

  static LiveMessage? parse(Object? data) {
    if (data is! String) return null;
    try {
      final j = jsonDecode(data);
      if (j is! Map<String, dynamic>) return null;
      return LiveMessage(j['t'] as String? ?? '', j);
    } catch (_) {
      return null;
    }
  }

  /// [p2p]: how a PC in another home reaches this one directly (beta.217).
  static String hello({required bool family, required List<OnlineDevice> online, LibraryAccess? access, String? p2p}) =>
      jsonEncode({
        't': 'hello',
        'family': family,
        if (access != null) 'access': access.name,
        'online': [for (final d in online) d.toJson()],
        'p2p': ?p2p,
      });
  static String up(OnlineDevice d) => jsonEncode({'t': 'up', 'd': d.toJson()});
  static String down(String id) => jsonEncode({'t': 'down', 'id': id});
  static String you({required bool family, LibraryAccess? access}) =>
      jsonEncode({'t': 'you', 'family': family, if (access != null) 'access': access.name});
  static String changed() => jsonEncode({'t': 'changed'});

  /// Something new arrived in the PC's library (a phone browsing it shows it).
  static String added() => jsonEncode({'t': 'added'});

  /// Who may see what changed in the PC's library ("only me" on / off): a
  /// phone browsing it loads it again at once.
  static String library() => jsonEncode({'t': 'lib'});

  /// PC → PC in another home (beta.213): "open a connection back to me"
  /// (the PC with the open port sends there through it; [id] names it).
  static String reverse(String id) => jsonEncode({'t': 'rev', 'id': id});

  /// PC → phone (beta.224): where it is met directly from outside changed
  /// while linked — null: switched off there. [allowed]: whether this phone
  /// may come from outside (told at once when that is changed, beta.228).
  static String met(String? address, {bool? allowed}) => jsonEncode({'t': 'met', 'p2p': address, 'ok': ?allowed});

  /// PC → phone: "back up to me now" (the PC's "Back up now" button).
  static String backup() => jsonEncode({'t': 'backup'});

  /// PC → phone (beta.240): "take a photo for me" — asked on the phone,
  /// never taken by itself. [use]: 'pdf' (goes into the PDF being edited) or
  /// 'app' ([app]: the program it is pasted into).
  static String snap(String id, {required String use, String? app}) => jsonEncode({'t': 'snap', 'id': id, 'use': use, 'app': ?app});

  /// PC → phone: not needed any more.
  static String snapOver(String id) => jsonEncode({'t': 'snapover', 'id': id});

  List<OnlineDevice> get online => OnlineDevice.listFrom(json);
  OnlineDevice? get device {
    final d = json['d'];
    return d is Map<String, dynamic> ? OnlineDevice.fromJson(d) : null;
  }

  String? get id => json['id'] as String?;
  bool? get family => json['family'] as bool?;

  /// What this device may do with the PC's library (null: older PC).
  LibraryAccess? get access => json['access'] == null ? null : LibraryAccess.parse(json['access']);
}

/// Ping interval on both ends: a dead link (Wi-Fi gone, phone switched off)
/// is closed after about two missed pongs.
const Duration livePingInterval = Duration(seconds: 8);

/// The device side of a live link to one PC: connects, keeps reconnecting
/// while [start]ed (backing off up to 30 s), reports messages and whether it
/// is connected. Pure dart:io (used by the phone and by other PCs).
class LiveLink {
  LiveLink({
    required this.deviceId,
    required this.onMessage,
    required this.onConnected,
  });

  final String deviceId;

  /// A message from the PC.
  final void Function(LiveMessage m) onMessage;

  /// Connected (true) / lost (false). Called on every change.
  final void Function(bool connected) onConnected;

  /// An attempt failed, with the target it tried (for the log).
  void Function(LiveTarget target, Object error)? onError;

  WebSocket? _ws;
  bool _running = false;
  Timer? _retry;
  int _failures = 0;

  /// Where to connect; asked again before each attempt (the address may
  /// have changed). Null = not known now.
  Future<LiveTarget?> Function()? target;

  /// Sent with each connection; new each time the app opens or comes back.
  String session = '';

  /// More to tell the PC when connecting (a phone: where it receives —
  /// `rport` and `rfp`, its port and certificate fingerprint).
  Map<String, String> Function()? extraQuery;

  bool get connected => _ws != null;

  void start() {
    if (_running) return;
    _running = true;
    _failures = 0;
    unawaited(_connect());
  }

  /// Closes the link (the PC sees us leave at once) and stops reconnecting.
  Future<void> stop() async {
    _running = false;
    _retry?.cancel();
    _retry = null;
    final ws = _ws;
    _ws = null;
    if (ws != null) {
      onConnected(false);
      try {
        await ws.close(WebSocketStatus.normalClosure).timeout(const Duration(seconds: 1));
      } catch (_) {}
    }
  }

  /// Reconnect now (e.g. the address became known).
  void kick() {
    if (!_running || _ws != null) return;
    _retry?.cancel();
    _failures = 0;
    unawaited(_connect());
  }

  bool _connecting = false;

  /// Connects again where [target] says now and only then lets the present
  /// link go (beta.218: the PC is at home again) — never shown as offline.
  /// False: it did not work, the old link stays.
  Future<bool> relink() async {
    final old = _ws;
    if (old == null) {
      kick();
      return true;
    }
    await _connect(replace: true);
    return _ws != old;
  }

  /// [relink] under way, and whether the old link ended meanwhile (the PC
  /// closes it itself when the new one arrives).
  bool _replacing = false;
  bool _oldEnded = false;

  Future<void> _connect({bool replace = false}) async {
    if (_connecting || !_running || (_ws != null && !replace)) return;
    _connecting = true;
    _replacing = _ws != null;
    _oldEnded = false;
    LiveTarget? t;
    try {
      t = await target?.call();
      if (t == null) {
        _missed();
        return;
      }
      final uri = Uri(
        scheme: t.secure ? 'wss' : 'ws',
        host: t.host,
        port: t.port,
        path: LrProtocol.pathLive,
        queryParameters: {'session': session, ...?extraQuery?.call()},
      );
      final client = t.secure ? lrHttpClient(pin: t.pin, clientCert: t.clientCert, dial: t.dial) : (HttpClient()..connectionTimeout = const Duration(seconds: 4));
      final ws = await WebSocket.connect(
        uri.toString(),
        headers: {LrProtocol.headerDeviceId: deviceId, LrProtocol.headerToken: t.token},
        customClient: client,
      ).timeout(const Duration(seconds: 6));
      if (!_running) {
        await ws.close();
        return;
      }
      ws.pingInterval = livePingInterval;
      final old = _ws;
      final known = old != null || _oldEnded;
      _oldEnded = false;
      _ws = ws;
      _failures = 0;
      _retry?.cancel();
      if (!known) onConnected(true);
      if (old != null) unawaited(old.close(WebSocketStatus.normalClosure).then((_) {}, onError: (Object _) {}));
      ws.listen(
        (data) {
          final m = LiveMessage.parse(data);
          if (m != null) onMessage(m);
        },
        onDone: () => _lost(ws),
        onError: (_) => _lost(ws),
        cancelOnError: true,
      );
    } catch (e) {
      if (t != null) onError?.call(t, e);
      _missed();
    } finally {
      _connecting = false;
      _replacing = false;
    }
  }

  /// This try came to nothing (a link still open stays as it is).
  void _missed() {
    if (_ws != null || !_running) return;
    if (_oldEnded) {
      _oldEnded = false;
      onConnected(false);
    }
    _scheduleRetry();
  }

  void _lost(WebSocket ws) {
    if (_ws != ws) return;
    _ws = null;
    if (_replacing) {
      _oldEnded = true;
      return;
    }
    _lostAt = DateTime.now();
    onConnected(false);
    _scheduleRetry();
  }

  /// When the link was lost: for the first minutes tried every few seconds
  /// (beta.220) — a hotspot or Wi-Fi often comes back with the same address,
  /// so nothing else tells.
  DateTime? _lostAt;

  void _scheduleRetry() {
    if (!_running) return;
    _failures++;
    final lost = _lostAt;
    final soon = lost != null && DateTime.now().difference(lost) < const Duration(minutes: 3);
    final s = [1, 2, 4, 8, 15, 30][_failures.clamp(1, soon ? 3 : 6) - 1];
    _retry?.cancel();
    _retry = Timer(Duration(seconds: s), () => unawaited(_connect()));
  }
}

class LiveTarget {
  const LiveTarget({required this.host, required this.port, required this.token, this.secure = false, this.pin, this.clientCert, this.dial});

  final String host;
  final int port;
  final String token;
  final bool secure;
  final String? pin;

  /// Certificate + key shown to the PC (from outside).
  final (String, String)? clientCert;

  /// Opens the plain connection (a PC paired from afar, beta.211).
  final Future<Socket> Function(String host, int port)? dial;
}
