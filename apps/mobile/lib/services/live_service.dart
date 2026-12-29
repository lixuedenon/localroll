// apps/mobile/lib/services/live_service.dart
import 'dart:async';
import 'dart:io' show HttpClient, Socket;

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:localroll_core/localroll_core.dart';

import 'discovery.dart';
import 'mobile_settings.dart';
import 'direct_link.dart';
import 'outside.dart';
import 'owner_key.dart';
import 'tls_identity.dart' show OutsideCert;
import 'visibility_sync.dart';

/// Someone came online / went offline (as this phone sees it).
class PresenceEvent {
  const PresenceEvent(this.id, this.name, {required this.pc, required this.online, this.again = false});

  final String id;
  final String name;
  final bool pc;
  final bool online;

  /// Closed and opened again quickly (never seen offline in between).
  final bool again;
}

/// Live links from this phone to each paired PC (see core live.dart):
///  * a PC is online exactly while its link is open;
///  * each PC tells us at once who else comes and goes (other phones too);
///  * closing the links when the app leaves the screen is our "goodbye",
///    and if the app is killed, the system closes them for us.
/// Results go into [DesktopDiscovery] (so every screen sees the same
/// state) and [events] (one note per change).
class LiveService extends ChangeNotifier {
  LiveService(this.settings, this.discovery);

  final MobileSettings settings;
  final DesktopDiscovery discovery;

  final Map<String, LiveLink> _links = {};
  final Map<String, Map<String, OnlineDevice>> _heard = {};

  final StreamController<PresenceEvent> _events = StreamController.broadcast();
  Stream<PresenceEvent> get events => _events.stream;

  /// A PC's library got something new (its id): an open view of that
  /// library refreshes itself.
  static final StreamController<String> _added = StreamController.broadcast();
  static Stream<String> get added => _added.stream;

  /// A PC's library changed in a way an open view must show at once (who
  /// may see what, deletions): that view loads it again.
  static final StreamController<String> _changedLib = StreamController.broadcast();
  static Stream<String> get libraryChanged => _changedLib.stream;

  bool _running = false;
  String _session = '';

  /// Where this phone receives (port and certificate), told to each PC so
  /// it can send here.
  Map<String, String> Function(String pcId)? receiveInfo;

  int _backs = 0;

  /// PC [pcId] wants to send here but cannot reach this phone (it is away
  /// from home): it is connected back to, the way the link to it goes, and
  /// what it sends goes to this phone's receiver — which asks "Accept?" as
  /// always (beta.223).
  Future<void> _connectBack(String pcId, String? rid) async {
    final pc = settings.byId(pcId);
    final r = _viaOutside[pcId] == true ? _usedRoute[pcId] : null;
    final entry = int.tryParse(receiveInfo?.call(pcId)['rport'] ?? '');
    final pin = pc?.fingerprint;
    if (pc == null || rid == null || rid.length > 200 || r == null || entry == null || pin == null || _backs >= 4) return;
    _backs++;
    HttpClient? http;
    try {
      http = lrHttpClient(pin: pin, clientCert: await OutsideCert.load(), dial: await r.dial());
      DiagLog.log('outside', '${pc.name} wants to send: connecting back at ${r.label}');
      await connectBack(http: http, host: r.host, port: r.port, id: rid, deviceId: settings.deviceId, token: pc.token, entry: entry);
    } catch (e) {
      DiagLog.log('outside', 'connecting back to ${pc.name}: ${outsideReason(e)}');
    } finally {
      _backs--;
      http?.close();
    }
  }

  /// Others online as last reported (to tell what changed).
  Map<String, OnlineDevice> _others = {};

  bool get running => _running;

  /// App on screen: (re)connect everything, as a new visit.
  /// Right after this phone comes on (app opened or back on screen) it
  /// finds devices that were already on: shown online, not announced as
  /// "came online" — they didn't, we did.
  DateTime _quietUntil = DateTime.fromMillisecondsSinceEpoch(0);
  bool get _quiet => DateTime.now().isBefore(_quietUntil);

  /// Just came on: what is found now was already there (no notes).
  bool get quiet => _quiet;

