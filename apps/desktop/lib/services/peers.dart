// apps/desktop/lib/services/peers.dart
import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:localroll_core/localroll_core.dart';

import '../server/transfer_server.dart';
import '../ui/format.dart' show formatBytes;
import 'keep_awake.dart';
import 'lan_finder.dart';
import 'library_index.dart';
import 'net_helper.dart' show NetError;
import 'network.dart';
import 'phone_formats.dart';
import 'remote_invite.dart';
import 'tls_identity.dart' show PcOutsideCert;
import 'settings.dart';
import 'temp_files.dart';
import 'way_check.dart';

/// Another LocalRoll PC seen on the network right now.
class FoundPc {
  FoundPc({required this.id, required this.name, required this.hosts, required this.port, this.info});

  final String id;
  String name;
  List<String> hosts;
  int port;
  DeviceInfo? info;
}

/// Finds other LocalRoll PCs (mDNS + a scan of the local network) and keeps
/// track of which paired PCs are reachable.
class PeerDirectory extends ChangeNotifier {
  PeerDirectory({required this.settings, required this.server});

  final AppSettings settings;
  final TransferServer server;

  final Map<String, FoundPc> _scanned = {};

  /// Paired PCs that answered recently: id -> where.
  final Map<String, FoundPc> _reachable = {};
  bool scanning = false;

  /// How many looks round have finished (0: none yet this run).
  int scans = 0;
  Timer? _timer;
  int _users = 0;

  /// PCs seen right now (paired or not), never this one.
  List<FoundPc> get found {
    final all = <String, FoundPc>{..._scanned, ..._reachable};
    all.remove(settings.deviceId);
    return all.values.toList()..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
  }

  /// A paired PC is there: our live link to it is open (closed the moment
  /// it quits). Older PCs without live links: it answered our last check.
  bool isOnline(String id) =>
      (_links[id]?.connected ?? false) || (!_liveCapable.contains(id) && _reachable.containsKey(id));

  // ------------------------------------------------------------ live links

  /// Per paired PC: is this PC in its family group (what we send there goes
  /// straight in) — from its live link; missing = not known (older PC).
  final Map<String, bool> familyAt = {};

  /// Ask PC [id] to make us a family member (its owner says yes or no
  /// there, within 2 minutes) or leave its family group. Returns the
  /// membership now.
  Future<bool> requestMembership(String id, {required bool family}) async {
    final p = settings.peers[id];
    if (p == null) throw const PeerError('not_paired');
    final f = where(id);
    final host = f?.hosts.first ?? p.lastHost ?? (p.hosts.isEmpty ? null : p.hosts.first);
    if (host == null) throw const PeerError('peer_offline');
    LrClient? c;
    try {
      c = await openPeer(settings, p, host, f?.port ?? p.port);
      if (c == null) throw const PeerError('peer_offline');
      final now = await c.membership(family: family);
      familyAt[id] = now;
      notifyListeners();
      return now;
    } on LrHttpError catch (e) {
      throw PeerError(e.status == 404 ? 'old_version' : e.code);
    } on SocketException {
      throw const PeerError('peer_offline');
    } finally {
      c?.close();
    }
  }

  final Map<String, LiveLink> _links = {};

  /// PCs that have accepted a live link at least once (newer versions).
  final Set<String> _liveCapable = {};

  /// This run of LocalRoll (sent with each link).
  final String _session = DateTime.now().microsecondsSinceEpoch.toRadixString(36);

  /// A friend's PC, paused here (beta.250): neither side reaches the other.
  bool _paused(String id) {
    final t = settings.trusted[id];
    return t != null && t.remote && !t.outsideOn;
  }

  /// After pausing or going on: the link follows at once.
  void pausedChanged() {
    _syncLinks();
    notifyListeners();
  }

  /// One link per paired PC; links to PCs no longer paired are closed.
  void _syncLinks() {
    if (_users == 0) return;
    for (final id in _links.keys.toList()) {
      if (!settings.peers.containsKey(id) || _paused(id)) unawaited(_links.remove(id)!.stop());
    }
    for (final p in settings.peers.values) {
      if (_links.containsKey(p.id) || _paused(p.id)) continue;
      final id = p.id;
      final link = LiveLink(
        deviceId: settings.deviceId,
        onMessage: (m) {
          // Are we in its family group? (Its transfers to … no: ours to it.)
          if ((m.type == 'hello' || m.type == 'you') && m.family != null) {
            familyAt[id] = m.family!;
            notifyListeners();
          }
          // Where it is reached directly now (beta.217; only a PC that may
          // be reached from afar anyway).
          final direct = m.json['p2p'];
          final pc = settings.peers[id];
          if (m.type == 'hello' && direct is String && direct.length < 300 && pc != null && pc.remote && pc.p2p != direct) {
            unawaited(settings.update((s) => s.peers[id]?.p2p = direct));
          }
          // It wants to send here and cannot reach us: connect back (beta.213).
          if (m.type == 'rev') unawaited(_connectBack(id, m.json['id'] as String?));
        },
        onConnected: (c) {
          if (c) _liveCapable.add(id);
          final far = _far[id] ?? false;
          if (c && far) {
            // Maybe it is at home after all (just come back): looked for.
            unawaited(lookHome(id));
          } else if (!c && !far && (settings.peers[id]?.remote ?? false)) {
            // Taken out of the house, perhaps: the next try goes far.
            _reachable.remove(id);
          }
          // Linked from afar: tell it our name as it is now (beta.213).
          if (c && (settings.peers[id]?.remote ?? false)) unawaited(_sayName(id));
          notifyListeners();
        },
      )
        ..session = _session
        ..target = () async {
          final pc = settings.peers[id];
          if (pc == null) return null;
          if (pc.remote && (pc.afar || _reachable[id] == null)) {
            // In another home (beta.211), or a home PC not seen at home now
            // (beta.213): through the helper, our certificate shown.
            final r = remoteReach, cert = remoteReach?.cert();
            if (r == null || cert == null || pc.fingerprint == null) return null;
            _far[id] = true;
            return LiveTarget(
              host: RemoteReach.anyHost,
              port: 1,
              token: pc.token,
              secure: true,
              pin: pc.fingerprint,
              clientCert: cert,
              dial: await r.way(p2p: pc.p2p),
            );
          }
          final host = _reachable[id]?.hosts.first ?? pc.lastHost ?? (pc.hosts.isEmpty ? null : pc.hosts.first);
          if (host == null) return null;
          final port = _reachable[id]?.port ?? pc.port;
          _far[id] = false;
          return LiveTarget(host: host, port: port, token: pc.token, secure: pc.fingerprint != null, pin: pc.fingerprint);
        };
      _links[id] = link;
      link.start();
    }
  }

  /// Whether the link to a PC goes (or last went) the way to other homes.
  final Map<String, bool> _far = {};
  final Set<String> _looking = {};

  /// PC [id] is linked as if in another home: found in this one, the link
  /// moves over to its home address (beta.218).
  Future<void> lookHome(String id) async {
    final p = settings.peers[id];
    if (p == null || p.afar || !_looking.add(id)) return;
    try {
      await _checkOne(p).timeout(const Duration(seconds: 12), onTimeout: () {});
      // Not at an address known: asked for in this network (a hotspot never
      // used before, beta.222).
      if (_reachable[id] == null && _users > 0) await _askAround(pairedOnly: true);
    } catch (e) {
      DiagLog.log('net', 'looking for ${p.name}: $e');
    } finally {
      _looking.remove(id);
    }
  }

  Timer? _netTimer;
  String? _netMark;

  /// This PC's addresses changed (another Wi-Fi, a hotspot).
  void Function()? onNetworkChanged;

  /// A network that comes (back) or another one is noticed within seconds:
  /// links are tried at once, not only when the next try is due (up to
  /// 30 s), and paired PCs are looked for in it (beta.219).
  void _watchNetwork() {
    if (_netTimer != null || _users == 0) return;
    unawaited(_lookAgain());
    // From now on, not from the first look 4 s later: a hotspot switched on
    // in between went unnoticed (beta.222).
    unawaited(networkMark().then((m) => _netMark ??= m));
    _netTimer = Timer.periodic(const Duration(seconds: 4), (t) async {
      final now = await networkMark();
      final before = _netMark;
      _netMark = now;
      if (before == null || before == now || now.isEmpty || _users == 0) return;
      DiagLog.log('net', 'the network changed: connecting again');
      onNetworkChanged?.call();
      for (final e in _links.entries) {
        if (e.value.connected) continue;
        // Its address belonged to the network before.
        _reachable.remove(e.key);
        e.value.kick();
      }
      notifyListeners();
      unawaited(_lookAgain());
    });
  }

  int _lookRound = 0;

  /// Paired PCs not linked are looked for now and a few times more (the
  /// other PC may join this network a moment later).
  Future<void> _lookAgain() async {
    final round = ++_lookRound;
    for (final wait in const [2, 6, 15, 40]) {
      await Future<void>.delayed(Duration(seconds: wait));
      if (round != _lookRound || _users == 0) return;
      if (!settings.peers.values.any((p) => !p.afar && !(_links[p.id]?.connected ?? false))) return;
      try {
        await _askAround(pairedOnly: true);
      } catch (e) {
        DiagLog.log('net', 'looking for paired PCs: $e');
      }
    }
  }

  /// Everyone on this network is asked once, and the PC whose hotspot this
  /// is (its address there is always the first one) directly. Paired PCs
  /// found are linked at their new address; others are kept only when the
  /// person is searching ([pairedOnly] false).
  Future<void> _askAround({required bool pairedOnly}) async {
    final ports = <int>{
      LrProtocol.defaultPort,
      if (LrProtocol.fallbackPorts.isNotEmpty) LrProtocol.fallbackPorts.first,
      for (final p in settings.peers.values) p.port,
    };
    final mine = await localIPv4Addresses();
    final spots = <(String, int)>{
      for (final ip in mine.take(2))
        if (ip.startsWith('192.168.') && !ip.endsWith('.1'))
          for (final p in ports) ('${ip.substring(0, ip.lastIndexOf('.'))}.1', p),
    };
    final answers = await LanFinder.ask();
    await Future.wait([for (final (h, p) in {...answers, ...spots}) _probe(h, p, pairedOnly: pairedOnly)]);
    for (final id in _scanned.keys.toList()) {
      final p = settings.peers[id];
      if (p == null || (_links[id]?.connected ?? false) && !(_far[id] ?? false)) continue;
      DiagLog.log('net', '${p.name} found in this network at ${_scanned[id]?.hosts.first}:${_scanned[id]?.port}');
      await _checkOne(p).timeout(const Duration(seconds: 12), onTimeout: () {});
      _links[id]?.kick();
    }
    notifyListeners();
  }

  /// Linked now, and through the way to other homes.
  bool linkedFar(String id) => (_far[id] ?? false) && (_links[id]?.connected ?? false);

  /// It said "I'm leaving".
  void markGone(String id) {
    if (_reachable.remove(id) != null) notifyListeners();
  }

  /// It said "I'm here": look now instead of at the next check, and link up.
  Future<void> checkNow(String id) async {
    final p = settings.peers[id];
    if (p == null) return;
    _syncLinks();
    _links[id]?.kick();
    await _checkOne(p).timeout(const Duration(seconds: 12), onTimeout: () {});
    _links[id]?.kick();
    notifyListeners();
  }

