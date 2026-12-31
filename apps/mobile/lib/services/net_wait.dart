// apps/mobile/lib/services/net_wait.dart
import 'dart:async';

import 'package:flutter/foundation.dart';

import 'desktop_client.dart';

/// Waiting for the network at the very file it was lost at (photos since
/// beta.250, any file since beta.251): nothing is given up because of it.
/// After [waitAtMost] the whole run stops; what is left stays unsent.
mixin NetWait on ChangeNotifier {
  static Duration waitAtMost = const Duration(minutes: 30);
  static Duration waitStep = const Duration(seconds: 15);

  /// Null while all is well.
  DateTime? waitingSince;
  Completer<void>? _wake;

  /// Replaced when the other side is found again elsewhere ([reconnect]).
  DesktopClient get client;
  set client(DesktopClient c);

  /// Looks for the other side anew (another address, another network).
  Future<DesktopClient?> Function()? get reconnect;

  /// Not to go on (stopped by hand, no background time left…).
  bool get stopped;

  /// What to say then.
  Exception get stoppedError;

  /// Waited long enough: must make [stopped] true.
  void networkGone();

  /// "Try now".
  void retryNow() {
    final w = _wake;
    if (w != null && !w.isCompleted) w.complete();
  }

  /// [f] until the network is there again. What the other side answers is
  /// passed on.
  Future<T> patiently<T>(Future<T> Function() f) async {
    while (true) {
      try {
        final r = await f();
        online();
        return r;
      } on LrHttpException {
        online();
        rethrow;
      } catch (_) {
        await waitForNetwork();
      }
    }
  }

  void online() {
    if (waitingSince == null) return;
    waitingSince = null;
    notifyListeners();
  }

  Future<void> waitForNetwork() async {
    if (stopped) throw stoppedError;
    final since = waitingSince ??= DateTime.now();
    notifyListeners();
    final waited = DateTime.now().difference(since);
    if (waited >= waitAtMost) {
      networkGone();
      throw stoppedError;
    }
    final w = _wake = Completer<void>();
    // Quickly at first: mostly the Wi-Fi is back in a moment.
    await w.future.timeout(waited < waitStep * 2 ? waitStep ~/ 5 : waitStep, onTimeout: () {});
    _wake = null;
    final again = reconnect;
    if (!stopped && again != null && (w.isCompleted || waited >= waitStep)) {
      try {
        final c = await again();
        if (c != null) {
          final old = client;
          client = c;
          if (!identical(old, c)) old.close();
        }
      } catch (_) {
        // Not there yet.
      }
    }
    if (stopped) throw stoppedError;
  }
}
