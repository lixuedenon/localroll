// apps/desktop/lib/services/updater.dart
//
// "Update" on any of this person's PCs (beta.230): it asks the other PCs at
// home for a newer Keepnear and takes the installer from there, so it is
// downloaded from GitHub once for the whole home. Only between this
// person's own PCs, over the pinned connection; always newer, never older;
// size and SHA-256 are checked; it is installed only when the person says so.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:localroll_core/localroll_core.dart';

import 'peers.dart';
import 'settings.dart';

/// 230 of "v0.1.0-beta.230"; null: not a released version.
int? betaNumber(String? version) {
  final m = RegExp(r'^v?0\.1\.0-beta\.(\d{1,6})$').firstMatch(version ?? '');
  return m == null ? null : int.parse(m[1]!);
}

/// "beta.230".
String shortVersion(String version) => version.replaceFirst(RegExp(r'^v?0\.1\.0-(?=beta)'), '');

/// One Keepnear-Setup.exe.
class SetupInfo {
  const SetupInfo(this.version, this.size, this.sha256);

  final String version;
  final int size;
  final String sha256;

  Map<String, dynamic> toJson() => {'version': version, 'size': size, 'sha256': sha256};

  static SetupInfo? of(Object? o) {
    if (o is! Map) return null;
    final v = o['version'], n = o['size'], h = o['sha256'];
    if (v is! String || n is! int || h is! String) return null;
    if (betaNumber(v) == null || n <= 0 || n > 2 * 1024 * 1024 * 1024 || !RegExp(r'^[0-9a-f]{64}$').hasMatch(h)) return null;
    return SetupInfo(v, n, h);
  }
}

enum UpdateStep {
  idle,
  checking,

  /// [Updater.version] can be had from [Updater.from].
  found,

  /// Nothing newer.
  latest,

  /// No other PC of this person is on.
  nobody,

  /// They are on but could not say (offline, or an older Keepnear).
  unknown,

  /// Being fetched ([Updater.progress]).
  fetching,
  ready,
  failed,
}

class Updater extends ChangeNotifier {
  Updater({
    required this.settings,
    required this.peers,
    String? mine,
    Uri? releases,
  })  : mine = mine ?? lrVersion,
        releases = releases ?? Uri.parse('https://api.github.com/repos/lixuedenon/localroll/releases/latest');

  final AppSettings settings;
  final PeerDirectory peers;

  /// What runs here.
  final String mine;
  final Uri releases;

  static const String setupName = 'Keepnear-Setup.exe';

  UpdateStep step = UpdateStep.idle;

  /// The newer one, and where from (null: GitHub).
  String? version;
  PeerPc? from;

  /// 0..1 while [UpdateStep.fetching]; [preparing]: the other PC is still
  /// downloading it from GitHub itself.
  double progress = 0;
  bool preparing = false;
  int size = 0;

  /// The checked installer ([UpdateStep.ready]).
  File? file;

  bool _cancel = false;
  LrClient? _client;
  HttpClient? _web;
  DateTime? _quietAt;

  bool get busy => step == UpdateStep.checking || step == UpdateStep.fetching;

  void _to(UpdateStep s) {
    step = s;
    notifyListeners();
  }

  Directory get _dir => Directory('${settings.dataDir.path}${Platform.pathSeparator}updates');
  File get _kept => File('${_dir.path}${Platform.pathSeparator}$setupName');
  File get _note => File('${_dir.path}${Platform.pathSeparator}setup.json');

  /// The installer kept here (it serves the other PCs too); null: none.
  Future<SetupInfo?> kept() async {
    try {
      if (!await _kept.exists() || !await _note.exists()) return null;
      final i = SetupInfo.of(jsonDecode(await _note.readAsString()));
      return i != null && await _kept.length() == i.size ? i : null;
    } catch (_) {
      return null;
    }
  }

  // ------------------------------------------------------------ GitHub

  SetupInfo? _known;
  DateTime? _knownAt;

  /// The newest release (asked for by a person: here or on another own PC).
  Future<SetupInfo?> _newest() async {
    final at = _knownAt;
    if (at != null && DateTime.now().difference(at) < const Duration(minutes: 3)) return _known;
    final web = HttpClient()..connectionTimeout = const Duration(seconds: 10);
    try {
      final req = await web.getUrl(releases).timeout(const Duration(seconds: 15));
      req.headers
        ..set(HttpHeaders.userAgentHeader, 'Keepnear')
        ..set(HttpHeaders.acceptHeader, 'application/vnd.github+json');
      final res = await req.close().timeout(const Duration(seconds: 15));
      final text = await utf8.decoder.bind(res).join().timeout(const Duration(seconds: 15));
      if (res.statusCode != 200) throw HttpException('HTTP ${res.statusCode}');
      final j = jsonDecode(text) as Map<String, dynamic>;
      for (final a in j['assets'] as List) {
        if (a is! Map || a['name'] != setupName) continue;
        final info = SetupInfo.of({
          'version': j['tag_name'],
          'size': a['size'],
          'sha256': '${a['digest']}'.replaceFirst('sha256:', ''),
        });
        if (info == null) break;
        _url = Uri.parse(a['browser_download_url'] as String);
        _knownAt = DateTime.now();
        return _known = info;
      }
      throw const FormatException('no installer in the release');
    } catch (e) {
      DiagLog.log('update', 'GitHub not asked: ${'$e'.split('\n').first}');
      return null;
    } finally {
      web.close(force: true);
    }
  }

