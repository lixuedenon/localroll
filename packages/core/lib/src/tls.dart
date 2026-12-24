// packages/core/lib/src/tls.dart
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;

/// Encrypted LAN transfers.
///
/// Every PC has its own self-signed certificate. A certificate signed by
/// nobody proves nothing by itself, so the phone (or the other PC) remembers
/// the certificate's fingerprint when pairing and from then on talks only to
/// a PC that presents exactly that certificate ("pinning"):
///   * QR code: the fingerprint is in the code itself;
///   * tap-to-pair: the three symbols both screens show are computed from
///     the fingerprint too, so someone in the middle would change them.

/// Lower-case hex SHA-256 of a certificate (DER bytes).
String certFingerprint(List<int> der) => crypto.sha256.convert(der).toString();

/// What a receiver keeps of a sign-in token: its SHA-256 (hex). Enough to
/// check a token, useless for signing in if the settings file is copied.
String tokenHash(String token) => crypto.sha256.convert(utf8.encode(token)).toString();

/// Compares two strings in time that doesn't depend on where they differ.
bool sameSecret(String a, String b) {
  if (a.length != b.length) return false;
  var diff = 0;
  for (var i = 0; i < a.length; i++) {
    diff |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
  }
  return diff == 0;
}

/// For people: the first 16 hex digits in groups of four ("3F2A 91C0 …").
String shortFingerprint(String fp) {
  final s = fp.toUpperCase();
  final head = s.length > 16 ? s.substring(0, 16) : s;
  return [for (var i = 0; i < head.length; i += 4) head.substring(i, (i + 4).clamp(0, head.length))].join(' ');
}

/// An HttpClient for LocalRoll peers.
///
/// With [pin], only a server whose certificate has that fingerprint is
/// accepted. Without it (first contact while pairing) any certificate is
/// accepted and reported to [onCertificate], so the caller can show it in
/// the pairing check and remember it.
///
/// [clientCert] (certificate PEM, key PEM): shown to the server — a PC
/// reached from outside lets in only devices with their registered one.
///
/// [via] (beta.210, from outside): "lan-ip:port" of a PC at home reached
/// through another PC of that home — its network helper is told "KNTO
/// [via]" first and passes the still-encrypted connection on; the
/// certificate checked is still the one of the PC at [via].
///
/// [dial] (beta.211, a PC paired from afar): opens the plain connection
/// instead of connecting directly — on a PC, through its network helper,
/// which Keepnear itself never goes online without. TLS (with [pin]) runs
/// on top of it, end to end.
HttpClient lrHttpClient({
  String? pin,
  void Function(String fingerprint)? onCertificate,
  (String, String)? clientCert,
  String? via,
  Future<Socket> Function(String host, int port)? dial,
}) {
  // No public roots: every certificate goes through the check below, so a
  // certificate some public authority signed is not taken instead of the pin.
  final ctx = SecurityContext(withTrustedRoots: false);
  if (clientCert != null) {
    ctx
      ..useCertificateChainBytes(utf8.encode(clientCert.$1))
      ..usePrivateKeyBytes(utf8.encode(clientCert.$2));
  }
  final c = HttpClient(context: ctx)
    ..connectionTimeout = const Duration(seconds: 4)
    ..idleTimeout = const Duration(seconds: 30)
    // Straight to the device, never through a proxy set on the computer
    // (beta.213): a proxy would get the plain connection meant for TLS.
    ..findProxy = (_) => 'DIRECT';
  c.badCertificateCallback = (X509Certificate cert, String host, int port) {
    final fp = certFingerprint(cert.der);
    onCertificate?.call(fp);
    return pin == null ? onCertificate != null : fp == pin.toLowerCase();
  };
  if (via != null || dial != null) {
    bool check(X509Certificate cert) {
      final fp = certFingerprint(cert.der);
      onCertificate?.call(fp);
      return pin != null && fp == pin.toLowerCase();
    }

    c.connectionFactory = (Uri uri, String? _, int? _) async {
      Socket? raw;
      var cancelled = false;
      Future<Socket> open() async {
        raw = dial != null
            ? await dial(uri.host, uri.port).timeout(const Duration(seconds: 6))
            : await Socket.connect(uri.host, uri.port, timeout: const Duration(seconds: 4));
        if (cancelled) {
          raw!.destroy();
          throw const SocketException('cancelled');
        }
        try {
          if (via != null) raw!.add(ascii.encode('KNTO $via\n'));
          // What [dial] or the line above wrote must be out before TLS takes
          // the socket over (unwritten bytes would be lost).
          await raw!.flush();
          return await SecureSocket.secure(raw!, host: uri.host, context: ctx, onBadCertificate: check)
              .timeout(const Duration(seconds: 8));
        } catch (_) {
          raw?.destroy();
          rethrow;
        }
      }

      // (Its error also when nobody waits for it any more, e.g. after a
      // timeout: not an uncaught one.)
      return ConnectionTask.fromSocket(open()..ignore(), () {
        cancelled = true;
        raw?.destroy();
      });
    };
  }
  return c;
}

/// Addresses LocalRoll answers: this computer, home/office networks, and
/// "100.64.x.x" overlay networks (Tailscale & co.). Anything else is the
/// open internet (e.g. a forwarded router port) and is refused.
bool isLanAddress(InternetAddress a) {
  if (a.isLoopback || a.isLinkLocal) return true;
  final b = a.rawAddress;
  if (a.type == InternetAddressType.IPv4) {
    if (b[0] == 10) return true;
    if (b[0] == 172 && b[1] >= 16 && b[1] <= 31) return true;
    if (b[0] == 192 && b[1] == 168) return true;
    if (b[0] == 100 && b[1] >= 64 && b[1] <= 127) return true;
    return false;
  }
  if (a.type == InternetAddressType.IPv6) {
    // IPv4-mapped (::ffff:a.b.c.d).
    final mapped = b.sublist(0, 10).every((x) => x == 0) && b[10] == 0xff && b[11] == 0xff;
    if (mapped) return isLanAddress(InternetAddress.fromRawAddress(b.sublist(12)));
    // Unique local fc00::/7.
    if ((b[0] & 0xfe) == 0xfc) return true;
    return false;
  }
  return false;
}
