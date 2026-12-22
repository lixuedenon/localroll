// apps/desktop/lib/services/tls_identity.dart
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'package:basic_utils/basic_utils.dart';
import 'package:localroll_core/localroll_core.dart';

/// This PC's own certificate for HTTPS (made once, kept next to settings).
///
/// Phones and other PCs remember its fingerprint when pairing and then
/// accept only this certificate, so nobody else on the network can read
/// or change what is sent.
class TlsIdentity {
  TlsIdentity._(this.certPem, this.keyPem) : fingerprint = certFingerprint(pemToDer(certPem));

  final String certPem;
  final String keyPem;

  /// Lower-case hex SHA-256 of the certificate.
  final String fingerprint;

  SecurityContext get context => SecurityContext(withTrustedRoots: false)
    ..useCertificateChainBytes(utf8.encode(certPem))
    ..usePrivateKeyBytes(utf8.encode(keyPem));

  /// Loads tls_cert.pem / tls_key.pem from [dir], creating them the first
  /// time. A damaged pair is replaced (paired devices then have to pair
  /// again — they see "certificate changed").
  static Future<TlsIdentity> load(Directory dir) async {
    final sep = Platform.pathSeparator;
    final certFile = File('${dir.path}${sep}tls_cert.pem');
    final keyFile = File('${dir.path}${sep}tls_key.pem');
    if (await certFile.exists() && await keyFile.exists()) {
      try {
        final id = TlsIdentity._(await certFile.readAsString(), await keyFile.readAsString());
        id.context; // throws if unusable
        return id;
      } catch (_) {}
    }
    // RSA key generation in pure Dart takes a few seconds: not on the UI
    // thread. Each new pair is tried before it is kept (the TLS library
    // refuses the odd malformed one).
    for (var attempt = 1;; attempt++) {
      final (cert, key) = await Isolate.run(_generate);
      final id = TlsIdentity._(cert, key);
      try {
        id.context; // throws if unusable
      } catch (e) {
        DiagLog.log('tls', 'new certificate unusable (try $attempt): $e');
        if (attempt >= 5) rethrow;
        continue;
      }
      await dir.create(recursive: true);
      await keyFile.writeAsString(key, flush: true);
      await certFile.writeAsString(cert, flush: true);
      return id;
    }
  }

  static (String, String) _generate() {
    final pair = CryptoUtils.generateRSAKeyPair(keySize: 2048);
    final priv = pair.privateKey as RSAPrivateKey;
    final pub = pair.publicKey as RSAPublicKey;
    final csr = X509Utils.generateRsaCsrPem({'CN': 'LocalRoll'}, priv, pub);
    // Long-lived on purpose: it is pinned, not checked against a date chain.
    final cert = X509Utils.generateSelfSignedCertificate(priv, csr, 365 * 30);
    return (cert, CryptoUtils.encodeRSAPrivateKeyToPem(priv));
  }
}

/// The certificate this PC shows when it connects to a PC in another home
/// (beta.212). Not [TlsIdentity]'s: that one is made for 30 years, which
/// the certificate format writes as a two-digit year past 2049 — read back
/// as the 1950s, so a PC checking it as a client certificate (with dates,
/// unlike pinning) finds it expired. This one: 10 years, from a day back
/// (a clock a little behind still takes it), its own name and serial.
class PcOutsideCert {
  static (String, String)? _now;
  static Future<(String, String)>? _making;

  /// Loaded / made already (else null: being made at start).
  static (String, String)? get now => _now;

  /// (certificate PEM, key PEM), made the first time.
  static Future<(String, String)> load(Directory dir) {
    final now = _now;
    if (now != null) return Future.value(now);
    return _making ??= _load(dir).then((v) => _now = v).whenComplete(() => _making = null);
  }

  static Future<(String, String)> _load(Directory dir) async {
    final sep = Platform.pathSeparator;
    final certFile = File('${dir.path}${sep}outside_cert.pem');
    final keyFile = File('${dir.path}${sep}outside_key.pem');
    if (await certFile.exists() && await keyFile.exists()) {
      try {
        final v = (await certFile.readAsString(), await keyFile.readAsString());
        _check(v);
        if (certDatesOk(v.$1) == null) {
          _say(v.$1);
          return v;
        }
      } catch (_) {}
    }
    for (var attempt = 1;; attempt++) {
      final v = await Isolate.run(_generate);
      try {
        _check(v);
        final bad = certDatesOk(v.$1);
        if (bad != null) throw StateError(bad);
      } catch (e) {
        DiagLog.log('tls', 'outside certificate unusable (try $attempt): $e');
        if (attempt >= 5) rethrow;
        continue;
      }
      await dir.create(recursive: true);
      await keyFile.writeAsString(v.$2, flush: true);
      await certFile.writeAsString(v.$1, flush: true);
      _say(v.$1);
      return v;
    }
  }

  static void _say(String pem) {
    try {
      DiagLog.log('outside', 'this PC shows certificate ${certFingerprint(pemToDer(pem)).substring(0, 12)} to PCs in other homes');
    } catch (_) {}
  }

  static void _check((String, String) v) => SecurityContext(withTrustedRoots: false)
    ..useCertificateChainBytes(utf8.encode(v.$1))
    ..usePrivateKeyBytes(utf8.encode(v.$2));

  static (String, String) _generate() {
    final pair = CryptoUtils.generateRSAKeyPair(keySize: 2048);
    final priv = pair.privateKey as RSAPrivateKey;
    final pub = pair.publicKey as RSAPublicKey;
    final rnd = Random.secure();
    final tag = List.generate(6, (_) => rnd.nextInt(256).toRadixString(16).padLeft(2, '0')).join();
    final serial = BigInt.parse(List.generate(16, (_) => rnd.nextInt(256).toRadixString(16).padLeft(2, '0')).join(), radix: 16) >> 1;
    final csr = X509Utils.generateRsaCsrPem({'CN': 'Keepnear PC $tag'}, priv, pub);
    return (
      X509Utils.generateSelfSignedCertificate(priv, csr, 3650,
          serialNumber: '${serial + BigInt.one}', notBefore: DateTime.now().toUtc().subtract(const Duration(days: 1))),
      CryptoUtils.encodeRSAPrivateKeyToPem(priv),
    );
  }
}

/// Null when [pem]'s dates take it now (and for at least a day more);
/// otherwise why not ("expired", "not yet valid", "unreadable").
String? certDatesOk(String pem) {
  try {
    final v = X509Utils.x509CertificateFromPem(pem).validity;
    final now = DateTime.now().toUtc();
    // Past 2049 the certificate library writes a two-digit year (it should
    // switch format): this reader takes 2056, the TLS library the 1950s.
    if (v.notAfter.toUtc().year >= 2050) return 'expired (date past 2049 read as 19xx)';
    if (v.notAfter.toUtc().isBefore(now.add(const Duration(days: 1)))) return 'expired (${v.notAfter.toUtc().toIso8601String()})';
    if (v.notBefore.toUtc().isAfter(now.add(const Duration(days: 1)))) return 'not yet valid (${v.notBefore.toUtc().toIso8601String()})';
    return null;
  } catch (e) {
    return 'unreadable';
  }
}

/// DER bytes of the first PEM block in [pem].
List<int> pemToDer(String pem) {
  final m = RegExp(r'-----BEGIN [^-]+-----([\s\S]*?)-----END [^-]+-----').firstMatch(pem);
  if (m == null) throw const FormatException('not PEM');
  return base64.decode(m.group(1)!.replaceAll(RegExp(r'\s'), ''));
}