  /// Closing: tell the paired PCs we can reach, so they show us offline at
  /// once. Best effort, short.
  Future<void> sayBye() async {
    await Future.wait([
      // Older PCs only: linked ones see the link close.
      for (final f in _reachable.values.where((f) => !_liveCapable.contains(f.id)).toList())
        () async {
          final p = settings.peers[f.id];
          if (p == null) return;
          LrClient? c;
          try {
            c = await openPeer(settings, p, f.hosts.first, f.port);
            await c?.presence(online: false, timeout: const Duration(milliseconds: 900));
          } catch (_) {
          } finally {
            c?.close();
          }
        }(),
    ]).timeout(const Duration(milliseconds: 1200), onTimeout: () => const []);
  }
  FoundPc? where(String id) => found.where((f) => f.id == id).firstOrNull;

  /// The Send page is open: look actively. Balanced by [release].
  void acquire() {
    _users++;
    if (_users > 1) return;
    // No mDNS browsing on Windows: the plugin resolves services on the
    // window's own thread, which can freeze the whole app. Paired PCs are
    // checked at their known address and others are found by [scan].
    unawaited(checkPaired());
    _syncLinks();
    _watchNetwork();
    // Names, looks and addresses; being online is the live links' job.
    _timer = Timer.periodic(const Duration(seconds: 60), (_) => checkPaired());
  }

  void release() {
    _users = max(0, _users - 1);
    if (_users > 0) return;
    _timer?.cancel();
    _timer = null;
    _netTimer?.cancel();
    _netTimer = null;
    _netMark = null;
    for (final l in _links.values) {
      unawaited(l.stop());
    }
    _links.clear();
  }

  /// Asks each paired PC (last known address first) whether it is there,
  /// and picks up its new name / look / address.
  Future<void> checkPaired() async {
    _syncLinks();
    await Future.wait([
      for (final p in settings.peers.values.toList())
        _checkOne(p).timeout(const Duration(seconds: 12), onTimeout: () {}),
    ]);
    notifyListeners();
  }

  Future<void> _checkOne(PeerPc p) async {
    final m = _scanned[p.id];
    final candidates = <(String, int)>{
      // Just seen there: first, old addresses take 2 s each.
      if (m != null) for (final h in m.hosts) (h, m.port),
      for (final h in p.tryHosts) (h, p.port),
    };
    for (final (host, port) in candidates) {
      final c = LrClient(host: host, port: port);
      try {
        final info = await c.info(timeout: const Duration(seconds: 2));
        if (info.id != p.id) continue;
        _reachable[p.id] = FoundPc(id: p.id, name: info.name, hosts: [host], port: port, info: info);
        // Still paired over there? (It may have unpaired while we were off.)
        if (!await _stillPaired(p, host, port)) return;
        if (p.lastHost != host || p.port != port || p.name != info.name || p.icon != info.icon || p.color != info.color) {
          await settings.update((s) {
            p
              ..lastHost = host
              ..port = port
              ..name = info.name
              ..icon = info.icon
              ..color = info.color
              ..avatar = info.avatar;
            if (!p.hosts.contains(host)) p.hosts = [host, ...p.hosts];
            s.trusted[p.id]?.name = info.name;
          });
        }
        final link = _links[p.id];
        if ((_far[p.id] ?? false) && !p.afar && link != null && link.connected) {
          DiagLog.log('net', '${p.name} is at home: linked there now');
          unawaited(link.relink().then((ok) {
            if (!ok) _far[p.id] = true;
          }));
        }
        return;
      } catch (_) {
      } finally {
        c.close();
      }
    }
    // Gone: forget where it was seen, too.
    if (_reachable.remove(p.id) != null) notifyListeners();
    _scanned.remove(p.id);
  }

  /// False (and the pairing removed here too) when the other PC answers
  /// "not paired" — it disconnected or forgot us while we could not hear it.
  Future<bool> _stillPaired(PeerPc p, String host, int port) async {
    LrClient? c;
    try {
      c = await openPeer(settings, p, host, port);
      if (c == null) return true;
      // "I'm here" (also tells it we are online).
      await c.presence(online: true);
      return true;
    } on LrHttpError catch (e) {
      if (e.status != 401) return true;
      await settings.update((s) {
        s.peers.remove(p.id);
        s.trusted.remove(p.id);
      });
      _reachable.remove(p.id);
      return false;
    } catch (_) {
      return true; // network trouble: decide another time
    } finally {
      c?.close();
    }
  }

  /// Looks for PCs nearby: asks everyone at once, then every address of
  /// this PC's local network on the usual ports. Not the latter in a public
  /// network (hotel, café) unless [insist] (searching once more).
  Future<void> scan({bool insist = false}) async {
    if (scanning) return;
    scanning = true;
    notifyListeners();
    try {
      await _askAround(pairedOnly: false).timeout(const Duration(seconds: 15), onTimeout: () {});
      // The usual port and its first fallback (plus ports paired PCs use):
      // fewer knocks on every address.
      final ports = <int>{
        LrProtocol.defaultPort,
        if (LrProtocol.fallbackPorts.isNotEmpty) LrProtocol.fallbackPorts.first,
        for (final p in settings.peers.values) p.port,
      };
      final all = await localIPv4Addresses();
      final mine = all.toSet();
      // The real network only (virtual adapters are listed last).
      final first = all.firstOrNull ?? '';
      // Someone's own hotspot is small and private, whatever Windows says.
      final hotspot = first.startsWith('192.168.137.') || first.startsWith('172.20.10.');
      final sweep = insist || hotspot || !await onPublicNetwork();
      if (!sweep) DiagLog.log('net', 'public network: not every address is tried');
      final prefixes = {for (final ip in all.take(sweep ? 1 : 0)) ip.substring(0, ip.lastIndexOf('.'))};
      final targets = <(String, int)>[
        for (final pre in prefixes)
          for (var i = 1; i < 255; i++)
            if (!mine.contains('$pre.$i'))
              for (final p in ports) ('$pre.$i', p),
      ];
      // Small batches: no burst a router could take for an attack.
      const batch = 24;
      final until = DateTime.now().add(const Duration(seconds: 25));
      for (var i = 0; i < targets.length && DateTime.now().isBefore(until); i += batch) {
        await Future.wait([
          for (final (h, p) in targets.sublist(i, min(i + batch, targets.length))) _probe(h, p),
        ]).timeout(const Duration(seconds: 6), onTimeout: () => const []);
      }
      await checkPaired().timeout(const Duration(seconds: 15), onTimeout: () {});
    } catch (_) {
    } finally {
      scanning = false;
      scans++;
      notifyListeners();
    }
  }

  Future<void> _probe(String host, int port, {bool pairedOnly = false}) async {
    try {
      final sock = await Socket.connect(host, port, timeout: const Duration(milliseconds: 350));
      sock.destroy();
    } catch (_) {
      return;
    }
    final c = LrClient(host: host, port: port);
    try {
      final info = await c.info(timeout: const Duration(seconds: 2));
      if (info.id == settings.deviceId || !isDesktopPlatform(info.platform)) return;
      if (pairedOnly && !settings.peers.containsKey(info.id)) return;
      _scanned[info.id] = FoundPc(id: info.id, name: info.name, hosts: [host], port: port, info: info);
      notifyListeners();
    } catch (_) {
    } finally {
      c.close();
    }
  }

  /// Tap-to-pair with another PC. One "Allow" there pairs both ways:
  /// we send a token it can use to send back to us.
  /// [onWaiting] gets the three symbols both screens show.
  Future<PeerPc?> pair(
    FoundPc pc, {
    required void Function(List<String> emoji) onWaiting,
    required bool Function() cancelled,
  }) async {
    final back = randomId(40);
    final grant = PeerGrant(
      token: back,
      hosts: await localIPv4Addresses(),
      port: server.port,
      tlsPort: settings.tlsFingerprint == null ? null : server.port,
      fingerprint: settings.tlsFingerprint,
    );
    Object? lastError;
    for (final host in pc.hosts) {
      LrClient? c;
      try {
        // Does it speak HTTPS? Then ask over HTTPS and bind the symbols to
        // the certificate we see (someone in between would change them).
        final probe = LrClient(host: host, port: pc.port);
        final DeviceInfo info;
        try {
          info = await probe.info();
        } finally {
          probe.close();
        }
        // Pairing only over HTTPS: an older PC without it must be updated
        // (our token would otherwise cross the Wi‑Fi readable).
        if (info.fingerprint == null || settings.tlsFingerprint == null) throw const PeerError('upgrade_required');
        final first = LrClient(host: host, port: info.tlsPort ?? pc.port, secure: true);
        c = first;
        final nonce = PairingNonce.make();
        var st = await first.requestApproval(settings.deviceInfo, peer: grant, seal: PairingNonce.seal(nonce));
        final seen = first.secure ? first.seenFingerprint : null;
        if (first.secure && seen == null) throw const PeerError('cannot_reach');
        final theirs = st.nonce;
        if (!PairingNonce.good(theirs)) throw const PeerError('pair_old');
        // From now on only that certificate.
        if (seen != null) {
          first.close();
          c = LrClient(host: host, port: info.tlsPort ?? pc.port, secure: true, pin: seen);
        }
        st = await c.approvalStatus(st.requestId, open: nonce);
        onWaiting(pairingEmoji(st.requestId, fingerprint: seen, asking: nonce, asked: theirs!));
        final until = DateTime.now().add(LrProtocol.pairApprovalTimeout + const Duration(seconds: 5));
        while (st.status == PairApprovalStatus.pending) {
          if (cancelled()) return null;
          if (DateTime.now().isAfter(until)) throw const PeerError('pair_expired');
          await Future<void>.delayed(const Duration(seconds: 1));
          st = await c.approvalStatus(st.requestId);
        }
        if (st.status == PairApprovalStatus.denied) throw const PeerError('pair_denied');
        if (st.status != PairApprovalStatus.approved || st.token == null || st.desktop == null) {
          throw const PeerError('pair_expired');
        }
        final d = st.desktop!;
        final peer = PeerPc(
          id: d.id,
          name: d.name,
          hosts: pc.hosts,
          port: pc.port,
          token: st.token!,
          pairedMs: DateTime.now().millisecondsSinceEpoch,
          lastHost: host,
          icon: d.icon,
          color: d.color,
          avatar: d.avatar,
          fingerprint: seen,
        );
        await settings.update((s) {
          s.peers[d.id] = peer;
          // The other PC sends to us with the token we gave it.
          s.trusted[d.id] = TrustedDevice(
            id: d.id,
            name: d.name,
            platform: d.platform,
            token: back,
            pairedMs: DateTime.now().millisecondsSinceEpoch,
            // It will send to us over HTTPS (it got our certificate above).
            secure: seen != null && settings.tlsFingerprint != null,
          );
        });
        _reachable[d.id] = FoundPc(id: d.id, name: d.name, hosts: [host], port: pc.port, info: d);
        notifyListeners();
        return peer;
      } on PeerError {
        rethrow;
      } on LrHttpError catch (e) {
        throw PeerError(e.code);
      } catch (e) {
        lastError = e;
      } finally {
        c?.close();
      }
    }
    throw PeerError('cannot_reach', '$lastError');
  }

