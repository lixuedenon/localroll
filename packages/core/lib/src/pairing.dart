// packages/core/lib/src/pairing.dart
import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart' as crypto;

/// Content of the QR code shown by the desktop app.
///
/// Encoded as `LOCALROLL:` + base64url(JSON) so the phone can recognise it
/// and ignore unrelated QR codes.
class PairingPayload {
  const PairingPayload({
    required this.deviceId,
    required this.name,
    required this.hosts,
    required this.port,
    required this.pin,
    this.protocolVersion = 1,
    this.tlsPort,
    this.fingerprint,
  });

  static const String prefix = 'LOCALROLL:';

  final String deviceId;
  final String name;

  /// All LAN IPv4 addresses of the desktop; the phone tries each in order.
  final List<String> hosts;
  final int port;
  final String pin;
  final int protocolVersion;

  /// HTTPS port and certificate fingerprint (newer PCs): the phone pairs
  /// over HTTPS and trusts only this certificate.
  final int? tlsPort;
  final String? fingerprint;

  String encode() {
    final json = jsonEncode({
      'v': protocolVersion,
      'id': deviceId,
      'name': name,
      'hosts': hosts,
      'port': port,
      'pin': pin,
      if (tlsPort != null) 'tls': tlsPort,
      if (fingerprint != null) 'fp': fingerprint,
    });
    return prefix + base64Url.encode(utf8.encode(json));
  }

  /// Returns null when [text] is not a LocalRoll pairing code.
  static PairingPayload? tryDecode(String? text) {
    if (text == null || !text.startsWith(prefix)) return null;
    try {
      final raw = utf8.decode(base64Url.decode(base64Url.normalize(text.substring(prefix.length))));
      final j = jsonDecode(raw) as Map<String, dynamic>;
      return PairingPayload(
        deviceId: j['id'] as String,
        name: j['name'] as String? ?? 'PC',
        hosts: (j['hosts'] as List).cast<String>(),
        port: (j['port'] as num).toInt(),
        pin: j['pin'] as String,
        protocolVersion: (j['v'] as num?)?.toInt() ?? 1,
        tlsPort: (j['tls'] as num?)?.toInt(),
        fingerprint: j['fp'] as String?,
      );
    } catch (_) {
      return null;
    }
  }
}

/// Three emoji derived from a pairing request id. Both the phone and the PC
/// show them, so the user can check they are approving their own phone.
/// Over HTTPS the PC's certificate [fingerprint] is mixed in: a device in
/// the middle with its own certificate makes the two screens differ.
///
/// [mine] and [theirs] (beta.250): a random number of each side, exchanged
/// so that neither can choose its own after seeing the other's (see
/// [PairingNonce]). Before, someone in between could try request ids until
/// both screens showed the same symbols — a fraction of a second.
List<String> pairingEmoji(String requestId, {String? fingerprint, String asking = '', String asked = ''}) {
  final input = [
    'localroll-pair',
    requestId,
    if (fingerprint != null) fingerprint.toLowerCase(),
    if (asking.isNotEmpty || asked.isNotEmpty) ...[asking, asked],
  ].join('|');
  final h = crypto.sha256.convert(utf8.encode(input)).bytes;
  return [for (var i = 0; i < 3; i++) _emoji[h[i] % _emoji.length]];
}

/// The random numbers behind the symbols. The asking side first sends only
/// [seal] of its number; the asked side answers with its own number; then
/// the asking side opens its seal. So each has fixed its number before it
/// knows the other's, and nobody in between can steer the symbols: a guess
/// is right once in 262 144.
class PairingNonce {
  PairingNonce._();

  static String make() {
    final r = Random.secure();
    return [for (var i = 0; i < 16; i++) r.nextInt(256).toRadixString(16).padLeft(2, '0')].join();
  }

  static String seal(String nonce) => crypto.sha256.convert(utf8.encode('localroll-seal|$nonce')).toString();

  static bool good(String? nonce) => nonce != null && RegExp(r'^[0-9a-f]{32}$').hasMatch(nonce);
  static bool goodSeal(String? s) => s != null && RegExp(r'^[0-9a-f]{64}$').hasMatch(s);
}

// Distinct at a glance, no flags/faces/hands (skin tones, cultural meaning).
const List<String> _emoji = [
  '🍊', '🍋', '🍉', '🍇', '🍓', '🍒', '🥝', '🍍', '🥥', '🌽', '🥕', '🍄',
  '🌵', '🌲', '🌻', '🌷', '🍀', '🌙', '⭐', '☀️', '🌈', '❄️', '🔥', '💧',
  '⚓', '🚲', '🚀', '⛵', '🚂', '🎈', '🎁', '🎨', '🎸', '🎺', '🥁', '🎲',
  '🧩', '🪁', '🔔', '🔑', '💡', '📷', '📚', '✏️', '🧭', '⏰', '☂️', '🧸',
  '🐚', '🦋', '🐢', '🐬', '🦉', '🐝', '🦊', '🐧', '🐼', '🦒', '🐙', '🦜',
  '🏔️', '🏝️', '🌋', '🏰',
];
