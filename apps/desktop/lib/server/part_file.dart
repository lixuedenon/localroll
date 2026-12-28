// apps/desktop/lib/server/part_file.dart
//
// Half-received files. Until beta.228 a piece was answered only once it was
// on the disk, and the file was opened and closed for every piece: with a
// slow disk the network stood still most of the time. Now the file stays
// open, pieces wait in memory for the disk (never more than [maxWaiting]),
// and it is noted how much is really on the disk — after a power cut the
// file goes on from there, not from a length whose last part is empty.

import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:localroll_core/localroll_core.dart';

class PartFile {
  PartFile._(this.path, this._raf, this._at, this._hash)
      : _written = _at,
        _safe = _at;

  /// Down to the disk itself, and noted, this often.
  static const int markEvery = 64 * 1024 * 1024;

  /// In memory at most, waiting for the disk; then the sender waits too.
  static const int maxWaiting = 48 * 1024 * 1024;

  final String path;
  final RandomAccessFile _raf;

  /// Taken so far (some of it may still be in memory).
  int get at => _at;
  int _at;
  int _written;
  int _safe;

  /// Counted along while it comes in; null: begun in an earlier run, the
  /// whole file is read once at the end.
  Sha256Stream? _hash;

  final Queue<Uint8List> _queue = Queue();
  int _waiting = 0;
  Future<void>? _loop;
  Completer<void>? _moved;
  Object? _error;
  DateTime used = DateTime.now();

  /// Slowest write of the disk since last asked (for the log).
  int slowMs = 0;

  static File markOf(String path) => File('$path.ok');

  /// There when its sender's person cancelled it: kept a day only (see
  /// `LibraryIndex.tidy`).
  static File offOf(String path) => File('$path.off');

  /// What is noted as being on the disk for certain; null: nothing noted
  /// (small files, or begun by an older version).
  static Future<int?> _mark(String path) async {
    try {
      final f = markOf(path);
      if (!await f.exists()) return null;
      int? last;
      // Read as bytes: a power cut can leave zeros at its end.
      for (final line in String.fromCharCodes(await f.readAsBytes()).split('\n')) {
        if (RegExp(r'^\d{16}$').hasMatch(line)) last = int.parse(line);
      }
      return last;
    } catch (_) {
      return null;
    }
  }

  /// How much of a file nobody has open is there and good.
  static Future<int> lengthOf(String path) async {
    final f = File(path);
    if (!await f.exists()) return 0;
    final len = await f.length();
    final mark = await _mark(path);
    return mark == null ? len : min(len, mark);
  }

  static Future<PartFile> open(String path) async {
    final good = await lengthOf(path);
    final raf = await File(path).open(mode: FileMode.append);
    try {
      if (await raf.length() != good) await raf.truncate(good);
      await raf.setPosition(good);
    } catch (_) {
      await raf.close();
      rethrow;
    }
    return PartFile._(path, raf, good, good == 0 ? Sha256Stream() : null);
  }

  /// Takes [bytes]; returns as soon as there is room for more. What went
  /// wrong with writing earlier is thrown here ([at] is then what is there).
  Future<void> add(Uint8List bytes) async {
    _throwOnce();
    used = DateTime.now();
    _queue.add(bytes);
    _at += bytes.length;
    _waiting += bytes.length;
    _loop ??= _write();
    while (_waiting > maxWaiting && _error == null) {
      await (_moved ??= Completer<void>()).future;
    }
    used = DateTime.now();
    _throwOnce();
  }

  void _throwOnce() {
    final e = _error;
    if (e == null) return;
    _error = null;
    throw e;
  }

  void _tell() {
    final m = _moved;
    _moved = null;
    m?.complete();
  }

  Future<void> _write() async {
    try {
      while (_queue.isNotEmpty) {
        final b = _queue.first;
        final clock = Stopwatch()..start();
        await _raf.writeFrom(b);
        _written += b.length;
        _queue.removeFirst();
        final h = _hash;
        if (h != null) await addSlowly([h], b);
        _waiting -= b.length;
        _tell();
        if (_written - _safe >= markEvery) await _toDisk(note: true);
        slowMs = max(slowMs, clock.elapsedMilliseconds);
      }
    } catch (e) {
      // Back to what was written whole; what waited is asked for again.
      _queue.clear();
      _waiting = 0;
      _at = _written;
      try {
        await _raf.truncate(_written);
        await _raf.setPosition(_written);
      } catch (_) {}
      _error = e;
      _tell();
    } finally {
      _loop = null;
    }
  }

