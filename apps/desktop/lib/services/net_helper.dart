// apps/desktop/lib/services/net_helper.dart
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:localroll_core/localroll_core.dart';

import 'child_procs.dart';

/// The network helper (beta.203): Keepnear itself never goes online; what
/// needs the internet (reading videos from web addresses, taking their
/// sound) is done by keepnear-net.exe, a separate open-source program
/// (github.com/lixuedenon/keepnear-net) the user downloads in the browser
/// and installs from the ZIP here. Keepnear starts it and talks to it one
/// JSON object per line.
class NetHelper extends ChangeNotifier {
  NetHelper(Directory dataDir) : dir = Directory('${dataDir.path}${Platform.pathSeparator}net');

  final Directory dir;

  static const String pageUrl = 'https://github.com/lixuedenon/keepnear-net/releases/latest';

  File get exe => File('${dir.path}${Platform.pathSeparator}keepnear-net.exe');
  File get _offMark => File('${dir.path}${Platform.pathSeparator}off');

  bool get installed => exe.existsSync();

  /// Switched off in Settings (kept, not used).
  bool get enabled => installed && !_offMark.existsSync();

  /// From "hello": the helper's, yt-dlp's and Deno's versions.
  String? version;
  String? ytdlp;
  String? deno;

  /// The newest times it went online ({t, k, s, w}).
  List<Map<String, Object?>> recent = const [];

  // ------------------------------------------------------------ keeping up
  //
  // On: the helper, yt-dlp and Deno kept at their newest without asking —
  // looked at once a day (Keepnear starts the helper for it when it has
  // not run), at once when a read / download fails (the helper does that),
  // or with "立即检查". The helper fetches its own new ZIP; Keepnear puts it
  // in when nothing is running, and goes back to the old one if the new
  // one does not answer (that version is then skipped).

  File get _lastCheck => File('${dir.path}${Platform.pathSeparator}checked');
  File get _updatedNote => File('${dir.path}${Platform.pathSeparator}updated');
  File get _bad => File('${dir.path}${Platform.pathSeparator}bad');

  /// "1.0.3|<ms>": the last update put in by itself, for Settings.
  (String, DateTime)? get lastUpdate {
    try {
      final p = _updatedNote.readAsStringSync().trim().split('|');
      return (p[0], DateTime.fromMillisecondsSinceEpoch(int.parse(p[1])));
    } catch (_) {
      return null;
    }
  }

  /// A new version fetched while something ran: put in when idle.
  (String, String)? _waiting;
  Timer? _daily;

  void start() {
    _daily?.cancel();
    // A while after start (not to slow it), then every few hours.
    Timer(const Duration(seconds: 40), () => unawaited(autoCheck()));
    _daily = Timer.periodic(const Duration(hours: 4), (_) => unawaited(autoCheck()));
  }

  bool get _dueToday {
    try {
      return DateTime.now().difference(_lastCheck.lastModifiedSync()).inHours >= 24;
    } catch (_) {
      return true;
    }
  }

  /// Once a day, quietly.
  Future<void> autoCheck() async {
    if (!enabled || !_dueToday) return;
    final wasRunning = _p != null;
    try {
      await _check(force: false);
    } catch (e) {
      DiagLog.log('net', 'daily check: $e');
    }
    // Started only for this: closed again.
    if (!wasRunning && _calls.isEmpty) await stop();
  }

  /// "立即检查": what changed (for the user), or null when all is newest.
  Future<List<String>> checkNow() => _check(force: true);

  Future<List<String>> _check({required bool force}) async {
    final before = (version, ytdlp, deno);
    final r = await call('update', {'force': force});
    try {
      _lastCheck.writeAsStringSync(DateTime.now().toIso8601String());
    } catch (_) {}
    if (r['error'] != null) DiagLog.log('net', 'check: ${r['error']}');
    final changed = <String>[
      if (r['ytdlp'] != null && r['ytdlp'] != before.$2) 'yt-dlp ${r['ytdlp']}',
      if (r['deno'] != null && r['deno'] != before.$3) 'Deno ${r['deno']}',
    ];
    final mine = r['self'];
    if (mine is Map) {
      final v = '${mine['version']}', zip = '${mine['zip']}';
      _waiting = (v, zip);
      if (await _putInWaiting()) changed.add('keepnear-net $v');
    }
    await refresh();
    return changed;
  }

