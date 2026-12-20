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
    if (r['ok'] == true) {
      if (op != 'hello' && op != 'log') unawaited(_afterOnline());
      return r;
    }
    if (r['cancelled'] == true) throw const NetError('cancelled');
    throw NetError('${r['error'] ?? 'failed'}');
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
  const NetError(this.message);
  final String message;
  bool get cancelled => message == 'cancelled';
  @override
  String toString() => message;
}
