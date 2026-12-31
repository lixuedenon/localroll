// apps/mobile/lib/services/background_transfer.dart
import 'package:flutter/services.dart';

/// How the current transfer is protected when the app leaves the foreground.
enum BackgroundMode {
  /// Android foreground service: keeps going with the screen off.
  service,

  /// iOS 26+ continued-processing task: keeps going, iOS shows the progress.
  continued,

  /// Older iOS: only ~30 s of grace; keep the app open.
  short,

  /// No native support (tests, other platforms).
  none,
}

/// Thin wrapper around the native side (MainActivity.kt / AppDelegate.swift,
/// channel `localroll/background`). The upload loop itself stays in Dart.
class BackgroundTransfer {
  BackgroundTransfer._();

  static const MethodChannel _channel = MethodChannel('localroll/background');
  static bool _listening = false;
  static DateTime _lastUpdate = DateTime.fromMillisecondsSinceEpoch(0);

  /// Sending right now, each protected until it is done itself (beta.251:
  /// the first one done took the protection from the others).
  static final Map<Object, void Function()?> _runs = {};
  static Future<BackgroundMode>? _started;

  /// Sent by hand: that one is shown in the notification.
  static Object? _shown;

  static void _listen() {
    if (_listening) return;
    _listening = true;
    _channel.setMethodCallHandler((call) async {
      if (call.method != 'expired') return;
      _started = null; // it is over: whoever begins next asks anew
      for (final f in [..._runs.values]) {
        f?.call();
      }
    });
  }

  /// A transfer is running (it keeps talking to the PC in the background,
  /// so leaving the app is not "going offline").
  static bool get active => _runs.isNotEmpty;

  /// [run] begins. [channel] is the Android notification-category name shown
  /// in system settings (translated, like everything the user sees).
  /// [onExpired]: iOS took the background time back (can be resumed later).
  static Future<BackgroundMode> start(
    Object run, {
    required String channel,
    required String title,
    required String text,
    void Function()? onExpired,
    bool byHand = false,
  }) {
    _runs[run] = onExpired;
    if (byHand || _shown == null) _shown = run;
    return _started ??= _begin(channel, title, text);
  }

  static Future<BackgroundMode> _begin(String channel, String title, String text) async {
    _listen();
    try {
      final mode = await _channel.invokeMethod<String>('start', {'channel': channel, 'title': title, 'text': text});
      return switch (mode) {
        'service' => BackgroundMode.service,
        'continued' => BackgroundMode.continued,
        'short' => BackgroundMode.short,
        _ => BackgroundMode.none,
      };
    } catch (_) {
      return BackgroundMode.none;
    }
  }

  /// [progress] 0..1 for the whole batch, or negative when unknown.
  /// Throttled to about once a second unless [force] is set.
  static Future<void> update(
    Object run, {
    required String title,
    required String text,
    double progress = -1,
    bool force = false,
  }) async {
    if (_shown != run) return;
    final now = DateTime.now();
    if (!force && now.difference(_lastUpdate) < const Duration(seconds: 1)) return;
    _lastUpdate = now;
    try {
      await _channel.invokeMethod<void>('update', {'title': title, 'text': text, 'progress': progress});
    } catch (_) {}
  }

  /// Free bytes on the phone (-1 if unknown).
  static Future<int> freeSpace() async {
    try {
      return await _channel.invokeMethod<int>('freeSpace') ?? -1;
    } catch (_) {
      return -1;
    }
  }

  /// Size of an asset's original (iOS; -1 if unknown). [live]: the Live
  /// Photo's video instead.
  static Future<int> originalSize(String assetId, {bool live = false}) async {
    try {
      return await _channel.invokeMethod<int>('assetSize', {'id': assetId, 'live': live}) ?? -1;
    } catch (_) {
      return -1;
    }
  }

  /// Original sizes (bytes) for many assets at once; missing = unknown.
  static Future<Map<String, int>> originalSizes(List<String> ids) async {
    if (ids.isEmpty) return const {};
    try {
      final m = await _channel.invokeMethod<Map<Object?, Object?>>('assetSizes', {'ids': ids});
      return {
        for (final e in (m ?? const {}).entries)
          if (e.key is String && e.value is num) e.key! as String: (e.value! as num).toInt(),
      };
    } catch (_) {
      return const {};
    }
  }

  /// Battery level 0–100 (-1 unknown) and whether it is charging.
  static Future<({int level, bool charging})> battery() async {
    try {
      final m = await _channel.invokeMethod<Map<Object?, Object?>>('battery');
      return (
        level: (m?['level'] as num?)?.toInt() ?? -1,
        charging: m?['charging'] == true,
      );
    } catch (_) {
      return (level: -1, charging: false);
    }
  }

  /// iPhone: ask for a few seconds after leaving the app (to say "I'm
  /// leaving" to the PCs). No-op elsewhere.
  static Future<void> grace(bool on) async {
    try {
      await _channel.invokeMethod<void>(on ? 'graceBegin' : 'graceEnd');
    } catch (_) {}
  }

  /// [run] is done. True when it was the last one: only then the
  /// protection is given back.
  static Future<bool> stop(Object run, {bool success = true}) async {
    _runs.remove(run);
    if (_shown == run) _shown = _runs.keys.firstOrNull;
    if (_runs.isNotEmpty) return false;
    _started = null;
    try {
      await _channel.invokeMethod<void>('stop', {'success': success});
    } catch (_) {}
    return _runs.isEmpty;
  }
}
