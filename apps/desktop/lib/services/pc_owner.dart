// apps/desktop/lib/services/pc_owner.dart
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:localroll_core/localroll_core.dart' show DiagLog;

/// Is this PC's owner there? Asked by Windows itself (Hello: PIN,
/// fingerprint, face; else the account's password) before this PC is opened
/// to the outside: switching that on, giving out an invitation code, letting
/// a PC in from another home (beta.225).
abstract final class PcOwner {
  static DateTime? _ok;

  /// Confirmed a moment ago counts (switch on → code → allow: once).
  static const Duration remembered = Duration(minutes: 5);

  static Future<bool> confirm(String why) async {
    if (!Platform.isWindows) return true;
    final last = _ok;
    if (last != null && DateTime.now().difference(last).abs() < remembered) return true;
    String? r;
    try {
      r = await const MethodChannel('keepnear/shell').invokeMethod<String>('owner', why);
    } catch (e) {
      r = '$e'.split('\n').first;
    }
    DiagLog.log('net', 'owner of this PC: $r');
    // "none": an account without PIN and password — nothing to ask for.
    if (r != 'ok' && r != 'none') return false;
    _ok = DateTime.now();
    return true;
  }
}
