// apps/desktop/lib/services/local_word.dart
import 'dart:io';

import 'package:localroll_core/localroll_core.dart' show DiagLog;
import 'package:path_provider/path_provider.dart';

import 'settings.dart' show randomId;

/// How another copy of Keepnear on this PC (a file opened from Explorer)
/// shows the running one that it is Keepnear (beta.250): a word, new at
/// each start, in this person's own data folder. Other people on this PC
/// cannot read it there, and web pages cannot read files at all.
class LocalWord {
  LocalWord._();

  static const String header = 'x-keepnear-local';

  static Future<File> _file() async =>
      File('${(await getApplicationSupportDirectory()).path}${Platform.pathSeparator}local.key');

  /// The running copy: a new word.
  static Future<String> make() async {
    final word = randomId(40);
    try {
      await (await _file()).writeAsString(word, flush: true);
    } catch (e) {
      DiagLog.log('start', 'local word not written: $e');
    }
    return word;
  }

  /// Another copy: the running one's word.
  static Future<String?> read() async {
    try {
      final t = (await (await _file()).readAsString()).trim();
      return t.isEmpty ? null : t;
    } catch (_) {
      return null;
    }
  }
}
