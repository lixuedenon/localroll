// apps/mobile/lib/services/tls_identity.dart
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:basic_utils/basic_utils.dart';
import 'package:localroll_core/localroll_core.dart';
import 'package:path_provider/path_provider.dart';

/// This phone's own certificate for receiving over HTTPS (made once).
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

/// This phone's certificate for reaching its PCs from outside (beta.207).
///
/// Separate from [TlsIdentity] (which PCs pin): this one the phone shows
/// to the PC, which lets in from outside only certificates its devices
/// registered at home. Ten years (the TLS library checks its dates).
class OutsideCert {
  static (String, String)? _now;
  static Future<(String, String)>? _making;

  /// (certificate PEM, key PEM), made the first time.
  static Future<(String, String)> load() {
    final now = _now;
    if (now != null) return Future.value(now);
    return _making ??= _load().then((v) => _now = v).whenComplete(() => _making = null);
  }

  static Future<(String, String)> _load() async {
    final dir = await getApplicationSupportDirectory();
    final sep = Platform.pathSeparator;
    final certFile = File('${dir.path}${sep}outside_cert.pem');
    final keyFile = File('${dir.path}${sep}outside_key.pem');
    if (await certFile.exists() && await keyFile.exists()) {
      try {
        final v = (await certFile.readAsString(), await keyFile.readAsString());
        _check(v);
        return v;
      } catch (_) {}
    }
    for (var attempt = 1;; attempt++) {
      final v = await Isolate.run(_generate);
      try {
        _check(v);
      } catch (e) {
        DiagLog.log('tls', 'outside certificate unusable (try $attempt): $e');
        if (attempt >= 5) rethrow;
        continue;
      }
      await keyFile.writeAsString(v.$2, flush: true);
      await certFile.writeAsString(v.$1, flush: true);
      return v;
    }
  }

  static void _check((String, String) v) => SecurityContext(withTrustedRoots: false)
    ..useCertificateChainBytes(utf8.encode(v.$1))
    ..usePrivateKeyBytes(utf8.encode(v.$2));

  static (String, String) _generate() {
    final pair = CryptoUtils.generateRSAKeyPair(keySize: 2048);
    final priv = pair.privateKey as RSAPrivateKey;
    final pub = pair.publicKey as RSAPublicKey;
    final csr = X509Utils.generateRsaCsrPem({'CN': 'Keepnear phone'}, priv, pub);
    return (X509Utils.generateSelfSignedCertificate(priv, csr, 3650), CryptoUtils.encodeRSAPrivateKeyToPem(priv));
  }
}

/// DER bytes of the first PEM block in [pem].
List<int> pemToDer(String pem) {
  final m = RegExp(r'-----BEGIN [^-]+-----([\s\S]*?)-----END [^-]+-----').firstMatch(pem);
  if (m == null) throw const FormatException('not PEM');
  return base64.decode(m.group(1)!.replaceAll(RegExp(r'\s'), ''));
}
