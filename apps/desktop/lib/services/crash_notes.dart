// apps/desktop/lib/services/crash_notes.dart
import 'dart:io';

import 'package:localroll_core/localroll_core.dart';

import 'child_procs.dart';

/// What Windows noted when Keepnear ended by itself: which part, where.
/// Read from the Windows event log (nothing to set up, no administrator)
/// and put into our own log, so nobody has to look it up (beta.249).
class CrashNotes {
  CrashNotes._();

  /// After a run that did not quit normally, started at [since].
  static Future<void> look(DateTime since) async {
    if (!Platform.isWindows) return;
    try {
      final from = since.toUtc().toIso8601String();
      final r = await ChildProcs.run(
        '${Platform.environment['SystemRoot'] ?? r'C:\Windows'}\\System32\\wevtutil.exe',
        ['qe', 'Application', "/q:*[System[Provider[@Name='Application Error' or @Name='Application Hang'] and TimeCreated[@SystemTime>='$from']]]", '/f:xml', '/rd:true', '/c:40'],
        limit: const Duration(seconds: 20),
      );
      if (r == null) return;
      final found = notesIn(r.stdout as String, Platform.resolvedExecutable.split(Platform.pathSeparator).last);
      if (found.isEmpty) {
        DiagLog.log('start', 'Windows noted no fault of Keepnear (closed from outside, or the power)');
      }
      for (final n in found.take(3)) {
        DiagLog.log('start', 'Windows noted: $n');
      }
    } catch (e) {
      DiagLog.log('start', 'the Windows event log could not be read: $e');
    }
  }

  static final _event = RegExp(r'<Event[ >].*?</Event>', dotAll: true);
  static final _data = RegExp(r'<Data[^>]*?(?:/>|>(.*?)</Data>)', dotAll: true);
  static final _time = RegExp(r'''SystemTime=['"]([^'"]+)['"]''');
  static final _hang = RegExp(r'''<Provider Name=['"]Application Hang['"]''');

  /// The faults of [exe] in wevtutil's XML (the same in every language).
  static List<String> notesIn(String xml, String exe) {
    final out = <String>[];
    for (final m in _event.allMatches(xml)) {
      final e = m[0]!;
      final d = [for (final x in _data.allMatches(e)) (x[1] ?? '').trim()];
      if (d.isEmpty || d.first.toLowerCase() != exe.toLowerCase()) continue;
      final at = DateTime.tryParse(_time.firstMatch(e)?[1] ?? '')?.toLocal().toString().split('.').first ?? '?';
      if (_hang.hasMatch(e)) {
        out.add('$at not responding, closed by Windows');
      } else if (d.length >= 8) {
        // app, version, time stamp, part, version, time stamp, code, place
        out.add('$at fault in ${d[3]} (${d[5]}), code ${d[6]}, at ${d[7]}');
      }
    }
    return out;
  }
}
