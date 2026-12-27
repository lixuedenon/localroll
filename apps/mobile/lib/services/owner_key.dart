// apps/mobile/lib/services/owner_key.dart
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:localroll_core/localroll_core.dart';

import '../l10n/l10n.dart';

/// The key in this phone's security chip that signs only after its owner
/// confirmed (face / fingerprint / code): PCs reached from outside ask for
/// it before showing files or the clipboard, or deleting (beta.225; see
/// core owner_gate.dart). iPhone: Secure Enclave; Android: its Keystore
/// (OwnerKey.kt, beta.227).
abstract final class OwnerKey {
  static const MethodChannel _ch = MethodChannel('localroll/owner');

  static final Map<String, OwnerGate> _gates = {};

  /// Being asked now. Android's lock screen covers the app meanwhile: that
  /// is not leaving it (HomePage).
  static bool get asking => _asking > 0;
  static int _asking = 0;

  /// The public half (DER, base64), made the first time; null: this phone
  /// has none (no code set).
  static Future<String?> public() async {
    try {
      return await _ch.invokeMethod<String>('public');
    } on MissingPluginException {
      return null;
    } catch (e) {
      DiagLog.log('outside', 'owner key: $e');
      return null;
    }
  }

  static OwnerGate gate(String pcId, String deviceId, String pcName) => _gates[pcId] ??= OwnerGate(
        pcId: pcId,
        deviceId: deviceId,
        sign: (what, message) async {
          _asking++;
          try {
            final sig = await _ch.invokeMethod<String>('sign', {
              'data': Uint8List.fromList(utf8.encode(message)),
              'reason': tr(what == OwnerCheck.change ? 'out.auth_change' : 'out.auth_read', {'name': pcName}),
            });
            if (sig == null) throw const OwnerRefused('no_lock');
            return sig;
          } on PlatformException catch (e) {
            DiagLog.log('outside', 'owner not confirmed: ${e.code}');
            throw OwnerRefused(switch (e.code) { 'no_lock' => 'no_lock', 'unset' => 'unset', _ => 'cancelled' });
          } on MissingPluginException {
            throw const OwnerRefused('no_lock');
          } finally {
            _asking--;
          }
        },
      );

  /// The app was put away: whoever opens it next confirms again.
  static void forget() {
    for (final g in _gates.values) {
      g.forget();
    }
  }

  /// What to say when it was not confirmed, or null ([e] is something else).
  static String? text(Object e, String pcName) {
    final code = e is OwnerRefused ? 'owner_${e.why}' : (e is LrHttpError ? e.code : '');
    return switch (code) {
      'owner_no_lock' => tr('out.owner_no_lock'),
      'owner_unset' => tr('out.owner_unset', {'name': pcName}),
      'owner_cancelled' || 'owner_check' || 'owner_bad' => tr('out.owner_cancelled'),
      _ => null,
    };
  }
}
