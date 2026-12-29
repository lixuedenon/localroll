// apps/desktop/lib/services/window_memory.dart
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:localroll_core/localroll_core.dart';
import 'package:path_provider/path_provider.dart';
import 'package:window_manager/window_manager.dart';

import '../ui/app_nav.dart';

/// The window opens the way it was left: maximized, or at its last size
/// (centred, so it is never off a screen that is gone). The very first
/// time it opens maximized, so every tool along the top is in view.
class WindowMemory with WindowListener {
  WindowMemory._(this._file);

  final File _file;
  Timer? _save;
  DateTime _quietUntil = DateTime(2000);

  static WindowMemory? _instance;

  /// Before the window is shown: the size. True: maximize it — done by the
  /// caller after showing (maximizing a hidden window can give it the wrong
  /// size on some screens, its buttons beyond the edge).
  static Future<bool> apply() async {
    var max = false;
    try {
      final dir = await getApplicationSupportDirectory();
      final m = WindowMemory._(File('${dir.path}${Platform.pathSeparator}window.json'));
      _instance = m;
      Map<String, dynamic>? j;
      if (await m._file.exists()) {
        try {
          j = jsonDecode(await m._file.readAsString()) as Map<String, dynamic>;
        } catch (_) {}
      }
      if (j == null || j['max'] == true) {
        max = true;
        await windowManager.setSize(const Size(1280, 760));
        await windowManager.center();
      } else {
        final w = (j['w'] as num?)?.toDouble() ?? 1280, h = (j['h'] as num?)?.toDouble() ?? 760;
        await windowManager.setSize(Size(w < 960 ? 960 : w, h < 620 ? 620 : h));
        await windowManager.center();
      }
      windowManager.addListener(m);
      // Back from recording / snipping: the window is put back where it
      // was, which is not a new size to keep.
      AppNav.instance.fullscreen.addListener(() => m._quietUntil = DateTime.now().add(const Duration(seconds: 3)));
    } catch (e) {
      DiagLog.log('ui', 'window size not restored: $e');
    }
    return max;
  }

  /// After showing: never bigger than the screen or partly outside of it (a
  /// friend's PC, 1920x1080 at 150 %: the title bar was cut off), and
  /// maximized when it should be, which there did not happen (beta.236).
  static Future<void> settle(bool max) async {
    await _fit();
    await Future<void>.delayed(const Duration(seconds: 1));
    try {
      if (max && !await windowManager.isMaximized() && !await windowManager.isMinimized() && !AppNav.instance.fullscreen.value) {
        DiagLog.log('ui', 'window: not maximized as asked, once more');
        await windowManager.maximize();
        await Future<void>.delayed(const Duration(milliseconds: 500));
      }
    } catch (_) {}
    await _fit();
    await report();
  }

  static Future<void> _fit() async {
    if (!Platform.isWindows) return;
    try {
      if (await const MethodChannel('keepnear/shell').invokeMethod<bool>('fit') == true) DiagLog.log('ui', 'window: was partly outside the screen, moved in');
    } catch (_) {}
  }

  static Future<void> report() async {
    try {
      final b = await windowManager.getBounds();
      DiagLog.log('ui', 'window: ${b.left.round()},${b.top.round()} ${b.width.round()}x${b.height.round()}'
          '${await windowManager.isMaximized() ? ' maximized' : ''}');
    } catch (_) {}
  }

  void _later() {
    _save?.cancel();
    _save = Timer(const Duration(seconds: 1), () => unawaited(_write()));
  }

  Future<void> _write() async {
    try {
      // Recording / snipping spreads the window over a screen: not a size to keep.
      if (AppNav.instance.fullscreen.value || DateTime.now().isBefore(_quietUntil)) return;
      final max = await windowManager.isMaximized();
      if (await windowManager.isMinimized()) return;
      final size = await windowManager.getSize();
      await _file.writeAsString(jsonEncode({'max': max, if (!max) 'w': size.width, if (!max) 'h': size.height}));
    } catch (_) {}
  }

  @override
  void onWindowMaximize() => _later();

  @override
  void onWindowUnmaximize() => _later();

  @override
  void onWindowResized() => _later();

  /// Keeps the instance reachable (listeners hold it too).
  static WindowMemory? get current => _instance;
}
