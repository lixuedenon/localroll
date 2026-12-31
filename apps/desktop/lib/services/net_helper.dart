// apps/desktop/lib/services/net_helper.dart
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:localroll_core/localroll_core.dart';

import '../server/transfer_server.dart';
import 'settings.dart' show TrustedDevice;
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

  // ---------------------------------------------------------- from outside
  //
  // Paired devices away from home (beta.206): on here, the helper has this
  // PC met by others and lets them in directly (beta.217) — no port opened,
  // nothing asked of the router (beta.225: the open-port way is gone) — and
  // hands connections to Keepnear's entry on 127.0.0.1 (see
  // TransferServer.openOutside). Off again by itself after a while without
  // anybody coming (beta.225).

  /// Set by AppServices.
  TransferServer? server;

  File get _outsideFile => File('${dir.path}${Platform.pathSeparator}outside');

  /// On (the file is there; it once held the port used outside).
  bool get outsideOn => enabled && _outsideFile.existsSync();

  /// It could not be started (for the user), or null.
  String? outsideError;

  // --- off by itself

  File get _daysFile => File('${dir.path}${Platform.pathSeparator}outside-days');
  File get _usedFile => File('${dir.path}${Platform.pathSeparator}outside-used');
  File get _closedFile => File('${dir.path}${Platform.pathSeparator}outside-closed');

  static const List<int> offAfterChoices = [1, 7, 0];

  /// Off after so many days without any device coming (0: stays on).
  int get offAfterDays {
    try {
      final d = int.parse(_daysFile.readAsStringSync().trim());
      if (offAfterChoices.contains(d)) return d;
    } catch (_) {}
    return 7;
  }

  set offAfterDays(int d) {
    try {
      dir.createSync(recursive: true);
      _daysFile.writeAsStringSync('$d');
    } catch (_) {}
    DiagLog.log('net', 'outside: off by itself after $d days (0: never)');
    notifyListeners();
  }

  /// A device came from outside, or it was switched on: counted from now.
  void _used([DateTime? at]) {
    try {
      _usedFile.writeAsStringSync('${(at ?? DateTime.now()).millisecondsSinceEpoch}');
    } catch (_) {}
  }

  DateTime? get _lastUsed {
    try {
      return DateTime.fromMillisecondsSinceEpoch(int.parse(_usedFile.readAsStringSync().trim()));
    } catch (_) {
      return null;
    }
  }

  /// Closed by itself and not yet said (kept until seen, also over a
  /// restart): after so many days, else null.
  int? get closedByItself {
    try {
      return int.parse(_closedFile.readAsStringSync().trim());
    } catch (_) {
      return null;
    }
  }

  void closedSeen() {
    try {
      if (_closedFile.existsSync()) _closedFile.deleteSync();
    } catch (_) {}
  }

  /// Looked at now and then: nobody for [offAfterDays]? Then off.
  Future<void> checkIdle({DateTime? now}) async {
    final srv = server, days = offAfterDays, at = now ?? DateTime.now();
    if (!outsideOn || srv == null) return;
    var last = _lastUsed;
    // On since before beta.225: counted from now. A clock set back too.
    if (last == null || last.isAfter(at.add(const Duration(minutes: 5)))) {
      last = at;
      _used(at);
    }
    // Somebody is here (a transfer goes over such a link too).
    if (srv.anyFromOutside) {
      _used(at);
      return;
    }
    if (srv.lastOutsideMs > last.millisecondsSinceEpoch) {
      last = DateTime.fromMillisecondsSinceEpoch(srv.lastOutsideMs);
      _used(last);
    }
    if (days == 0 || at.difference(last) < Duration(days: days)) return;
    DiagLog.log('net', 'outside: nobody for $days days, off by itself');
    await setOutside(false);
    try {
      _closedFile.writeAsStringSync('$days');
    } catch (_) {}
    notifyListeners();
  }

  /// A device connected from outside: the corner note (Notices).
  void Function(TrustedDevice d, String address)? onArrived;

  /// Stops [d] from outside at once (its connections cut).
  Future<void> stopFromOutside(TrustedDevice d) async {
    d.outsideOn = false;
    await server?.settings.save();
    server?.tellOutside(d.id);
    await server?.outsideChanged();
    server?.pausedChanged(d.id);
    DiagLog.log('net', 'outside: ${d.name} stopped');
    notifyListeners();
  }

  Future<void> allowFromOutside(TrustedDevice d, bool on) async {
    if (!on) return stopFromOutside(d);
    d.outsideOn = true;
    await server?.settings.save();
    await server?.outsideChanged();
    server?.tellOutside(d.id);
    server?.pausedChanged(d.id);
    DiagLog.log('net', 'outside: ${d.name} allowed');
    notifyListeners();
  }

  /// "Something is wrong" (beta.228): everything from outside cut at once,
  /// and nobody may come again until allowed anew — own devices by their
  /// switch, friends' PCs ([friends]: ids) by a new invitation. At home
  /// nothing changes.
  Future<void> cutAll(Iterable<String> friends) async {
    final srv = server;
    if (srv == null) return;
    final gone = friends.toSet();
    srv.invites?.cancelAll();
    for (final d in srv.settings.trusted.values) {
      d.outsideOn = false;
    }
    await srv.settings.update((s) {
      s.trusted.removeWhere((id, _) => gone.contains(id));
      s.peers.removeWhere((id, _) => gone.contains(id));
    });
    await srv.outsideChanged();
    await setOutside(false);
    DiagLog.log('net', 'outside: all cut, nobody allowed any more (${gone.length} friends\' PCs removed)');
    notifyListeners();
  }

  /// What happened from outside, newest first (this run).
  final List<(DateTime, String)> outsideEvents = [];

  Future<void> setOutside(bool on) async {
    if (on) {
      dir.createSync(recursive: true);
      _outsideFile.writeAsStringSync('on');
      _used();
      closedSeen();
      notifyListeners();
      await startOutside();
    } else {
      // Still starting: finished first, or what it opens would stay open.
      for (var i = 0; i < 60 && _startingOutside; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 500));
      }
      try {
        if (_outsideFile.existsSync()) _outsideFile.deleteSync();
      } catch (_) {}
      try {
        if (_p != null && _direct != null) await call('p2p_stop');
      } catch (_) {}
      _direct = null;
      directOnline = false;
      await server?.closeOutside();
      outsideError = null;
      notifyListeners();
    }
  }

  bool _startingOutside = false;

  /// Opens Keepnear's entry, has the helper listen and pass it on.
  Future<void> startOutside() async {
    final srv = server;
    if (!outsideOn || srv == null || _startingOutside) return;
    _startingOutside = true;
    try {
      final to = await srv.openOutside();
      if (to == null) throw const NetError('no certificate');
      srv.onOutsideBlocked = (a) => unawaited(call('ban', {'address': a, 'minutes': 60}).catchError((Object _) => <String, Object?>{}));
      srv.onOutsideGood = (a) => unawaited(call('good', {'address': a}).catchError((Object _) => <String, Object?>{}));
      srv.onOutsideBrake = (d) => unawaited(call('brake', {'minutes': d.inMinutes}).catchError((Object _) => <String, Object?>{}));
      srv.onOutsideEvent = (what) {
        outsideEvents.insert(0, (DateTime.now(), what));
        if (outsideEvents.length > 20) outsideEvents.removeLast();
        notifyListeners();
      };
      srv.onOutsideArrived = (d, address) {
        _used();
        onArrived?.call(d, address);
      };
      await _startDirect(to);
    } catch (e) {
      outsideError = '$e'.split('\n').first;
      DiagLog.log('net', 'outside: $e');
    } finally {
      _startingOutside = false;
    }
    notifyListeners();
  }

  // ------------------------------------------- directly (beta.217)
  //
  // Two PCs in different homes reach each other without any open port: the
  // helper (1.5+) has both sides knock at the same moment, introduced by
  // Iroh's servers; Keepnear's own TLS runs over it as ever, and never
  // through those servers — no direct way: said so.

  /// This PC's address for it, when others may come in.
  String? _direct;

  /// Met by the servers: an invitation code from here works.
  bool directOnline = false;

  Future<void> _startDirect(int? to) async {
    try {
      final r = await call('p2p_start', {'to': ?to});
      _direct = r['me'] as String?;
      directOnline = r['online'] == true;
      if (outsideOn) server?.p2pAddress = _direct;
      outsideError = null;
      DiagLog.log('net', 'direct: ${directOnline ? 'ready' : 'the servers do not answer'}');
    } catch (e) {
      directOnline = false;
      outsideError = '$e'.split('\n').first;
      DiagLog.log('net', 'direct: ${'$e'.contains('unknown op') ? 'needs a newer helper' : '$e'.split('\n').first}');
    }
  }

  /// Direct tries that failed: when, and whether the PC was found but the
  /// networks let nothing through.
  final Map<String, (DateTime, bool)> _directFailed = {};

  bool notDirect(String? p2p) => p2p != null && (_directFailed[p2p.split('@').first]?.$2 ?? false);

  /// The direct way to a PC in another home. [patient]: pairing — it is
  /// tried even right after a failure.
  Future<Future<Socket> Function(String, int)> wayTo({String? p2p, bool patient = false}) async {
    if (p2p == null) throw const NetError('no way there');
    final id = p2p.split('@').first;
    final last = _directFailed[id];
    // Reached before in this run: only away for a moment (beta.220).
    final worked = _directSaid.contains(id) && !(last?.$2 ?? false);
    if (!patient && last != null && DateTime.now().difference(last.$1) < Duration(seconds: worked ? 2 : 10)) {
      throw NetError(last.$2 ? 'no direct way' : 'not found');
    }
    try {
      final r = await call('p2p_connect', {'peer': p2p});
      if (_directFailed.remove(id) != null || !_directSaid.contains(id)) {
        _directSaid.add(id);
        DiagLog.log('net', 'direct: connected to ${r['address']}, ${r['ms']} ms');
      }
    } catch (e) {
      _directFailed[id] = (DateTime.now(), '$e'.contains('no direct way'));
      if (last == null) DiagLog.log('net', 'direct: ${'$e'.split('\n').first}');
      if ('$e'.contains('unknown op')) throw const NetError('helper_old');
      rethrow;
    }
    return (_, _) => _out('p2p:$p2p');
  }

  final Set<String> _directSaid = {};

  Timer? _netSoon;

  /// Another Wi-Fi, a hotspot on or off (beta.222): the direct connection
  /// looks at the network anew. It once stayed blind for hours after a
  /// hotspot came on: others met this PC but could not get through.
  void networkChanged() {
    if (_p == null || _direct == null) return;
    // Several changes come at once.
    _netSoon?.cancel();
    _netSoon = Timer(const Duration(seconds: 3), () async {
      if (_p == null || _direct == null) return;
      try {
        await call('p2p_network');
        DiagLog.log('net', 'direct: the network changed, looked at anew');
      } catch (e) {
        DiagLog.log('net', 'direct: ${'$e'.contains('unknown op') ? 'needs a newer helper to follow the network' : '$e'.split('\n').first}');
      }
      await _startDirect(null);
    });
  }

  /// The direct connection's program, when it may be reached from outside.
  File? get directExe {
    final f = File('${dir.path}${Platform.pathSeparator}keepnear-p2p.exe');
    return outsideOn && f.existsSync() ? f : null;
  }

  /// Whether an invitation code made here can work: this PC is met.
  Future<bool> canInvite() async {
    for (var i = 0; i < 60 && _startingOutside; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
    if (!directOnline && outsideOn) {
      final to = await server?.openOutside();
      if (to != null) await _startDirect(to);
    }
    return directOnline && server?.p2pAddress != null;
  }

  // ------------------------------------------------------- out to afar
  //
  // PCs paired from afar (beta.211): Keepnear never goes online itself —
  // a connection to such a PC is opened by the helper (op dial_start, 1.4+):
  // Keepnear connects to it on 127.0.0.1 and names the place with a key
  // only it knows; Keepnear's own TLS runs end to end on top.

  (int, String)? _dialAt;

  /// One connection out: [to] is "p2p:<address>".
  Future<Socket> _out(String to) async {
    var at = _dialAt;
    if (at == null || _p == null) {
      final Map<String, Object?> r;
      try {
        r = await call('dial_start');
      } on NetError catch (e) {
        // An older helper: not yet able to (it updates itself).
        if (e.message.contains('unknown op')) throw const NetError('helper_old');
        rethrow;
      }
      at = _dialAt = ((r['port'] as num).toInt(), '${r['key']}');
    }
    final s = await Socket.connect(InternetAddress.loopbackIPv4, at.$1, timeout: const Duration(seconds: 3));
    s.add(utf8.encode('KNOUT ${at.$2} $to\n'));
    return s;
  }

  /// A new version fetched while something ran: put in when idle.
  (String, String)? _waiting;
  Timer? _daily;
  Timer? _idle;
  Timer? _again;

  /// The fetched new version not put in yet, and why (null: it waits until
  /// nothing uses the helper). Said in Settings (beta.233: it used to say
  /// "all up to date").
  ({String version, String? why})? notIn;
  Timer? _retry;
  DateTime? _notBefore;

  /// Tried again by itself after [d].
  void _later(Duration d) {
    _notBefore = DateTime.now().add(d);
    _retry?.cancel();
    _retry = Timer(d, () {
      _notBefore = null;
      unawaited(_putInWaiting());
    });
  }

  void start() {
    _sweep();
    _daily?.cancel();
    // A while after start (not to slow it), then every few hours.
    Timer(const Duration(seconds: 40), () => unawaited(autoCheck()));
    _daily = Timer.periodic(const Duration(hours: 4), (_) {
      unawaited(autoCheck());
      // Met still? (also gets the address back after a network failure)
      if (outsideOn && _p != null) unawaited(_startDirect(null));
    });
    _idle?.cancel();
    Timer(const Duration(seconds: 90), () => unawaited(checkIdle()));
    _idle = Timer.periodic(const Duration(minutes: 30), (_) => unawaited(checkIdle()));
    // Not met yet (no internet at the start…): tried again.
    _again?.cancel();
    _again = Timer.periodic(const Duration(minutes: 2), (_) async {
      if (!outsideOn || directOnline || _startingOutside) return;
      _p == null || _direct == null ? await startOutside() : await _startDirect(null);
      notifyListeners();
    });
    // From outside was on: on again (the helper starts with it).
    if (outsideOn) Timer(const Duration(seconds: 8), () => unawaited(startOutside()));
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
    if (!wasRunning && _calls.isEmpty && !outsideOn) await stop();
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
    if (mine is! Map && _waiting == null) notIn = null;
    if (mine is Map) {
      final v = '${mine['version']}', zip = '${mine['zip']}';
      _waiting = (v, zip);
      _notBefore = null;
      if (await _putInWaiting()) changed.add('keepnear-net $v');
    }
    await refresh();
    return changed;
  }

  /// Puts in the fetched new version when nothing runs. True: done.
  Future<bool> _putInWaiting() async {
    final w = _waiting;
    // (Its video window is open: after it is closed.)
    if (w == null) return false;
    final (v, zip) = w;
    if (_calls.isNotEmpty || webOpen) {
      notIn = (version: v, why: null);
      if (webOpen) _later(const Duration(minutes: 1));
      notifyListeners();
      return false;
    }
    _waiting = null;
    final old = File('${dir.path}${Platform.pathSeparator}keepnear-net.old.exe');
    try {
      exe.copySync(old.path);
    } catch (_) {}
    final err = await installZip(zip);
    if (err != null && err != _notOurs) {
      // Nothing wrong with the new one: it could not be written (its file in
      // use…). The old one is as it was; tried again in a while.
      _waiting = (v, zip);
      notIn = (version: v, why: err);
      _later(const Duration(minutes: 10));
      try {
        if (old.existsSync()) old.deleteSync();
      } catch (_) {}
      await refresh();
      return false;
    }
    notIn = null;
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
    _retry?.cancel();
    _notBefore = null;
    return true;
  }

  // ------------------------------------------------------------- web video
  //
  // A window for video sites without their ads (beta.232, helper 1.7.0): a
  // program of the helper's own, opened here and then left alone — it stays
  // when Keepnear is closed.

  File get webExe => File('${dir.path}${Platform.pathSeparator}keepnear-web.exe');

  /// Its window is there (Windows lets nobody write to a running program).
  bool get webOpen {
    if (!Platform.isWindows || !webExe.existsSync()) return false;
    try {
      webExe.openSync(mode: FileMode.append).closeSync();
      return false;
    } catch (_) {
      return true;
    }
  }

  /// Opens it (or brings it to the front), with its words in our language.
  Future<void> openWeb(Map<String, String> words) async {
    final ui = File('${dir.path}${Platform.pathSeparator}web-ui.json');
    await ui.writeAsString(jsonEncode(words), flush: true);
    await Process.start(webExe.path, ['--ui', ui.path], workingDirectory: dir.path, mode: ProcessStartMode.detached);
    DiagLog.log('net', 'web video opened');
  }

  Future<void> closeWeb() async {
    if (!webOpen) return;
    for (final force in [false, true]) {
      await Process.run('taskkill', ['/IM', 'keepnear-web.exe', if (force) ...['/F', '/T']]);
      for (var i = 0; i < 15 && webOpen; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
      if (!webOpen) break;
    }
    // Its browser parts end a moment later.
    await Future<void>.delayed(const Duration(seconds: 1));
  }

  Process? _p;
  int _next = 1;
  final Map<int, _Call> _calls = {};

  /// The download page, in the browser (Keepnear itself does not download).
  void openDownloadPage() => unawaited(Process.start('cmd', ['/c', 'start', '', pageUrl]));

  Future<void> setEnabled(bool on) async {
    if (on) {
      if (_offMark.existsSync()) _offMark.deleteSync();
      // Reached from outside again at once, not at the next start.
      if (outsideOn) unawaited(startOutside());
    } else {
      _offMark.writeAsStringSync('off');
      await stop();
      await closeWeb();
      _direct = null;
      directOnline = false;
      server?.p2pAddress = null;
      outsideError = null;
    }
    notifyListeners();
  }

  static const String _notOurs = 'not a Keepnear-Net.zip';

  /// Left over from an update (then still in use).
  void _sweep() {
    try {
      for (final f in dir.listSync().whereType<File>()) {
        if (!f.path.contains('.replaced-')) continue;
        try {
          f.deleteSync();
        } catch (_) {}
      }
    } catch (_) {}
  }

  /// Every helper that runs from this folder is ended, also one Keepnear
  /// lost sight of (beta.233: such a one kept the file in use, and the new
  /// version could never be put in).
  Future<void> _endAll() async {
    await stop();
    for (final p in _running.toList()) {
      DiagLog.log('net', 'another helper was still running (${p.pid}): ended');
      p.kill(ProcessSignal.sigkill);
      try {
        await p.exitCode.timeout(const Duration(seconds: 3));
      } catch (_) {}
    }
    if (!Platform.isWindows) return;
    for (final name in ['keepnear-net.exe', 'keepnear-p2p.exe']) {
      try {
        await Process.run('taskkill', ['/F', '/T', '/IM', name]).timeout(const Duration(seconds: 5));
      } catch (_) {}
    }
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
      if (r.exitCode != 0 || !got.existsSync()) return _notOurs;
      final v = await Process.run(got.path, ['--version']).timeout(const Duration(seconds: 20));
      final ver = '${v.stdout}'.trim();
      if (!RegExp(r'^\d+\.\d+\.\d+$').hasMatch(ver)) return _notOurs;
      // From here until the new files are there none is started.
      final swapped = Completer<void>();
      _swap = swapped.future;
      try {
        await _endAll();
        await closeWeb();
        await _replace(tmp);
      } finally {
        _swap = null;
        swapped.complete();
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

  /// The files of [from] take the place of ours: all of them, or none.
  /// yt-dlp, Deno, the log and settings stay.
  Future<void> _replace(Directory from) async {
    dir.createSync(recursive: true);
    final mark = '.replaced-${DateTime.now().millisecondsSinceEpoch}';
    final done = <(File, File?)>[];
    try {
      for (final f in from.listSync().whereType<File>()) {
        final to = File('${dir.path}${Platform.pathSeparator}${f.path.split(Platform.pathSeparator).last}');
        File? was;
        if (to.existsSync()) {
          // A program that just ended may hold its file a moment longer.
          for (var i = 0; was == null; i++) {
            try {
              was = to.renameSync('${to.path}$mark');
            } catch (_) {
              if (i >= 10) rethrow;
              await Future<void>.delayed(const Duration(milliseconds: 300));
            }
          }
        }
        done.add((to, was));
        f.renameSync(to.path);
      }
    } catch (_) {
      for (final (to, was) in done.reversed) {
        try {
          if (to.existsSync()) to.deleteSync();
          was?.renameSync(to.path);
        } catch (e) {
          DiagLog.log('net', 'putting back ${to.path}: $e');
        }
      }
      rethrow;
    }
    _sweep();
  }

  Future<void> uninstall() async {
    await _endAll();
    _waiting = null;
    notIn = null;
    await closeWeb();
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
  Future<Map<String, Object?>> call(String op, [Map<String, Object?> args = const {}, void Function(double pct, String text)? progress, void Function(int id)? started, void Function(Map<String, Object?> m)? steps]) async {
    if (!enabled) throw const NetError('off');
    final p = await _process();
    final id = _next++;
    final c = _Call(progress, steps);
    _calls[id] = c;
    started?.call(id);
    p.stdin.writeln(jsonEncode({'id': id, 'op': op, ...args}));
    final r = await c.done.future;
    if (_waiting != null && _calls.isEmpty && _notBefore == null) unawaited(Future(_putInWaiting));
    if (r['ok'] == true) {
      if (op != 'hello' && op != 'log') unawaited(_afterOnline());
      return r;
    }
    if (r['cancelled'] == true) throw const NetError('cancelled');
    throw NetError('${r['error'] ?? 'failed'}', latest: r['latest'] == true, at: (r['pct'] as num?)?.toDouble(), network: r['net'] as bool?);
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

  /// The new files are being put in: none is started meanwhile.
  Future<void>? _swap;

  /// The one being asked for / just being started, for all who ask.
  Future<Process>? _starting;
  Future<Process>? _launching;

  /// All started here that have not ended.
  final Set<Process> _running = {};

  @visibleForTesting
  int get runningCount => _running.length;

  /// The helper, started when it does not run: only ever one (beta.233: two
  /// asked at the same moment and each started one).
  Future<Process> _process() {
    final now = _p;
    if (now != null) return Future.value(now);
    return _starting ??= _startOne().whenComplete(() => _starting = null);
  }

  Future<Process> _startOne() async {
    for (var w = _swap; w != null; w = _swap) {
      await w;
    }
    try {
      return await (_launching = _launch());
    } finally {
      _launching = null;
    }
  }

  Future<Process> _launch() async {
    // Its own folder as the current one: Keepnear's may be system32, where
    // nothing can be written (yt-dlp did, reading some videos; beta.216).
    final p = await ChildProcs.start(exe.path, const [], workingDirectory: dir.path);
    _p = p;
    _running.add(p);
    DiagLog.log('net', 'helper started');
    // A new helper (after an update or a crash): from outside again.
    if (outsideOn && !_startingOutside) Timer(const Duration(milliseconds: 300), () => unawaited(startOutside()));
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
        c.steps?.call(m);
      } else {
        _calls.remove((m['id'] as num).toInt());
        if (!c.done.isCompleted) c.done.complete(m);
      }
    });
    p.stderr.transform(const Utf8Decoder(allowMalformed: true)).listen((t) => DiagLog.log('net', t.trim()));
    unawaited(p.exitCode.then((code) {
      _running.remove(p);
      DiagLog.log('net', 'helper ended ($code)');
      // (Another one runs already: its calls are not ours to end.)
      if (_p != null && !identical(_p, p)) return;
      _p = null;
      _dialAt = null;
      for (final c in _calls.values) {
        if (!c.done.isCompleted) c.done.complete({'ok': false, 'error': 'helper ended'});
      }
      _calls.clear();
    }));
    return p;
  }

  Future<void> stop() async {
    try {
      await _launching;
    } catch (_) {}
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
  _Call(this.progress, this.steps);

  /// The whole line (what a download is at, helper 1.8.0+).
  final void Function(Map<String, Object?> m)? steps;
  final void Function(double pct, String text)? progress;
  final Completer<Map<String, Object?>> done = Completer();
}

class NetError implements Exception {
  const NetError(this.message, {this.latest = false, this.at, this.network});

  /// A download that broke off: how far it was (percent; null: not known).
  final double? at;

  /// It was the network, not the site (helper 1.8.0+).
  final bool? network;

  /// What had arrived is kept, asked again it goes on from there.
  bool get kept => at != null || network == true;
  final String message;

  /// Failed although yt-dlp / Deno are the newest.
  final bool latest;
  bool get cancelled => message == 'cancelled';
  @override
  String toString() => message;
}
