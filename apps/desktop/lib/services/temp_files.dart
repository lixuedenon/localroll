// apps/desktop/lib/services/temp_files.dart
import 'dart:io';

import 'package:localroll_core/localroll_core.dart' show DiagLog;

/// Files programs make for a while and take away themselves — not the
/// person's files: never listed, kept, asked about or sent.
/// Word / Excel / PowerPoint locks (~$x.docx), Word's temporary saves
/// (~WRL1234.tmp), LibreOffice / WPS locks (.~lock.x#), .tmp files, and
/// Windows' own Thumbs.db / desktop.ini.
bool isTempFileName(String name) {
  final n = name.toLowerCase();
  return n.startsWith(r'~$') ||
      (n.startsWith('~') && n.endsWith('.tmp')) ||
      n.endsWith('.tmp') ||
      (n.startsWith('.~lock.') && n.endsWith('#')) ||
      n == 'thumbs.db' ||
      n == 'desktop.ini' ||
      n == '.ds_store';
}

/// The lock files left in [dirs] (one put back by 恢复, or left by an
/// editor that ended badly) go — only when no Office / WPS / LibreOffice
/// program runs (one that does may be using them).
Future<int> cleanLeftoverLocks(List<String> dirs) async {
  try {
    final r = await Process.run('tasklist', ['/FO', 'CSV', '/NH']);
    final running = '${r.stdout}'.toLowerCase();
    const editors = ['winword.exe', 'excel.exe', 'powerpnt.exe', 'wps.exe', 'et.exe', 'wpp.exe', 'soffice.bin', 'soffice.exe'];
    if (editors.any((e) => running.contains('"$e"'))) return 0;
  } catch (_) {
    return 0;
  }
  var n = 0;
  for (final d in dirs) {
    final dir = Directory(d);
    if (!dir.existsSync()) continue;
    try {
      await for (final e in dir.list(recursive: true, followLinks: false)) {
        if (e is! File) continue;
        final name = e.path.split(Platform.pathSeparator).last.toLowerCase();
        if (!(name.startsWith(r'~$') || (name.startsWith('.~lock.') && name.endsWith('#')))) continue;
        try {
          if (e.lengthSync() > 4096) continue; // a lock is a few hundred bytes
          e.deleteSync();
          n++;
        } catch (_) {}
      }
    } catch (_) {}
  }
  if (n > 0) DiagLog.log('library', 'left-over lock files removed: $n');
  return n;
}