  /// Over the link to [pcId] (from afar) it asked us to connect back
  /// (beta.213): a connection to its public address, handed over there,
  /// is joined to our own outside entry — its TLS ends here, checked like
  /// any connection from outside (its certificate, files only).
  Future<void> _connectBack(String pcId, String? rid) async {
    final pc = settings.peers[pcId];
    final r = remoteReach, cert = remoteReach?.cert();
    if (pc == null || rid == null || r == null || cert == null || !pc.remote || pc.fingerprint == null) return;
    final entry = await server.openOutside();
    if (entry == null) return;
    final Future<Socket> Function(String, int) dial;
    try {
      dial = await r.way(p2p: pc.p2p);
    } catch (e) {
      DiagLog.log('send', 'connect back to ${pc.name}: ${'$e'.split('\n').first}');
      return;
    }
    final http = lrHttpClient(pin: pc.fingerprint, clientCert: cert, dial: dial);
    try {
      final req = await http
          .postUrl(Uri(scheme: 'https', host: RemoteReach.anyHost, port: 1, path: LrProtocol.pathReverse, queryParameters: {'id': rid}))
          .timeout(const Duration(seconds: 12));
      req.headers
        ..set(LrProtocol.headerDeviceId, settings.deviceId)
        ..set(LrProtocol.headerToken, pc.token)
        ..set(HttpHeaders.connectionHeader, 'Upgrade')
        ..set(HttpHeaders.upgradeHeader, 'keepnear-reverse');
      req.contentLength = 0;
      final res = await req.close().timeout(const Duration(seconds: 12));
      if (res.statusCode != HttpStatus.switchingProtocols) {
        await res.drain<void>();
        DiagLog.log('send', 'connect back to ${pc.name}: ${res.statusCode}');
        return;
      }
      final up = await res.detachSocket();
      final local = await Socket.connect(InternetAddress.loopbackIPv4, entry, timeout: const Duration(seconds: 3));
      local.add(ascii.encode('KN p2p:${pc.id.replaceAll(RegExp('[^A-Za-z0-9-]'), '')}\n'));
      await joinSockets(up, local);
    } catch (e) {
      DiagLog.log('send', 'connect back to ${pc.name}: ${'$e'.split('\n').first}');
    } finally {
      http.close();
    }
  }

  /// Linked from afar: our name as it is now, to it (and its, to us).
  Future<void> _sayName(String pcId) async {
    final pc = settings.peers[pcId];
    if (pc == null || settings.trusted[pcId]?.remote == true) return;
    try {
      final c = await openRemote(settings, pc);
      if (c == null) return;
      try {
        await c.presence(online: true, name: settings.deviceName);
      } finally {
        c.close();
      }
    } catch (_) {}
  }

  /// Pairs with a PC in another home by its invitation code (beta.211):
  /// connects to its public address through the network helper (its
  /// certificate checked against the code), asks with the code's secret and
  /// this PC's certificate, and waits for "Allow" there. [onWaiting] gets the
  /// three symbols both screens show.
  Future<PeerPc?> joinRemote(
    String code, {
    required void Function(List<String> emoji, String name) onWaiting,
    required bool Function() cancelled,
  }) async {
    final inv = RemoteInviteCode.parse(code);
    if (inv == null) throw const PeerError('invite_bad');
    if (inv.id == settings.deviceId) throw const PeerError('invite_own');
    final r = remoteReach;
    var cert = r?.cert();
    if (r != null && cert == null) {
      // Still being made (first start of beta.212): wait for it.
      try {
        cert = await PcOutsideCert.load(settings.dataDir);
      } catch (_) {}
    }
    if (r == null || cert == null) throw const PeerError('upgrade_required');
    final grant = PeerGrant(
      token: randomId(40),
      hosts: const [],
      port: 0,
      fingerprint: settings.tlsFingerprint,
      invite: inv.secret,
      cert: cert.$1,
    );
    final Future<Socket> Function(String, int) dial;
    try {
      dial = await r.way(p2p: inv.p2p, patient: true);
    } on NetError catch (e) {
      throw PeerError(switch (e.message) {
        'helper_old' => 'helper_old',
        'off' => 'helper_off',
        _ => e.message.contains('no direct way') ? 'no_direct' : 'cannot_reach',
      }, e.message);
    }
    final c = LrClient(host: RemoteReach.anyHost, port: 1, secure: true, pin: inv.fingerprint, dial: dial);
    try {
      final nonce = PairingNonce.make();
      // Paired with it at home: the sign-in it gave this PC proves that
      // (the certificate from the code is checked, so only it sees this).
      final had = settings.peers[inv.id];
      var st = await c.requestApproval(settings.deviceInfo,
          peer: grant, seal: PairingNonce.seal(nonce), known: had != null && !had.afar && had.token.isNotEmpty ? had.token : null);
      final theirs = st.nonce;
      if (!PairingNonce.good(theirs)) throw const PeerError('pair_old');
      st = await c.approvalStatus(st.requestId, open: nonce);
      onWaiting(pairingEmoji(st.requestId, fingerprint: inv.fingerprint, asking: nonce, asked: theirs!), inv.name);
      DiagLog.log('pair', 'asked ${inv.name} from afar');
      final until = DateTime.now().add(LrProtocol.pairApprovalTimeout + const Duration(seconds: 5));
      while (st.status == PairApprovalStatus.pending) {
        if (cancelled()) return null;
        if (DateTime.now().isAfter(until)) throw const PeerError('pair_expired');
        await Future<void>.delayed(const Duration(seconds: 2));
        st = await c.approvalStatus(st.requestId);
      }
      if (st.status == PairApprovalStatus.denied) throw const PeerError('pair_denied');
      if (st.status != PairApprovalStatus.approved || st.token == null || st.desktop == null) {
        throw const PeerError('pair_expired');
      }
      final d = st.desktop!;
      if (d.id != inv.id) throw const PeerError('cert_changed');
      final known = settings.peers[d.id];
      final PeerPc peer;
      if (known != null) {
        // Paired at home already (a laptop taken out, beta.213): it keeps
        // its home addresses and gets the outside one too.
        if (known.fingerprint != null && known.fingerprint != inv.fingerprint) throw const PeerError('cert_changed');
        peer = known;
      } else {
        peer = PeerPc(
          id: d.id,
          name: d.name,
          hosts: const [],
          port: 0,
          token: st.token!,
          pairedMs: DateTime.now().millisecondsSinceEpoch,
          icon: d.icon,
          color: d.color,
          avatar: d.avatar,
          fingerprint: inv.fingerprint,
        );
      }
      await settings.update((s) {
        peer
          ..p2p = inv.p2p
          ..token = st.token!
          ..fingerprint = inv.fingerprint;
        s.peers[d.id] = peer;
        // It may connect back through our link (it sends to us that way,
        // beta.213): its certificate, its sign-in (the one we gave it).
        final t = s.trusted[d.id];
        if (t != null) {
          t
            ..outsideCert = st.cert ?? t.outsideCert
            ..outsideOn = true
            ..setToken(grant.token);
        } else {
          s.trusted[d.id] = TrustedDevice(
            id: d.id,
            name: d.name,
            platform: d.platform,
            token: grant.token,
            pairedMs: DateTime.now().millisecondsSinceEpoch,
            secure: true,
            familyMember: false,
            access: LibraryAccess.none,
            outsideCert: st.cert,
            remote: true,
          );
        }
      });
      unawaited(server.outsideChanged());
      DiagLog.log('pair', 'paired with ${d.name} from afar');
      _syncLinks();
      notifyListeners();
      return peer;
    } on PeerError {
      rethrow;
    } on LrHttpError catch (e) {
      throw PeerError(e.code);
    } on NetError catch (e) {
      throw PeerError(e.message == 'helper_old' ? 'helper_old' : 'helper_off', e.message);
    } catch (e) {
      throw PeerError(r.notDirect(inv.p2p) ? 'no_direct' : 'cannot_reach', '$e');
    } finally {
      c.close();
    }
  }

  /// Unpair a PC on both sides (the other side is told if it is reachable;
  /// if not, it finds out the next time it tries). [hide]: "Forget" — also
  /// stop listing it under "Nearby".
  Future<void> forget(PeerPc p, {bool hide = false}) async {
    final at = where(p.id);
    // Here at once (beta.250: only after trying to tell the other side,
    // which can take a while when it is off).
    await settings.update((s) {
      s.peers.remove(p.id);
      s.trusted.remove(p.id);
      if (hide) s.hiddenPeers.add(p.id);
    });
    _reachable.remove(p.id);
    _syncLinks();
    notifyListeners();
    unawaited(_tellForgotten(p, at));
  }

  Future<void> _tellForgotten(PeerPc p, FoundPc? at) async {
    // In another home: told through the helper (host / port unused there).
    for (final host in p.afar ? {''} : {...?at?.hosts, ...p.tryHosts}) {
      LrClient? c;
      try {
        c = await openPeer(settings, p, host, at?.port ?? p.port);
        await c?.unpair();
        if (c != null) break;
      } catch (_) {
      } finally {
        c?.close();
      }
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }
}

/// A stable error code for the UI ('pair_denied', 'not_paired', …).
class PeerError implements Exception {
  const PeerError(this.code, [this.detail]);

  final String code;
  final String? detail;

  @override
  String toString() => detail == null ? code : '$code: $detail';
}

/// How this PC reaches PCs in other homes (beta.211; set by AppServices):
/// connections opened by the network helper, this PC's certificate shown.
class RemoteReach {
  const RemoteReach({required this.way, required this.notDirect, required this.cert, required this.reverse, required this.linked, this.linkedFar});

  /// Stands in for the address where there is none ([way] knows where to).
  static const String anyHost = 'afar.keepnear';

  /// Finds the direct way there (beta.217) and gives what opens connections.
  final Future<Future<Socket> Function(String host, int port)> Function({String? p2p, bool patient}) way;

  /// The last direct try found the PC, but the networks let nothing through.
  final bool Function(String? p2p) notDirect;
  final (String, String)? Function() cert;

  /// A PC in another home without an open port (beta.213): a connection it
  /// opens back to us when asked over its link here, and whether it has one.
  final Future<Socket> Function(String deviceId) reverse;
  final bool Function(String deviceId) linked;

