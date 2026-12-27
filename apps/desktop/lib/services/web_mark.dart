// apps/desktop/lib/services/web_mark.dart
import 'dart:io';

import 'package:localroll_core/localroll_core.dart';

/// Windows' own mark "came from somewhere else" on a file, what browsers set
/// on downloads: Windows then checks a program before it runs, and Word /
/// Excel open it protected, macros off (beta.227). For files from other
/// people — friends' PCs, guests —, not from this person's own devices.
///
/// It is a side stream of the file (NTFS): it stays when the file is
/// renamed or moved on this disk. Set before the file's date (writing it
/// changes that). Not possible (another file system): the file goes without.
Future<void> markFromElsewhere(File f) async {
  if (!Platform.isWindows) return;
  try {
    await File('${f.path}:Zone.Identifier').writeAsString('[ZoneTransfer]\r\nZoneId=3\r\n', flush: true);
  } catch (e) {
    DiagLog.log('receive', 'not marked as from elsewhere: $e');
  }
}