  /// Puts in the fetched new version when nothing runs. True: done.
  Future<bool> _putInWaiting() async {
    final w = _waiting;
    if (w == null || _calls.isNotEmpty) return false;
    _waiting = null;
    final (v, zip) = w;
    final old = File('${dir.path}${Platform.pathSeparator}keepnear-net.old.exe');
    try {
      exe.copySync(old.path);
    } catch (_) {}
    final err = await installZip(zip);
    var ok = err == null;
    if (ok) {
      try {
        final h = await call('hello');
        ok = h['version'] == v;
      } catch (_) {
        ok = false;
      }
    }
    if (!ok) {
      // Back to the one that worked; this version is not tried again.
      await stop();
      try {
        if (old.existsSync()) {
          if (exe.existsSync()) exe.deleteSync();
          old.renameSync(exe.path);
        }
        _bad.writeAsStringSync('$v\n', mode: FileMode.append);
      } catch (_) {}
      DiagLog.log('net', 'helper $v did not start (${err ?? 'no answer'}); back to the old one');
      await refresh();
      return false;
    }
    try {
      if (old.existsSync()) old.deleteSync();
      _updatedNote.writeAsStringSync('$v|${DateTime.now().millisecondsSinceEpoch}');
    } catch (_) {}
    DiagLog.log('net', 'helper updated to $v');
    return true;
  }

  Process? _p;
  int _next = 1;
  final Map<int, _Call> _calls = {};

  /// The download page, in the browser (Keepnear itself does not download).
  void openDownloadPage() => unawaited(Process.start('cmd', ['/c', 'start', '', pageUrl]));

  Future<void> setEnabled(bool on) async {
    if (on) {
      if (_offMark.existsSync()) _offMark.deleteSync();
    } else {
      _offMark.writeAsStringSync('off');
      await stop();
    }
    notifyListeners();
  }

  /// Installs (or updates) from the ZIP the user downloaded. Null: done;
  /// else what went wrong, for the user.
  Future<String?> installZip(String zip) async {
    final tmp = Directory('${dir.path}-new');
    try {
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      tmp.createSync(recursive: true);
      // Windows 10+ has bsdtar, which reads ZIP files.
      final r = await Process.run('tar', ['-xf', zip, '-C', tmp.path]);
      final got = File('${tmp.path}${Platform.pathSeparator}keepnear-net.exe');
      if (r.exitCode != 0 || !got.existsSync()) return 'not a Keepnear-Net.zip';
      final v = await Process.run(got.path, ['--version']).timeout(const Duration(seconds: 20));
      final ver = '${v.stdout}'.trim();
      if (!RegExp(r'^\d+\.\d+\.\d+$').hasMatch(ver)) return 'not a Keepnear-Net.zip';
      await stop();
      dir.createSync(recursive: true);
      // yt-dlp, Deno and the log stay; the program and its README change.
      for (final f in tmp.listSync().whereType<File>()) {
        final name = f.path.split(Platform.pathSeparator).last;
        final to = File('${dir.path}${Platform.pathSeparator}$name');
        if (to.existsSync()) to.deleteSync();
        f.renameSync(to.path);
      }
      DiagLog.log('net', 'helper $ver installed');
      await refresh();
      return null;
    } catch (e) {
      DiagLog.log('net', 'install failed: $e');
      return '$e';
    } finally {
      try {
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      } catch (_) {}
    }
  }

  Future<void> uninstall() async {
    await stop();
    try {
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    } catch (e) {
      DiagLog.log('net', 'uninstall: $e');
    }
    version = ytdlp = deno = null;
    recent = const [];
    notifyListeners();
  }