  /// Its link here comes from another network.
  final bool Function(String deviceId)? linkedFar;
}

RemoteReach? remoteReach;

/// A client for PC [p] in another home (directly), or null if another PC
/// answers there.
Future<LrClient?> openRemote(AppSettings settings, PeerPc p, {Duration timeout = const Duration(seconds: 12)}) async {
  final r = remoteReach, cert = remoteReach?.cert(), pin = p.fingerprint;
  if (r == null || cert == null || pin == null || !p.remote) throw const PeerError('peer_offline');
  final dial = await r.way(p2p: p.p2p);
  final c = LrClient(
    host: RemoteReach.anyHost,
    port: 1,
    secure: true,
    pin: pin,
    deviceId: settings.deviceId,
    token: p.token,
    clientCert: cert,
    dial: dial,
  );
  try {
    final info = await c.info(timeout: timeout);
    if (info.id != p.id) {
      c.close();
      return null;
    }
    // Renamed over there (beta.213): shown here too.
    // (A friend's PC is called what this PC's user calls it, beta.250.)
    if (info.name.isNotEmpty && info.name != p.name && settings.trusted[p.id]?.remote != true) {
      await settings.update((s) {
        p.name = info.name;
        s.trusted[p.id]?.name = info.name;
      });
    }
    return c;
  } catch (_) {
    c.close();
    rethrow;
  }
}

/// A client for PC [p] in another home that has no open port (beta.213):
/// each connection is one it opens back to us when asked over its link;
/// this PC's own TLS (its outside certificate, [p]'s pinned) runs on top.
Future<LrClient?> openBack(AppSettings settings, PeerPc p) async {
  final r = remoteReach, cert = remoteReach?.cert(), pin = p.fingerprint;
  if (r == null || cert == null || pin == null || !r.linked(p.id)) return null;
  final c = LrClient(
    host: 'back.keepnear',
    port: 1,
    secure: true,
    pin: pin,
    deviceId: settings.deviceId,
    token: p.token,
    clientCert: cert,
    dial: (_, _) => r.reverse(p.id),
  );
  try {
    final info = await c.info(timeout: const Duration(seconds: 20));
    if (info.id != p.id) {
      c.close();
      return null;
    }
    return c;
  } catch (_) {
    c.close();
    rethrow;
  }
}

/// An authenticated client for a paired PC at [host]:[port], or null if
/// another (or no) LocalRoll answers there.
///
/// * Paired with HTTPS: only its pinned certificate is accepted; a different
///   one means it was reinstalled (or someone is in between): 'cert_changed'.
/// * Paired before encryption and it now offers HTTPS: move over once (new
///   token over HTTPS, the old one stops working), then pin.
/// * It has no HTTPS yet (older version): plain HTTP as before.
Future<LrClient?> openPeer(AppSettings settings, PeerPc p, String host, int port) async {
  if (p.remote && (host.isEmpty || p.hosts.isEmpty)) return openRemote(settings, p);
  final probe = LrClient(host: host, port: port);
  final DeviceInfo info;
  try {
    info = await probe.info(timeout: const Duration(seconds: 3));
  } finally {
    probe.close();
  }
  if (info.id != p.id) return null;
  final tlsPort = info.tlsPort ?? port;
  final pinned = p.fingerprint;
  if (pinned != null) {
    if (info.fingerprint != null && info.fingerprint != pinned) throw const PeerError('cert_changed');
    return LrClient(host: host, port: tlsPort, secure: true, pin: pinned, deviceId: settings.deviceId, token: p.token);
  }
  final offered = info.fingerprint;
  if (offered == null) return LrClient(host: host, port: port, deviceId: settings.deviceId, token: p.token);
  final up = LrClient(host: host, port: tlsPort, secure: true, pin: offered, deviceId: settings.deviceId, token: p.token);
  final String token;
  try {
    token = await up.upgrade();
  } finally {
    up.close();
  }
  await settings.update((_) {
    p
      ..token = token
      ..fingerprint = offered;
  });
  return LrClient(host: host, port: tlsPort, secure: true, pin: offered, deviceId: settings.deviceId, token: token);
}

// ------------------------------------------------------------------ sending

/// One file to send to another PC.
class SendFile {
  SendFile({
    required this.path,
    required this.name,
    required this.assetId,
    required this.kind,
    required this.createdMs,
    required this.modifiedMs,
    required this.size,
    this.target,
    this.relPath,
    this.private = false,
  });

  final String path;
  final String name;
  final String assetId;
  final MediaKind kind;
  final int createdMs;
  final int modifiedMs;
  final int size;
  final String? target;
  final String? relPath;
  final bool private;

  Map<String, dynamic> toJson() => {
        'path': path,
        'name': name,
        'assetId': assetId,
        'kind': kind.name,
        'createdMs': createdMs,
        'modifiedMs': modifiedMs,
        'size': size,
        if (target != null) 'target': target,
        if (relPath != null) 'relPath': relPath,
        if (private) 'private': true,
      };

  static SendFile? fromJson(Object? j) {
    if (j is! Map) return null;
    try {
      return SendFile(
        path: j['path'] as String,
        name: j['name'] as String,
        assetId: j['assetId'] as String,
        kind: MediaKind.values.firstWhere((k) => k.name == j['kind'], orElse: () => MediaKind.other),
        createdMs: (j['createdMs'] as num).toInt(),
        modifiedMs: (j['modifiedMs'] as num).toInt(),
        size: (j['size'] as num).toInt(),
        target: j['target'] as String?,
        relPath: j['relPath'] as String?,
        private: j['private'] == true,
      );
    } catch (_) {
      return null;
    }
  }

  FileOffer offer(String id) => FileOffer(
        id: id,
        assetId: assetId,
        name: name,
        kind: kind,
        createdMs: createdMs,
        modifiedMs: modifiedMs,
        size: size,
        private: private,
        target: target,
        relPath: relPath,
      );

  /// The same file under the name (and size) it has now.
  SendFile nowAt(String at, FileStat st) {
    final now = at.split(Platform.pathSeparator).last;
    final mtime = st.modified.millisecondsSinceEpoch;
    final same = at == path;
    return SendFile(
      path: at,
      name: same ? name : now,
      assetId: assetId.startsWith('file:') ? 'file:${shortKey('${File(at).absolute.path}|${st.size}|$mtime')}' : assetId,
      kind: kind,
      createdMs: createdMs,
      modifiedMs: mtime,
      size: st.size,
      target: target,
      relPath: same || relPath == null ? relPath : [...relPath!.split('/').take(relPath!.split('/').length - 1), now].join('/'),
      private: private,
    );
  }

  /// Ordinary file (or a file inside a chosen folder): arrives as a file.
  /// [toLibrary]: a single photo or video lands in the other PC's library
  /// (by its file date) instead of the "Received files" folder.
  static SendFile? plain(File f, String relPath, {bool toLibrary = false}) {
    try {
      final st = f.statSync();
      if (st.type != FileSystemEntityType.file) return null;
      final name = relPath.split('/').last;
      final mtime = st.modified.millisecondsSinceEpoch;
      return SendFile(
        path: f.path,
        name: name,
        assetId: 'file:${shortKey('${f.absolute.path}|${st.size}|$mtime')}',
        kind: MediaKind.fromName(name),
        createdMs: mtime,
        modifiedMs: mtime,
        size: st.size,
        target: toLibrary ? null : LrProtocol.targetFiles,
        relPath: toLibrary ? null : relPath,
      );
    } catch (_) {
      return null;
    }
  }

  /// A library item: lands in the other PC's library, by capture date.
  static SendFile? fromLibrary(LibraryIndex lib, MediaItem i) {
    final f = File(lib.absPath(i));
    try {
      final st = f.statSync();
      if (st.type != FileSystemEntityType.file) return null;
      // Same id every time, so sending again is recognised as a duplicate;
      // a Live Photo video keeps the '#live' ending of its photo's id.
      final id = i.assetId != null
          ? 'o:${i.deviceId ?? ''}|${i.assetId}'
          : i.sha256 != null
              ? 'h:${i.sha256}'
              : 'p:${shortKey('${i.relPath}|${i.size}')}';
      return SendFile(
        path: f.path,
        name: i.name,
        assetId: id,
        kind: i.kind,
        createdMs: i.captureMs,
        modifiedMs: st.modified.millisecondsSinceEpoch,
        size: st.size,
        private: i.private,
      );
    } catch (_) {
      return null;
    }
  }
}

/// Every file inside [dir] (sub-folders included), as "<folder>/<path>".
Future<List<SendFile>> filesInFolder(String dir) async {
  final root = Directory(dir);
  final sep = Platform.pathSeparator;
  final top = root.absolute.path.replaceAll(RegExp(r'[\\/]+$'), '');
  final base = top.split(sep).last;
  final out = <SendFile>[];
  await for (final e in root.list(recursive: true, followLinks: false)) {
    if (e is! File) continue;
    final name = e.path.split(sep).last;
    // Windows housekeeping files, Office locks, temporary files.
    if (isTempFileName(name)) continue;
    final rel = e.absolute.path.substring(top.length + 1).replaceAll(sep, '/');
    final f = SendFile.plain(e, '$base/$rel');
    if (f != null) out.add(f);
  }
  return out;
}

/// [held]: the other device is not online; starts by itself when it is
/// (kept across restarts; cancelled after [PeerSender.holdFor]).
enum SendJobState { waiting, held, converting, connecting, sending, done, failed, cancelled }

class SendJob {
  /// What did not go, and why (beta.232: said by name).
  final List<({SendFile file, String code})> failures = [];

  /// How much of what is counted in [sentFiles] there is.
  int arrivedBytes = 0;

  /// Converted for this transfer only → what it was made from.
  final Map<SendFile, SendFile> _madeFrom = {};

  void _failed(SendFile f, String code) {
    failedFiles++;
    error = code;
    failures.add((file: _madeFrom[f] ?? f, code: code));
  }

  SendJob(this.peer, this.files, this.title, {this.toPhone = false, this.convert = false, this.platform = '', String? id})
      : id = id ?? randomId(10),
        totalBytes = files.fold(0, (a, f) => a + f.size);

  /// To a phone: turn what its photo app can't take into formats it can
  /// (see PhoneFormatter). [platform]: 'ios' / 'android'.
  final bool convert;
  final String platform;

  /// While converting: how many done, of how many, and the current one.
  int convertDone = 0;
  int convertTotal = 0;
  double convertProgress = 0;

  /// Videos are re-encoded on the graphics chip (fast).
  bool convertHw = false;

  final String id;
  PeerPc peer;

  /// Since when it waits for the other device to come online.
  DateTime? heldSince;

  /// Not finished when Keepnear (or the PC) went off: goes on by itself
  /// (beta.235).
  bool fromBefore = false;

  /// Waiting although the device is seen online: it can't be reached
  /// (most often its firewall).
  bool blocked = false;

  /// Waiting for a phone that is away and cannot be sent to there.
  bool away = false;

  /// Blocked: tried again quietly (no transfer shown) after a growing
  /// pause — 30 s, 1, 2, then every 5 minutes.
  int tries = 0;
  DateTime? nextTry;
  bool _probing = false;

  /// Files deleted or changed while it waited: left out.
  int goneFiles = 0;

  /// To a phone (it asks its owner first; address and certificate come
  /// from its live link — see [PhoneEndpoint]).
  final bool toPhone;
  List<SendFile> files;

  /// What was sent ("3 files", "Trip", "12 photos").
  final String title;
  int totalBytes;

  SendJobState state = SendJobState.waiting;
  int sentFiles = 0;
  int skippedFiles = 0;
  int failedFiles = 0;
  int sentBytes = 0;
  String? current;
  String? error;

  /// Declined with a reason (what the other side typed).
  String? reason;
  DateTime? started;
  DateTime? finished;
  bool _cancel = false;

  /// Stopped by "Pause" (cancelled, to be sent again by "Resume": what
  /// already arrived is skipped).
  bool paused = false;

  int get processed => sentFiles + skippedFiles + failedFiles;
  bool get active => state == SendJobState.converting || state == SendJobState.connecting || state == SendJobState.sending;

  /// Still has something to send, and no person stopped it.
  bool get unfinished => !over && !_cancel;
  bool get over => state == SendJobState.done || state == SendJobState.failed || state == SendJobState.cancelled;

  /// The line broke in the middle (since when): it goes on by itself when
  /// the other device is back (beta.220: said, the card used to vanish).
  DateTime? brokenAt;

  /// Went on after that: when, and from how much (0…1).
  DateTime? resumedAt;
  double resumedFrom = 0;

  /// Of [sentBytes]: what was already over there when this run began.
  int hadBytes = 0;

  /// Still worth a card in the corner.
  bool get brokenNow => brokenAt != null && DateTime.now().difference(brokenAt!) < const Duration(minutes: 15);
  bool get justResumed => resumedAt != null && DateTime.now().difference(resumedAt!) < const Duration(seconds: 8);

  /// How much is sent at a time: little, so the amount shown (what has
  /// really arrived) moves on a slow line too and a break costs little
  /// (beta.220) — but never so little that it costs speed (beta.222).
  final PieceSize _piece = PieceSize(most: LrProtocol.chunkSize);
  final RecentSpeed _recent = RecentSpeed();
  DateTime? _slowSaid;

  /// Slower than a home network should be: where (looked for by itself,
  /// beta.234), and how long each PC took to its router.
  SlowAt? slowWhere;
  int? slowHere, slowThere;
  bool slowWifi = true;

