// apps/desktop/lib/services/start_notes.dart
import 'dart:async';
import 'dart:io';

import 'package:localroll_core/localroll_core.dart' show DiagLog;
import 'package:path_provider/path_provider.dart';

/// What the start window (windows/runner/start_watch.cpp) noted about a
/// window without a picture, and why that may be: into the log. It writes
/// beside the log, being there before Dart is and when Dart is stuck.
class StartNotes {
  StartNotes._();

  static bool _busy = false;

  static Future<void> take() async {
    if (!Platform.isWindows || _busy) return;
    _busy = true;
    try {
      final logs = '${(await getApplicationSupportDirectory()).path}${Platform.pathSeparator}logs${Platform.pathSeparator}';
      final f = File('${logs}start-trouble.txt');
      if (!await f.exists()) return;
      // Out of its way first: it may write another line meanwhile.
      final mine = await f.rename('${logs}start-trouble.taken');
      for (final l in await mine.readAsLines()) {
        if (l.trim().isNotEmpty) DiagLog.log('window', 'noted $l');
      }
      await mine.delete();
    } catch (e) {
      DiagLog.log('window', 'notes not taken: $e');
    } finally {
      _busy = false;
    }
  }

  /// Now (from the last start), and a little later (from this one).
  static void watch() {
    unawaited(take());
    for (final s in const [20, 60, 300]) {
      Timer(Duration(seconds: s), () => unawaited(take()));
    }
  }
}