  /// PC [pcId] says photos were deleted there: ask it for /changes now.
  void Function(String pcId)? onChanged;

  /// The PC's "Back up now": start backing up to it.
  void Function(String pcId)? onBackupAsked;

  /// The PC asks for a photo (beta.240); and: not needed any more.
  void Function(String pcId, String id, String use, String? app)? onSnapAsked;
  void Function(String id)? onSnapOver;

  /// Devices seen online since this phone came on; and when that was.
  final Set<String> _seenUp = {};
  DateTime _startedAt = DateTime.fromMillisecondsSinceEpoch(0);

  /// Should "X is online" be shown for [id] now? Not right after we came on
  /// (it was there before us), and not the first time we reach a device in
  /// the first minute either — a link can take a while to get through
  /// (Wi‑Fi waking up, address changed), and that PC was on all along.
  /// A device that went away and came back is always announced.
  bool announceOnline(String id) {
    final first = _seenUp.add(id);
    if (_quiet) return false;
    if (first && DateTime.now().difference(_startedAt) < const Duration(seconds: 60)) return false;
    return true;
  }

  /// Seen online without a note (already there).
  void markSeen(String id) => _seenUp.add(id);

  void start() {
    _seenUp.clear();
    _startedAt = DateTime.now();
    _quietUntil = DateTime.now().add(const Duration(seconds: 15));
    _session = DateTime.now().microsecondsSinceEpoch.toRadixString(36);
    _running = true;
    _watchNetwork();
    Outside.instance.reached = (id) {
      _refusedAt.remove(id);
      _brokeOff.remove(id);
      _links[id]?.kick();
    };
    sync();
  }

  /// App left the screen: close every link (the PCs see us leave at once).
  Future<void> stop() async {
    _running = false;
    _netSoon?.cancel();
    // (Changes while away do not matter: coming back starts anew.)
    unawaited(_net?.cancel());
    _net = null;
    _netNow = null;
    final links = _links.values.toList();
    _links.clear();
    for (final d in settings.desktops) {
      Outside.instance.linked(d.id, home: false);
    }
    await Future.wait([for (final l in links) l.stop()]);
  }

  /// Paired PCs changed: one link each.
  void sync() {
    if (!_running) return;
    for (final id in _links.keys.toList()) {
      if (settings.byId(id) == null) unawaited(_links.remove(id)!.stop());
    }
    for (final d in settings.desktops) {
      if (_links.containsKey(d.id)) continue;
      final id = d.id;
      final link = LiveLink(
        deviceId: settings.deviceId,
        onMessage: (m) => _onMessage(id, m),
        onConnected: (up) => _onConnected(id, up),
      )
        ..onError = ((t, e) {
          if (_viaOutside[id] != true) return;
          final k = outsideKind(e);
          // "No" from the PC itself. A handshake that broke off looks the
          // same when the network changed under it: believed the second time
          // in a row (beta.226).
          if (k == OutsideFail.refusedCert) {
            final n = _brokeOff[id] = (_brokeOff[id] ?? 0) + 1;
            // Known not to be allowed there: no second look needed.
            if (n >= 2 || settings.byId(id)?.p2pState == 'tick') _refusedAt[id] = DateTime.now();
          } else {
            _brokeOff.remove(id);
            if (k == OutsideFail.refusedSignIn) _refusedAt[id] = DateTime.now();
          }
          final r = _usedRoute[id];
          _note(id, 'outside ${settings.byId(id)?.name ?? id} via ${r?.label ?? '${t.host}:${t.port}'} failed: ${outsideReason(e)}');
        })
        ..session = _session
        ..extraQuery = (() => receiveInfo?.call(id) ?? const <String, String>{})
        ..target = () async {
          final pc = settings.byId(id);
          if (pc == null || pc.token.isEmpty) return null;
          final seen = discovery.found.where((f) => f.id == id).firstOrNull;
          final host = pc.lastHost ?? seen?.hosts.firstOrNull ?? pc.hosts.firstOrNull;
          // Not reached at home: every other try from outside (beta.206);
          // on mobile data always from outside (beta.208 — a PC the Wi-Fi
          // search saw earlier is no reason to skip it).
          final tries = _tries[id] = (_tries[id] ?? 0) + 1;
          final r = outsideRoute(pc);
          final cell = await Outside.onCellular();
          final canOut = r != null;
          if (cell && !canOut) _note(id, 'no outside address for ${pc.name} (connect once at home with the PC\'s "reach from outside" on)');
          // Refused by the PC a moment ago: wait 5 minutes (beta.209) —
          // trying every few seconds would get this phone's address stopped.
          final refused = _refusedAt[id];
          final rest = refused != null && DateTime.now().difference(refused) < Duration(seconds: pc.p2pState == 'tick' ? 150 : 300);
          final out = canOut && !rest && (cell || host == null || tries.isEven);
          if (cell && rest) return null;
          _viaOutside[id] = out;
          if (out) {
            _usedRoute[id] = r;
            final Future<Socket> Function(String, int) dial;
            try {
              dial = await r.dial();
            } catch (e) {
              _note(id, 'outside ${pc.name} via ${r.label} failed: ${outsideReason(e)}');
              return null;
            }
            return LiveTarget(
                host: r.host, port: r.port, token: pc.token, secure: true, pin: pc.fingerprint, clientCert: await OutsideCert.load(), dial: dial);
          }
          if (host == null) return null;
          return LiveTarget(
            host: host,
            port: pc.port,
            token: pc.token,
            secure: pc.fingerprint != null,
            pin: pc.fingerprint,
          );
        };
      _links[id] = link;
      link.start();
    }
  }