  /// Being looked for now.
  bool looking = false;
  DateTime? _looked;
  _Line? _line;

  /// Of the time since [_since]: reading and counting here / waiting for
  /// the other PC's answer (for the log).
  final Stopwatch _reading = Stopwatch(), _answers = Stopwatch(), _since = Stopwatch();

  /// Which way it goes now (for the log).
  String? way;

  /// Files that arrived or were compared in this run of the job: not read
  /// again after every short break of the line.
  final Set<String> _sure = {};

  /// Files on their way now (small ones: several), and how far each is.
  final Map<String, int> _going = {};

  /// File [id] is over there up to [at].
  void _reached(String id, int at) {
    sentBytes += at - (_going[id] ?? 0);
    _going[id] = at;
  }

  void _broke() {
    _recent.clear();
    brokenAt ??= DateTime.now();
    resumedAt = null;
  }

  void _goesOn() {
    if (brokenAt == null) return;
    brokenAt = null;
    resumedAt = DateTime.now();
    resumedFrom = fraction;
  }

  /// All of a big file is over there; both PCs read it once more to be
  /// sure it is the same (beta.219: said, it looked stuck).
  bool checking = false;

  double get fraction => totalBytes == 0 ? (files.isEmpty ? 1 : processed / files.length) : (sentBytes / totalBytes).clamp(0, 1);

  /// Bytes per second: now (the last seconds, beta.222); of the whole
  /// transfer when it is over or has only just begun.
  double get speed => (over ? null : _recent.value) ?? average;

  /// Bytes per second since the start.
  double get average {
    final s = started;
    if (s == null || sentBytes <= hadBytes) return 0;
    final secs = (finished ?? DateTime.now()).difference(s).inMilliseconds / 1000;
    return secs <= 0 ? 0 : (sentBytes - hadBytes) / secs;
  }

  /// Hardly anything gets through, but it goes on: said, or it looks stuck.
  bool get slow {
    if (state != SendJobState.sending || checking || brokenAt != null) return false;
    final v = _recent.value;
    return v != null && v < 200 * 1024 && totalBytes - sentBytes > 1024 * 1024 && DateTime.now().difference(started ?? DateTime.now()) > const Duration(seconds: 10);
  }
}

/// The connection a transfer goes over; another one when a nearer way is
/// found in the middle (beta.222).
class _Line {
  _Line(this.client);

  LrClient client;
  LrClient? found;
  bool looking = false;
  bool over = false;
  DateTime looked = DateTime.now();

  String get way => client.dial == null ? 'in this network (${client.host})' : 'from afar';
}

/// Sends files to paired PCs, one job at a time to each, with resume: an interrupted
/// file continues from what the other PC already has.
class PeerSender extends ChangeNotifier {
  PeerSender({required this.settings, required this.peers}) {
    // Often: a phone tells where it receives a moment after it is online,
    // and this is only a look at what is in memory (no network).
    _check = Timer.periodic(const Duration(seconds: 5), (_) => _checkHeld());
  }

  /// How long a transfer waits for its device to come online.
  static const Duration holdFor = Duration(days: 7);

  /// Is this device online now (set by AppServices).
  bool Function(String id)? isOnline;

  Timer? _check;

  final AppSettings settings;
  final PeerDirectory peers;

  final List<SendJob> jobs = [];

  /// Devices being sent to now: one transfer to each at a time, to a few
  /// devices at once (beta.229: a slow one no longer holds up the others).
  final Set<String> _busy = {};
  static const int devicesAtOnce = 3;
  DateTime _lastNotify = DateTime.fromMillisecondsSinceEpoch(0);

  bool get busy => jobs.any((j) => j.active || j.state == SendJobState.waiting);

  /// Where a phone receives now, as a send target (set by AppServices).
  PeerPc? Function(String id)? phoneTarget;

  /// Converts for phones (set by AppServices).
  PhoneFormatter? formatter;

  SendJob add(PeerPc peer, List<SendFile> files, String title,
      {bool toPhone = false, bool convert = false, String platform = '', String? id}) {
    final j = SendJob(peer, files, title, toPhone: toPhone, convert: convert, platform: platform, id: id);
    // Not online: waits for it (nothing is copied; the files stay where they are).
    if (!(isOnline?.call(peer.id) ?? true)) _hold(j);
    jobs.insert(0, j);
    while (jobs.length > 50 && jobs.last.over && !jobs.last.paused) {
      jobs.removeLast();
    }
    notifyListeners();
    unawaited(_saveHeld());
    unawaited(_pump());
    return j;
  }

  /// Is phone [id] away, linked, but not able to receive there (beta.223)?
  bool Function(String id)? stuckAway;

  void _hold(SendJob j, {bool tried = false}) {
    j.away = j.toPhone && (stuckAway?.call(j.peer.id) ?? false);
    // (Never got going: simply waits, as before.)
    if (tried && j.sentBytes > 0) j._broke();
    j
      ..state = SendJobState.held
      ..heldSince ??= DateTime.now()
      ..blocked = tried && (isOnline?.call(j.peer.id) ?? false)
      ..error = null;
    if (j.blocked) _later(j);
  }

  static const List<Duration> _pauses = [
    Duration(seconds: 30),
    Duration(minutes: 1),
    Duration(minutes: 2),
    Duration(minutes: 5),
  ];

  void _later(SendJob j) {
    j.nextTry = DateTime.now().add(_pauses[min(j.tries, _pauses.length - 1)]);
    j.tries++;
  }

  /// "Reconnect" (transfer records): a quiet try now.
  void retryNow(SendJob j) {
    if (j.state != SendJobState.held) return;
    j.nextTry = null;
    unawaited(_probe(j));
  }

  /// Seen online but not reachable: knocked on quietly first; only when it
  /// answers does the transfer start (and show).
  Future<void> _probe(SendJob j) async {
    if (j._probing) return;
    j._probing = true;
    LrClient? c;
    try {
      c = await _connect(j.peer);
    } catch (_) {}
    j._probing = false;
    if (j.state != SendJobState.held) {
      c?.close();
      return;
    }
    if (c == null) {
      _later(j);
      notifyListeners();
      return;
    }
    c.close();
    j
      ..blocked = false
      ..tries = 0
      ..nextTry = null
      ..state = SendJobState.waiting;
    DiagLog.log('send', '${j.peer.name} answers again: sending');
    notifyListeners();
    unawaited(_pump());
  }

  void cancel(SendJob j) {
    j._cancel = true;
    if (j.state == SendJobState.waiting || j.state == SendJobState.held) {
      j.state = SendJobState.cancelled;
      j.finished = DateTime.now();
    }
    notifyListeners();
    unawaited(_saveHeld());
  }

  /// [id] came online: what waits for it starts. [justCame]: it has just come
  /// online (not a periodic look) — a blocked job is knocked on at once.
  void online(String id, {bool justCame = false}) {
    var any = false;
    final now = DateTime.now();
    for (final j in jobs) {
      if (j.state != SendJobState.held || j.peer.id != id) continue;
      if (j.blocked) {
        // Couldn't be reached last time: quietly, when due.
        if (justCame || j.nextTry == null || now.isAfter(j.nextTry!)) unawaited(_probe(j));
        continue;
      }
      final fresh = j.toPhone ? phoneTarget?.call(id) : settings.peers[id];
      // A phone that has not said yet where it receives: a few seconds
      // more ([_checkHeld] looks again).
      if (j.toPhone && fresh == null) continue;
      if (fresh != null) j.peer = fresh;
      j.state = SendJobState.waiting;
      any = true;
    }
    if (!any) return;
    DiagLog.log('send', '${deviceName(id)} is online: sending what waited for it');
    notifyListeners();
    unawaited(_saveHeld());
    unawaited(_pump());
  }

  String deviceName(String id) => settings.peers[id]?.name ?? settings.trusted[id]?.name ?? id;

  /// Every few seconds: online again (missed the moment)? Waited too long?
  void _checkHeld() {
    final now = DateTime.now();
    var changed = false;
    for (final j in jobs) {
      if (j.state != SendJobState.held) continue;
      final since = j.heldSince ?? now;
      final away = j.toPhone && (stuckAway?.call(j.peer.id) ?? false);
      if (away != j.away) {
        j.away = away;
        changed = true;
      }
      if (now.difference(since) > holdFor) {
        j
          ..state = SendJobState.failed
          ..error = 'expired'
          ..finished = now;
        DiagLog.log('send', 'to ${j.peer.name}: waited ${holdFor.inDays} days, cancelled');
        changed = true;
      } else if (isOnline?.call(j.peer.id) ?? false) {
        online(j.peer.id);
      }
    }
    if (changed) {
      notifyListeners();
      unawaited(_saveHeld());
    }
  }

  File get _heldFile => File('${settings.dataDir.path}${Platform.pathSeparator}send_waiting.json');
  Future<void> _savingHeld = Future.value();

  /// Something was going on: Keepnear opens by itself once after the next
  /// sign-in to Windows (set by AppServices).
  Future<void> Function(bool on)? onUnfinished;

  /// What is not finished, kept across restarts: waiting for a device, being
  /// sent, in the queue, paused (until beta.234 only the first).
  Future<void> _saveHeld() => _savingHeld = _savingHeld.then((_) async {
        final held = [for (final j in jobs) if (j.unfinished || j.paused) j];
        // (Merely waiting for a device that is off is no reason to open.)
        unawaited(onUnfinished?.call(held.any((j) => j.unfinished && (j.state != SendJobState.held || j.fromBefore || j.sentBytes > 0))));
        try {
          if (held.isEmpty) {
            if (await _heldFile.exists()) await _heldFile.delete();
            return;
          }
          final tmp = File('${_heldFile.path}.tmp');
          await tmp.writeAsString(jsonEncode([
            for (final j in held)
              {
                'id': j.id,
                'state': j.paused ? 'paused' : (j.state == SendJobState.held && !j.fromBefore && j.sentBytes == 0 ? 'held' : 'going'),
                'done': j.sentFiles,
                'sent': j.sentBytes,
                'peer': j.peer.id,
                'title': j.title,
                'toPhone': j.toPhone,
                'convert': j.convert,
                'platform': j.platform,
                'since': j.heldSince?.millisecondsSinceEpoch,
                'files': [for (final f in j.files) f.toJson()],
              },
          ]), flush: true); // (the power may go any moment)
          await tmp.rename(_heldFile.path);
        } catch (e) {
          DiagLog.log('send', 'waiting list not saved: $e');
        }
      });

  /// At start: what was waiting for a device before LocalRoll closed.
  Future<void> loadHeld() async {
    try {
      if (!await _heldFile.exists()) return;
      final list = jsonDecode(await _heldFile.readAsString());
      if (list is! List) return;
      for (final e in list.whereType<Map>()) {
        final id = e['peer'] as String?;
        if (id == null) continue;
        final toPhone = e['toPhone'] == true;
        final t = settings.trusted[id];
        final peer = toPhone
            ? (phoneTarget?.call(id) ??
                (t == null ? null : PeerPc(id: id, name: t.name, hosts: const [], port: 0, token: '', pairedMs: t.pairedMs)))
            : settings.peers[id];
        if (peer == null) continue; // no longer paired
        final files = [for (final f in (e['files'] as List? ?? const [])) ?SendFile.fromJson(f)];
        if (files.isEmpty) continue;
        final j = SendJob(peer, files, e['title'] as String? ?? '',
            toPhone: toPhone, convert: e['convert'] == true, platform: e['platform'] as String? ?? '', id: e['id'] as String?)
          ..fromBefore = e['state'] == 'going'
          ..state = SendJobState.held
          ..heldSince = e['since'] is num ? DateTime.fromMillisecondsSinceEpoch((e['since'] as num).toInt()) : DateTime.now();
        if (e['done'] case final num n) j.sentFiles = n.toInt();
        if (e['sent'] case final num n) j.sentBytes = min(n.toInt(), j.totalBytes);
        if (e['state'] == 'paused') {
          j
            ..paused = true
            .._cancel = true
            ..heldSince = null
            ..state = SendJobState.cancelled
            ..finished = DateTime.now();
        }
        if (j.fromBefore) DiagLog.log('send', 'to ${j.peer.name}: "${j.title}" was not finished when Keepnear closed: goes on');
        jobs.add(j);
      }
      notifyListeners();
      _checkHeld();
      unawaited(_saveHeld());
    } catch (e) {
      DiagLog.log('send', 'waiting list unreadable: $e');
    }
  }

