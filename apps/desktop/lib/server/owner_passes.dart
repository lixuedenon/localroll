// apps/desktop/lib/server/owner_passes.dart
import 'dart:convert';
import 'dart:typed_data';

import 'package:basic_utils/basic_utils.dart';
import 'package:localroll_core/localroll_core.dart';

import '../services/settings.dart' show TrustedDevice, randomId;

/// This PC's side of "is the phone's owner there?" from outside (beta.225;
/// see core owner_gate.dart): one-time numbers given out, signatures
/// checked with the key the phone handed over at home, passes given.
class OwnerPasses {
  OwnerPasses({DateTime Function()? clock}) : _now = clock ?? DateTime.now;

  final DateTime Function() _now;

  /// Asked, not yet answered: number → who, what for, when.
  final Map<String, ({String device, String what, DateTime at})> _asked = {};
  final Map<String, _Pass> _passes = {};

  static const Duration _answerWithin = Duration(minutes: 2);

  /// The public key [der] (base64), or null when it is none (P-256 only).
  static ECPublicKey? key(String? der) {
    if (der == null || der.length > 400) return null;
    try {
      final k = CryptoUtils.ecPublicKeyFromDerBytes(base64.decode(der));
      final q = k.Q;
      final p = k.parameters;
      if (q == null || q.isInfinity || p == null || p.curve.fieldSize != 256) return null;
      // On the curve: y² = x³ + ax + b.
      final x = q.x!, y = q.y!;
      if (y * y != (x * x * x) + (p.curve.a! * x) + p.curve.b!) return null;
      return k;
    } catch (_) {
      return null;
    }
  }

  /// A new one-time number for [d].
  String ask(TrustedDevice d, String what) {
    final now = _now();
    _asked.removeWhere((_, a) => now.difference(a.at) > _answerWithin);
    // (Pictures scrolling by each ask for one.)
    while (_asked.length >= 200) {
      _asked.remove(_asked.keys.first);
    }
    final n = randomId(32);
    _asked[n] = (device: d.id, what: what, at: now);
    return n;
  }

  /// The pass for a right answer, else null. A number is good for one try.
  String? answer(TrustedDevice d, {required String pcId, required String what, required String nonce, required String sig}) {
    final now = _now();
    final a = _asked.remove(nonce);
    final k = key(d.outsideOwner);
    if (a == null || k == null || a.device != d.id || a.what != what || now.difference(a.at) > _answerWithin) return null;
    try {
      final signed = Uint8List.fromList(utf8.encode(OwnerCheck.message(pcId: pcId, deviceId: d.id, what: what, nonce: nonce)));
      final ok = CryptoUtils.ecVerify(k, signed, CryptoUtils.ecSignatureFromDerBytes(base64.decode(sig)), algorithm: 'SHA-256/ECDSA');
      if (!ok) return null;
    } catch (_) {
      return null;
    }
    _passes.removeWhere((_, p) => !p.good(now));
    final t = randomId(40);
    _passes[t] = _Pass(d.id, what, now);
    return t;
  }

  /// May [d] do [what] with [pass]? One for changing is used up.
  bool allows(TrustedDevice d, String what, String? pass) {
    final p = pass == null ? null : _passes[pass];
    final now = _now();
    if (p == null || p.device != d.id || p.what != what || !p.good(now)) return false;
    if (what == OwnerCheck.change) {
      _passes.remove(pass);
    } else {
      p.last = now;
    }
    return true;
  }

  /// No longer allowed from outside, or a new key.
  void forget(String deviceId) {
    _passes.removeWhere((_, p) => p.device == deviceId);
    _asked.removeWhere((_, a) => a.device == deviceId);
  }
}

class _Pass {
  _Pass(this.device, this.what, this.since) : last = since;

  final String device;
  final String what;
  final DateTime since;
  DateTime last;

  bool good(DateTime now) => what == OwnerCheck.change
      ? now.difference(since) < OwnerCheck.changeWithin
      : now.difference(last) < OwnerCheck.readIdle && now.difference(since) < OwnerCheck.readMost;
}
