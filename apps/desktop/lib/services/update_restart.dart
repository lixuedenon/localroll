// apps/desktop/lib/services/update_restart.dart
import 'dart:io';

import 'hotspot.dart';

/// Keepnear closes for an update and is opened again by the installer or
/// the update script: Windows then leaves its window behind the others, so
/// it looked as if it had not started (beta.220).
class UpdateRestart {
  static File _file(Directory dataDir) => File('${dataDir.path}${Platform.pathSeparator}update_restart');

  /// Just before closing for an update.
  static Future<void> closing(Directory dataDir) async {
    await Hotspot.instance.rememberForUpdate(dataDir);
    try {
      await _file(dataDir).writeAsString('${DateTime.now().millisecondsSinceEpoch}');
    } catch (_) {}
  }

  /// At the start: opened again after an update a moment ago? (Once.)
  static Future<bool> opened(Directory dataDir) async {
    final f = _file(dataDir);
    try {
      if (!await f.exists()) return false;
      final ms = int.tryParse((await f.readAsString()).trim()) ?? 0;
      await f.delete();
      return DateTime.now().millisecondsSinceEpoch - ms < const Duration(minutes: 20).inMilliseconds;
    } catch (_) {
      return false;
    }
  }
}