  @override
  void dispose() {
    _check?.cancel();
    super.dispose();
  }

  /// Sends a piece of text; null when it arrived, else an error code.
  /// [toPhone]: phones since beta.239 ('not_found': an older one, it only
  /// takes files); its owner may be asked first.
  Future<String?> sendText(PeerPc p, String text, {bool toPhone = false}) async {
    LrClient? c;
    try {
      c = await _connect(p);
      if (c == null) return toPhone ? 'phone_closed' : 'peer_offline';
      if (toPhone) {
        await c.sendText(text, from: settings.deviceInfo, timeout: const Duration(seconds: 130));
      } else {
        await c.sendText(text);
      }
      onTextSent?.call(p, text);
      return null;
    } on PeerError catch (e) {
      return e.code;
    } on LrHttpError catch (e) {
      return e.status == 401 ? 'not_paired' : e.code;
    } catch (_) {
      return toPhone ? 'phone_closed' : 'peer_offline';
    } finally {
      c?.close();
    }
  }

  /// A text went out (the history notes it).
  void Function(PeerPc p, String text)? onTextSent;

  /// Pause: stopped now; [resume] sends it again from where it was.
  void pause(SendJob j) {
    if (j.over) return;
    j.paused = true;
    cancel(j);
  }

  /// A paused send given up: stays cancelled.
  void drop(SendJob j) {
    j.paused = false;
    notifyListeners();
    unawaited(_saveHeld());
  }

  void resume(SendJob j) {
    if (!j.over) return;
    j.paused = false;
    _again(j, id: j.id);
  }

  /// Send a failed or cancelled job again (what already arrived is skipped).
  void resend(SendJob j) => _again(j);

  /// [id]: it is the same transfer, going on.
  void _again(SendJob j, {String? id}) {
    if (!j.over) return;
    final peer = (j.toPhone ? phoneTarget?.call(j.peer.id) : settings.peers[j.peer.id]) ?? j.peer;
    jobs.remove(j);
    add(peer, j.files, j.title, toPhone: j.toPhone, convert: j.convert, platform: j.platform, id: id);
  }

  void clearFinished() {
    jobs.removeWhere((j) => j.over && !j.paused);
    notifyListeners();
  }

  void _tick({bool force = false}) {
    final now = DateTime.now();
    if (force || now.difference(_lastNotify).inMilliseconds > 150) {
      _lastNotify = now;
      notifyListeners();
    }
  }

  Future<void> _pump() async {
    for (final j in jobs.reversed.toList()) {
      if (_busy.length >= devicesAtOnce) return;
      if (j.state != SendJobState.waiting || _busy.contains(j.peer.id)) continue;
      final id = j.peer.id;
      _busy.add(id);
      unawaited(_run(j).whenComplete(() {
        _busy.remove(id);
        _tick(force: true);
        unawaited(_pump());
      }));
    }
  }

  /// Where the PC answers now: last address, then what discovery saw.
  Future<LrClient?> _connect(PeerPc p) async {
    // At home first (a PC paired from afar has no home address). Linked
    // from another network just now: all home addresses are only knocked on
    // at once, for a moment — each old one would take 3 s (beta.220), but
    // the link may just not have noticed that both are in one network
    // (beta.222).
    final far = peers.linkedFar(p.id) || (remoteReach?.linkedFar?.call(p.id) ?? false);
    if (!p.afar) {
      final c = far ? await _homeNow(p, const Duration(milliseconds: 1500)) : await _connectHome(p);
      if (c != null) return c;
    }
    // Its home's public address, through the helper (an open port there).
    if (p.remote) {
      try {
        final c = await openRemote(settings, p);
        if (c != null) return c;
      } catch (e) {
        _cannot(p, 'from afar ${'$e'.split('\n').first}');
      }
    }
    // No open port there, but it keeps a link here: it connects back (beta.213).
    if (settings.trusted[p.id]?.outsideCert != null && (remoteReach?.linked(p.id) ?? false)) {
      try {
        final c = await openBack(settings, p);
        if (c != null) return c;
      } catch (e) {
        _cannot(p, 'connecting back ${'$e'.split('\n').first}');
      }
    }
    if (!p.afar && far) return _connectHome(p);
    return null;
  }

  /// Its home addresses all at once: the first that answers within [wait].
  Future<LrClient?> _homeNow(PeerPc p, Duration wait) async {
    final seen = peers.where(p.id);
    final at = <(String, int)>{
      if (seen != null) for (final h in seen.hosts) (h, seen.port),
      for (final h in p.tryHosts) (h, p.port),
    };
    if (at.isEmpty) return null;
    final done = Completer<LrClient?>();
    var left = at.length;
    for (final (host, port) in at) {
      unawaited(() async {
        LrClient? c;
        try {
          c = await openPeer(settings, p, host, port);
        } catch (_) {}
        if (c != null && !done.isCompleted) return done.complete(c);
        c?.close();
        if (--left == 0 && !done.isCompleted) done.complete(null);
      }());
    }
    final c = await done.future.timeout(wait, onTimeout: () {
      if (!done.isCompleted) done.complete(null);
      return null;
    });
    if (c != null && (p.lastHost != c.host)) {
      final host = c.host;
      await settings.update((_) => p.lastHost = host);
    }
    return c;
  }

  @visibleForTesting
  static Duration lookNearer = const Duration(seconds: 10);

  /// Sending from afar: found in this network meanwhile, the rest goes
  /// there (looked for beside the sending, every 10 s — beta.222).
  void _nearer(SendJob j, _Line line) {
    final found = line.found;
    if (found != null) {
      // Pieces may still be on their way over the old one.
      final old = line.client;
      Timer(const Duration(minutes: 2), old.close);
      line
        ..found = null
        ..client = found;
      j
        ..way = line.way
        .._recent.clear();
      DiagLog.log('send', '${j.peer.name}: nearer now, goes on ${line.way}');
      return;
    }
    if (j.toPhone || j.peer.afar || line.client.dial == null || line.looking) return;
    if (DateTime.now().difference(line.looked) < lookNearer) return;
    line
      ..looking = true
      ..looked = DateTime.now();
    unawaited(_homeNow(j.peer, const Duration(seconds: 3)).then((c) {
      line.looking = false;
      if (line.over) {
        c?.close();
      } else {
        line.found = c;
      }
    }, onError: (Object _) => line.looking = false));
  }

  void _cannot(PeerPc p, String why) {
    final short = why.length > 160 ? why.substring(0, 160) : why;
    if (_unreachable[p.id] != short) {
      _unreachable[p.id] = short;
      DiagLog.log('send', 'cannot reach ${p.name}: $short');
    }
  }

  Future<LrClient?> _connectHome(PeerPc p) async {
    final seen = peers.where(p.id);
    final candidates = <(String, int)>{
      if (seen != null) for (final h in seen.hosts) (h, seen.port),
      for (final h in p.tryHosts) (h, p.port),
    };
    final first = await _connectAt(p, candidates);
    if (first != null) return first;
    // Its port may have changed (Windows keeps some ports for itself, so
    // Keepnear moves to a fallback): the usual ports, all at once.
    for (final h in p.tryHosts) {
      final other = <(String, int)>{
        for (final port in {LrProtocol.defaultPort, ...LrProtocol.fallbackPorts})
          if (!candidates.contains((h, port))) (h, port),
      };
      final c = await _firstAnswer(p, other);
      if (c != null) return c;
    }
    return null;
  }

  /// Several addresses at once: the first that opens (remembered), the
  /// rest closed.
  Future<LrClient?> _firstAnswer(PeerPc p, Set<(String, int)> at) async {
    if (at.isEmpty) return null;
    final done = Completer<(LrClient, String, int)?>();
    var left = at.length;
    for (final (host, port) in at) {
      unawaited(() async {
        LrClient? c;
        Object? err;
        try {
          c = await openPeer(settings, p, host, port);
        } catch (e) {
          err = e;
        }
        if (c != null) {
          if (done.isCompleted) {
            c.close();
          } else {
            done.complete((c, host, port));
          }
          return;
        }
        if (err is PeerError && !done.isCompleted) {
          done.completeError(err);
          return;
        }
        if (--left == 0 && !done.isCompleted) done.complete(null);
      }());
    }
    final got = await done.future;
    if (got == null) return null;
    final (c, host, port) = got;
    DiagLog.log('send', '${p.name} found at $host:$port (its port changed)');
    await settings.update((_) {
      p
        ..lastHost = host
        ..port = port;
    });
    return c;
  }

  Future<LrClient?> _connectAt(PeerPc p, Set<(String, int)> candidates) async {
    for (final (host, port) in candidates) {
      try {
        final c = await openPeer(settings, p, host, port);
        if (c == null) continue;
        if (p.lastHost != host || p.port != port) {
          await settings.update((_) {
            p
              ..lastHost = host
              ..port = port;
          });
        }
        return c;
      } on PeerError {
        rethrow; // certificate changed: don't try elsewhere
      } catch (e) {
        // Why it can't be reached (said once per reason, not every retry).
        final why = '$host:$port ${'$e'.split('\n').first}';
        final short = why.length > 160 ? why.substring(0, 160) : why;
        if (_unreachable[p.id] != short) {
          _unreachable[p.id] = short;
          DiagLog.log('send', 'cannot reach ${p.name}: $short');
        }
      }
    }
    return null;
  }

  final Map<String, String> _unreachable = {};