  /// Versions and the online list, for Settings.
  Future<void> refresh() async {
    if (!enabled) {
      notifyListeners();
      return;
    }
    try {
      final h = await call('hello');
      version = h['version'] as String?;
      ytdlp = h['ytdlp'] as String?;
      deno = h['deno'] as String?;
      final l = await call('log', {'max': 30});
      recent = [for (final x in (l['items'] as List? ?? const [])) (x as Map).cast<String, Object?>()];
    } catch (e) {
      DiagLog.log('net', 'refresh: $e');
    }
    notifyListeners();
  }

  /// Sends [op]; the answer (ok) or a [NetError]. [progress]: 0–100 and
  /// what is being fetched; [started]: the call's id (for [cancel]).
  Future<Map<String, Object?>> call(String op, [Map<String, Object?> args = const {}, void Function(double pct, String text)? progress, void Function(int id)? started]) async {
    if (!enabled) throw const NetError('off');
    final p = await _process();
    final id = _next++;
    final c = _Call(progress);
    _calls[id] = c;
    started?.call(id);
    p.stdin.writeln(jsonEncode({'id': id, 'op': op, ...args}));
    final r = await c.done.future;
    if (_waiting != null && _calls.isEmpty) unawaited(Future(_putInWaiting));
    if (r['ok'] == true) {
      if (op != 'hello' && op != 'log') unawaited(_afterOnline());
      return r;
    }
    if (r['cancelled'] == true) throw const NetError('cancelled');
    throw NetError('${r['error'] ?? 'failed'}', latest: r['latest'] == true);
  }

  /// Stops call [id]: Keepnear stops waiting at once (whatever the helper
  /// does), and the helper is told to stop it.
  Future<void> cancel(int id) async {
    final c = _calls.remove(id);
    if (c != null && !c.done.isCompleted) c.done.complete({'ok': false, 'cancelled': true});
    final p = _p;
    if (p == null) return;
    try {
      p.stdin.writeln(jsonEncode({'id': _next++, 'op': 'cancel', 'target': id}));
    } catch (_) {}
  }

  Future<void> _afterOnline() async {
    try {
      final l = await call('log', {'max': 30});
      recent = [for (final x in (l['items'] as List? ?? const [])) (x as Map).cast<String, Object?>()];
      notifyListeners();
    } catch (_) {}
  }

  Future<Process> _process() async {
    final now = _p;
    if (now != null) return now;
    final p = await ChildProcs.start(exe.path, const []);
    _p = p;
    DiagLog.log('net', 'helper started');
    p.stdout.transform(const Utf8Decoder(allowMalformed: true)).transform(const LineSplitter()).listen((line) {
      Map<String, Object?> m;
      try {
        m = (jsonDecode(line) as Map).cast<String, Object?>();
      } catch (_) {
        return;
      }
      final c = _calls[(m['id'] as num?)?.toInt() ?? -1];
      if (c == null) return;
      if (m['ev'] == 'progress') {
        c.progress?.call((m['pct'] as num?)?.toDouble() ?? 0, '${m['text'] ?? ''}');
      } else {
        _calls.remove((m['id'] as num).toInt());
        if (!c.done.isCompleted) c.done.complete(m);
      }
    });
    p.stderr.transform(const Utf8Decoder(allowMalformed: true)).listen((t) => DiagLog.log('net', t.trim()));
    unawaited(p.exitCode.then((code) {
      if (identical(_p, p)) _p = null;
      DiagLog.log('net', 'helper ended ($code)');
      for (final c in _calls.values) {
        if (!c.done.isCompleted) c.done.complete({'ok': false, 'error': 'helper ended'});
      }
      _calls.clear();
    }));
    return p;
  }

  Future<void> stop() async {
    final p = _p;
    _p = null;
    if (p == null) return;
    try {
      await p.stdin.close();
      await p.exitCode.timeout(const Duration(seconds: 3));
    } catch (_) {
      p.kill();
    }
  }
}

class _Call {
  _Call(this.progress);
  final void Function(double pct, String text)? progress;
  final Completer<Map<String, Object?>> done = Completer();
}

class NetError implements Exception {
  const NetError(this.message, {this.latest = false});
  final String message;

  /// Failed although yt-dlp / Deno are the newest.
  final bool latest;
  bool get cancelled => message == 'cancelled';
  @override
  String toString() => message;
}
