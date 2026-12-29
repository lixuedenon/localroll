// apps/desktop/lib/services/global_keys.dart
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:localroll_core/localroll_core.dart';

/// A key that works everywhere in Windows, even while Keepnear is hidden
/// (RegisterHotKey in the runner, flutter_window.cpp).
enum SnipKey {
  off(0, 0, ''),
  ctrlAltX(_ctrl | _alt, 0x58, 'Ctrl + Alt + X'),
  ctrlShiftX(_ctrl | _shift, 0x58, 'Ctrl + Shift + X'),
  altShiftX(_alt | _shift, 0x58, 'Alt + Shift + X'),
  ctrlAltZ(_ctrl | _alt, 0x5A, 'Ctrl + Alt + Z');

  const SnipKey(this.mods, this.vk, this.label);

  final int mods, vk;
  final String label;

  static SnipKey of(String? name) => values.firstWhere((v) => v.name == name, orElse: () => ctrlAltX);
}

/// "Take it with the phone" in any program (beta.240).
enum SnapKey {
  off(0, 0, ''),
  ctrlAltP(_ctrl | _alt, 0x50, 'Ctrl + Alt + P'),
  ctrlShiftP(_ctrl | _shift, 0x50, 'Ctrl + Shift + P'),
  altShiftP(_alt | _shift, 0x50, 'Alt + Shift + P'),
  ctrlAltJ(_ctrl | _alt, 0x4A, 'Ctrl + Alt + J');

  const SnapKey(this.mods, this.vk, this.label);

  final int mods, vk;
  final String label;

  static SnapKey of(String? name) => values.firstWhere((v) => v.name == name, orElse: () => ctrlAltP);
}

const int _alt = 1, _ctrl = 2, _shift = 4;

class GlobalKeys {
  GlobalKeys._();

  static const MethodChannel _ch = MethodChannel('keepnear/hotkeys');

  /// The snip key's id.
  static const int snip = 1;

  /// "Take it with the phone".
  static const int snap = 2;

  static final Map<int, VoidCallback> _actions = {};
  static bool _listening = false;

  /// Whether the snip key could be had (false: another program has it).
  static final ValueNotifier<bool?> snipOk = ValueNotifier(null);
  static final ValueNotifier<bool?> snapOk = ValueNotifier(null);

  /// [key] runs [action] (off: nothing). Returns false when another
  /// program already uses the key.
  static Future<bool> setSnip(SnipKey key, VoidCallback action) => _set(snip, snipOk, key.mods, key.vk, key.label, action);

  static Future<bool> setSnap(SnapKey key, VoidCallback action) => _set(snap, snapOk, key.mods, key.vk, key.label, action);

  /// [vk] 0: off.
  static Future<bool> _set(int id, ValueNotifier<bool?> had, int mods, int vk, String label, VoidCallback action, {bool retry = true}) async {
    if (!_listening) {
      _listening = true;
      _ch.setMethodCallHandler((call) async {
        if (call.method == 'pressed') _actions[call.arguments as int]?.call();
        return null;
      });
    }
    try {
      if (vk == 0) {
        _actions.remove(id);
        await _ch.invokeMethod<bool>('unregister', [id]);
        had.value = null;
        return true;
      }
      _actions[id] = action;
      final ok = await _ch.invokeMethod<bool>('register', [id, mods, vk]) ?? false;
      had.value = ok;
      DiagLog.log('keys', '$label: ${ok ? 'ready' : 'taken by another program'}');
      return ok;
    } on MissingPluginException {
      // Very early at start: the runner's side may not be listening yet.
      if (!retry) return false;
      await Future<void>.delayed(const Duration(seconds: 2));
      return _set(id, had, mods, vk, label, action, retry: false);
    } catch (e) {
      DiagLog.log('keys', 'global key unavailable: $e');
      had.value = false;
      return false;
    }
  }
}
