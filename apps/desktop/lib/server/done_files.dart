// apps/desktop/lib/server/done_files.dart
//
// Which ordinary files have arrived already, kept across restarts: until
// beta.228 a folder that was half through when the receiving PC was switched
// off came again from its first file, as "name (2)".

import 'dart:convert';
import 'dart:io';

class DoneFiles {
  DoneFiles(this.file);

  final File file;

  /// Never more lines than about this.
  static const int most = 50000;

  /// key -> (where it was put, its size, its SHA-256: since beta.230).
  final Map<String, (String, int, String?)> _all = {};
  Future<void>? _loading;
  Future<void> _saving = Future.value();

  Future<void> _load() => _loading ??= () async {
        try {
          if (!await file.exists()) return;
          var lines = 0;
          for (final line in utf8.decode(await file.readAsBytes(), allowMalformed: true).split('\n')) {
            if (line.isEmpty) continue;
            lines++;
            try {
              final j = jsonDecode(line) as List;
              final key = j[0] as String;
              // The newest last.
              _all.remove(key);
              _all[key] = (j[1] as String, (j[2] as num).toInt(), j.length > 3 ? j[3] as String? : null);
            } catch (_) {
              // The last line of a run that ended suddenly.
            }
          }
          if (lines <= most) return;
          while (_all.length > most ~/ 2) {
            _all.remove(_all.keys.first);
          }
          final tmp = File('${file.path}.tmp');
          await tmp.writeAsString([for (final e in _all.entries) _line(e.key, e.value.$1, e.value.$2, e.value.$3)].join());
          await tmp.rename(file.path);
        } catch (_) {}
      }();

  static String _line(String key, String path, int size, String? sha) => '${jsonEncode([key, path, size, ?sha])}\n';

  /// Its checksum when it came, if noted.
  String? shaOf(String key) => _all[key]?.$3;

  /// Where [key] was put, if it is still there as it came (deleted or
  /// changed since: it is taken again).
  Future<String?> where(String key) async {
    await _load();
    final d = _all[key];
    if (d == null) return null;
    final f = File(d.$1);
    if (await f.exists() && await f.length() == d.$2) return d.$1;
    return null;
  }

  Future<void> add(String key, String path, int size, {String? sha256}) async {
    await _load();
    _all.remove(key);
    _all[key] = (path, size, sha256);
    _saving = _saving.then((_) async {
      try {
        await file.writeAsString(_line(key, path, size, sha256), mode: FileMode.append);
      } catch (_) {}
    });
    await _saving;
  }
}