  Uri? _url;
  Future<File?>? _preparing;
  double _prepared = 0;

  /// The newest installer from GitHub, kept here (once at a time; what is
  /// kept already is not downloaded again). Null: not possible.
  Future<File?> prepare({void Function(double)? onProgress}) async {
    final going = _preparing ??= _prepare().whenComplete(() => _preparing = null);
    if (onProgress == null) return going;
    final t = Timer.periodic(const Duration(milliseconds: 300), (_) => onProgress(_prepared));
    try {
      return await going;
    } finally {
      t.cancel();
    }
  }

  Future<File?> _prepare() async {
    _prepared = 0;
    final want = await _newest();
    final url = _url;
    if (want == null || url == null) return null;
    final have = await kept();
    if (have != null && have.sha256 == want.sha256 && await sha256OfFile(_kept) == want.sha256) return _kept;
    final web = _web = HttpClient()..connectionTimeout = const Duration(seconds: 20);
    try {
      final req = await web.getUrl(url);
      req.headers.set(HttpHeaders.userAgentHeader, 'Keepnear');
      final res = await req.close().timeout(const Duration(seconds: 30));
      if (res.statusCode != 200) throw HttpException('HTTP ${res.statusCode}');
      await _take(res, want, (p) => _prepared = p);
      DiagLog.log('update', '${want.version} downloaded from GitHub (${want.size} bytes)');
      return _kept;
    } catch (e) {
      DiagLog.log('update', 'not downloaded from GitHub: ${'$e'.split('\n').first}');
      return null;
    } finally {
      web.close(force: true);
      _web = null;
    }
  }

  /// Writes what comes in, checks it, and only then keeps it.
  Future<void> _take(Stream<List<int>> data, SetupInfo want, void Function(double) at) async {
    await _dir.create(recursive: true);
    final part = File('${_kept.path}.part');
    final out = part.openWrite();
    final hash = Sha256Stream();
    var got = 0;
    try {
      await for (final d in data.timeout(const Duration(seconds: 60))) {
        got += d.length;
        if (got > want.size) throw const FormatException('longer than it should be');
        hash.add(d);
        out.add(d);
        // The disk keeps up (not all of it in memory).
        if (got % (4 * 1024 * 1024) < d.length) await out.flush();
        at(got / want.size);
      }
      await out.flush();
      await out.close();
      if (got != want.size || hash.finish() != want.sha256) throw const FormatException('not the file it should be');
      if (await _note.exists()) await _note.delete();
      if (await _kept.exists()) await _kept.delete();
      await part.rename(_kept.path);
      await _note.writeAsString(jsonEncode(want.toJson()), flush: true);
    } catch (_) {
      hash.drop();
      try {
        await out.close();
      } catch (_) {}
      try {
        await part.delete();
      } catch (_) {}
      rethrow;
    }
  }

  // ------------------------------------------- asked by another own PC

  /// "What do you have?" [look]: its person pressed "check", so ask GitHub.
  Future<Map<String, dynamic>> tell({required bool look}) async => {
        'running': mine,
        'have': ?(await kept())?.toJson(),
        if (look) 'newest': ?(await _newest())?.toJson(),
      };

  /// "Get one newer than [than] ready." Answers at once how far it is.
  Future<Map<String, dynamic>> give(int than) async {
    if (_preparing != null) return {'state': 'fetching', 'progress': _prepared};
    final have = await kept();
    final newest = _known;
    final n = betaNumber(have?.version) ?? 0;
    if (have != null && n > than && (newest == null || n >= (betaNumber(newest.version) ?? 0))) {
      return {'state': 'ready', ...have.toJson()};
    }
    final failed = _failedAt;
    if (failed != null && DateTime.now().difference(failed) < const Duration(seconds: 20)) {
      return have != null && n > than ? {'state': 'ready', ...have.toJson()} : {'state': 'failed'};
    }
    unawaited(prepare().then((f) => _failedAt = f == null ? DateTime.now() : null));
    return {'state': 'fetching', 'progress': 0};
  }

  DateTime? _failedAt;
  File get keptFile => _kept;

  // ----------------------------------------------------------- this PC

  /// This person's other PCs, at home and on.
  Future<List<(PeerPc, LrClient)>> _own() async {
    final all = await Future.wait([
      for (final p in settings.peers.values.toList())
        if (!p.remote && ownPc(settings, p.id))
          () async {
            final seen = peers.where(p.id);
            final at = <(String, int)>{
              if (seen != null)
                for (final h in seen.hosts) (h, seen.port),
              for (final h in p.tryHosts)
                if (h.isNotEmpty) (h, p.port),
            };
            for (final (host, port) in at) {
              try {
                final c = await openPeer(settings, p, host, port);
                if (c != null) return (p, c);
              } catch (_) {}
            }
            return null;
          }(),
    ]);
    return [for (final x in all) ?x];
  }