  /// Address learned (Wi-Fi search found the PC): try now.
  void kick() {
    for (final l in _links.values) {
      l.kick();
    }
  }

  final Map<String, int> _tries = {};

  final Map<String, OutsideRoute> _usedRoute = {};
  final Map<String, DateTime> _refusedAt = {};
  final Map<String, int> _brokeOff = {};

  // ------------------------------------------- the network changed (beta.226)
  //
  // With the app on screen, going from Wi-Fi to mobile data (or back) told
  // nobody: the old link had to time out first, and the direct connection
  // still looked through the old network. Now all is tried anew at once.

  StreamSubscription<List<ConnectivityResult>>? _net;
  String? _netNow;
  Timer? _netSoon;
  int _netGen = 0;

  static String _netKey(List<ConnectivityResult> l) => (l.map((r) => r.name).toList()..sort()).join('+');

  void _watchNetwork() {
    if (_net != null) return;
    try {
      _net = Connectivity().onConnectivityChanged.listen((l) {
        final k = _netKey(l), was = _netNow;
        _netNow = k;
        if (was == null || was == k) return;
        DiagLog.log('live', 'network: $was → $k');
        _netSoon?.cancel();
        if (k == 'none') return;
        // (It settles for a moment: an address, a route.)
        _netSoon = Timer(const Duration(milliseconds: 1200), () => unawaited(_lookAnew()));
      }, onError: (Object _) {});
      unawaited(Connectivity().checkConnectivity().then((l) => _netNow ??= _netKey(l), onError: (Object _) => ''));
    } catch (_) {}
  }

  Future<void> _lookAnew() async {
    if (!_running) return;
    final gen = ++_netGen;
    DirectLink.instance.resumed();
    _refusedAt.clear();
    _brokeOff.clear();
    _tries.clear();
    await Future.wait([
      for (final e in _links.entries.toList())
        () async {
          for (var i = 0; i < 4; i++) {
            if (!_running || gen != _netGen || _links[e.key] != e.value) return;
            // Not linked: it goes on trying by itself, every few seconds.
            if (!e.value.connected) return e.value.kick();
            if (await e.value.relink()) return _placed(e.key);
            await Future<void>.delayed(const Duration(seconds: 2));
          }
        }(),
    ]);
  }

  /// Where the link to PC [pcId] goes now: this network or from outside.
  void _placed(String pcId) {
    final out = _viaOutside[pcId] ?? false;
    Outside.instance.linked(pcId, home: !out);
    Outside.instance.mark(pcId, out);
    if (!out) unawaited(_learnOutside(pcId));
  }

