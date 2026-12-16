// apps/desktop/lib/services/update_inbox.dart
import 'dart:io';

import 'package:localroll_core/localroll_core.dart' show DiagLog;

/// Keepnear's installer sent from another of this person's PCs (beta.197):
/// kept in Keepnear's own folder (dataDir/updates/received), never in the
/// library; once it has been installed, deleted at the next start.
class UpdateInbox {
  UpdateInbox._();

  static bool isSetup(String name) => RegExp(r'^Keepnear-Setup.*\.exe$', caseSensitive: false).hasMatch(name);

  static Directory dir(Directory data) => Directory('${data.path}${Platform.pathSeparator}updates${Platform.pathSeparator}received');

  static File _marker(Directory data) => File('${dir(data).path}${Platform.pathSeparator}installing');

  /// Where a received installer goes (one of that name: replaced).
  static Future<String> place(Directory data, String name) async {
    final d = dir(data);
    await d.create(recursive: true);
    final p = '${d.path}${Platform.pathSeparator}$name';
    try {
      if (await File(p).exists()) await File(p).delete();
    } catch (_) {}
    return p;
  }

  /// "Install" chosen: deleted at the next start (the install closes Keepnear).
  static Future<void> installing(Directory data) async {
    try {
      await dir(data).create(recursive: true);
      await _marker(data).writeAsString('${DateTime.now().toIso8601String()}\n', flush: true);
    } catch (_) {}
  }

  /// At start: installed ones deleted; ones never installed, after 14 days.
  static Future<void> tidy(Directory data) async {
    final d = dir(data);
    try {
      if (!await d.exists()) return;
      final installed = await _marker(data).exists();
      final old = DateTime.now().subtract(const Duration(days: 14));
      await for (final e in d.list()) {
        if (e is! File || !isSetup(e.uri.pathSegments.last)) continue;
        if (installed || (await e.lastModified()).isBefore(old)) {
          await e.delete();
          DiagLog.log('update', 'received installer deleted: ${e.uri.pathSegments.last}${installed ? ' (installed)' : ' (old)'}');
        }
      }
      if (installed) await _marker(data).delete();
    } catch (e) {
      DiagLog.log('update', 'received installers not tidied: $e');
    }
  }
}
