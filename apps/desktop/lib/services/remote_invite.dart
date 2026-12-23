// apps/desktop/lib/services/remote_invite.dart
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:localroll_core/localroll_core.dart';

import 'settings.dart' show randomId;

/// An invitation code for pairing with a PC in another home (beta.211).
///
/// The inviting PC ("reach it from outside" on) makes one; the user sends it to a friend (chat, mail); the friend's Keepnear
/// connects with it. It holds where the PC is reached from outside, its
/// certificate (so nobody in between can pose as it) and a one-time secret
/// (so only who got the code can ask). Valid 24 hours, once; the inviting
/// PC's user still allows it, the same three symbols on both screens.
class RemoteInviteCode {
  const RemoteInviteCode({
    required this.host,
    required this.port,
    required this.fingerprint,
    required this.id,
    required this.name,
    required this.secret,
    this.p2p,
  });

  /// The open port at its home; '' when there is none ([p2p] then).
  final String host;
  final int port;

  /// Reached directly, no open port (beta.217).
  final String? p2p;
  bool get hasPort => host.isNotEmpty;
  final String fingerprint;
  final String id;
  final String name;
  final String secret;

  static const String _prefix = 'KN1-';

  String encode() {
    final j = jsonEncode({'h': host, 'p': port, 'f': fingerprint, 'i': id, 'n': name, 's': secret, 'e': ?p2p});
    return '$_prefix${base64Url.encode(utf8.encode(j)).replaceAll('=', '')}';
  }

  /// Null when [text] is not a code (spaces, line breaks and text around it
  /// — as chat apps add — are ignored).
  static RemoteInviteCode? parse(String text) {
    final m = RegExp(r'KN1-([A-Za-z0-9_\-\s]+)').firstMatch(text);
    if (m == null) return null;
    var b = m.group(1)!.replaceAll(RegExp(r'\s'), '');
    while (b.length % 4 != 0) {
      b += '=';
    }
    try {
      final j = jsonDecode(utf8.decode(base64Url.decode(b)));
      if (j is! Map) return null;
      final host = j['h'], port = j['p'], fp = j['f'], id = j['i'], name = j['n'], secret = j['s'];
      if (host is! String || port is! int || fp is! String || id is! String || secret is! String) return null;
      final e = j['e'];
      final p2p = e is String && RegExp(r'^[0-9a-f]{64}(@https://[^\s]{4,200})?$').hasMatch(e) ? e : null;
      if (host.isEmpty && p2p == null) return null;
      if (port < 1 || port > 65535 || fp.length != 64 || secret.length < 16) return null;
      return RemoteInviteCode(host: host, port: port, fingerprint: fp.toLowerCase(), id: id, name: name is String ? name : 'PC', secret: secret, p2p: p2p);
    } catch (_) {
      return null;
    }
  }
}

/// The invitations this PC gave out: only a hash of each secret is kept.
class RemoteInvites {
  RemoteInvites(Directory dataDir) : _file = File('${dataDir.path}${Platform.pathSeparator}invites.json') {
    _load();
  }

  final File _file;
  final List<({String hash, DateTime until, bool used})> _list = [];

  static const Duration valid = Duration(hours: 24);

  static String _hash(String secret) => sha256.convert(utf8.encode(secret)).toString();

  /// A new one: its secret (put into the code).
  String create() {
    final secret = randomId(32);
    _list.add((hash: _hash(secret), until: DateTime.now().add(valid), used: false));
    _save();
    return secret;
  }

  /// Any still open (unused, not expired): connections without a known
  /// certificate may then ask to pair, nothing else.
  bool get anyOpen {
    final now = DateTime.now();
    return _list.any((i) => !i.used && i.until.isAfter(now));
  }

  /// Uses [secret] up: true when it was an open invitation.
  bool take(String? secret) {
    if (secret == null || secret.isEmpty) return false;
    final h = _hash(secret);
    final now = DateTime.now();
    final i = _list.indexWhere((x) => !x.used && x.until.isAfter(now) && sameSecret(x.hash, h));
    if (i < 0) return false;
    _list[i] = (hash: _list[i].hash, until: _list[i].until, used: true);
    _save();
    return true;
  }

  /// Takes back every open invitation.
  void cancelAll() {
    _list.clear();
    _save();
  }

  void _load() {
    try {
      final j = jsonDecode(_file.readAsStringSync());
      final now = DateTime.now();
      for (final e in j as List) {
        final until = DateTime.fromMillisecondsSinceEpoch((e['until'] as num).toInt());
        if (until.isAfter(now)) _list.add((hash: e['hash'] as String, until: until, used: e['used'] == true));
      }
    } catch (_) {}
  }

  void _save() {
    final now = DateTime.now();
    _list.removeWhere((i) => !i.until.isAfter(now));
    try {
      if (_list.isEmpty) {
        if (_file.existsSync()) _file.deleteSync();
        return;
      }
      _file.writeAsStringSync(jsonEncode([
        for (final i in _list) {'hash': i.hash, 'until': i.until.millisecondsSinceEpoch, 'used': i.used},
      ]));
    } catch (_) {}
  }
}