  Future<void> _run(SendJob j) async {
    j
      ..state = SendJobState.connecting
      ..started = DateTime.now()
      ..error = null;
    _tick(force: true);
    LrClient? c;
    _Line? line;
    Timer? look;
    Directory? temp;
    String? sessionId;
    // Waited for the device: what was deleted or changed meanwhile is left out.
    if (j.heldSince != null) {
      final kept = [
        for (final f in j.files)
          if (() {
            try {
              final st = File(f.path).statSync();
              return st.type == FileSystemEntityType.file && st.size == f.size;
            } catch (_) {
              return false;
            }
          }())
            f,
      ];
      j.goneFiles += j.files.length - kept.length;
      j
        ..files = kept
        ..totalBytes = kept.fold(0, (a, f) => a + f.size);
    }
    var files = j.files;
    try {
      // Phone: first make what its photo app can't take into what it can.
      final fmt = formatter;
      if (j.toPhone && j.convert && fmt != null) {
        temp = Directory('${Directory.systemTemp.path}${Platform.pathSeparator}localroll_to_phone_${j.id}');
        files = await _convertForPhone(j, fmt, temp);
        if (j._cancel) throw const PeerError('cancelled');
      }
      j.state = SendJobState.connecting;
      _tick(force: true);
      if (j.toPhone) {
        // The phone's address and certificate as it told us just now.
        final p = phoneTarget?.call(j.peer.id) ?? j.peer;
        final host = p.lastHost;
        if (host == null || p.fingerprint == null) throw const PeerError('phone_closed');
        // Away from here: over a connection it opens back to us when asked.
        final reach = remoteReach;
        final back = host == PhoneEndpoint.backHost;
        if (back && reach == null) throw const PeerError('phone_closed');
        c = LrClient(
          host: host,
          port: p.port,
          secure: true,
          pin: p.fingerprint,
          deviceId: settings.deviceId,
          token: p.token.isEmpty ? null : p.token,
          dial: back ? (_, _) => reach!.reverse(p.id) : null,
        );
      } else {
        c = await _connect(j.peer);
      }
      if (c == null) throw const PeerError('peer_offline');
      line = _Line(c);
      final way = line;
      j
        ..way = way.way
        .._recent.clear()
        ..state = SendJobState.sending;
      // The speed shown sinks also while nothing arrives.
      look = Timer.periodic(const Duration(seconds: 2), (_) => _tick(force: true));
      _tick(force: true);
      // Run before and interrupted: counted anew, what arrived then comes
      // back as "already there".
      var arrivedBefore = j.sentFiles;
      const perSession = 200;
      j._going.clear();
      // Many small files: each waits for the other PC to write it down for
      // good, so several go at once (to a PC that can, beta.229).
      const smallFile = 4 * 1024 * 1024, atOnce = 4;
      final going = <Future<void>>{};
      Object? stop;
      Future<void> allDone() => Future.wait(going.toList());
      // Not found (or not readable) when their turn came: looked for again
      // after all others (beta.232).
      final lost = <SendFile, String>{};
      var looked = 0;
      var start = 0, end = 0;
      while (!j._cancel) {
        start = end;
        if (start >= files.length) {
          if (lost.isEmpty || looked >= 3) break;
          final found = await _lookAgain(j, lost, files, looked++);
          if (found.isNotEmpty) files = [...files, ...found];
          continue;
        }
        end = min(start + perSession, files.length);
        final batch = files.sublist(start, end);
        final offers = [for (var i = 0; i < batch.length; i++) batch[i].offer('f${start + i}')];
        // A phone asks its owner first (and wants to know who is sending).
        final request = j.toPhone
            ? SessionRequest(files: offers, from: settings.deviceInfo, batch: files.length, transfer: j.id)
            : SessionRequest(files: offers, batch: files.length, transfer: j.id, title: j.title, bytes: j.totalBytes);
        final session = await _retry(() => way.client.createSession(request));
        sessionId = session.fast ? session.sessionId : null;
        if (start == 0) {
          j
            ..sentFiles = 0
            ..skippedFiles = 0
            ..failedFiles = 0
            ..sentBytes = 0
            ..hadBytes = 0
            ..arrivedBytes = 0
            ..failures.clear();
        }
        for (var i = 0; i < batch.length; i++) {
          if (j._cancel || stop != null) break;
          final f = batch[i];
          final offer = offers[i];
          final r = session.results[offer.id];
          var there = r == null || r.status == OfferStatus.duplicate;
          var from = r?.offset ?? 0;
          // Something is there in its place: whole? Only what is damaged or
          // missing is sent (beta.230).
          if (r != null && r.check && f.size > 0 && !j._sure.contains(f.assetId)) {
            await allDone();
            if (j._cancel || stop != null) break;
            final same = await _compare(way, j, session.sessionId, offer, f);
            if (j._cancel) break;
            if (there && !same) from = await _retry(() => way.client.status(session.sessionId, offer.id));
            there = same;
          }
          if (there) {
            j._sure.add(f.assetId);
            if (arrivedBefore > 0) {
              arrivedBefore--;
              j.sentFiles++;
              j.arrivedBytes += f.size;
            } else {
              j.skippedFiles++;
            }
            j.sentBytes += f.size;
            j.hadBytes += f.size;
            _tick();
            continue;
          }
          // A Live Photo's video looks for its photo: that one first.
          final small = session.fast && f.size <= smallFile && !isLiveCompanion(f.assetId);
          if (!small) {
            await allDone();
          } else if (going.length >= atOnce) {
            await Future.any(going.toList());
          }
          if (j._cancel || stop != null) break;
          j.current = f.relPath ?? f.name;
          _tick();
          Future<void> one() async {
            try {
              await _sendChecked(way, j, session, offer, f, from);
              j._sure.add(f.assetId);
              j.sentFiles++;
              j.arrivedBytes += f.size;
            } on PeerError catch (e) {
              if (e.code == 'cancelled') return;
              if (e.code == 'not_paired' || e.code == 'library_offline' || e.code == 'peer_offline') {
                stop ??= e;
                return;
              }
              if (e.code == 'file_missing' || e.code == 'file_unreadable') {
                lost[f] = e.code;
                return;
              }
              DiagLog.log('send', 'to ${j.peer.name}: ${f.path} failed: ${e.code}');
              j._failed(f, e.code);
            } catch (e) {
              stop ??= e;
            } finally {
              j._going.remove(offer.id);
            }
            _tick();
          }

          final sending = one();
          going.add(sending);
          unawaited(sending.whenComplete(() => going.remove(sending)));
          if (!small) await sending;
        }
        await allDone();
        final why = stop;
        if (why != null) throw why;
      }
      if (!j._cancel) lost.forEach(j._failed);
      j.brokenAt = null;
      j.state = j._cancel ? SendJobState.cancelled : (j.failedFiles > 0 ? SendJobState.failed : SendJobState.done);
    } on PeerError catch (e) {
      if (e.code == 'cancelled' || j._cancel) {
        j.state = SendJobState.cancelled;
      } else if (e.code == 'peer_offline' || e.code == 'phone_closed') {
        // Gone offline: waits for it (what arrived is skipped next time).
        _hold(j, tried: true);
      } else {
        j
          ..state = SendJobState.failed
          ..error = e.code;
      }
    } on LrHttpError catch (e) {
      j
        ..state = SendJobState.failed
        ..error = e.code
        ..reason = (e.body['reason'] as String?)?.trim();
    } catch (e) {
      _hold(j, tried: true);
      debugPrint('send failed: $e');
    } finally {
      look?.cancel();
      if (line != null) {
        // Stopped here: the other PC hears it at once, not when nothing
        // came for a while (on a connection of its own: the old one may
        // still be full of what was being sent).
        final id = sessionId;
        if (j._cancel && id != null) {
          final tell = line.client.again();
          unawaited(tell.endSession(id, paused: j.paused).catchError((Object _) {}).whenComplete(tell.close));
        }
        line
          ..over = true
          ..found?.close()
          ..client.close();
      } else {
        c?.close();
      }
      // Converted copies were only for this transfer.
      try {
        if (temp != null && await temp.exists()) await temp.delete(recursive: true);
      } catch (_) {}
      j
        ..slowWhere = null
        .._line = null
        ..current = null
        ..finished = j.state == SendJobState.held ? null : DateTime.now();
      unawaited(_saveHeld());
      DiagLog.log('send', 'to ${j.peer.name}${j.toPhone ? ' (phone)' : ''}: "${j.title}" ${j.state.name}, ${j.sentFiles} sent, '
          '${j.skippedFiles} already there, ${j.failedFiles} failed${j.error == null ? '' : ', ${j.error}'}'
          '${line == null ? '' : ' · ${line.way}, ${formatBytes(max(0, j.sentBytes - j.hadBytes))}, ${formatBytes(j.average.round())}/s'}');
      _tick(force: true);
    }
  }

  /// Under this at home, something is wrong with the way there.
  static const int slowAtHome = 2 * 1024 * 1024;

  /// A transfer at home that is slow for a while: both PCs look how their
  /// way to the router is, and which one it is gets said by name.
  void _lookWhy(SendJob j, _Line line, {bool now = false}) {
    if (j.toPhone || j.peer.afar || line.client.dial != null || j.looking) return;
    final v = j._recent.value;
    if (v == null) return;
    j._line = line;
    if (v > slowAtHome * 2 && j.slowWhere != null) {
      j.slowWhere = null;
      _tick(force: true);
    }
    final t = DateTime.now();
    if (!now) {
      if (v > slowAtHome || j.totalBytes - j.sentBytes < 50 * 1024 * 1024) return;
      if (t.difference(j.started ?? t) < const Duration(seconds: 30)) return;
      if (j._looked != null && t.difference(j._looked!) < const Duration(minutes: 5)) return;
    }
    j
      .._looked = t
      ..looking = true;
    _tick(force: true);
    unawaited(() async {
      // On a connection of its own: this one is full.
      final ask = line.client.again();
      try {
        // (An older Keepnear over there does not know the question.)
        final theirs = ask.way().then<WayState?>(WayState.fromJson).catchError((Object _) => null);
        final here = await WayCheck.instance.look();
        final there = await theirs;
        final where = slowAt(here, there);
        j
          ..slowWhere = j.state == SendJobState.sending ? where : null
          ..slowHere = here.avg
          ..slowThere = there?.avg
          ..slowWifi = (where == SlowAt.there ? there?.wifi : here.wifi) ?? false;
        final all = max(1, j._since.elapsedMilliseconds);
        DiagLog.log('send', 'slow to ${j.peer.name}, "${j.title}": ${formatBytes(v.round())}/s, ${line.way}, pieces of ${formatBytes(j._piece.size)}; '
            'reading here ${j._reading.elapsedMilliseconds * 100 ~/ all}%, waiting for answers ${j._answers.elapsedMilliseconds * 100 ~/ all}% of the time; '
            'here: $here; there: ${there ?? 'does not say'} -> ${where?.name ?? 'not clear'}');
      } catch (e) {
        DiagLog.log('send', 'slow to ${j.peer.name}: looking why: $e');
      } finally {
        j.looking = false;
        ask.close();
        _tick(force: true);
      }
    }());
  }

  /// "Look again" on the note.
  void lookAgainWhy(SendJob j) {
    final l = j._line;
    if (l != null && j.state == SendJobState.sending) _lookWhy(j, l, now: true);
  }

  /// Converts what the phone can't take; returns the files to send (the
  /// original where nothing was needed or conversion failed).
  Future<List<SendFile>> _convertForPhone(SendJob j, PhoneFormatter fmt, Directory temp) async {
    final actions = [for (final f in j.files) await fmt.decide(f, j.platform)];
    final todo = actions.where((a) => a != PhoneAction.asIs).length;
    if (todo == 0) return j.files;
    if (actions.contains(PhoneAction.toH264)) j.convertHw = await fmt.hardwareEncoder() != null;
    j
      ..state = SendJobState.converting
      ..convertTotal = todo
      ..convertDone = 0;
    _tick(force: true);
    final out = <SendFile>[];
    for (var i = 0; i < j.files.length; i++) {
      final f = j.files[i];
      if (j._cancel) return out;
      if (actions[i] == PhoneAction.asIs) {
        out.add(f);
        continue;
      }
      j
        ..current = f.relPath ?? f.name
        ..convertProgress = 0;
      _tick(force: true);
      final c = await fmt.convert(f, actions[i], temp, onProgress: (p) {
        j.convertProgress = p;
        _tick();
      });
      if (c != null) j._madeFrom[c] = f;
      out.add(c ?? f);
      j.convertDone++;
      _tick(force: true);
    }
    j.totalBytes = out.fold(0, (a, f) => a + f.size);
    return out;
  }