  /// Log lines about outside, each said again only when it changes or after
  /// 10 minutes (the link retries every few seconds).
  final Map<String, (String, DateTime)> _noted = {};

  void _note(String id, String line) {
    final was = _noted[id];
    if (was != null && was.$1 == line && DateTime.now().difference(was.$2) < const Duration(minutes: 10)) return;
    _noted[id] = (line, DateTime.now());
    DiagLog.log('outside', line);
  }
  final Map<String, bool> _viaOutside = {};

  /// At home: ask the PC where it is reached from outside (kept for later).
  Future<void> _learnOutside(String pcId, {bool again = false, int tries = 0}) async {
    final pc = settings.byId(pcId);
    if (pc == null) return;
    try {
      final c = await connectToDesktop(settings, pc, discovered: discovery.found);
      try {
        if (c.outside) return;
        final e = await c.outsideEndpoint((await OutsideCert.load()).$1, ownerKey: await OwnerKey.public());
        _refusedAt.remove(pcId); // certificate handed over again: may try now
        if (e == null) return;
        // A PC just started is met a few seconds later: asked once more
        // before "off" is believed.
        if (e.p2p == null && !again) {
          Timer(const Duration(seconds: 20), () {
            if (_links[pcId]?.connected ?? false) unawaited(_learnOutside(pcId, again: true));
          });
          return;
        }
        final state = e.p2p == null ? 'off' : (e.allowed ? null : 'tick');
        if ((e.p2p != null && e.p2p != pc.p2p) || state != pc.p2pState) {
          pc.p2p = e.p2p ?? pc.p2p;
          pc.p2pState = state;
          await settings.saveDesktop();
          settings.changed();
          DiagLog.log('outside', '${pc.name}: directly from outside: ${state ?? 'known'}');
        }
      } finally {
        c.close();
      }
    } catch (e) {
      DiagLog.log('outside', 'could not ask ${pc.name} for its outside address: ${outsideReason(e)}');
      // Just joined this network, perhaps: asked again, a few times.
      if (tries < 4) {
        Timer(Duration(seconds: const [3, 10, 30, 60][tries]), () {
          if (Outside.instance.home(pcId)) unawaited(_learnOutside(pcId, again: again, tries: tries + 1));
        });
      }
    }
  }

  /// Told over the link where [pc] is met directly, or that it is not (any
  /// more), and whether this phone may ([allowed]; null: not said).
  void _met(PairedDesktop pc, String? address, {bool? allowed}) {
    if (address != null && address.length >= 300) return;
    final state = address == null
        ? 'off'
        : allowed == null
            ? (pc.p2pState == 'off' ? null : pc.p2pState)
            : (allowed ? null : 'tick');
    if ((address == null || address == pc.p2p) && state == pc.p2pState) return;
    pc
      ..p2p = address ?? pc.p2p
      ..p2pState = state;
    unawaited(settings.saveDesktop());
    settings.changed();
    DiagLog.log('outside', '${pc.name}: directly from outside: ${state ?? 'known'} (told)');
  }

  void _onConnected(String pcId, bool up) {
    Outside.instance.linked(pcId, home: up && !(_viaOutside[pcId] ?? false));
    if (up) {
      final out = _viaOutside[pcId] ?? false;
      Outside.instance.mark(pcId, out);
      final pc = settings.byId(pcId), r = _usedRoute[pcId];
      if (out && pc != null && r != null) {
        unawaited(reachedDirectly(settings, pc));
        DiagLog.log('outside', '${pc.name} linked at ${r.label}');
      }
      _tries[pcId] = 0;
      _brokeOff.remove(pcId);
      if (!out) unawaited(_learnOutside(pcId));
    }
    final name = settings.byId(pcId)?.name ?? '';
    final was = discovery.isOnline(pcId);
    discovery.live(pcId, up);
    if (!up) _heard.remove(pcId);
    if (was != up) DiagLog.log('live', '$name ${up ? 'linked' : 'lost'}');
    // A PC found while we are just coming on was already there.
    if (was != up && _running) {
      if (!up) {
        _events.add(PresenceEvent(pcId, name, pc: true, online: false));
      } else if (announceOnline(pcId)) {
        _events.add(PresenceEvent(pcId, name, pc: true, online: true));
      }
    } else if (up) {
      markSeen(pcId);
    }
    // Losing the link to a PC doesn't mean the devices it told us about
    // went away: no notes for them.
    _recompute(quiet: !up);
    notifyListeners();
  }

