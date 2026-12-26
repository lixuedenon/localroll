// packages/core/lib/src/owner_gate.dart
import 'dart:async';

/// From outside, a phone's owner proves being there before the PC shows its
/// files or clipboard, or deletes something (beta.225).
///
/// The PC decides, not the phone: it answers "owner_check" with a one-time
/// number; the phone's security chip signs it — only after the face, the
/// fingerprint or the phone's code — with a key that never leaves the chip
/// and whose public half the PC was given at home. For that the PC hands out
/// a pass: looking lasts [readIdle] after the last use, changing is for once.
abstract final class OwnerCheck {
  static const String read = 'read';
  static const String change = 'change';

  static const Duration readIdle = Duration(minutes: 10);
  static const Duration readMost = Duration(hours: 1);
  static const Duration changeWithin = Duration(minutes: 2);

  /// What is signed: this PC, this phone, this purpose, this once.
  static String message({required String pcId, required String deviceId, required String what, required String nonce}) =>
      'keepnear-owner-1\n$pcId\n$deviceId\n$what\n$nonce';
}

/// Not confirmed: 'cancelled', or 'no_lock' (the phone has no code set, or
/// no such key).
class OwnerRefused implements Exception {
  const OwnerRefused(this.why);

  final String why;

  @override
  String toString() => 'owner_$why';
}

/// The phone's side for one PC: asks once for several requests at the same
/// time, keeps the pass for looking, never one for changing.
class OwnerGate {
  OwnerGate({required this.pcId, required this.deviceId, required this.sign});

  final String pcId;
  final String deviceId;

  /// Has the owner confirm and the chip sign; throws [OwnerRefused].
  final Future<String> Function(String what, String message) sign;

  /// Sent with every request (it is worth nothing for changing).
  String? pass;

  Future<String>? _asking;
  DateTime? _refused;

  /// The phone was put away: asked again.
  void forget() => pass = null;

  /// A pass for [what]. [redeem] hands the signature to the PC. [quiet]:
  /// asked for by a picture scrolling by — not again right after "no".
  Future<String> get(String what, String nonce, Future<String> Function(String signature) redeem, {bool quiet = false}) {
    Future<String> go() async =>
        redeem(await sign(what, OwnerCheck.message(pcId: pcId, deviceId: deviceId, what: what, nonce: nonce)));
    if (what != OwnerCheck.read) return go();
    final r = _refused;
    if (quiet && r != null && DateTime.now().difference(r) < const Duration(seconds: 30)) {
      return Future.error(const OwnerRefused('cancelled'));
    }
    return _asking ??= go().then((p) {
      _refused = null;
      return pass = p;
    }, onError: (Object e, StackTrace s) {
      if (e is OwnerRefused) _refused = DateTime.now();
      Error.throwWithStackTrace(e, s);
    }).whenComplete(() => _asking = null);
  }
}