  /// Network hiccups: try again a few times before giving up.
  /// [broke]: told at each failed try (not when the other side refuses).
  Future<T> _retry<T>(Future<T> Function() f, {void Function()? broke}) async {
    for (var attempt = 0;; attempt++) {
      try {
        return await f();
      } on LrHttpError catch (e) {
        if (e.status == 401) throw const PeerError('not_paired');
        if (e.code == 'library_offline') throw const PeerError('library_offline');
        rethrow;
      } catch (e) {
        broke?.call();
        if (attempt >= 4) throw const PeerError('peer_offline');
        await Future<void>.delayed(Duration(seconds: 1 << attempt));
      }
    }
  }

  /// Is what is over there the same as [f]? Both PCs read their own copy at
  /// the same time; nothing is sent.
  Future<bool> _compare(_Line line, SendJob j, String sessionId, FileOffer offer, SendFile f) async {
    j
      ..current = f.relPath ?? f.name
      ..checking = f.size > 32 * 1024 * 1024;
    _tick(force: true);
    final hash = Sha256Stream();
    try {
      await _retry(() => line.client.compare(sessionId, offer.id));
      final raf = await File(f.path).open();
      try {
        final buf = Uint8List(1024 * 1024);
        while (true) {
          if (j._cancel) return false;
          KeepAwake.instance.ping();
          final n = await raf.readInto(buf);
          if (n <= 0) break;
          await addSlowly([hash], Uint8List.sublistView(buf, 0, n));
        }
      } finally {
        await raf.close();
      }
      final sha = hash.finish();
      while (true) {
        if (j._cancel) return false;
        KeepAwake.instance.ping();
        final same = await _retry(() => line.client.compare(sessionId, offer.id, sha256: sha));
        if (same != null) return same;
      }
    } on FileSystemException {
      // Ours cannot be read: sending says why.
      return false;
    } finally {
      hash.drop();
      j.checking = false;
      _tick(force: true);
    }
  }

  /// The files of [lost] that are there after all: twice after a few
  /// seconds (a drive or a sync program that was busy), then in their folder
  /// under another name (renamed meanwhile: same size, time and kind).
  /// Those found leave [lost].
  Future<List<SendFile>> _lookAgain(SendJob j, Map<SendFile, String> lost, List<SendFile> all, int round) async {
    final found = <SendFile>[];
    if (round < 2) {
      for (var i = 0; i < 6 && !j._cancel; i++) {
        await Future<void>.delayed(retryLost ~/ 6);
      }
      for (final f in lost.keys.toList()) {
        try {
          final st = await File(f.path).stat();
          if (st.type != FileSystemEntityType.file) continue;
          lost.remove(f);
          final now = f.nowAt(f.path, st);
          if (j._madeFrom[f] case final o?) j._madeFrom[now] = o;
          j.totalBytes += now.size - f.size;
          found.add(now);
        } catch (_) {}
      }
    } else {
      final taken = {for (final f in all) f.path};
      for (final f in lost.keys.where((f) => lost[f] == 'file_missing').toList()) {
        try {
          final ending = extensionOf(f.path);
          await for (final e in File(f.path).parent.list(followLinks: false)) {
            if (e is! File || taken.contains(e.path) || extensionOf(e.path) != ending) continue;
            final st = await e.stat();
            if (st.size != f.size || (st.modified.millisecondsSinceEpoch - f.modifiedMs).abs() > 2000) continue;
            taken.add(e.path);
            lost.remove(f);
            found.add(f.nowAt(e.path, st));
            DiagLog.log('send', '${f.path} is called ${e.path} now');
            break;
          }
        } catch (_) {}
      }
    }
    return found;
  }

  /// How long to wait before looking for a file again.
  @visibleForTesting
  static Duration retryLost = const Duration(seconds: 3);

  /// Only what did not go in [j], as a transfer of its own, as it is now.
  Future<SendJob> resendFailed(SendJob j, String title) async {
    final files = <SendFile>[];
    for (final x in j.failures) {
      final f = x.file;
      FileStat? st;
      try {
        st = await File(f.path).stat();
      } catch (_) {}
      files.add(st == null || st.type != FileSystemEntityType.file ? f : f.nowAt(f.path, st));
    }
    final peer = (j.toPhone ? phoneTarget?.call(j.peer.id) : settings.peers[j.peer.id]) ?? j.peer;
    return add(peer, files, title, toPhone: j.toPhone, convert: j.convert, platform: j.platform);
  }

  /// [_sendFile], and once more from the beginning when it did not arrive
  /// as it is here (beta.229: by itself; the user used to be told to).
  Future<void> _sendChecked(_Line line, SendJob j, SessionResponse session, FileOffer offer, SendFile f, int offset) async {
    for (var attempt = 0;; attempt++) {
      try {
        return await _sendFile(line, j, session, offer, f, attempt == 0 ? offset : 0);
      } on PeerError catch (e) {
        if (e.code != 'sha256_mismatch' || attempt >= 2) rethrow;
        DiagLog.log('send', 'to ${j.peer.name}: ${f.name} did not arrive as it is here, sent again');
        j._reached(offer.id, 0);
        if (attempt == 0) j.hadBytes = max(0, j.hadBytes - offset);
      }
    }
  }

  Future<void> _sendFile(_Line line, SendJob j, SessionResponse session, FileOffer offer, SendFile f, int offset) async {
    try {
      await _sendOpened(line, j, session, offer, f, offset);
    } on FileSystemException catch (e) {
      // In use by another program, no right to read it, its drive gone…:
      // this one file, not the whole transfer.
      DiagLog.log('send', 'to ${j.peer.name}: cannot read ${f.path}: ${e.osError ?? e.message}');
      throw const PeerError('file_unreadable');
    }
  }

  Future<void> _sendOpened(_Line line, SendJob j, SessionResponse session, FileOffer offer, SendFile f, int offset) async {
    final sessionId = session.sessionId;
    final file = File(f.path);
    if (!await file.exists()) {
      // What Windows says about it, for the log.
      Object? why;
      try {
        await (await file.open()).close();
      } on FileSystemException catch (e) {
        why = e.osError ?? e.message;
      }
      final folder = await file.parent.exists();
      DiagLog.log('send', 'to ${j.peer.name}: not found ${f.path} (${why ?? 'opens now'}; its folder is ${folder ? 'there' : 'not there'})');
      throw const PeerError('file_missing');
    }
    final asBegun = await file.stat();
    if (asBegun.size != f.size) throw const PeerError('file_changed');
    var pos = offset;
    j._reached(offer.id, pos);
    j.hadBytes += pos;
    // Only now: the amount shown is the true one.
    j._goesOn();
    j._recent.add(j.sentBytes - j.hadBytes);
    _tick(force: true);
    void broke() {
      j._broke();
      _tick(force: true);
    }

    // The checksum of the whole file, counted while it is read for sending;
    // not when it goes on from the middle (then it is read for that).
    var whole = offset == 0 ? Sha256Stream() : null;
    var counted = 0;
    var damaged = 0;

    // One piece on its way and the next one behind it (beta.229): the line
    // does not stand still while the answer travels back.
    final lanes = session.fast ? 2 : 1;
    final going = Queue<_Piece>();
    final since = Stopwatch()..start();
    final raf = await file.open();
    try {
      var next = pos;
      while (pos < f.size) {
        if (j._cancel) throw const PeerError('cancelled');
        KeepAwake.instance.ping();
        while (going.length < lanes && next < f.size) {
          _nearer(j, line);
          final n = min(j._piece.size, f.size - next);
          j._since.start();
          j._reading.start();
          await raf.setPosition(next);
          final chunk = await raf.read(n);
          if (chunk.length != n) throw const PeerError('file_changed');
          String? sum;
          final own = session.fast ? Sha256Stream() : null;
          if (next > counted) {
            // It had more than was read here: read whole at the end.
            whole?.drop();
            whole = null;
          }
          // A piece sent again was counted before.
          final fresh = next <= counted && next + n > counted ? Uint8List.sublistView(chunk, counted - next) : null;
          final w = whole;
          if (w != null && fresh != null) {
            if (own != null && fresh.length == n) {
              await addSlowly([w, own], chunk);
              sum = own.finish();
            } else {
              await addSlowly([w], fresh);
            }
            counted = next + n;
          }
          if (own != null && sum == null) {
            await addSlowly([own], chunk);
            sum = own.finish();
          }
          j._reading.stop();
          final at = next, ahead = going.isNotEmpty;
          going.add(_Piece(
            at,
            n,
            _retry(() => line.client.putChunk(sessionId, offer.id, at, f.size, chunk, sum: sum, ahead: ahead, done: j.processed, sent: j.sentBytes), broke: broke)
              ..ignore(),
          ));
          next += n;
        }
        final p = going.removeFirst();
        var again = false;
        try {
          j._answers.start();
          try {
            pos = await p.answer;
          } finally {
            j._answers.stop();
          }
          // The time this piece had the line for itself.
          final took = since.elapsed < p.clock.elapsed ? since.elapsed : p.clock.elapsed;
          since.reset();
          j._piece.took(p.size, took);
          j._goesOn();
          again = pos != p.at + p.size;
          // For the log: slow, and where the time goes (the other PC's log
          // says when its disk is what takes long).
          _lookWhy(j, line);
          if (j.slow && (j._slowSaid == null || DateTime.now().difference(j._slowSaid!) > const Duration(minutes: 1))) {
            j._slowSaid = DateTime.now();
            DiagLog.log('send', 'slow to ${j.peer.name}: ${formatBytes(j.speed.round())}/s now, ${line.way}, '
                '${formatBytes(p.size)} took ${took.inMilliseconds} ms');
          }
        } on LrHttpError catch (e) {
          // The other side has a different amount: continue from there.
          final spoilt = e.code == 'piece_damaged';
          if (e.status != 409 && !spoilt) rethrow;
          if (spoilt && ++damaged > 5) throw const PeerError('sha256_mismatch');
          // What is behind it ends first, or the amount moves meanwhile.
          for (final b in going) {
            try {
              await b.answer;
            } catch (_) {}
          }
          pos = await _retry(() => line.client.status(sessionId, offer.id));
          again = true;
        }
        if (again) {
          going.clear();
          next = pos;
        }
        j._reached(offer.id, pos);
        j._recent.add(j.sentBytes - j.hadBytes);
        _tick();
      }
    } catch (_) {
      whole?.drop();
      whole = null;
      rethrow;
    } finally {
      await raf.close();
    }
    // Saved by another program meanwhile: half old, half new.
    final asEnded = await file.stat();
    if (asEnded.size != f.size || asEnded.modified != asBegun.modified) {
      whole?.drop();
      throw const PeerError('file_changed');
    }
    j.checking = f.size > 32 * 1024 * 1024;
    if (j.checking) _tick(force: true);
    final CompleteResponse res;
    try {
      final String hash;
      if (whole != null && counted == f.size) {
        hash = whole.finish();
      } else {
        whole?.drop();
        hash = await sha256OfFile(file);
      }
      res = await _retry(() => line.client.complete(sessionId, offer.id, CompleteRequest(size: f.size, sha256: hash)), broke: broke);
      j._goesOn();
    } on LrHttpError catch (e) {
      throw PeerError(e.code);
    } finally {
      j.checking = false;
    }
    if (!res.saved) throw PeerError(res.error ?? 'not_saved');
    j._reached(offer.id, f.size);
  }
}

/// A piece on its way.
class _Piece {
  _Piece(this.at, this.size, this.answer);

  final int at;
  final int size;
  final Future<int> answer;
  final Stopwatch clock = Stopwatch()..start();
}