  /// Is there a newer one? [quiet]: only what the other PCs have (nothing
  /// goes online), at most every 10 minutes, and says only good news.
  Future<void> check({bool quiet = false}) async {
    if (busy || step == UpdateStep.ready) return;
    if (quiet) {
      if (step != UpdateStep.idle) return;
      final at = _quietAt;
      if (at != null && DateTime.now().difference(at) < const Duration(minutes: 10)) return;
      _quietAt = DateTime.now();
    } else {
      _to(UpdateStep.checking);
    }
    final here = betaNumber(mine) ?? 0;
    final on = await _own();
    var best = here;
    var bestReady = false;
    var told = false;
    String? v;
    PeerPc? who;
    var n = 0;
    await Future.wait([
      for (final (p, c) in on)
        () async {
          try {
            final j = await c.updateInfo(look: !quiet);
            final have = SetupInfo.of(j['have']), newest = SetupInfo.of(j['newest']);
            if (newest != null) told = true;
            for (final (name, bytes, ready) in [
              (j['running'] as String?, 0, false),
              (newest?.version, newest?.size ?? 0, false),
              (have?.version, have?.size ?? 0, true),
            ]) {
              final b = betaNumber(name) ?? 0;
              if (b > best || (b == best && b > here && ready && !bestReady)) {
                best = b;
                bestReady = ready;
                v = name;
                who = p;
                n = bytes;
              }
            }
          } catch (_) {
            // An older Keepnear there: it does not know this question.
          } finally {
            c.close();
          }
        }(),
    ]);
    if (quiet && (busy || step != UpdateStep.idle)) return;
    if (v != null) {
      version = v;
      from = who;
      size = n;
      DiagLog.log('update', '$v can be had from ${who!.name}');
      return _to(UpdateStep.found);
    }
    if (quiet) return;
    _to(on.isEmpty
        ? UpdateStep.nobody
        : told
            ? UpdateStep.latest
            : UpdateStep.unknown);
  }

  /// Gets it: from [from], or from GitHub when [github].
  Future<void> fetch({bool github = false}) async {
    if (busy) return;
    _cancel = false;
    progress = 0;
    preparing = false;
    if (github) from = null;
    _to(UpdateStep.fetching);
    try {
      github ? await _fromGitHub() : await _fromPc(from!);
      if (_cancel) return _to(UpdateStep.idle);
      final have = await kept();
      if (have == null) throw const FormatException('not kept');
      if ((betaNumber(have.version) ?? 0) <= (betaNumber(mine) ?? 0)) return _to(UpdateStep.latest);
      version = have.version;
      size = have.size;
      file = _kept;
      _to(UpdateStep.ready);
    } catch (e) {
      if (_cancel) return _to(UpdateStep.idle);
      DiagLog.log('update', 'not fetched: ${'$e'.split('\n').first}');
      _to(UpdateStep.failed);
    }
  }

  void _at(double p) {
    if (_cancel) throw const FormatException('cancelled');
    if ((p - progress).abs() < 0.01 && p < 1) return;
    progress = p;
    notifyListeners();
  }

  Future<void> _fromGitHub() async {
    final f = await prepare(onProgress: (p) {
      if (!_cancel) _at(p);
    });
    if (f == null) throw const HttpException('GitHub');
  }

  Future<void> _fromPc(PeerPc p) async {
    final mineNow = betaNumber(mine) ?? 0;
    final all = await _own();
    final c = _client = all.where((x) => x.$1.id == p.id).firstOrNull?.$2;
    for (final (q, other) in all) {
      if (q.id != p.id) other.close();
    }
    if (c == null) throw const SocketException('gone');
    try {
      SetupInfo? want;
      while (want == null) {
        if (_cancel) return;
        final j = await c.updateGive(mineNow);
        switch (j['state']) {
          case 'ready':
            want = SetupInfo.of(j);
            if (want == null || betaNumber(want.version)! <= mineNow) throw const FormatException('nothing newer');
          case 'fetching':
            preparing = true;
            _at((j['progress'] as num?)?.toDouble() ?? 0);
            notifyListeners();
            await Future<void>.delayed(const Duration(seconds: 1));
          default:
            throw const HttpException('it could not get it');
        }
      }
      preparing = false;
      progress = 0;
      version = want.version;
      size = want.size;
      notifyListeners();
      final res = await c.updateFile();
      if (res.statusCode != 200) throw HttpException('HTTP ${res.statusCode}');
      await _take(res, want, _at);
      DiagLog.log('update', '${want.version} fetched from ${p.name}');
    } finally {
      c.close();
      _client = null;
    }
  }

  void cancel() {
    if (step != UpdateStep.fetching) return;
    _cancel = true;
    _client?.close();
    // Another PC may be waiting for this same download: then it goes on.
    if (from == null) _web?.close(force: true);
    _to(UpdateStep.idle);
  }

  /// "Later": found again next time.
  void later() {
    if (busy) return;
    _to(UpdateStep.idle);
  }
}