  void _onMessage(String pcId, LiveMessage m) {
    switch (m.type) {
      case 'hello':
        // Where it is met directly may have changed (also told from afar).
        final met = m.json['p2p'];
        final pc = settings.byId(pcId);
        if (met is String && pc != null) _met(pc, met);
        // A change of "who can see what I sent" made while this PC was off.
        unawaited(VisibilitySync.push(settings, discovery, pcId));
        final f = m.family;
        if (f != null) _family(pcId, f);
        final a = m.access;
        if (a != null) discovery.setAccessAt(pcId, a);
        _heard[pcId] = {for (final d in m.online) d.id: d};
        for (final d in m.online) {
          markSeen(d.id);
        }
        // Who was already on when we connected: shown, not announced.
        _recompute(quiet: true);
        notifyListeners();
        return;
      case 'up':
        final d = m.device;
        if (d == null) break;
        final known = _others.containsKey(d.id);
        (_heard[pcId] ??= {})[d.id] = d;
        // Already online here: it was closed and opened again.
        if (known && !_quiet && d.id != settings.deviceId && settings.byId(d.id) == null) {
          _events.add(PresenceEvent(d.id, d.name, pc: d.isDesktop, online: true, again: true));
        }
      case 'down':
        final id = m.id;
        if (id != null) _heard[pcId]?.remove(id);
      case 'you':
        final f = m.family;
        if (f != null) _family(pcId, f);
        final a = m.access;
        if (a != null) discovery.setAccessAt(pcId, a);
      case 'changed':
        onChanged?.call(pcId);
        _changedLib.add(pcId);
        return;
      case 'lib':
        _changedLib.add(pcId);
        return;
      case 'added':
        _added.add(pcId);
        return;
      case 'met':
        final pc = settings.byId(pcId), met = m.json['p2p'];
        if (pc != null) _met(pc, met is String ? met : null, allowed: m.json['ok'] as bool?);
        return;
      case 'rev':
        unawaited(_connectBack(pcId, m.json['id'] as String?));
        return;
      case 'snap':
        final id = m.id, use = m.json['use'], app = m.json['app'];
        if (id != null && id.length <= 64 && use is String) onSnapAsked?.call(pcId, id, use, app is String && app.length <= 60 ? app : null);
        return;
      case 'snapover':
        if (m.id case final id?) onSnapOver?.call(id);
        return;
      case 'backup':
        onBackupAsked?.call(pcId);
        return;
    }
    _recompute();
    notifyListeners();
  }

  /// Our place at PC [pcId] (family / guest): shown, and remembered (auto-
  /// send only goes to PCs where we are family).
  void _family(String pcId, bool family) {
    discovery.setFamilyAt(pcId, family);
    final d = settings.byId(pcId);
    if (d != null && d.family != family) {
      d.family = family;
      unawaited(settings.saveDesktop());
    }
  }

  /// Everyone the connected PCs see (minus us and our own PCs, which have
  /// their own links); one note per device that came or went.
  void _recompute({bool quiet = false}) {
    final now = <String, OnlineDevice>{};
    for (final e in _heard.entries) {
      for (final d in e.value.values) {
        if (d.id == settings.deviceId || settings.byId(d.id) != null) continue;
        now[d.id] = d;
      }
    }
    if (!quiet && !_quiet) {
      for (final d in now.values) {
        if (!_others.containsKey(d.id) && announceOnline(d.id)) {
          _events.add(PresenceEvent(d.id, d.name, pc: d.isDesktop, online: true));
        }
      }
      for (final d in _others.values) {
        if (!now.containsKey(d.id)) _events.add(PresenceEvent(d.id, d.name, pc: d.isDesktop, online: false));
      }
    }
    _others = now;
    discovery.liveOthers(now.values.toList());
  }
}