  Future<void> _toDisk({required bool note}) async {
    final upTo = _written;
    await _raf.flush();
    _safe = upTo;
    if (!note) return;
    try {
      await markOf(path).writeAsString('${'$upTo'.padLeft(16, '0')}\n', mode: FileMode.append);
    } catch (_) {}
  }

  /// Everything written; throws what went wrong.
  Future<void> _drain() async {
    await _loop;
    _throwOnce();
  }

  /// All there: on the disk, closed. Returns its SHA-256, or null when it
  /// has to be read for that.
  Future<String?> finish() async {
    await _drain();
    if (_written != _safe) await _toDisk(note: _written >= markEvery);
    await _raf.close();
    final h = _hash?.finish();
    _hash = null;
    return h;
  }

  /// Put aside (nothing came for a while, or Keepnear closes).
  Future<void> close() async {
    try {
      await _drain();
      if (_written != _safe) await _toDisk(note: _written >= markEvery);
    } catch (_) {}
    _hash?.drop();
    _hash = null;
    try {
      await _raf.close();
    } catch (_) {}
  }
}

/// The half-received files open now. Callers see to it that only one of
/// them works on a path at a time.
class PartFiles {
  PartFiles({this.idle = const Duration(seconds: 30)});

  /// Closed after this long without a piece (a drive can be taken out).
  final Duration idle;

  final Map<String, PartFile> _open = {};
  Timer? _look;

  /// Runs [fn] while nobody else works on a path (set by the server).
  Future<void> Function(String path, Future<void> Function() fn) alone = (_, fn) => fn();

  Future<PartFile> open(String path) async {
    var p = _open[path];
    if (p == null) {
      p = _open[path] = await PartFile.open(path);
      // It goes on after all.
      try {
        final off = PartFile.offOf(path);
        if (await off.exists()) await off.delete();
      } catch (_) {}
    }
    _look ??= Timer.periodic(const Duration(seconds: 10), (_) => _closeIdle());
    return p;
  }

  int? known(String path) => _open[path]?.at;

  /// How much of it is here.
  Future<int> length(String path) async => _open[path]?.at ?? await PartFile.lengthOf(path);

  /// All there (see [PartFile.finish]).
  Future<String> finish(String path) async {
    final p = await open(path);
    final h = await p.finish();
    _forget(path);
    return h ?? await sha256OfFile(File(path));
  }

  /// Its sender stopped: closed now; [cancelled]: not to be kept for long.
  Future<void> leave(String path, {required bool cancelled}) async {
    final p = _open[path];
    if (p != null) {
      await p.close();
      _forget(path);
    }
    if (!cancelled || !await File(path).exists()) return;
    try {
      await PartFile.offOf(path).writeAsString('');
    } catch (_) {}
  }

  /// Done with: the note goes too.
  Future<void> dropMark(String path) async {
    try {
      final m = PartFile.markOf(path);
      if (await m.exists()) await m.delete();
    } catch (_) {}
  }

  /// Not wanted: file and note go.
  Future<void> discard(String path) async {
    await _open[path]?.close();
    _forget(path);
    final f = File(path);
    if (await f.exists()) await f.delete();
    await dropMark(path);
  }

  void _forget(String path) {
    _open.remove(path);
    if (_open.isEmpty) {
      _look?.cancel();
      _look = null;
    }
  }

  void _closeIdle() {
    final now = DateTime.now();
    for (final e in _open.entries.toList()) {
      if (now.difference(e.value.used) < idle) continue;
      unawaited(alone(e.key, () async {
        final p = _open[e.key];
        if (p == null || DateTime.now().difference(p.used) < idle) return;
        await p.close();
        _forget(e.key);
      }));
    }
  }

  Future<void> closeAll() async {
    for (final p in _open.values.toList()) {
      await p.close();
    }
    _open.clear();
    _look?.cancel();
    _look = null;
  }
}
