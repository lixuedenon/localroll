// apps/desktop/lib/server/transfer_server.dart
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:localroll_core/localroll_core.dart';

import 'phone_backups.dart';
import '../services/local_word.dart';
import '../services/file_actions.dart';
import '../services/keep_awake.dart';
import '../services/network.dart' show inSameHome;
import '../services/tls_identity.dart';
import '../services/library_index.dart';
import '../services/receive_hub.dart';
import '../services/library_trash.dart';
import '../services/received_files.dart';
import '../services/remote_invite.dart';
import '../services/people.dart';
import '../services/picture_index.dart';
import '../services/text_index.dart';
import '../services/file_tools.dart' show OfficePdf;
import '../services/transfer_log.dart';
import '../services/settings.dart';
import '../services/update_inbox.dart';
import '../services/updater.dart';
import '../l10n/l10n.dart';
import 'done_files.dart';
import 'owner_passes.dart';
import 'part_file.dart';
import 'port_mux.dart';
import '../services/way_check.dart';
import '../services/web_mark.dart';

/// A phone waiting for someone to click Allow / Deny on this PC.
class PendingPair {
  PendingPair(this.id, this.device, {this.peer, this.fingerprint, this.remoteCert, this.known = false, required this.seal});

  /// Both sides' random numbers (see [PairingNonce]): the asking one's comes
  /// sealed first; only once it is open there are symbols to show.
  final String seal;
  final String nonce = PairingNonce.make();
  String? opened;

  /// A friend's PC: what this PC's user calls it (beta.250).
  String? nameHere;

  /// From afar, but paired at home already (beta.213, e.g. a laptop taken
  /// out): it keeps everything it had, and may now come from outside too.
  final bool known;

  /// The certificate this PC shows when connecting back to it (beta.213).
  String? backCert;

  /// Asked from afar with an invitation code (beta.211): the asking PC's
  /// certificate, what it will show from outside.
  final String? remoteCert;
  bool get remote => remoteCert != null;

  final String id;
  final DeviceInfo device;

  /// Asked over HTTPS: this PC's certificate fingerprint, mixed into the
  /// symbols (the asking side mixes in the certificate it saw). Null for
  /// older phones that still use plain HTTP.
  final String? fingerprint;
  bool get secure => fingerprint != null;

  /// Set when another PC asks: allowing also lets this PC send to it.
  final PeerGrant? peer;
  bool get fromPc => peer != null && isDesktopPlatform(device.platform);
  final DateTime created = DateTime.now();
  PairApprovalStatus status = PairApprovalStatus.pending;
  String? token;

  List<String> get emoji => pairingEmoji(id, fingerprint: fingerprint, asking: opened ?? '', asked: nonce);
  bool get expired => DateTime.now().difference(created) > LrProtocol.pairApprovalTimeout;
}

/// A paired guest asks to join the family group; the UI asks the user.
class MembershipAsk {
  MembershipAsk(this.device);

  final TrustedDevice device;
  final Completer<bool> answer = Completer<bool>();
}

/// Where a linked phone receives (it listens only while LocalRoll is open).
class PhoneEndpoint {
  const PhoneEndpoint(this.host, this.port, this.fingerprint, [this.token, this.away = false, this.back = false]);

  /// In place of the address of a phone that is away: it is asked over its
  /// live link to connect back (beta.223).
  static const String backHost = 'back.keepnear';

  /// Linked from outside: no address this PC could send to…
  final bool away;

  /// …but it connects back when asked (its version knows how).
  final bool back;

  final String host;
  final int port;

  /// Its certificate: the only one accepted when sending there.
  final String fingerprint;

  /// The secret the phone gave us (over the encrypted, signed-in link):
  /// shown when sending there, so the phone knows it is really us. Null
  /// from older phones.
  final String? token;
}

class _LiveConn {
  _LiveConn(this.ws, this.session, {this.outside = false, this.snaps = false});

  /// A phone that can be asked for a photo (beta.240).
  final bool snaps;

  final WebSocket ws;
  final String session;

  /// It came in from another home / network.
  final bool outside;
}

/// A photo asked for from a phone (beta.240).
class SnapWait {
  SnapWait(this.id, this.deviceId, this.onOpen);

  final String id;
  final String deviceId;

  /// The person there said yes, the camera is open.
  final void Function()? onOpen;

  /// The JPEG; null: not taken.
  final Completer<List<int>?> photo = Completer();
}

/// What the user answered to "X wants to send …".
class AskAnswer {
  const AskAnswer({required this.accept, this.reason, this.quiet = false, this.timedOut = false});

  final bool accept;

  /// Nobody answered within 2 minutes.
  final bool timedOut;

  /// Declined with a reason the sender sees (plain text, short).
  final String? reason;

  /// Accepted: don't ask again for 30 minutes (paired guests).
  final bool quiet;
}

/// A guest device wants to send: the UI asks "Accept / Decline".
class IncomingAsk {
  IncomingAsk(this.device, this.count, this.bytes);

  final TrustedDevice device;
  final int count;
  final int bytes;
  final Completer<AskAnswer> answer = Completer<AskAnswer>();
}

/// A request body bigger than [TransferServer.maxJson].
class _TooLarge implements Exception {
  const _TooLarge();
}

class _UploadSession {
  _UploadSession(this.id, this.device, this.offers);

  final String id;
  final TrustedDevice device;
  final Map<String, FileOffer> offers;
  DateTime lastSeen = DateTime.now();

  /// What is in the place of a file already, by offer (beta.230), and its
  /// checksum while / once it is read.
  final Map<String, String> there = {};
  final Map<String, Future<String?>> _read = {};

  /// Stopped by the sender's person: nothing more of it is taken.
  bool ended = false;

  /// The whole transfer it is a part of, when the sender says.
  InJob? job;
}

/// HTTP receiver phones upload to. Plain dart:io so request bodies stream
/// straight to disk — a 10 GB video never sits in memory.
///
/// Flow (see docs/ARCHITECTURE.md):
///   GET  /api/v1/info                                  no auth
///   POST /api/v1/pair            {device, pin}         -> {token}
///   POST /api/v1/sessions        {files:[FileOffer]}   -> per file: duplicate | ready@offset
///   GET  /api/v1/sessions/S/files/F                    -> {offset}
///   PUT  /api/v1/sessions/S/files/F?offset=N  <bytes>  -> {offset}
///   POST /api/v1/sessions/S/files/F/complete {size, sha256} -> saved
class TransferServer extends ChangeNotifier {
  TransferServer({
    required this.settings,
    required this.library,
    required this.hub,
    this.tls,
    Future<int?> Function(String path)? freeSpace,
  }) : _freeSpace = freeSpace ?? ((p) async => (await diskSpace(p))?.free);

  /// Free bytes on the library's drive (null = can't tell; then no check).
  final Future<int?> Function(String path) _freeSpace;

  /// Largest JSON request accepted (a session of 200 files is ~60 KB).
  static const int maxJson = 4 * 1024 * 1024;

  /// Kept free on the library drive: a transfer that would leave less is
  /// refused up front ("not enough space on the PC") instead of failing
  /// half-way with a full disk.
  static const int keepFree = 256 * 1024 * 1024;

  /// Free space, asked at most every 20 s (on Windows it starts a process);
  /// what was accepted since is subtracted meanwhile.
  int? _free;
  DateTime _freeAt = DateTime.fromMillisecondsSinceEpoch(0);

  Future<int?> _freeNow() async {
    if (DateTime.now().difference(_freeAt) > const Duration(seconds: 20)) {
      try {
        _free = await _freeSpace(library.rootPath);
      } catch (_) {
        _free = null;
      }
      _freeAt = DateTime.now();
    }
    return _free;
  }

  final AppSettings settings;
  final LibraryIndex library;
  final ReceiveHub hub;

  /// Documents / other files received (Documents and Other folders), and who
  /// sent each.
  late final ReceivedFiles files = ReceivedFiles(library, folderPath);

  /// Whole phones: kept, and handed to a new one (beta.252).
  late final PhoneBackups phones = PhoneBackups(library, () => folderPath(document: false));

  /// LocalRoll's "Recently deleted" (30 days): every deletion goes there,
  /// from this PC or from a phone allowed to manage the library.
  late final LibraryTrash trash = LibraryTrash(library, files);

  /// The text found in photos and files (searching here and from phones).
  late final TextIndex textIndex = TextIndex(library);

  /// What photos / videos look like (searching by picture).
  late final PictureIndex pictureIndex = PictureIndex(library);

  /// Text / pictures / faces still being read (searches may miss some).
  bool Function()? indexing;

  /// Who is in which photo (named people can be searched by name).
  late final PeopleIndex people = PeopleIndex(library);

  /// Items that look like a search (keys, best first); null: picture search
  /// is off or not here.
  Future<List<(String, double)>> Function(String query)? pictureSearch;

  /// Something new arrived: linked phones browsing the library refresh
  /// (many arrivals in a row are told once).
  Timer? _addedSoon;

  /// Who may see what changed: browsing phones load the library again.
  Timer? _librarySoon;

  void _announceLibrary() {
    _librarySoon?.cancel();
    _librarySoon = Timer(const Duration(milliseconds: 400), () {
      final msg = LiveMessage.library();
      for (final list in _live.values) {
        for (final c in list) {
          try {
            c.ws.add(msg);
          } catch (_) {}
        }
      }
    });
  }

  void _announceAdded() {
    _addedSoon?.cancel();
    _addedSoon = Timer(const Duration(milliseconds: 1500), () {
      final msg = LiveMessage.added();
      for (final list in _live.values) {
        for (final c in list) {
          try {
            c.ws.add(msg);
          } catch (_) {}
        }
      }
    });
  }

  /// This PC's certificate; null only if it could not be made (then plain
  /// HTTP only, as before).
  final TlsIdentity? tls;

  PortMux? _mux;
  HttpServer? _plainHttp;
  HttpServer? _secureHttp;

  // ------------------------------------------------------- from outside
  //
  // Paired devices away from home (beta.206). Keepnear itself never faces
  // the internet: the network helper listens on the router's port and
  // hands each connection over on this PC only (127.0.0.1), saying who it
  // really is. Here: TLS only, paired devices only, no pairing, no
  // controlling this PC, a few wrong tries and that address is stopped.

  OutsideMux? _outMux;
  HttpServer? _outHttp;

  /// How PCs in other homes reach this one directly, no port open
  /// (beta.217; from the helper), or null.
  String? get p2pAddress => _p2pAddress;
  String? _p2pAddress;

  /// Linked phones are told at once (beta.224): one that heard "off" once
  /// kept to it until it asked again at home.
  set p2pAddress(String? v) {
    if (v == _p2pAddress) return;
    _p2pAddress = v;
    _live.keys.toList().forEach(tellOutside);
  }

  /// Phone [id], if linked: where it meets this PC from outside, and
  /// whether it may — at once when either changes (beta.228: it had to come
  /// home again to hear of the latter).
  void tellOutside(String id) {
    final d = settings.trusted[id];
    if (d == null || isDesktopPlatform(d.platform) || d.outsideCert == null) return;
    for (final c in [...?_live[id]]) {
      try {
        c.ws.add(LiveMessage.met(_p2pAddress, allowed: d.outsideOn));
      } catch (_) {}
    }
  }

  /// An address that tried wrongly too often: the helper stops it.
  void Function(String address)? onOutsideBlocked;

  /// A device asks to pair with a version from before beta.250.
  void Function(String name)? onOldPairing;

  /// The word other copies on this PC show (see [LocalWord]).
  String? localWord;

  /// What happened from outside, for Settings ("山岚平原 · connected").
  void Function(String what)? onOutsideEvent;

  /// A device connected from outside (now and then): the PC says so.
  void Function(TrustedDevice d, String address)? onOutsideArrived;

  /// A device reached us directly from within this home (beta.218).
  void Function(String deviceId)? onAtHome;

  /// Paused for strangers (many failed tries from many addresses): the
  /// helper lets known addresses through and few new ones.
  void Function(Duration d)? onOutsideBrake;

  /// A device got through from [address]: the helper remembers it as good.
  void Function(String address)? onOutsideGood;

  final List<DateTime> _outsideFails = [];
  DateTime? _brakeUntil;

  void _outsideFailed(String address, [String why = 'no accepted device certificate']) {
    _failed('o:$address');
    // In the log (beta.208), once per address and reason per 10 minutes.
    final key = '$address|$why';
    final last = _outsideFailSaid[key];
    if (last == null || DateTime.now().difference(last) > const Duration(minutes: 10)) {
      _outsideFailSaid[key] = DateTime.now();
      DiagLog.log('server', 'outside: refused $address — $why');
    }
    // A few wrong tries from one address: the helper stops it.
    if ((_failures['o:$address']?.length ?? 0) >= 5) {
      DiagLog.log('server', 'outside: $address stopped for 60 min after repeated failed tries');
      onOutsideBlocked?.call(address);
    }
    final now = DateTime.now();
    _outsideFails
      ..removeWhere((t) => now.difference(t) > const Duration(minutes: 10))
      ..add(now);
    // Many, from anywhere: the brake (said once).
    if (_outsideFails.length >= 30 && (_brakeUntil == null || now.isAfter(_brakeUntil!))) {
      _brakeUntil = now.add(const Duration(minutes: 30));
      DiagLog.log('server', 'outside: ${_outsideFails.length} failed tries in 10 min — brake for 30 min');
      onOutsideBrake?.call(const Duration(minutes: 30));
      onOutsideEvent?.call('!brake');
    }
  }

  final Map<String, DateTime> _outsideFailSaid = {};

  /// The TLS setup for outside: this PC's certificate, and as the only
  /// trusted ones the certificates paired devices registered at home. One
  /// not allowed from outside is recognised by that — and turned away
  /// without counting as a wrong try (beta.228: [_knownOutside]).
  SecurityContext? _outCtx;
  String _outCtxKey = '';

  SecurityContext _outsideContext() {
    final t = tls!;
    final allowed = [
      for (final d in settings.trusted.values)
        if (d.secure && d.outsideCert != null) d,
    ];
    final key = allowed.map((d) => '${d.id}:${d.outsideFingerprint}:${d.outsideOn}').join(',');
    if (_outCtx != null && key == _outCtxKey) return _outCtx!;
    final c = SecurityContext(withTrustedRoots: false)
      ..useCertificateChainBytes(utf8.encode(t.certPem))
      ..usePrivateKeyBytes(utf8.encode(t.keyPem));
    for (final d in allowed) {
      try {
        c.setTrustedCertificatesBytes(utf8.encode(d.outsideCert!));
      } catch (e) {
        DiagLog.log('server', 'outside cert of ${d.name} unusable: $e');
      }
    }
    DiagLog.log('server', 'outside trusts: ${allowed.isEmpty ? 'nobody' : allowed.where((d) => d.outsideOn).map((d) => '${d.name} ${(d.outsideFingerprint ?? '?').padRight(12).substring(0, 12)}').join(', ')}');
    _outCtx = c;
    _outCtxKey = key;
    return c;
  }

  static String? _pemFingerprint(String pem) {
    try {
      final m = RegExp(r'-----BEGIN CERTIFICATE-----([\s\S]*?)-----END CERTIFICATE-----').firstMatch(pem);
      if (m == null) return null;
      return certFingerprint(base64.decode(m.group(1)!.replaceAll(RegExp(r'\s'), '')));
    } catch (_) {
      return null;
    }
  }

  String? _outsideDevice(String fingerprint) {
    for (final d in settings.trusted.values) {
      if (d.outsideOn && d.secure && d.outsideFingerprint == fingerprint) return d.id;
    }
    return null;
  }

  /// One of this person's devices, only not allowed from outside (now): it
  /// tries now and then, so that it is there as soon as it is allowed.
  bool _knownOutside(String fingerprint) {
    for (final d in settings.trusted.values) {
      if (!d.secure || d.outsideOn || d.outsideFingerprint != fingerprint) continue;
      final last = _outsideFailSaid[d.id];
      if (last == null || DateTime.now().difference(last) > const Duration(minutes: 10)) {
        _outsideFailSaid[d.id] = DateTime.now();
        DiagLog.log('server', 'outside: ${d.name} turned away, not allowed from outside on this PC');
      }
      return true;
    }
    return false;
  }

  /// A device's outside access changed: connections from outside start
  /// again (one just stopped is cut off at once).
  /// Who may come from outside changed: new connections use the new list
  /// (the TLS setup is asked per connection); open ones of devices no longer
  /// allowed are cut. (Before beta.209 the entry was reopened here, which
  /// closed its socket source for good — outside then took nothing.)
  Future<void> outsideChanged() async {
    _outCtx = null;
    _outMux?.cut((id) {
      final d = settings.trusted[id];
      return d != null && d.outsideOn && d.secure && d.outsideCert != null;
    });
  }

  // ------------------------------------------- PCs in other homes (beta.211)

  /// Invitation codes given out (set up in [start]).
  RemoteInvites? invites;

  /// A new invitation code for a PC in another home, or null when this PC
  /// cannot be reached from outside now.
  String? newInvite() {
    final t = tls, inv = invites, direct = p2pAddress;
    if (direct == null || t == null || inv == null || _outMux == null) return null;
    final code = RemoteInviteCode(
      p2p: direct,
      fingerprint: t.fingerprint,
      id: settings.deviceId,
      name: settings.deviceName,
      secret: inv.create(),
    ).encode();
    DiagLog.log('pair', 'invitation code made (24 h, once)');
    return code;
  }

  /// Connections without a known certificate may ask to pair: while an
  /// invitation is open, or a request from afar still waits / is answered.
  bool get _joinOpen =>
      (invites?.anyOpen ?? false) ||
      _pairs.values.any((p) => p.remote && DateTime.now().difference(p.created) < LrProtocol.pairApprovalTimeout * 2);

  /// The port on 127.0.0.1 the helper hands connections to.
  Future<int?> openOutside() async {
    if (tls == null) return null;
    if (_outMux != null) return _outMux!.port;
    final mux = await OutsideMux.bind(_outsideContext, _outsideDevice, _outsideFailed, joinOpen: () => _joinOpen, known: _knownOutside);
    final http = HttpServer.listenOn(mux.secure)..idleTimeout = const Duration(minutes: 2);
    http.listen((r) => _handle(r, secure: true, outside: true), onError: (Object e) => debugPrint('outside error: $e'));
    _outMux = mux;
    _outHttp = http;
    DiagLog.log('server', 'outside entry on 127.0.0.1:${mux.port}');
    return mux.port;
  }

  Future<void> closeOutside() async {
    await _outHttp?.close(force: true);
    await _outMux?.close();
    _outHttp = null;
    _outMux = null;
    p2pAddress = null;
  }

  // -------------------------------------------- is its owner there? (beta.225)

  final OwnerPasses _owners = OwnerPasses();

  /// What a device from outside needs its owner's word for; null: nothing.
  static String? ownerNeeded(String method, String path) {
    if (path == LrProtocol.pathLibraryDelete || path == LrProtocol.pathLibraryVisibility) return OwnerCheck.change;
    if (path == LrProtocol.pathLibrary || path.startsWith('${LrProtocol.pathLibrary}/')) return OwnerCheck.read;
    if (method == 'GET' && path == LrProtocol.pathClipboard) return OwnerCheck.read;
    return null;
  }

  Future<void> _ownerAnswer(HttpRequest req, TrustedDevice device, String address) async {
    final body = await _readJson(req);
    final what = body['what'], n = body['n'], sig = body['sig'];
    if (what is! String || n is! String || sig is! String || sig.length > 400) return _json(req.response, 400, {'error': 'bad_request'});
    final pass = _owners.answer(device, pcId: settings.deviceId, what: what, nonce: n, sig: sig);
    if (pass == null) {
      _outsideFailed(address, '${device.name}: owner not confirmed');
      return _json(req.response, 403, {'error': 'owner_bad'});
    }
    DiagLog.log('server', 'outside: ${device.name}, owner confirmed ($what)');
    return _json(req.response, 200, {'pass': pass});
  }

  /// When a device was last here from outside (0: not in this run).
  int lastOutsideMs = 0;

  /// Any device linked from outside now.
  bool get anyFromOutside => _live.values.any((l) => l.any((c) => c.outside));

  final Map<String, DateTime> _outsideSaid = {};

  /// Once in a while per device, not every request.
  void _outsideSeen(TrustedDevice d, String address) {
    final key = '${d.id}|$address';
    final last = _outsideSaid[key];
    if (last != null && DateTime.now().difference(last) < const Duration(minutes: 10)) return;
    _outsideSaid[key] = DateTime.now();
    if (address.startsWith('p2p:')) {
      unawaited(_directSeen(d, address));
    } else {
      _outsideArrived(d, address);
    }
  }

  /// Directly, without a port (beta.217): also taken when the PC has just
  /// come home and was found that way first — then it is not "from outside"
  /// (beta.218), and its home address is looked for at once.
  Future<void> _directSeen(TrustedDevice d, String address) async {
    final ip = InternetAddress.tryParse(address.substring(4));
    if (ip != null && await inSameHome(ip)) {
      DiagLog.log('server', '${d.name} is at home ($address)');
      onAtHome?.call(d.id);
      return;
    }
    _outsideArrived(d, address);
  }

  void _outsideArrived(TrustedDevice d, String address) {
    lastOutsideMs = DateTime.now().millisecondsSinceEpoch;
    onOutsideGood?.call(address);
    DiagLog.log('server', 'outside: ${d.name} from $address');
    final shown = address.startsWith('p2p:') ? address.substring(4) : address;
    onOutsideEvent?.call('${d.name} · $shown');
    onOutsideArrived?.call(d, shown);
  }

  /// Auto-receive off: devices accepted (until) / declined (until).
  final Map<String, DateTime> _acceptedUntil = {};
  final Map<String, DateTime> _declinedUntil = {};
  final Map<String, IncomingAsk> _asking = {};

  /// Open "Accept / Decline" questions (the UI shows a dialog for each).
  final ValueNotifier<List<IncomingAsk>> incomingAsks = ValueNotifier(const []);

  static const Duration _acceptWindow = Duration(minutes: 30);

  /// The answer to the last decline per device (sent back with every
  /// refused request until it may ask again).
  final Map<String, AskAnswer> _lastDecline = {};

  /// May [device] send now? Family members: yes. Guests: the user is asked;
  /// an Accept covers this transfer (each file is its own request) — or 30
  /// minutes when they ticked "don't ask again". Null = yes; otherwise the
  /// answer that refused it.
  Future<AskAnswer?> _mayReceive(TrustedDevice device, List<FileOffer> files) async {
    if (device.familyMember) return null;
    final now = DateTime.now();
    final ok = _acceptedUntil[device.id];
    if (ok != null && ok.isAfter(now)) {
      _acceptedUntil[device.id] = now.add(_quietAccept[device.id] == true ? _acceptWindow : const Duration(minutes: 2));
      return null;
    }
    final no = _declinedUntil[device.id];
    if (no != null && no.isAfter(now)) return _lastDecline[device.id] ?? const AskAnswer(accept: false);
    final ask = _asking[device.id] ??= () {
      final a = IncomingAsk(device, files.length, files.fold(0, (s, f) => s + (f.size ?? 0)));
      incomingAsks.value = [...incomingAsks.value, a];
      return a;
    }();
    AskAnswer a;
    try {
      a = await ask.answer.future
          .timeout(const Duration(minutes: 2), onTimeout: () => const AskAnswer(accept: false, timedOut: true));
    } finally {
      _asking.remove(device.id);
      incomingAsks.value = incomingAsks.value.where((x) => x != ask).toList();
    }
    // Timed out: close the dialog too.
    if (!ask.answer.isCompleted) ask.answer.complete(a);
    if (a.accept) {
      _quietAccept[device.id] = a.quiet;
      // The rest of this batch arrives as separate requests: a short window
      // (or 30 minutes when asked not to ask again).
      _acceptedUntil[device.id] = DateTime.now().add(a.quiet ? _acceptWindow : const Duration(minutes: 2));
      return null;
    }
    // Declined: the same sender can't ask again for a minute.
    _lastDecline[device.id] = a;
    _declinedUntil[device.id] = DateTime.now().add(const Duration(minutes: 1));
    return a;
  }

  final Map<String, bool> _quietAccept = {};

  /// Called by the Accept / Decline dialog.
  void answerIncoming(IncomingAsk ask, AskAnswer answer) {
    if (!ask.answer.isCompleted) ask.answer.complete(answer);
  }

  /// Last signed-in request from each paired device. Devices say "I'm
  /// here" when LocalRoll opens, check in once a minute while it is open and
  /// say "I'm leaving" when it closes; this is how the PC knows who is online.
  final Map<String, DateTime> lastSeen = {};

  /// No word for this long = gone (closed without saying so — an iPhone
  /// app swiped away gets no chance to — Wi-Fi lost, phone asleep). Phones
  /// check in every 10 s while LocalRoll is on screen, PCs every 60 s.
  static const Duration phoneWindow = Duration(seconds: 30);
  static const Duration pcWindow = Duration(seconds: 90);

  /// A paired PC says where its own server is now: remembered when it
  /// changed (its port moved, or it has a new address).
  void _followPort(String id, String? said, String ip) {
    final peer = settings.peers[id];
    final port = int.tryParse(said ?? '');
    if (peer == null || port == null || port <= 0 || port > 65535 || ip.isEmpty) return;
    if (peer.port == port && peer.lastHost == ip) return;
    DiagLog.log('server', '${peer.name} is now at $ip:$port');
    unawaited(settings.update((_) {
      peer
        ..port = port
        ..lastHost = ip;
    }));
  }

  bool isOnline(String deviceId) {
    // A live link open: there (closed the moment the app ends).
    if (_live[deviceId]?.isNotEmpty ?? false) return true;
    final t = lastSeen[deviceId];
    if (t == null) return false;
    final pc = isDesktopPlatform(settings.trusted[deviceId]?.platform ?? '');
    return DateTime.now().difference(t) < (pc ? pcWindow : phoneWindow);
  }

  // ------------------------------------------------------------ live links

  /// Open live links per device (normally one; briefly two while a phone
  /// reconnects).
  final Map<String, List<_LiveConn>> _live = {};

  bool hasLiveLink(String deviceId) => _live[deviceId]?.isNotEmpty ?? false;

  /// It is linked here, but from another network: its home address is not
  /// worth trying first.
  bool linkedFromOutside(String deviceId) => _live[deviceId]?.any((c) => c.outside) ?? false;

  /// Whose last request came from outside.
  final Set<String> _cameFromOutside = {};

  /// [deviceId] is in another network, as far as is known: its live link —
  /// or, right after it came on, its last request.
  bool isFromOutside(String deviceId) => hasLiveLink(deviceId) ? linkedFromOutside(deviceId) : isOnline(deviceId) && _cameFromOutside.contains(deviceId);

  /// Phones that told us (over their live link) where they receive.
  final Map<String, PhoneEndpoint> _phoneAt = {};

  /// Where phone [id] receives now, or null (app closed / older version).
  PhoneEndpoint? phoneEndpoint(String id) {
    final e = hasLiveLink(id) ? _phoneAt[id] : null;
    return e != null && e.away && !e.back ? null : e;
  }

  /// Phone [id] is linked from outside now, and whether it can be sent to
  /// there; null: not away.
  ({bool canSend})? phoneAway(String id) {
    final d = settings.trusted[id];
    if (d == null || isDesktopPlatform(d.platform) || !linkedFromOutside(id)) return null;
    return (canSend: phoneEndpoint(id) != null);
  }

  OnlineDevice? _describe(String id) {
    final t = settings.trusted[id];
    if (t == null) return null;
    // Away: other devices cannot send to it (it connects back only here).
    final at = phoneEndpoint(id);
    final ep = at == null || at.away ? null : at;
    return OnlineDevice(id: id, name: t.name, platform: t.platform, host: ep?.host, port: ep?.port, fingerprint: ep?.fingerprint);
  }

  /// Tell every other linked device that [id] came / went.
  void _broadcast(String id, {required bool online}) {
    final d = _describe(id);
    final msg = online ? (d == null ? null : LiveMessage.up(d)) : LiveMessage.down(id);
    if (msg == null) return;
    for (final e in _live.entries) {
      // (Not a friend's PC: this home's devices are none of its business.)
      if (e.key == id || (settings.trusted[e.key]?.remote ?? true)) continue;
      for (final c in e.value) {
        try {
          c.ws.add(msg);
        } catch (_) {}
      }
    }
  }

  Future<void> _openLive(HttpRequest req, TrustedDevice device, {required bool wasOnline, required bool secure, bool outside = false}) async {
    final session = req.uri.queryParameters['session'] ?? '';
    // A phone says where it receives (PC → phone sending), and — only over
    // HTTPS — the secret to show when sending there.
    final rport = int.tryParse(req.uri.queryParameters['rport'] ?? '');
    final rfp = req.uri.queryParameters['rfp'];
    final rtk = secure ? req.uri.queryParameters['rtk'] : null;
    final host = req.connectionInfo?.remoteAddress.address;
    final WebSocket ws;
    try {
      ws = await WebSocketTransformer.upgrade(req);
    } catch (_) {
      return;
    }
    ws.pingInterval = livePingInterval;
    final list = _live.putIfAbsent(device.id, () => []);
    // An older link of the same device is stale (the app was closed and
    // opened again before that link died): drop it. A different session
    // means it really left and came back — announce it again.
    final before = _presenceSession[device.id];
    final again = wasOnline && before != null && before != session;
    for (final old in list.toList()) {
      list.remove(old);
      unawaited(old.ws.close(WebSocketStatus.goingAway).catchError((_) {}));
    }
    final conn = _LiveConn(ws, session, outside: outside, snaps: req.uri.queryParameters['snap'] == '1');
    list.add(conn);
    if (rport != null && rfp != null && rfp.isNotEmpty && host != null && !isDesktopPlatform(device.platform)) {
      // From outside it comes in through the helper on 127.0.0.1: that is
      // not where the phone is (until beta.223 it was taken for it).
      _phoneAt[device.id] = PhoneEndpoint(outside ? PhoneEndpoint.backHost : host, outside ? 1 : rport, rfp,
          (rtk == null || rtk.isEmpty || rtk.length > 128) ? null : rtk, outside, outside && req.uri.queryParameters['rback'] == '1');
    }
    _presenceSession[device.id] = session;
    lastSeen[device.id] = DateTime.now();
    final others = onlineNow?.call() ?? {for (final id in lastSeen.keys) if (isOnline(id)) id};
    ws.add(LiveMessage.hello(
      family: device.familyMember,
      access: device.libraryAccess,
      p2p: device.outsideCert != null ? p2pAddress : null,
      online: [
        for (final id in others)
          if (id != device.id && !device.remote) ?_describe(id),
      ],
    ));
    final asked = _backupAsked.remove(device.id);
    if (asked != null && DateTime.now().difference(asked) < const Duration(hours: 1)) {
      try {
        ws.add(LiveMessage.backup());
      } catch (_) {}
    }
    if (!wasOnline) {
      notifyListeners();
      onPresence?.call(device.id, true);
      _broadcast(device.id, online: true);
    } else if (again) {
      _arrivals.add(device.id);
      _broadcast(device.id, online: true);
    }
    ws.listen((_) {}, onDone: () => _closedLive(device.id, conn), onError: (_) => _closedLive(device.id, conn), cancelOnError: true);
  }

  void _closedLive(String id, _LiveConn conn) {
    final list = _live[id];
    if (list == null || !list.remove(conn)) return; // replaced by a newer link
    if (list.isEmpty) _live.remove(id);
    if (hasLiveLink(id)) return;
    _phoneAt.remove(id);
    // Gone now (not after the usual quiet time).
    lastSeen.remove(id);
    notifyListeners();
    onPresence?.call(id, false);
    _broadcast(id, online: false);
  }

  // --------------------------------------------- devices removed (beta.250)
  //
  // Six places take a device off the list. What has to end with it ends
  // here, whichever it was: until beta.249 its link stayed open, and what
  // it had been allowed waited for the next device with its id.

  /// Paired devices and since when; the same id paired anew is another one.
  Map<String, int>? _paired;

  /// Friends' PCs paused here.
  Set<String> _pausedNow = {};

  /// Set by AppServices: what is not the server's (sending to it, control).
  void Function(String deviceId)? onRemoved;

  void _watchPaired() {
    if (_paired != null) return;
    _paired = {for (final t in settings.trusted.values) t.id: t.pairedMs};
    settings.addListener(_onPairedChanged);
  }

  void _onPairedChanged() {
    final before = _paired;
    if (before == null) return;
    final now = _paired = {for (final t in settings.trusted.values) t.id: t.pairedMs};
    var any = false;
    for (final MapEntry(key: id, value: since) in before.entries) {
      if (now[id] == since) continue;
      any = true;
      _cutOff(id, 'removed');
      _owners.forget(id);
      _quietAccept.remove(id);
      onRemoved?.call(id);
    }
    if (any) unawaited(outsideChanged());
  }

  /// A friend's PC paused, or going on.
  void pausedChanged(String id) {
    final t = settings.trusted[id];
    if (t == null || !t.remote || t.outsideOn) {
      _pausedNow.remove(id);
    } else if (_pausedNow.add(id)) {
      _cutOff(id, 'paused');
    }
  }

  /// Nothing goes on with [id]: its links closed, what it was sending
  /// stopped, its open questions answered with no.
  void _cutOff(String id, String why) {
    DiagLog.log('pair', '$id: $why, everything with it ended');
    final links = _live.remove(id) ?? const <_LiveConn>[];
    for (final c in links) {
      unawaited(c.ws.close(WebSocketStatus.goingAway).catchError((Object _) {}));
    }
    _phoneAt.remove(id);
    phones.forget(id);
    _presenceSession.remove(id);
    _cameFromOutside.remove(id);
    _backupAsked.remove(id);
    _acceptedUntil.remove(id);
    _declinedUntil.remove(id);
    final ask = _asking[id];
    if (ask != null && !ask.answer.isCompleted) ask.answer.complete(const AskAnswer(accept: false));
    for (final m in membershipAsks.value) {
      if (m.device.id == id && !m.answer.isCompleted) m.answer.complete(false);
    }
    for (final s in _sessions.values.where((s) => s.device.id == id && !s.ended).toList()) {
      _stopSession(s.device, s, StopWhy.cancelled);
      for (final o in s.offers.values) {
        final path = _partPath(s.device, o);
        unawaited(_withPart(path, () => _parts.leave(path, cancelled: true)).catchError((Object _) {}));
      }
    }
    if (lastSeen.remove(id) != null || links.isNotEmpty) {
      _broadcast(id, online: false);
      onPresence?.call(id, false);
    }
    notifyListeners();
  }

  /// A device's family membership changed: tell it.
  void _tellMembership(TrustedDevice d) {
    for (final c in _live[d.id] ?? const <_LiveConn>[]) {
      try {
        c.ws.add(LiveMessage.you(family: d.familyMember, access: d.libraryAccess));
      } catch (_) {}
    }
  }

  /// Move a paired device in or out of the family group (from the UI).
  Future<void> setFamily(String id, bool family) async {
    // Becoming a guest also drops what it may do with the library back to
    // the guest default (can't look); back in the family it may look again.
    await settings.update((s) {
      final d = s.trusted[id];
      if (d == null) return;
      if (!family && d.familyMember) d.access = null;
      d.familyMember = family;
    });
    final d = settings.trusted[id];
    if (d != null) _tellMembership(d);
    if (family) {
      _acceptedUntil.remove(id);
    }
  }

  /// What a paired device may do with the library (from the UI): saved,
  /// and the device is told at once (its delete button appears / goes).
  Future<void> setAccess(String id, LibraryAccess? access) async {
    await settings.update((s) => s.trusted[id]?.access = access);
    final d = settings.trusted[id];
    if (d != null) _tellMembership(d);
  }

  /// Photos were deleted from the library: every linked device asks for
  /// /changes now (a phone shows "not backed up any more" without waiting).
  /// Many deletions in a row are told once.
  Timer? _changedSoon;
  int _deletionsSeen = 0;

  void _onLibraryDeletions() {
    if (library.deletions.value == _deletionsSeen) return;
    _deletionsSeen = library.deletions.value;
    _changedSoon?.cancel();
    _changedSoon = Timer(const Duration(milliseconds: 800), () {
      final msg = LiveMessage.changed();
      var n = 0;
      for (final MapEntry(key: id, value: list) in _live.entries) {
        if (settings.trusted[id]?.remote ?? true) continue;
        for (final c in list) {
          try {
            c.ws.add(msg);
            n++;
          } catch (_) {}
        }
      }
      if (n > 0) DiagLog.log('live', 'told $n linked device(s): library changed');
    });
  }

  /// "Make me a family member" requests waiting for the user here.
  final ValueNotifier<List<MembershipAsk>> membershipAsks = ValueNotifier(const []);

  void answerMembership(MembershipAsk ask, {required bool allow}) {
    if (!ask.answer.isCompleted) ask.answer.complete(allow);
  }

  Future<void> _membership(HttpRequest req, TrustedDevice device) async {
    final body = await _readJson(req);
    final want = body['family'] == true;
    // Leaving is always allowed (it only adds questions for the leaver).
    if (!want || device.familyMember) {
      if (device.familyMember != want) await setFamily(device.id, want);
      return _json(req.response, 200, {'family': device.familyMember});
    }
    if (membershipAsks.value.any((a) => a.device.id == device.id)) {
      return _json(req.response, 429, {'error': 'too_many_attempts'});
    }
    final ask = MembershipAsk(device);
    membershipAsks.value = [...membershipAsks.value, ask];
    bool yes;
    try {
      yes = await ask.answer.future.timeout(const Duration(minutes: 2), onTimeout: () => false);
    } finally {
      membershipAsks.value = membershipAsks.value.where((a) => a != ask).toList();
    }
    if (!ask.answer.isCompleted) ask.answer.complete(false); // timed out: close the dialog
    if (yes) await setFamily(device.id, true);
    return _json(req.response, 200, {'family': settings.trusted[device.id]?.familyMember ?? false});
  }

  /// Each app start (or return after leaving) has its own id: a new one from
  /// a device we still thought online means it was closed and opened again
  /// in between — announced as "online" again.
  final Map<String, String> _presenceSession = {};

  /// Devices that go quiet drop offline by time alone: look every 3 s and
  /// tell the listeners (dots, notes) when the set changed.
  Timer? _presenceTick;
  Set<String> _onlineBefore = const {};

  void _tickPresence() {
    final now = {for (final id in lastSeen.keys) if (isOnline(id)) id};
    if (now.length != _onlineBefore.length || !now.containsAll(_onlineBefore)) {
      _onlineBefore = now;
      notifyListeners();
    }
  }

  /// A device came back while still counted online (see [_presenceSession]).
  final StreamController<String> _arrivals = StreamController.broadcast();
  Stream<String> get arrivals => _arrivals.stream;

  /// Set by AppServices: a paired device said it is here / leaving (lets
  /// the PC list react at once).
  void Function(String deviceId, bool online)? onPresence;

  /// Set by AppServices: every paired device online now (phones and PCs).
  Set<String> Function()? onlineNow;

  // ------------------------------------------------- browsing (set by AppServices)

  /// Small JPEG for the grid / JPEG for the screen (made with ffmpeg).
  Future<File?> Function(MediaItem item)? thumbnail;
  Future<File?> Function(MediaItem item)? display;

  /// A phone controlling this PC (its own pages: "Other files on this PC"
  /// and later more). Set by AppServices; answers the request itself.
  Future<void> Function(HttpRequest req, TrustedDevice device, String path)? remote;

  /// Sends [f] (ranges for video), for [remote].
  Future<void> serveFile(HttpRequest req, File f) => _serveFile(req, f, _contentType(f.path));

  /// Small picture of a received file (PDF first page, photo, video frame),
  /// or null when there is none (Office files: the phone draws those).
  Future<File?> Function(String path)? fileThumbnail;

  /// Deletes library items; how many are gone. Default: into [trash]
  /// ("Recently deleted", 30 days).
  Future<int> Function(List<MediaItem> items)? deleter;

  /// LocalRoll's own recordings: hidden from phones not allowed to see them.
  bool Function(MediaItem item, String deviceId)? hiddenRecording;

  /// Send [items] to phone [d] the usual way (converted, it saves them);
  /// how many were queued. Throws [StateError] when it can't receive now.
  Future<int> Function(TrustedDevice d, List<MediaItem> items)? sendToPhone;

  /// Failed sign-ins per address, to slow down guessing.
  final Map<String, List<DateTime>> _failures = {};
  String? error;
  final Map<String, _UploadSession> _sessions = {};

  /// Ordinary files (PC → PC) that arrived, by device|asset: a retried
  /// "complete" whose answer was lost still gets "saved", and a folder sent
  /// on after a restart does not begin anew (kept since beta.229).
  late final DoneFiles _done = DoneFiles(File('${settings.dataDir.path}${Platform.pathSeparator}received_done.jsonl'));

  /// Half-received files being written.
  late final PartFiles _parts = PartFiles()..alone = _withPart;

  /// Gives Keepnear's installer to this person's other PCs.
  Updater? updater;

  /// Found damaged when it was sent again: the new one takes its place.
  final Map<String, String> _spoilt = {};

  /// Bytes on their way in now, by half-received file (two pieces can be).
  final Map<String, int> _flying = {};

  /// PIN currently shown on screen; changes after every successful pairing.
  final ValueNotifier<String> pin = ValueNotifier(randomPin());

  /// A second LocalRoll was started: bring this window to the front.
  void Function()? onShowRequested;

  /// A second copy of the app was started with these files (this PC only).
  void Function(List<String> paths)? onOpenRequested;

  /// "Send to → Keepnear" in Explorer: these files, to a device to choose.
  void Function(List<String> paths)? onSendRequested;

  /// Explorer's "Edit with Keepnear" (PDF), handed over by a second copy.
  void Function(List<String> paths)? onEditRequested;

  /// Explorer's "Copy to Keepnear library" (files handed over).
  void Function(List<String> paths)? onCopyInRequested;

  /// The transfer history (what arrives is written into it).
  TransferLog? log;

  /// Phones asked to back up while they were away: asked when they connect.
  final Map<String, DateTime> _backupAsked = {};

  /// A phone's Office file made into a PDF here (by this PC's Office).
  Future<void> _officePdf(HttpRequest req, TrustedDevice device) async {
    final res = req.response;
    final name = sanitizeFileName(req.uri.queryParameters['name'] ?? 'document.docx');
    if (!OfficePdf.handles(name)) return _json(res, 400, {'error': 'not_office'});
    if (!await OfficePdf.available()) return _json(res, 409, {'error': 'no_office'});
    final tmp = await Directory.systemTemp.createTemp('lr_office');
    try {
      final src = File('${tmp.path}${Platform.pathSeparator}$name');
      final sink = src.openWrite();
      var n = 0;
      await for (final chunk in req) {
        n += chunk.length;
        if (n > 200 * 1024 * 1024) {
          await sink.close();
          return _json(res, 413, {'error': 'too_big'});
        }
        sink.add(chunk);
      }
      await sink.close();
      final dot = name.lastIndexOf('.');
      final out = '${tmp.path}${Platform.pathSeparator}${dot > 0 ? name.substring(0, dot) : name}.pdf';
      final err = await OfficePdf.convert(src.path, out);
      if (err != null) return _json(res, 500, {'error': 'convert_failed', if (err == tr('tool.old_macros')) 'why': 'old_macros'});
      DiagLog.log('tools', '${device.name}: an Office file made into a PDF');
      res.statusCode = 200;
      res.headers.contentType = ContentType('application', 'pdf');
      res.contentLength = await File(out).length();
      await res.addStream(File(out).openRead());
      await res.close();
    } finally {
      unawaited(tmp.delete(recursive: true).then((_) {}, onError: (_) {}));
    }
  }

  // ------------------------------------------- connecting back (beta.213)

  final Map<String, ({String device, Completer<Socket> done})> _reverseWait = {};

  /// A connection to PC [deviceId] in another home, which has no open port:
  /// it is asked over the link it keeps here to connect back; that
  /// connection is handed over (this PC's own TLS to it runs on top).
  Future<Socket> reverseSocket(String deviceId) async {
    final conns = _live[deviceId] ?? const <_LiveConn>[];
    if (conns.isEmpty) throw const SocketException('not linked');
    final id = randomId(24);
    final done = Completer<Socket>();
    _reverseWait[id] = (device: deviceId, done: done);
    for (final c in conns) {
      try {
        c.ws.add(LiveMessage.reverse(id));
      } catch (_) {}
    }
    try {
      return await _plain(await done.future.timeout(const Duration(seconds: 12)));
    } finally {
      _reverseWait.remove(id);
    }
  }

  /// A handed-over connection cannot carry TLS itself (Dart's TLS needs a
  /// real socket): joined to one end of a socket pair on 127.0.0.1, the
  /// other end returned.
  static Future<Socket> _plain(Socket handed) async {
    final srv = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    try {
      final inner = srv.first;
      final outer = await Socket.connect(InternetAddress.loopbackIPv4, srv.port);
      final peer = await inner.timeout(const Duration(seconds: 3));
      unawaited(joinSockets(handed, peer));
      return outer;
    } finally {
      await srv.close();
    }
  }

  Future<void> _reverseIn(HttpRequest req, TrustedDevice device) async {
    final w = _reverseWait.remove(req.uri.queryParameters['id'] ?? '');
    await req.drain<void>();
    if (w == null || w.device != device.id || w.done.isCompleted) {
      return _json(req.response, 404, {'error': 'not_asked'});
    }
    final res = req.response
      ..statusCode = HttpStatus.switchingProtocols
      ..headers.set(HttpHeaders.connectionHeader, 'Upgrade')
      ..headers.set(HttpHeaders.upgradeHeader, 'keepnear-reverse');
    try {
      w.done.complete(await res.detachSocket(writeHeaders: true));
    } catch (e) {
      if (!w.done.isCompleted) w.done.completeError(e);
    }
  }

  // ------------------------------------------------ a photo from a phone

  final Map<String, SnapWait> _snaps = {};

  /// Phone [id] is there and can be asked for a photo.
  bool canSnap(String id) => (_live[id] ?? const <_LiveConn>[]).any((c) => c.snaps);

  /// Asks phone [id] for a photo ([use], [app]: see [LiveMessage.snap]).
  /// Null: it is not there.
  SnapWait? askSnap(String id, {required String use, String? app, void Function()? onOpen}) {
    final w = SnapWait(randomId(24), id, onOpen);
    var told = false;
    for (final c in _live[id] ?? const <_LiveConn>[]) {
      if (!c.snaps) continue;
      try {
        c.ws.add(LiveMessage.snap(w.id, use: use, app: app));
        told = true;
      } catch (_) {}
    }
    if (!told) return null;
    _snaps[w.id] = w;
    unawaited(w.photo.future.whenComplete(() => _snaps.remove(w.id)).then((_) {}, onError: (Object _) {}));
    return w;
  }

  /// Not needed any more: the question there goes away.
  void dropSnap(SnapWait w) {
    if (w.photo.isCompleted) return;
    w.photo.complete(null);
    for (final c in _live[w.deviceId] ?? const <_LiveConn>[]) {
      try {
        c.ws.add(LiveMessage.snapOver(w.id));
      } catch (_) {}
    }
  }

  static const int _mostPhoto = 40 * 1024 * 1024;

  /// The request's bytes; null: more than [most].
  Future<List<int>?> _bytes(HttpRequest req, int most) async {
    final b = BytesBuilder(copy: false);
    var over = req.contentLength > most;
    await for (final d in req) {
      if (over) continue;
      b.add(d);
      if (b.length > most) over = true;
    }
    return over ? null : b.takeBytes();
  }

  static bool _isJpeg(List<int> b) => b.length > 4 && b[0] == 0xFF && b[1] == 0xD8 && b[2] == 0xFF;

  Future<void> _snapIn(HttpRequest req, TrustedDevice device, String id) async {
    final w = _snaps[id];
    if (w == null || w.deviceId != device.id || w.photo.isCompleted) {
      await req.drain<void>();
      return _json(req.response, 404, {'error': 'over'});
    }
    if (req.headers.contentType?.mimeType == 'application/json') {
      final j = await _readJson(req);
      if (j['open'] == true) {
        w.onOpen?.call();
      } else if (!w.photo.isCompleted) {
        w.photo.complete(null);
      }
      return _json(req.response, 200, {'ok': true});
    }
    final b = await _bytes(req, _mostPhoto);
    if (b == null) return _json(req.response, 413, {'error': 'too_large'});
    if (!_isJpeg(b)) return _json(req.response, 400, {'error': 'bad_request'});
    if (w.photo.isCompleted) return _json(req.response, 404, {'error': 'over'});
    DiagLog.log('snap', '${device.name}: a photo, ${b.length} bytes');
    w.photo.complete(b);
    return _json(req.response, 200, {'ok': true});
  }

  /// Reads the words in a picture (the app sets it: Windows' own reader);
  /// null: this PC can't.
  Future<String?> Function(String path)? readPicture;
  int _reading = 0;

  /// A phone's photo in, its words out (beta.240); the photo is not kept.
  Future<void> _ocr(HttpRequest req, TrustedDevice device) async {
    if (_reading >= 3) {
      await req.drain<void>();
      return _json(req.response, 429, {'error': 'busy'});
    }
    _reading++;
    File? f;
    try {
      final b = await _bytes(req, _mostPhoto);
      if (b == null) return await _json(req.response, 413, {'error': 'too_large'});
      if (!_isJpeg(b)) return await _json(req.response, 400, {'error': 'bad_request'});
      f = File('${Directory.systemTemp.path}${Platform.pathSeparator}keepnear-read-${randomId(12)}.jpg');
      await f.writeAsBytes(b, flush: true);
      final t = await readPicture?.call(f.path);
      DiagLog.log('ocr', 'for ${device.name}: ${t == null ? 'not read' : '${t.length} characters'}');
      if (t == null) return await _json(req.response, 409, {'error': 'no_reader'});
      return await _json(req.response, 200, {'text': t});
    } finally {
      _reading--;
      try {
        await f?.delete();
      } catch (_) {}
    }
  }

  /// "Back up now" from this PC: the phone (Keepnear open on it) starts
  /// backing up here. Not connected: asked as soon as it connects (within
  /// an hour). True: told now.
  bool askBackup(String id) {
    final conns = _live[id] ?? const <_LiveConn>[];
    var told = false;
    for (final c in conns) {
      try {
        c.ws.add(LiveMessage.backup());
        told = true;
      } catch (_) {}
    }
    if (told) {
      _backupAsked.remove(id);
    } else {
      _backupAsked[id] = DateTime.now();
    }
    DiagLog.log('backup', 'asked ${told ? '' : '(later) '}a phone to back up');
    return told;
  }
  int _failedPinAttempts = 0;

  /// Tap-to-pair requests; the UI shows an Allow / Deny dialog for each.
  final ValueNotifier<List<PendingPair>> pairRequests = ValueNotifier(const []);
  final Map<String, PendingPair> _pairs = {};

  bool get running => _mux != null;
  int get port => _mux?.port ?? settings.port;

  /// Ports tried in order. Windows reserves whole blocks of ports for
  /// Hyper-V / WSL / Docker ("excluded port ranges", usually inside
  /// 49152–65535), so fall back to ports outside that range and finally to
  /// any free port. Phones learn the actual port from the QR code / mDNS.
  List<int> get _candidatePorts => {
        settings.port,
        LrProtocol.defaultPort,
        ...LrProtocol.fallbackPorts,
        0, // let the OS pick
      }.toList();

  Future<void> start() async {
    await stop();
    _watchPaired();
    _presenceTick ??= Timer.periodic(const Duration(seconds: 3), (_) => _tickPresence());
    if (!_watchingDeletions) {
      _watchingDeletions = true;
      _deletionsSeen = library.deletions.value;
      library.deletions.addListener(_onLibraryDeletions);
      library.visibility.addListener(_announceLibrary);
      // Renamed, deleted, restored received files: browsing phones too.
      files.changes.addListener(_announceLibrary);
    }
    final failures = <String>[];
    for (final p in _candidatePorts) {
      try {
        // One port for both: HTTPS for updated devices, plain HTTP for
        // older phones (see port_mux.dart).
        final mux = await PortMux.bind(InternetAddress.anyIPv4, p, tls?.context);
        final plain = HttpServer.listenOn(mux.plain)..idleTimeout = const Duration(minutes: 2);
        plain.listen((r) => _handle(r, secure: false), onError: (Object e) => debugPrint('server error: $e'));
        final secure = HttpServer.listenOn(mux.secure)..idleTimeout = const Duration(minutes: 2);
        secure.listen((r) => _handle(r, secure: true), onError: (Object e) => debugPrint('server error: $e'));
        _mux = mux;
        _plainHttp = plain;
        _secureHttp = secure;
        error = null;
        if (mux.port != settings.port) {
          // Remember the working port so it stays stable across restarts.
          await settings.update((s) => s.port = mux.port);
        }
        break;
      } on SocketException catch (e) {
        final code = e.osError?.errorCode;
        failures.add('$p${code != null ? ' (${tr('receive.port_error', {'code': code})})' : ''}');
      }
    }
    if (_mux == null) {
      error = tr('receive.no_port', {'ports': failures.join(', ')});
      DiagLog.log('server', 'no port: ${failures.join(', ')}');
    } else {
      DiagLog.log('server', 'listening on ${_mux!.port} (https: ${tls != null})');
      // Told to paired PCs with each request: they follow a change of port.
      LrClient.ownPort = _mux!.port;
    }
    notifyListeners();
  }

  Future<void> stop() async {
    // Close live links first: the other devices see us leave at once.
    for (final list in _live.values.toList()) {
      for (final c in list.toList()) {
        try {
          await c.ws.close(WebSocketStatus.goingAway).timeout(const Duration(milliseconds: 300));
        } catch (_) {}
      }
    }
    _live.clear();
    await _plainHttp?.close(force: true);
    await _secureHttp?.close(force: true);
    await _parts.closeAll();
    await _mux?.close();
    _plainHttp = null;
    _secureHttp = null;
    _mux = null;
  }

  void rotatePin() {
    pin.value = randomPin();
    _failedPinAttempts = 0;
  }

  bool _watchingDeletions = false;

  @override
  void dispose() {
    _presenceTick?.cancel();
    _changedSoon?.cancel();
    _addedSoon?.cancel();
    _librarySoon?.cancel();
    if (_watchingDeletions) {
      library.deletions.removeListener(_onLibraryDeletions);
      library.visibility.removeListener(_announceLibrary);
      files.changes.removeListener(_announceLibrary);
    }
    stop();
    unawaited(closeOutside());
    pin.dispose();
    super.dispose();
  }

  // ---------------------------------------------------------------- routing

  /// Too many failed sign-ins from [ip] in the last 10 minutes.
  bool _blocked(String ip) {
    final list = _failures[ip];
    if (list == null) return false;
    list.removeWhere((t) => DateTime.now().difference(t) > const Duration(minutes: 10));
    if (list.isEmpty) _failures.remove(ip);
    return (list.length) >= 20;
  }

  void _failed(String ip) {
    (_failures[ip] ??= []).add(DateTime.now());
    if (_failures.length > 1000) _failures.remove(_failures.keys.first);
  }

  Future<void> _handle(HttpRequest req, {required bool secure, bool outside = false}) async {
    final res = req.response;
    try {
      final path = req.uri.path;
      final segs = req.uri.pathSegments;
      final remote = req.connectionInfo?.remoteAddress;
      var ip = remote?.address ?? '';

      if (outside) {
        // Handed over by the helper: who it really is, and which device
        // its certificate proved.
        final rp = req.connectionInfo?.remotePort ?? -1;
        ip = 'o:${_outMux?.addressOf(rp) ?? '?'}';
        final certDevice = _outMux?.deviceOf(rp);
        // No certificate, an invitation open (beta.211): asking to pair
        // with the code, and reading the answer — nothing else.
        if (certDevice == '') {
          final ask = req.method == 'POST' && path == LrProtocol.pathPairRequest;
          final answer = req.method == 'GET' && segs.length == 4 && '/${segs.take(3).join('/')}' == LrProtocol.pathPairRequest;
          if (_blocked(ip)) {
            await req.drain<void>();
            return _json(res, 429, {'error': 'too_many_attempts'});
          }
          if (ask) return await _pairRequest(req, secure: true, fromAfar: ip.substring(2));
          if (answer) return await _pairRequestStatus(req, segs[3]);
          _outsideFailed(ip.substring(2), 'no certificate (only asking to pair is open)');
          await req.drain<void>();
          return _json(res, 401, {'error': 'not_paired'});
        }
        // What only home may do: pairing, this PC's own requests.
        if (path.startsWith('/local/') ||
            path == LrProtocol.pathPair && req.method != 'DELETE' ||
            path.startsWith(LrProtocol.pathPairRequest) ||
            path == LrProtocol.pathOutside) {
          await req.drain<void>();
          return _json(res, 403, {'error': 'home_only'});
        }
        if (_blocked(ip)) {
          await req.drain<void>();
          return _json(res, 429, {'error': 'too_many_attempts'});
        }
        if (!(req.method == 'GET' && path == LrProtocol.pathInfo)) {
          final device = await _authenticate(req);
          // The sign-in and the certificate must be the same device.
          if (device == null || !device.secure || device.id != certDevice || !device.outsideOn) {
            _outsideFailed(ip.substring(2), device == null
                ? 'sign-in not accepted'
                : !device.outsideOn
                    ? '${device.name} not allowed from outside'
                    : 'certificate and sign-in are different devices');
            await req.drain<void>();
            return _json(res, 401, {'error': 'not_paired'});
          }
          // Controlling this PC: not from outside (for now).
          if (path.startsWith('${LrProtocol.pathRemote}/') || path == LrProtocol.pathPhones || path.startsWith('${LrProtocol.pathPhones}/')) {
            await req.drain<void>();
            return _json(res, 403, {'error': 'home_only'});
          }
          _outsideSeen(device, ip.substring(2));
          // Its owner there? (beta.225; pictures and files, the clipboard,
          // deleting — sending goes without.)
          if (req.method == 'POST' && path == LrProtocol.pathOwner) return await _ownerAnswer(req, device, ip.substring(2));
          final need = ownerNeeded(req.method, path);
          if (need != null && !_owners.allows(device, need, req.headers.value(LrProtocol.headerPass))) {
            await req.drain<void>();
            if (OwnerPasses.key(device.outsideOwner) == null) return _json(res, 403, {'error': 'owner_unset'});
            return _json(res, 403, {'error': 'owner_check', 'what': need, 'n': _owners.ask(device, need)});
          }
        }
      } else if (remote == null || !isLanAddress(remote)) {
        // Home / office networks only: a port forwarded from the internet
        // must not expose the library (outside goes through the helper).
        await req.drain<void>();
        return _json(res, 403, {'error': 'not_lan'});
      }

      if (req.method == 'POST' && path == LrProtocol.pathLocalShow) {
        // Only from this computer.
        final local = _fromHere(req);
        await req.drain<void>();
        if (local) onShowRequested?.call();
        return _json(res, local ? 200 : 403, {'ok': local});
      }
      if (req.method == 'POST' && path == LrProtocol.pathLocalOpen) {
        // Only from this computer; just file paths, opened in the player.
        final local = _fromHere(req);
        if (!local) {
          await req.drain<void>();
          return _json(res, 403, {'ok': false});
        }
        try {
          final bytes = <int>[];
          await for (final chunk in req) {
            bytes.addAll(chunk);
            if (bytes.length > 256 * 1024) throw const FormatException('too big');
          }
          final j = jsonDecode(utf8.decode(bytes));
          final paths = [for (final p in (j is Map && j['paths'] is List ? j['paths'] as List : const [])) if (p is String) p];
          final list = paths.take(5000).toList();
          if (j is Map && j['send'] == true) {
            onSendRequested?.call(list);
          } else if (j is Map && j['copyIn'] == true) {
            onCopyInRequested?.call(list.take(2000).toList());
          } else if (j is Map && j['edit'] == true) {
            onEditRequested?.call(list.take(1).toList());
          } else {
            onOpenRequested?.call(list.take(500).toList());
          }
          return _json(res, 200, {'ok': true});
        } catch (_) {
          return _json(res, 400, {'ok': false});
        }
      }
      if (req.method == 'GET' && path == LrProtocol.pathInfo) {
        return _json(res, 200, settings.deviceInfo.toJson());
      }
      if (_blocked(ip)) {
        await req.drain<void>();
        return _json(res, 429, {'error': 'too_many_attempts'});
      }
      if (req.method == 'POST' && path == LrProtocol.pathPair) {
        return await _pair(req, secure: secure, ip: ip);
      }
      if (req.method == 'GET' && path == LrProtocol.pathAvatar) {
        return await _avatar(req);
      }
      if (req.method == 'POST' && path == LrProtocol.pathPairRequest) {
        return await _pairRequest(req, secure: secure);
      }
      if (req.method == 'GET' && segs.length == 4 && '/${segs.take(3).join('/')}' == LrProtocol.pathPairRequest) {
        return await _pairRequestStatus(req, segs[3]);
      }

      final device = await _authenticate(req);
      if (device == null) {
        _failed(ip);
        await req.drain<void>();
        return _json(res, 401, {'error': 'not_paired'});
      }
      final wasOnline = isOnline(device.id);
      lastSeen[device.id] = DateTime.now();
      final moved = outside ? _cameFromOutside.add(device.id) : _cameFromOutside.remove(device.id);
      if (moved && wasOnline) notifyListeners();
      if (!outside) _followPort(device.id, req.headers.value(LrProtocol.headerPort), ip);
      if (!wasOnline && !(path == LrProtocol.pathLive)) notifyListeners(); // came online
      try {
        return await _signedIn(req, res, device, path, segs, secure: secure, wasOnline: wasOnline, outside: outside);
      } finally {
        // Still here when it ends (unless this was its "I'm leaving").
        if (lastSeen.containsKey(device.id)) lastSeen[device.id] = DateTime.now();
      }
    } on _TooLarge {
      try {
        await _json(res, 413, {'error': 'too_large'});
      } catch (_) {}
    } on FormatException {
      try {
        await _json(res, 400, {'error': 'bad_request'});
      } catch (_) {}
    } on TypeError {
      // A field of the wrong type in the request.
      try {
        await _json(res, 400, {'error': 'bad_request'});
      } catch (_) {}
    } catch (e, st) {
      DiagLog.error('server', e, st);
      debugPrint('request failed: $e\n$st');
      try {
        await _json(res, 500, {'error': e.toString()});
      } catch (_) {
        // Response already started or socket gone.
      }
    }
  }

  /// From another copy of Keepnear started by this person on this PC. A web
  /// page in a browser here also comes from "this PC" (until beta.249 it
  /// could have files opened): it cannot read the word in [LocalWord], and
  /// says where it comes from.
  bool _fromHere(HttpRequest req) =>
      (req.connectionInfo?.remoteAddress.isLoopback ?? false) &&
      req.headers.value('origin') == null &&
      localWord != null &&
      sameSecret(localWord!, req.headers.value(LocalWord.header) ?? '');

  /// Requests from a paired device (already signed in).
  Future<void> _signedIn(
    HttpRequest req,
    HttpResponse res,
    TrustedDevice device,
    String path,
    List<String> segs, {
    required bool secure,
    required bool wasOnline, bool outside = false,
  }) async {
    {
      // A PC from another home (beta.211): files both ways, being online,
      // unpairing — nothing else (no clipboard, library, tools, texts).
      if (device.remote &&
          !(path.startsWith(LrProtocol.pathSessions) ||
              path == LrProtocol.pathLive ||
              path == LrProtocol.pathPresence ||
              path == LrProtocol.pathReverse ||
              path == LrProtocol.pathPair && req.method == 'DELETE')) {
        await req.drain<void>();
        return _json(res, 403, {'error': 'not_allowed'});
      }
      // A PC from afar connecting back as asked (beta.213).
      if (req.method == 'POST' && path == LrProtocol.pathReverse) return _reverseIn(req, device);
      // Paired over HTTPS (or already moved to it): plain HTTP is refused,
      // so a token seen on the network earlier is of no use.
      if (device.secure && !secure) {
        await req.drain<void>();
        return _json(res, 426, {'error': 'upgrade_required'});
      }
      // Older pairing, now over HTTPS: hand out a new token and stop
      // accepting plain HTTP from this device.
      if (req.method == 'POST' && path == LrProtocol.pathUpgrade) {
        await req.drain<void>();
        if (!secure) return _json(res, 426, {'error': 'upgrade_required'});
        final token = randomId(40);
        await settings.update((s) {
          final d = s.trusted[device.id];
          if (d == null) return;
          d.setToken(token);
          d.secure = true;
        });
        return _json(res, 200, {'token': token});
      }

      if (req.method == 'POST' && path == LrProtocol.pathSessions) {
        return await _createSession(req, device);
      }
      // At home: where to find this PC when away; POST also hands over
      // the device's certificate for outside (beta.207).
      if ((req.method == 'GET' || req.method == 'POST') && path == LrProtocol.pathOutside) {
        if (req.method == 'POST') {
          final body = await _readJson(req);
          final pem = body['cert'];
          if (pem is String && pem.contains('BEGIN CERTIFICATE') && pem.length < 8000) {
            try {
              SecurityContext(withTrustedRoots: false).setTrustedCertificatesBytes(utf8.encode(pem));
              if (device.outsideCert != pem) {
                device.outsideCert = pem;
                await settings.save();
                DiagLog.log('server', 'outside certificate from ${device.name}');
                unawaited(outsideChanged());
              }
            } catch (e) {
              DiagLog.log('server', 'outside certificate from ${device.name} unusable: $e');
            }
          }
          // The key its owner confirms with from outside (beta.225).
          final owner = body['owner'];
          if (owner is String && owner != device.outsideOwner && OwnerPasses.key(owner) != null) {
            device.outsideOwner = owner;
            _owners.forget(device.id);
            await settings.save();
            DiagLog.log('server', 'owner key from ${device.name}');
          }
        } else {
          await req.drain<void>();
        }
        return _json(res, 200, {
          'p2p': ?p2pAddress,
          'allowed': device.outsideOn,
          'registered': device.outsideCert != null,
        });
      }
      // The phone chose "Forget this PC": stop trusting it here too.
      if (req.method == 'DELETE' && path == LrProtocol.pathPair) {
        await settings.update((s) {
          s.trusted.remove(device.id);
          s.peers.remove(device.id); // another PC: no sending back either
        });
        return _json(res, 200, {'ok': true});
      }
      if (req.method == 'POST' && path == LrProtocol.pathText) {
        final body = await _readJson(req);
        final text = body['text'];
        if (text is! String || text.isEmpty) return _json(res, 400, {'error': 'bad_request'});
        if (text.length > LrProtocol.maxText) return _json(res, 413, {'error': 'too_large'});
        hub.textReceived(device.name, text, guest: !device.familyMember);
        log?.inText(device.id, device.name, text);
        // Clipboard sync: what the phone sent is ready to paste here too.
        // (Not from a guest: shown, and only "Copy" puts it there.)
        if (device.familyMember) unawaited(Clipboard.setData(ClipboardData(text: text)).catchError((Object _) {}));
        return _json(res, 200, {'ok': true});
      }
      // Clipboard sync: the phone takes what is copied on this PC.
      if (req.method == 'GET' && path == LrProtocol.pathClipboard) {
        if (!device.familyMember) return _json(res, 403, {'error': 'clipboard_closed'});
        String? text;
        try {
          text = (await Clipboard.getData(Clipboard.kTextPlain))?.text;
        } catch (_) {}
        if (text != null && text.length > LrProtocol.maxText) text = text.substring(0, LrProtocol.maxText);
        DiagLog.log('clipboard', '${device.name} took the clipboard');
        return _json(res, 200, {'text': text ?? ''});
      }
      if (path == LrProtocol.pathLive && WebSocketTransformer.isUpgradeRequest(req)) {
        if (!secure && device.secure) return _json(res, 426, {'error': 'upgrade_required'});
        return await _openLive(req, device, wasOnline: wasOnline, secure: secure, outside: outside);
      }
      if (req.method == 'POST' && path == LrProtocol.pathMembership) {
        return await _membership(req, device);
      }
      if (req.method == 'POST' && path == LrProtocol.pathOfficePdf) return _officePdf(req, device);
      if (req.method == 'POST' && path == LrProtocol.pathOcr) return _ocr(req, device);
      if (req.method == 'POST' && path.startsWith('${LrProtocol.pathSnap}/')) return _snapIn(req, device, segs.last);
      if (req.method == 'POST' && path == LrProtocol.pathBackupStatus) {
        final body = await _readJson(req);
        final n = body['pending'];
        if (n is! int || n < 0) return _json(res, 400, {'error': 'bad_request'});
        log?.phoneReported(device.id, n, body['bytes'] is int ? body['bytes'] as int : 0);
        return _json(res, 200, {'ok': true});
      }
      if (req.method == 'POST' && path == LrProtocol.pathPresence) {
        final body = await _readJson(req);
        final online = body['online'] != false;
        // The phone's name and its person's name, as set on the phone now
        // (renamed there: shown here at once).
        await _rename(device, body['name'], body['owner']);
        final session = body['session'];
        if (session is String) {
          final before = _presenceSession[device.id];
          _presenceSession[device.id] = session;
          // Closed and opened again before we noticed it was gone.
          if (online && wasOnline && before != null && before != session) _arrivals.add(device.id);
        }
        if (!online && !hasLiveLink(device.id)) {
          lastSeen.remove(device.id);
          notifyListeners();
          _broadcast(device.id, online: false);
        }
        onPresence?.call(device.id, online);
        if (!online) return _json(res, 200, {'online': const []});
        // Who else is here: the phone shows them too (it can't ask other
        // phones itself). Names only, and only to paired devices.
        final ids = onlineNow?.call() ?? {for (final id in lastSeen.keys) if (isOnline(id)) id};
        return _json(res, 200, {
          'online': [
            for (final id in ids)
              if (id != device.id && !device.remote) ?_describe(id)?.toJson(),
          ],
        });
      }
      if (req.method == 'POST' && path == LrProtocol.pathVerify) {
        return await _verify(req, device);
      }
      if (req.method == 'POST' && path == LrProtocol.pathVisibility) {
        final body = VisibilityRequest.fromJson(await _readJson(req));
        // "All I ever sent" (the phone's setting changed), or these ones.
        final items = body.all
            ? [for (final i in library.items) if (i.deviceId == device.id) i]
            : [for (final id in body.assetIds) ?library.findByAsset(device.id, id)];
        library.setPrivate(items, body.private);
        var n = items.length;
        if (body.all) {
          n += await files.setAllPrivate(device.id, body.private);
          _announceLibrary();
        }
        DiagLog.log('family', '${device.name}: ${body.private ? 'only me' : 'shared'} for $n${body.all ? ' (everything)' : ''}');
        return _json(res, 200, {'updated': n});
      }
      if (req.method == 'GET' && path == LrProtocol.pathChanges) {
        final since = int.tryParse(req.uri.queryParameters['since'] ?? '') ?? 0;
        return _json(
          res,
          200,
          ChangesResponse(
            deleted: library.deletedSince(device.id, since),
            now: DateTime.now().millisecondsSinceEpoch,
            library: library.libraryId.isEmpty ? null : library.libraryId,
          ).toJson(),
        );
      }

      if (path == LrProtocol.pathPhones || path.startsWith('${LrProtocol.pathPhones}/')) {
        return await _phones(req, device, segs, secure: secure);
      }
      if (path == LrProtocol.pathLibrary || path.startsWith('${LrProtocol.pathLibrary}/')) {
        return await _browse(req, device, path, secure: secure);
      }

      // Keepnear's own update: only this person's PCs, only at home.
      if (path == LrProtocol.pathUpdate || path == '${LrProtocol.pathUpdate}/file') {
        final u = updater;
        if (!secure || outside || u == null || !ownPc(settings, device.id)) {
          await req.drain<void>();
          return _json(res, 403, {'error': 'not_allowed'});
        }
        if (req.method == 'GET' && path == LrProtocol.pathUpdate) {
          final look = req.uri.queryParameters['look'] == '1';
          await req.drain<void>();
          return _json(res, 200, await u.tell(look: look));
        }
        if (req.method == 'POST' && path == LrProtocol.pathUpdate) {
          final than = (await _readJson(req))['than'];
          return _json(res, 200, await u.give(than is int ? than : 0));
        }
        if (req.method == 'GET' && await u.kept() != null) {
          DiagLog.log('update', '${device.name} takes the installer from here');
          return _serveFile(req, u.keptFile, 'application/octet-stream');
        }
      }

      // A transfer from there is slow: how is it here?
      if (path == LrProtocol.pathWay && req.method == 'GET') {
        await req.drain<void>();
        if (!secure || outside || !ownPc(settings, device.id)) return _json(res, 403, {'error': 'not_allowed'});
        final disk = DateTime.now().difference(_slowDiskSaid) < const Duration(minutes: 2);
        final w = (await WayCheck.instance.look()).withDisk(disk);
        DiagLog.log('receive', '${device.name} says it is slow; here: $w');
        return _json(res, 200, w.toJson());
      }

      if (path.startsWith('${LrProtocol.pathRemote}/')) {
        final h = remote;
        if (!secure || h == null) {
          await req.drain<void>();
          return _json(res, secure ? 404 : 426, {'error': secure ? 'not_found' : 'upgrade_required'});
        }
        return await h(req, device, path);
      }

      // /api/v1/sessions/{sid}/end: cancelled or paused over there.
      if (segs.length == 5 && segs[2] == 'sessions' && segs[4] == 'end' && req.method == 'POST') {
        return _endSession(req, device, _sessions[segs[3]]);
      }

      // /api/v1/sessions/{sid}/files/{fid}[/complete]
      if (segs.length >= 6 &&
          segs[0] == 'api' &&
          segs[1] == 'v1' &&
          segs[2] == 'sessions' &&
          segs[4] == 'files') {
        final session = _sessions[segs[3]];
        final offer = session?.offers[segs[5]];
        if (session == null || offer == null || session.device.id != device.id) {
          await req.drain<void>();
          return _json(res, 404, {'error': 'unknown_session'});
        }
        session.lastSeen = DateTime.now();
        if (session.ended) {
          await req.drain<void>();
          return _json(res, 410, {'error': 'cancelled'});
        }
        if (segs.length == 6 && req.method == 'GET') return await _status(req, device, offer);
        if (segs.length == 6 && req.method == 'PUT') {
          KeepAwake.instance.ping(); // don't let Windows sleep mid-transfer
          return await _chunk(req, device, offer, session.job);
        }
        if (segs.length == 7 && segs[6] == 'compare' && req.method == 'POST') {
          KeepAwake.instance.ping();
          return await _compare(req, device, session, offer);
        }
        if (segs.length == 7 && segs[6] == 'complete' && req.method == 'POST') {
          return await _complete(req, device, offer);
        }
      }

      await req.drain<void>();
      return _json(res, 404, {'error': 'not_found'});
    }
  }

  // --------------------------------------------------------- whole phones

  /// /phones: GET the backups here; PUT this phone's own.
  /// /phones/<id>/ask | pack | items | file | taken: taking one back.
  Future<void> _phones(HttpRequest req, TrustedDevice device, List<String> segs, {required bool secure}) async {
    final res = req.response;
    Future<void> no(int status, String why) async {
      await req.drain<void>();
      return _json(res, status, {'error': why});
    }

    if (!secure) return no(426, 'upgrade_required');
    if (!device.familyMember || isDesktopPlatform(device.platform)) return no(403, 'not_allowed');
    if (library.offline) return no(503, 'library_offline');
    final m = req.method;
    if (segs.length == 3) {
      if (m == 'GET') {
        await req.drain<void>();
        return _json(res, 200, {
          'phones': [for (final i in await phones.list()) {...i.toJson(), 'mine': phones.mayRead(device.id, i.id)}],
        });
      }
      if (m == 'PUT') {
        final b = BytesBuilder(copy: false);
        await for (final c in req) {
          b.add(c);
          if (b.length > PhoneBackups.maxPack) throw const _TooLarge();
        }
        final info = DeviceInfo(id: device.id, name: device.name, platform: device.platform);
        return _json(res, 200, {'folder': await phones.put(info, b.takeBytes())});
      }
      return no(404, 'not_found');
    }
    final id = segs[3], what = segs.length == 5 ? segs[4] : '';
    final info = what == 'ask' ? await phones.info(id) : null;
    if (what == 'ask' && m == 'POST') {
      await req.drain<void>();
      if (info == null) return _json(res, 404, {'error': 'not_found'});
      return _json(res, 200, {'ok': await phones.ask(device.id, device.name, info)});
    }
    if (!phones.mayRead(device.id, id)) return no(403, 'not_allowed');
    final q = req.uri.queryParameters;
    if (m == 'GET' && what == 'pack') {
      await req.drain<void>();
      final b = await phones.pack(id);
      if (b == null) return _json(res, 404, {'error': 'not_found'});
      res.headers.contentType = ContentType.binary;
      res.contentLength = b.length;
      res.add(b);
      return res.close();
    }
    if (m == 'GET' && what == 'items') {
      await req.drain<void>();
      return _json(res, 200, {
        'media': [for (final i in phones.items(id)) i.toJson()],
        'files': [for (final (rel, size, at) in await phones.files(id)) [rel, size, at]],
      });
    }
    if (m == 'GET' && what == 'file') {
      final f = await phones.file(id, asset: q['a'], live: q['live'] == '1', rel: q['f']);
      if (f == null) return no(404, 'not_found');
      KeepAwake.instance.ping();
      return _serveFile(req, f, 'application/octet-stream');
    }
    if (m == 'POST' && what == 'taken') {
      final l = (await _readJson(req))['pairs'];
      final pairs = [
        if (l is List)
          for (final x in l.take(1000))
            if (x is List && x.length == 2) ('${x[0]}', '${x[1]}'),
      ];
      return _json(res, 200, {'noted': await phones.taken(device.id, id, pairs)});
    }
    return no(404, 'not_found');
  }

  // ------------------------------------------------------------- browsing

  /// A phone looks at (or manages) this PC's library. Only what the PC
  /// allows that device, only over HTTPS, and never another phone's
  /// "only me" items.
  Future<void> _browse(HttpRequest req, TrustedDevice device, String path, {required bool secure}) async {
    final res = req.response;
    if (!secure) {
      await req.drain<void>();
      return _json(res, 426, {'error': 'upgrade_required'});
    }
    final access = device.libraryAccess;
    if (access == LibraryAccess.none) {
      await req.drain<void>();
      return _json(res, 403, {'error': 'no_access'});
    }
    if (library.offline) {
      await req.drain<void>();
      return _json(res, 503, {'error': 'library_offline'});
    }
    final get = req.method == 'GET' || req.method == 'HEAD';
    if (get && path == LrProtocol.pathLibrary) return _libraryPage(req, device, access);
    if (get && (path == LrProtocol.pathLibraryThumb || path == LrProtocol.pathLibraryView || path == LrProtocol.pathLibraryFile)) {
      final item = _visibleItem(device, req.uri.queryParameters['p']);
      if (item == null) {
        // A received file (document, scan…): the file itself only; the
        // phone draws its first page.
        final f = await _visibleFile(device, req.uri.queryParameters['p']);
        if (f == null) return _json(res, 404, {'error': 'not_found'});
        if (path == LrProtocol.pathLibraryThumb) {
          // The first page of a PDF, a frame of a video, a photo: made here.
          final make = fileThumbnail;
          final t = make == null ? null : await make(f.path);
          if (t == null || !await t.exists()) return _json(res, 404, {'error': 'no_picture'});
          res.headers.set(HttpHeaders.cacheControlHeader, 'private, max-age=86400');
          return _serveFile(req, t, t.path.toLowerCase().endsWith('.png') ? 'image/png' : 'image/jpeg');
        }
        if (path != LrProtocol.pathLibraryFile) return _json(res, 404, {'error': 'no_picture'});
        return _serveFile(req, File(f.path), _contentType(f.name));
      }
      if (path == LrProtocol.pathLibraryFile) {
        final f = File(library.absPath(item));
        if (!await f.exists()) return _json(res, 404, {'error': 'not_found'});
        return _serveFile(req, f, _contentType(item.name));
      }
      final make = path == LrProtocol.pathLibraryThumb ? thumbnail : display;
      final f = make == null ? null : await make(item);
      if (f == null || !await f.exists()) return _json(res, 404, {'error': 'no_picture'});
      res.headers.set(HttpHeaders.cacheControlHeader, 'private, max-age=86400');
      return _serveFile(req, f, 'image/jpeg');
    }
    if (req.method == 'POST' &&
        (path == LrProtocol.pathLibrarySend || path == LrProtocol.pathLibraryDelete || path == LrProtocol.pathLibraryVisibility)) {
      final body = await _readJson(req);
      final paths = (body['paths'] as List? ?? const []).whereType<String>().take(5000).toList();
      final items = [for (final p in paths) ?_visibleItem(device, p)];
      if (path == LrProtocol.pathLibrarySend) {
        final send = sendToPhone;
        if (send == null) return _json(res, 501, {'error': 'not_supported'});
        try {
          final n = await send(device, items);
          DiagLog.log('browse', '${device.name}: asked for $n items');
          return _json(res, 200, {'queued': n});
        } on StateError {
          return _json(res, 409, {'error': 'phone_closed'});
        }
      }
      if (path == LrProtocol.pathLibraryDelete) {
        if (access != LibraryAccess.manage) return _json(res, 403, {'error': 'no_access'});
        var n = items.isEmpty ? 0 : await (deleter ?? (List<MediaItem> x) async => (await trash.putMedia(x)).length)(items);
        // Received files among them.
        final known = {for (final i in items) i.relPath};
        final gone = <String>[
          for (final p in paths)
            if (!known.contains(p)) ?(await _visibleFile(device, p))?.path,
        ];
        if (gone.isNotEmpty) {
          n += (await (fileDeleter ?? (List<String> x) async => [for (final e in await trash.putFiles(x)) e.rel])(gone)).length;
          files.forget();
        }
        DiagLog.log('browse', '${device.name}: deleted $n of ${items.length} items (to Recently deleted)');
        return _json(res, 200, {'deleted': n});
      }
      // Visibility: only of what this device sent itself.
      final own = items.where((i) => i.ownedBy(device.id)).toList();
      library.setPrivate(own, body['private'] == true);
      final known = {for (final i in items) i.relPath};
      final others = [for (final p in paths) if (!known.contains(p)) p];
      final n = others.isEmpty ? 0 : await files.setPrivate(others, device.id, body['private'] == true);
      if (n > 0) _announceLibrary();
      return _json(res, 200, {'updated': own.length + n});
    }
    await req.drain<void>();
    return _json(res, 404, {'error': 'not_found'});
  }

  /// The phone was renamed (or its person's name changed) on the phone.
  static String? _clean(Object? v) {
    if (v is! String) return null;
    final t = v.replaceAll(RegExp(r'[\u0000-\u001f]'), '').trim();
    return t.length > 40 ? t.substring(0, 40) : t;
  }

  Future<void> _rename(TrustedDevice device, Object? name, Object? owner) async {
    // A friend's PC is called what this PC's user calls it (beta.250: it
    // could call itself "my laptop").
    if (device.remote) return;
    final n = _clean(name);
    final o = _clean(owner);
    final newName = n != null && n.isNotEmpty && n != device.name ? n : null;
    final newOwner = o != null && o != (device.owner ?? '') ? o : null;
    if (newName == null && newOwner == null) return;
    DiagLog.log('pair', 'renamed: ${device.name} → ${newName ?? device.name}');
    await settings.update((s) {
      final t = s.trusted[device.id];
      if (t == null) return;
      if (newName != null) t.name = newName;
      // A PC sending its name (from afar, beta.213): our record of it too.
      if (newName != null) s.peers[device.id]?.name = newName;
      if (newOwner != null) t.owner = newOwner.isEmpty ? null : newOwner;
    });
    notifyListeners();
  }

  /// Deletes received files; returns what is gone. Default: into [trash].
  Future<List<String>> Function(List<String> paths)? fileDeleter;

  /// The received file at [rel] if [device] may see it: one it sent, or one
  /// not marked "only me" (files from before beta.59 have no sender: shown).
  Future<ReceivedFile?> _visibleFile(TrustedDevice device, String? rel) async {
    if (rel == null || rel.isEmpty) return null;
    final f = await files.find(rel);
    if (f == null) return null;
    final o = f.owner;
    if (o != null && o.private && o.deviceId != device.id) return null;
    return f;
  }

  /// [rel] if it is in the library and [device] may see it.
  MediaItem? _visibleItem(TrustedDevice device, String? rel) {
    if (rel == null || rel.isEmpty) return null;
    final item = library.findByRel(rel);
    if (item == null) return null;
    if (item.private && !item.ownedBy(device.id)) return null; // someone else's "only me"
    if (hiddenRecording?.call(item, device.id) ?? false) return null;
    return item;
  }

  Future<void> _libraryPage(HttpRequest req, TrustedDevice device, LibraryAccess access) async {
    final q = req.uri.queryParameters;
    final offset = max(0, int.tryParse(q['offset'] ?? '') ?? 0);
    final limit = (int.tryParse(q['limit'] ?? '') ?? 200).clamp(1, LrProtocol.libraryPageMax);
    final kind = q['kind'];
    final byReceived = q['sort'] == 'received';
    // Search: the text found in photos / files, their names, what the
    // pictures show — and people by the names given to them ("Mum beach").
    var words = q['q'] ?? '';
    Set<String>? who;
    if (settings.faces && words.trim().isNotEmpty) {
      await people.load();
      final split = people.split(words);
      if (split != null) (who, words) = split;
    }
    final search = SearchQuery(words);
    // Searching: text matches first (newest first), then what looks like
    // it (most alike first).
    var pics = const <String, double>{};
    if (!search.isEmpty) {
      await textIndex.load();
      final find = pictureSearch;
      if (find != null) {
        try {
          // Not more than a few seconds: the text results come anyway (the
          // picture model may still be loading; it is ready next time).
          const none = <(String, double)>[];
          final hits = await Future.any([
            Future(() => find(words)).catchError((Object e) {
              DiagLog.log('search', 'picture search failed: $e');
              return none;
            }),
            Future.delayed(const Duration(seconds: 3), () {
              DiagLog.log('search', 'picture search slow: text results only');
              return none;
            }),
          ]);
          pics = {for (final (k, sc) in hits) k: sc};
        } catch (e) {
          DiagLog.log('search', 'picture search failed: $e');
        }
      }
    }
    int order(String key, String name, int time) =>
        search.isEmpty ? time : (textIndex.matches(key, name, search) ? 1000000000000000 + time : ((pics[key] ?? 0) * 1e12).round());
    bool found(String key, String name) =>
        (who == null || who.contains(key)) && (search.isEmpty || textIndex.matches(key, name, search) || pics.containsKey(key));
    final family = settings.family;
    // Photos / videos, then received files (documents, scans…) — newest
    // taken (files: arrived) or newest arrival first.
    final entries = <(int, int, RemoteItem)>[]; // (order time, arrival, item)
    if (kind == null || kind == MediaKind.image.name || kind == MediaKind.video.name) {
      for (final i in library.items) {
        if ((kind == null || i.kind.name == kind) &&
            (i.kind == MediaKind.image || i.kind == MediaKind.video) &&
            !(i.private && !i.ownedBy(device.id)) &&
            !(hiddenRecording?.call(i, device.id) ?? false) &&
            found(TextIndex.mediaKey(i), i.name)) {
          entries.add((
            order(TextIndex.mediaKey(i), i.name, byReceived ? i.receivedMs : i.captureMs),
            i.receivedMs,
            RemoteItem(
              path: i.relPath,
              name: i.name,
              kind: i.kind,
              takenMs: i.captureMs,
              size: i.size,
              live: library.liveFor(i)?.relPath,
              private: i.private,
              mine: i.ownedBy(device.id),
              from: i.deviceId == null ? null : (family.labelOf(i.deviceId!) ?? i.deviceName),
              receivedMs: i.receivedMs,
            ),
          ));
        }
      }
    }
    if (kind == null || kind == MediaKind.other.name) {
      for (final f in await files.list()) {
        final o = f.owner;
        if (o != null && o.private && o.deviceId != device.id) continue;
        final rel = files.relOf(f.path);
        if (rel == null) continue;
        if (!found(TextIndex.fileKey(rel, f.size), f.name)) continue;
        final at = f.arrived.millisecondsSinceEpoch;
        entries.add((
          order(TextIndex.fileKey(rel, f.size), f.name, at),
          at,
          RemoteItem(
            path: rel,
            name: f.name,
            kind: MediaKind.other,
            takenMs: at,
            size: f.size,
            private: o?.private ?? false,
            mine: o?.deviceId == device.id,
            from: o == null ? null : (family.labelOf(o.deviceId) ?? o.deviceName),
            receivedMs: at,
            file: true,
          ),
        ));
      }
    }
    entries.sort((a, b) => b.$1.compareTo(a.$1));
    final since = DateTime.now().subtract(const Duration(hours: 24)).millisecondsSinceEpoch;
    return _json(
      req.response,
      200,
      LibraryPage(
        items: [for (final e in entries.skip(offset).take(limit)) e.$3],
        total: entries.length,
        access: access,
        next: offset + limit < entries.length ? offset + limit : null,
        library: library.libraryId.isEmpty ? null : library.libraryId,
        recent: entries.where((e) => e.$2 > since).length,
        reading: !search.isEmpty && (indexing?.call() ?? false),
      ).toJson(),
    );
  }

  /// A file, whole or the asked-for part (players read videos piece by piece).
  Future<void> _serveFile(HttpRequest req, File f, String contentType) async {
    final res = req.response;
    await req.drain<void>();
    final len = await f.length();
    res.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
    res.headers.contentType = ContentType.parse(contentType);
    var start = 0;
    var end = len - 1;
    final range = req.headers.value(HttpHeaders.rangeHeader);
    if (range != null) {
      final m = RegExp(r'^bytes=(\d*)-(\d*)$').firstMatch(range.trim());
      if (m != null && (m[1]!.isNotEmpty || m[2]!.isNotEmpty)) {
        if (m[1]!.isEmpty) {
          start = max(0, len - int.parse(m[2]!)); // the last N bytes
        } else {
          start = int.parse(m[1]!);
          if (m[2]!.isNotEmpty) end = min(int.parse(m[2]!), len - 1);
        }
        if (start >= len || start > end) {
          res
            ..statusCode = 416
            ..headers.set(HttpHeaders.contentRangeHeader, 'bytes */$len');
          return res.close();
        }
        res
          ..statusCode = 206
          ..headers.set(HttpHeaders.contentRangeHeader, 'bytes $start-$end/$len');
      }
    }
    res.contentLength = len == 0 ? 0 : end - start + 1;
    if (req.method == 'HEAD' || len == 0) return res.close();
    // Removed meanwhile: a long video stops there too.
    final who = req.headers.value(LrProtocol.headerDeviceId);
    await res.addStream(f.openRead(start, end + 1).takeWhile((_) => who == null || settings.trusted.containsKey(who)));
    await res.close();
  }

  static String _contentType(String name) => switch (extensionOf(name)) {
        'jpg' || 'jpeg' => 'image/jpeg',
        'png' => 'image/png',
        'gif' => 'image/gif',
        'webp' => 'image/webp',
        'heic' => 'image/heic',
        'heif' => 'image/heif',
        'avif' => 'image/avif',
        'mp4' => 'video/mp4',
        'm4v' => 'video/x-m4v',
        'mov' => 'video/quicktime',
        'mkv' => 'video/x-matroska',
        'webm' => 'video/webm',
        'avi' => 'video/x-msvideo',
        _ => 'application/octet-stream',
      };

  Future<TrustedDevice?> _authenticate(HttpRequest req) async {
    final id = req.headers.value(LrProtocol.headerDeviceId);
    final token = req.headers.value(LrProtocol.headerToken);
    if (id == null || token == null) return null;
    var d = settings.trusted[id];
    if (d == null || !d.signsIn(token)) {
      // The pairing may have been saved after we loaded settings.json; re-read once.
      await settings.reloadTrusted();
      d = settings.trusted[id];
    }
    return (d != null && d.signsIn(token)) ? d : null;
  }

  // --------------------------------------------------------------- handlers

  Future<void> _pair(HttpRequest req, {required bool secure, required String ip}) async {
    // Pairing only over HTTPS (the PIN and the new token must not be seen
    // on the Wi‑Fi). Plain only if this PC has no certificate at all.
    if (!secure && tls != null) {
      await req.drain<void>();
      return _json(req.response, 426, {'error': 'upgrade_required'});
    }
    final body = PairRequest.fromJson(await _readJson(req));
    if (_failedPinAttempts >= 5) {
      // Too many wrong guesses: invalidate the PIN on screen.
      rotatePin();
      return _json(req.response, 429, {'error': 'too_many_attempts'});
    }
    if (body.pin.trim() != pin.value) {
      _failedPinAttempts++;
      _failed(ip);
      return _json(req.response, 403, {'error': 'wrong_pin'});
    }
    final token = randomId(40);
    await settings.update((s) {
      s.trusted[body.device.id] = TrustedDevice(
        id: body.device.id,
        name: body.device.name,
        platform: body.device.platform,
        token: token,
        pairedMs: DateTime.now().millisecondsSinceEpoch,
        owner: body.device.owner,
        // Paired again (e.g. after "Forget"): keep the member chosen here.
        memberName: s.trusted[body.device.id]?.memberName,
        secure: secure,
      );
    });
    rotatePin();
    return _json(
      req.response,
      200,
      PairResponse(token: token, desktop: settings.deviceInfo).toJson(),
    );
  }

  Future<void> _avatar(HttpRequest req) async {
    final f = settings.avatarFile;
    if (settings.avatarVersion == 0 || !await f.exists()) {
      return _json(req.response, 404, {'error': 'not_found'});
    }
    req.response
      ..statusCode = 200
      ..headers.contentType = ContentType('image', 'png')
      ..headers.set(HttpHeaders.cacheControlHeader, 'max-age=86400');
    await req.response.addStream(f.openRead());
    await req.response.close();
  }

  void _prunePairs() {
    // Answered requests are kept a little longer so the phone can read the answer.
    _pairs.removeWhere((_, p) => DateTime.now().difference(p.created) > LrProtocol.pairApprovalTimeout * 2);
    for (final p in _pairs.values) {
      if (p.status == PairApprovalStatus.pending && p.expired) p.status = PairApprovalStatus.expired;
    }
    // Asked, but never went on: makes room for others.
    _pairs.removeWhere((_, p) => p.opened == null && DateTime.now().difference(p.created) > const Duration(seconds: 30));
    pairRequests.value = _pairs.values.where((p) => p.status == PairApprovalStatus.pending && p.opened != null).toList();
  }

  Future<void> _pairRequest(HttpRequest req, {required bool secure, String? fromAfar}) async {
    if (!secure && tls != null) {
      await req.drain<void>();
      return _json(req.response, 426, {'error': 'upgrade_required'});
    }
    final body = PairApprovalRequest.fromJson(await _readJson(req));
    _prunePairs();
    if (!PairingNonce.goodSeal(body.seal)) {
      // An older version there: its symbols could be made to match by
      // someone in between (beta.250). Said on this screen too.
      DiagLog.log('pair', '${body.device.name}: asks as an older version, refused');
      onOldPairing?.call(body.device.name);
      return _json(req.response, 426, {'error': 'upgrade_required'});
    }
    String? remoteCert;
    var known = false;
    if (fromAfar != null) {
      // From another home: a PC, with an open invitation code (used up
      // now, whatever the answer) and the certificate it will show.
      final g = body.peer;
      final cert = g?.cert;
      if (g == null || !isDesktopPlatform(body.device.platform) || cert == null || _pemFingerprint(cert) == null) {
        _outsideFailed(fromAfar, 'asked to pair without a proper request');
        return _json(req.response, 400, {'error': 'bad_request'});
      }
      if (body.device.id == settings.deviceId) return _json(req.response, 409, {'error': 'already_paired'});
      // Its certificate must be one this PC can check (dates included):
      // otherwise "paired" but never let in (beta.211's PCs showed one
      // read as expired).
      final why = certDatesOk(cert);
      if (why != null) {
        DiagLog.log('pair', '${body.device.name} from afar: certificate $why');
        return _json(req.response, 400, {'error': 'cert_unusable'});
      }
      // Paired here at home already (beta.213): only with the sign-in it got
      // then — a name or an id alone proves nothing (beta.250).
      final before = settings.trusted[body.device.id];
      if (before != null && !before.remote) {
        known = before.signsIn(body.known ?? '');
        if (!known) {
          _outsideFailed(fromAfar, 'says it is ${before.name}, but cannot prove it');
          return _json(req.response, 409, {'error': 'already_paired'});
        }
      }
      if (!(invites?.take(g.invite) ?? false)) {
        _outsideFailed(fromAfar, 'invitation code wrong, used or expired');
        return _json(req.response, 403, {'error': 'invite_invalid'});
      }
      remoteCert = cert;
      DiagLog.log('pair', '${body.device.name} asks from afar ($fromAfar)');
    }
    // A few open requests at most, so nobody can flood the screen with dialogs.
    if (_pairs.values.where((p) => p.status == PairApprovalStatus.pending).length >= 3) {
      return _json(req.response, 429, {'error': 'too_many_attempts'});
    }
    final p = PendingPair(
      randomId(24),
      body.device,
      peer: body.peer,
      fingerprint: secure ? tls?.fingerprint : null,
      remoteCert: remoteCert,
      // Paired at home already: keeps all it had (beta.213).
      known: known,
      seal: body.seal!,
    );
    _pairs[p.id] = p;
    return _json(
      req.response,
      200,
      PairApprovalState(requestId: p.id, status: PairApprovalStatus.pending, nonce: p.nonce).toJson(),
    );
  }

  Future<void> _pairRequestStatus(HttpRequest req, String id) async {
    _prunePairs();
    final p = _pairs[id];
    if (p == null) {
      await _json(req.response, 404, PairApprovalState(requestId: id, status: PairApprovalStatus.expired).toJson());
      return;
    }
    final open = req.uri.queryParameters['open'];
    if (open != null && p.opened == null) {
      if (!PairingNonce.good(open) || PairingNonce.seal(open) != p.seal) {
        _pairs.remove(id);
        DiagLog.log('pair', '${p.device.name}: the number does not fit its seal, refused');
        return _json(req.response, 403, {'error': 'bad_request'});
      }
      p.opened = open;
      _prunePairs(); // now it is asked on the screen
    }
    await _json(
      req.response,
      200,
      PairApprovalState(
        requestId: id,
        status: p.status,
        token: p.status == PairApprovalStatus.approved ? p.token : null,
        desktop: p.status == PairApprovalStatus.approved ? settings.deviceInfo : null,
        cert: p.status == PairApprovalStatus.approved ? p.backCert : null,
      ).toJson(),
    );
    // The token is handed out once.
    if (p.status != PairApprovalStatus.pending) _pairs.remove(id);
  }

  /// Called by the Allow / Deny dialog.
  /// [family]: join the family group (its transfers need no "Accept");
  /// otherwise a guest.
  Future<void> answerPair(PendingPair p, {required bool allow, bool family = true}) async {
    if (p.status != PairApprovalStatus.pending || p.opened == null) return;
    final named = p.remote && !p.known ? _clean(p.nameHere) : null;
    final name = named == null || named.isEmpty ? p.device.name : named;
    if (p.expired) {
      p.status = PairApprovalStatus.expired;
    } else if (allow) {
      final token = randomId(40);
      // From afar: what this PC shows when it connects back (beta.213).
      if (p.remote) {
        try {
          p.backCert = (await PcOutsideCert.load(settings.dataDir)).$1;
        } catch (_) {}
      }
      final known = p.known ? settings.trusted[p.device.id] : null;
      await settings.update((s) {
        if (known != null) {
          // Paired at home (a laptop taken out): everything stays; it may now
          // come from outside too, and it gets a new sign-in (both sides).
          final t = s.trusted[p.device.id]!
            ..outsideCert = p.remoteCert
            ..outsideOn = true
            ..setToken(token);
          t.name = p.device.name;
          final g = p.peer;
          final back = s.peers[p.device.id];
          if (g != null && back != null) back.token = g.token;
          return;
        }
        s.trusted[p.device.id] = TrustedDevice(
          id: p.device.id,
          name: name,
          platform: p.device.platform,
          token: token,
          pairedMs: DateTime.now().millisecondsSinceEpoch,
          owner: p.remote ? null : p.device.owner,
          // Paired again (e.g. after "Forget"): keep the member chosen here.
          memberName: s.trusted[p.device.id]?.memberName,
          secure: p.secure,
          // From afar: a guest that only sends / receives files, let in
          // from outside with the certificate it gave (beta.211).
          familyMember: family && !p.remote,
          access: p.remote ? LibraryAccess.none : null,
          outsideCert: p.remoteCert,
          remote: p.remote,
        );
        // Another PC: one click pairs both ways. From afar (beta.213): no
        // address — this PC sends there through the link it keeps here.
        final g = p.peer;
        if (p.fromPc && g != null) {
          s.peers[p.device.id] = PeerPc(
            id: p.device.id,
            name: name,
            hosts: p.remote ? const [] : g.hosts,
            port: p.remote ? 0 : g.port,
            token: g.token,
            pairedMs: DateTime.now().millisecondsSinceEpoch,
            // Came over HTTPS from a PC the user just confirmed: trusted.
            fingerprint: p.secure ? g.fingerprint : null,
            icon: p.device.icon,
            color: p.device.color,
            avatar: p.device.avatar,
          );
        }
      });
      p.token = token;
      p.status = PairApprovalStatus.approved;
      if (p.remote) unawaited(outsideChanged());
      DiagLog.log('pair', 'allowed ${p.device.name} (${p.device.platform}, family: $family)');
    } else {
      p.status = PairApprovalStatus.denied;
    }
    pairRequests.value = _pairs.values.where((x) => x.status == PairApprovalStatus.pending).toList();
  }

  Future<void> _createSession(HttpRequest req, TrustedDevice device) async {
    final body = SessionRequest.fromJson(await _readJson(req));
    // Library folder unreachable (external drive unplugged): don't accept
    // files we could not store; the phone shows why and keeps them queued.
    if (library.offline) {
      DiagLog.log('receive', '${device.name}: refused, library offline');
      return _json(req.response, 503, {'error': 'library_offline'});
    }
    final refused = await _mayReceive(device, body.files);
    if (refused != null) {
      DiagLog.log('receive', '${device.name}: ${refused.timedOut ? 'no answer' : 'declined'}');
      final reason = refused.reason?.trim();
      return _json(req.response, 403, {
        'error': refused.timedOut ? 'no_answer' : 'declined',
        if (reason != null && reason.isNotEmpty) 'reason': reason.length > 200 ? reason.substring(0, 200) : reason,
      });
    }
    // Family group: the phone tells us whose phone it is (editable there).
    final owner = body.owner?.trim();
    if (!device.remote && owner != null && owner != (device.owner ?? '')) {
      await settings.update((s) => s.trusted[device.id]?.owner = owner.isEmpty ? null : owner);
    }
    _sessions.removeWhere(
      (_, s) => DateTime.now().difference(s.lastSeen) > const Duration(hours: 6),
    );

    final sessionId = randomId(20);
    final offers = {for (final f in body.files) f.id: f};
    final s = _sessions[sessionId] = _UploadSession(sessionId, device, offers);
    final transfer = body.transfer, title = body.title?.trim() ?? '';
    if (transfer != null && title.isNotEmpty) {
      s.job = hub.openJob('${device.id}|$transfer',
          deviceId: device.id,
          deviceName: device.name,
          title: title.length > 200 ? title.substring(0, 200) : title,
          files: body.batch ?? body.files.length,
          bytes: body.bytes ?? 0);
    }

    final results = <String, OfferResult>{};
    var need = 0;
    for (final f in body.files) {
      // Already received — and still there (if it was deleted
      // since, take it again).
      final done = f.isPlainFile ? await _done.where(_hubKey(device, f)) : null;
      if (done != null) {
        _sessions[sessionId]!.there[f.id] = done;
        results[f.id] = const OfferResult(status: OfferStatus.duplicate, check: true);
        hub.alreadyHad(_hubKey(device, f), device.name, f.name, f.size ?? 0, deviceId: device.id);
        continue;
      }
      // (Edited on the phone since: taken, the old one stays.)
      final existing = f.isPlainFile || f.fresh ? null : library.findByAsset(device.id, f.assetId);
      if (existing != null && File(library.absPath(existing)).existsSync()) {
        _sessions[sessionId]!.there[f.id] = library.absPath(existing);
        results[f.id] = const OfferResult(status: OfferStatus.duplicate, check: true);
        hub.alreadyHad(_hubKey(device, f), device.name, f.name, f.size ?? 0, deviceId: device.id);
        continue;
      }
      final offset = await _parts.length(_partPath(device, f));
      // Received by an older version (nothing was noted then): the same
      // name and size in its place may be the same file.
      final old = await _inItsPlace(device, f);
      if (old != null) _sessions[sessionId]!.there[f.id] = old;
      results[f.id] = OfferResult(status: OfferStatus.ready, offset: offset, check: old != null);
      // Phones send an expected size for photos (the exact one is known
      // only once the original is exported).
      need += max(0, (f.size ?? f.sizeHint ?? 0) - offset);
    }
    // Not enough room on this PC: say so now, not half-way through.
    if (need > 0) {
      final free = await _freeNow();
      if (free != null && need > free - keepFree) {
        _sessions.remove(sessionId);
        DiagLog.log('receive', '${device.name}: refused, disk full (need $need, free $free)');
        return _json(req.response, 507, {'error': 'disk_full', 'free': max(0, free - keepFree), 'need': need});
      }
      if (free != null) _free = free - need;
    }
    DiagLog.log('receive', '${device.name}: session${title.isEmpty ? '' : ' of "$title"'}, ${body.files.length} files, ${results.values.where((r) => r.status == OfferStatus.duplicate).length} already here');
    log?.inSession(device.id, device.name, body.files.length, body.files.fold<int>(0, (n, f) => n + (f.size ?? f.sizeHint ?? 0)),
        results.values.where((r) => r.status == OfferStatus.duplicate).length, job: s.job?.id, title: title, all: body.batch);
    return _json(req.response, 200, SessionResponse(sessionId: sessionId, results: results, fast: true).toJson());
  }

  /// A file of this name and size where [f] would go; null: none, or not
  /// this device's business (friends and guests).
  Future<String?> _inItsPlace(TrustedDevice device, FileOffer f) async {
    final size = f.size;
    if (!f.isPlainFile || size == null || size == 0 || device.remote || !device.familyMember) return null;
    final rel = f.relPath ?? '';
    final inFolder = rel.contains('/');
    final isDoc = isDocumentName(f.name);
    // Loose photos and videos go into the library, by content.
    if (!inFolder && !isDoc) return null;
    final name = inFolder || !isDoc ? settings.otherFolder : settings.docsFolder;
    if (name == null) return null;
    final segs = [
      for (final p in (inFolder ? rel : f.name).split('/'))
        if (p.trim().isNotEmpty && p != '.' && p != '..') sanitizeFileName(p),
    ];
    if (segs.isEmpty) return null;
    final file = File([library.rootPath, name, ...segs].join(Platform.pathSeparator));
    try {
      return await file.exists() && await file.length() == size ? file.path : null;
    } on FileSystemException {
      return null;
    }
  }

  /// "I have this file, is yours the same?" Our copy's checksum is never
  /// told, only whether it is the one the sender names.
  Future<void> _compare(HttpRequest req, TrustedDevice device, _UploadSession session, FileOffer offer) async {
    final sha = ((await _readJson(req))['sha256'] as String?)?.toLowerCase();
    if (library.offline) return _json(req.response, 503, {'error': 'library_offline'});
    final path = session.there[offer.id];
    if (path == null) return _json(req.response, 200, {'same': false});
    Future<String?> read() async {
      try {
        return await sha256OfFile(File(path));
      } on FileSystemException catch (e) {
        // Cannot be read whole: as good as damaged.
        DiagLog.log('receive', '${device.name}: ${offer.name} here cannot be read: ${e.osError?.message ?? e.message}');
        return '';
      }
    }

    final reading = session._read[offer.id] ??= read();
    if (sha == null) return _json(req.response, 200, const {});
    final mine = await reading.timeout(const Duration(seconds: 20), onTimeout: () => null);
    if (mine == null) return _json(req.response, 200, const {}); // still reading
    final key = _hubKey(device, offer);
    final item = offer.isPlainFile ? null : library.findByAsset(device.id, offer.assetId);
    final asItCame = item?.sha256 ?? _done.shaOf(key);
    // As it was when it came: whole, whatever the other side has now.
    if (mine == sha || (mine.isNotEmpty && mine == asItCame?.toLowerCase())) {
      _spoilt.remove(key);
      if (offer.isPlainFile) await _done.add(key, path, offer.size ?? await File(path).length(), sha256: mine);
      hub.alreadyHad(key, device.name, offer.name, offer.size ?? 0, deviceId: device.id);
      return _json(req.response, 200, {'same': true});
    }
    // Changed here on purpose (its time says so): left alone, the new one
    // goes beside it.
    var edited = false;
    if (offer.isPlainFile && offer.modifiedMs > 0) {
      try {
        edited = ((await File(path).lastModified()).millisecondsSinceEpoch - offer.modifiedMs).abs() > 3000;
      } catch (_) {}
    }
    if (!edited) _spoilt[key] = path;
    DiagLog.log('receive', '${device.name}: ${offer.name} here is not the same${edited ? ' (changed here)' : ', taken again'}');
    return _json(req.response, 200, {'same': false});
  }

  /// Safe cleanup: re-hash what we hold for each asset right now, so the
  /// phone deletes only files that are provably intact on this PC.
  Future<void> _verify(HttpRequest req, TrustedDevice device) async {
    final body = VerifyRequest.fromJson(await _readJson(req));
    // Unplugged library: "can't find it" must not read as "not backed up".
    if (library.offline) return _json(req.response, 503, {'error': 'library_offline'});
    final items = <VerifiedAsset>[];
    for (final id in body.assetIds.take(LrProtocol.verifyBatch)) {
      final m = library.findByAsset(device.id, id);
      if (m == null) {
        items.add(VerifiedAsset(assetId: id, ok: false, reason: 'missing'));
        continue;
      }
      final f = File(library.absPath(m));
      if (!await f.exists()) {
        items.add(VerifiedAsset(assetId: id, ok: false, reason: 'missing'));
        continue;
      }
      if (m.sha256 == null) {
        items.add(VerifiedAsset(assetId: id, ok: false, size: m.size, reason: 'unverified', receivedMs: m.receivedMs));
        continue;
      }
      final same = await f.length() == m.size && await sha256OfFile(f) == m.sha256;
      items.add(VerifiedAsset(assetId: id, ok: same, size: m.size, reason: same ? null : 'changed', sha256: m.sha256, receivedMs: m.receivedMs));
    }
    return _json(req.response, 200, VerifyResponse(items: items).toJson());
  }

  Future<void> _status(HttpRequest req, TrustedDevice device, FileOffer offer) async {
    return _json(req.response, 200, {'offset': await _parts.length(_partPath(device, offer))});
  }

  /// [_chunk]'s answer when the drive filled up while writing.
  static const int _diskFull = -(1 << 62);

  /// "Not enough space on the disk" (Windows 112 / 39, POSIX ENOSPC 28).
  static bool isDiskFull(FileSystemException e) {
    final code = e.osError?.errorCode;
    return code == 112 || code == 39 || code == 28;
  }

  /// One writer per half-received file: a chunk is appended, or the file
  /// checked and saved, only while no other request touches it.
  final Map<String, Future<void>> _partLocks = {};

  Future<T> _withPart<T>(String path, Future<T> Function() fn) async {
    final prev = _partLocks[path];
    final done = Completer<void>();
    final mine = done.future;
    _partLocks[path] = mine;
    try {
      if (prev != null) await prev;
      return await fn();
    } finally {
      done.complete();
      if (identical(_partLocks[path], mine)) _partLocks.remove(path);
    }
  }

  DateTime _slowDiskSaid = DateTime.fromMillisecondsSinceEpoch(0);

  void _stopSession(TrustedDevice device, _UploadSession session, StopWhy why) {
    session.ended = true;
    if (session.job case final job?) hub.endJob(job);
    for (final o in session.offers.values) {
      hub.stop(_hubKey(device, o), why);
    }
  }

  Future<void> _endSession(HttpRequest req, TrustedDevice device, _UploadSession? session) async {
    final paused = (await _readJson(req))['paused'] == true;
    if (session == null || session.device.id != device.id) return _json(req.response, 404, {'error': 'unknown_session'});
    _stopSession(device, session, paused ? StopWhy.paused : StopWhy.cancelled);
    DiagLog.log('receive', '${device.name}: ${paused ? 'paused' : 'cancelled'} there');
    await _json(req.response, 200, {'ok': true});
    for (final o in session.offers.values) {
      final path = _partPath(device, o);
      await _withPart(path, () => _parts.leave(path, cancelled: !paused));
    }
  }

  /// One chunk. It is received in full first and only then appended: a
  /// chunk cut off by a lost Wi-Fi leaves nothing behind, so a resumed send
  /// (on a new connection) can never be mixed with the remains of the old.
  Future<void> _chunk(HttpRequest req, TrustedDevice device, FileOffer offer, InJob? job) async {
    final path = _partPath(device, offer);
    final current = await _parts.length(path);
    final offset = int.tryParse(req.uri.queryParameters['offset'] ?? '') ?? -1;
    // The piece after one that is still on its way (beta.229): the network
    // never stands still between two.
    final ahead = req.uri.queryParameters['ahead'] == '1' && offset > current && offset - current <= LrProtocol.chunkSize * 2;
    if (offset != current && !ahead) {
      await req.drain<void>();
      return _json(req.response, 409, {'offset': current});
    }
    final total = int.tryParse(req.uri.queryParameters['total'] ?? '') ?? (offer.size ?? 0);
    final t = hub.track(_hubKey(device, offer), device.name, offer.name, total, deviceId: device.id);
    final told = int.tryParse(req.uri.queryParameters['sent'] ?? '');
    if (job != null && told != null) hub.jobAt(job, int.tryParse(req.uri.queryParameters['done'] ?? '') ?? 0, told, t);
    // Never more than the file said it is (a broken or hostile sender
    // can't fill the disk), and never more than two chunks in one request.
    final cap = offer.size ?? (total > 0 ? total : null);
    final room = min(cap == null ? LrProtocol.chunkSize * 2 : cap - offset, LrProtocol.chunkSize * 2);

    final buf = BytesBuilder(copy: false);
    var over = false;
    // Its own checksum, counted while it comes in.
    final sum = req.uri.queryParameters['sum'];
    final hash = sum == null ? null : Sha256Stream();
    void landed() {
      final left = (_flying[path] ?? 0) - buf.length;
      left > 0 ? _flying[path] = left : _flying.remove(path);
    }

    try {
      await for (final data in req) {
        if (over) continue; // drain the rest
        if (buf.length + data.length > room) {
          over = true;
          continue;
        }
        buf.add(data);
        hash?.add(data);
        final flying = _flying[path] = (_flying[path] ?? 0) + data.length;
        hub.progress(t, (_parts.known(path) ?? current) + flying);
      }
    } catch (e) {
      // Connection lost in the middle: keep nothing of this chunk.
      landed();
      hash?.drop();
      DiagLog.log('receive', '${device.name}: chunk at $offset cut off (${buf.length} bytes dropped)');
      return;
    }
    landed();
    final came = hash?.finish();
    if (over) return _json(req.response, 413, {'error': 'too_large', 'offset': current});
    final declared = req.contentLength;
    if (declared >= 0 && buf.length != declared) {
      return _json(req.response, 400, {'error': 'bad_request', 'offset': current});
    }
    if (sum != null && came != sum.toLowerCase()) {
      DiagLog.log('receive', '${device.name}: piece at $offset of ${offer.name} arrived damaged, asked for again');
      return _json(req.response, 422, {'error': 'piece_damaged', 'offset': await _parts.length(path)});
    }
    final bytes = buf.takeBytes();
    if (ahead) {
      // The one before it first.
      final wait = Stopwatch()..start();
      while ((_parts.known(path) ?? -1) != offset && wait.elapsed < const Duration(seconds: 20)) {
        await Future<void>.delayed(const Duration(milliseconds: 3));
      }
    }
    var at = 0;
    final stored = Stopwatch()..start();
    await _withPart(path, () async {
      // Another request may have written meanwhile: append only where we
      // were told to.
      final p = await _parts.open(path);
      if (p.at != offset) {
        at = -p.at - 1;
        return;
      }
      try {
        // Back as soon as there is room in memory; the disk goes on by itself.
        await p.add(bytes);
        at = p.at;
      } on FileSystemException catch (e) {
        if (!isDiskFull(e)) rethrow;
        at = _diskFull;
      }
      if (p.slowMs > 1500 && DateTime.now().difference(_slowDiskSaid) > const Duration(minutes: 1)) {
        _slowDiskSaid = DateTime.now();
        DiagLog.log('receive', '${device.name}: the disk is slow: one write took ${p.slowMs} ms, '
            'this piece waited ${stored.elapsedMilliseconds} ms for it');
        p.slowMs = 0;
      }
    });
    if (at == _diskFull) {
      _freeAt = DateTime.fromMillisecondsSinceEpoch(0); // ask again next time
      DiagLog.log('receive', '${device.name}: disk full while writing ${offer.name}');
      return _json(req.response, 507, {'error': 'disk_full', 'offset': await _parts.length(path)});
    }
    if (at < 0) return _json(req.response, 409, {'offset': -at - 1});
    return _json(req.response, 200, {'offset': at});
  }

  Future<void> _complete(HttpRequest req, TrustedDevice device, FileOffer offer) async {
    final body = CompleteRequest.fromJson(await _readJson(req));
    if (library.offline) return _json(req.response, 503, {'error': 'library_offline'});
    // Not while a chunk of the same file is being written.
    return _withPart(_partPath(device, offer), () => _completeNow(req, device, offer, body));
  }

  Future<void> _completeNow(HttpRequest req, TrustedDevice device, FileOffer offer, CompleteRequest body) async {
    final part = File(_partPath(device, offer));

    if (!await part.exists()) {
      final done = await _done.where(_hubKey(device, offer));
      if (done != null) return _json(req.response, 200, CompleteResponse(saved: true, path: done).toJson());
      // Retry of a request that already succeeded (response was lost).
      final existing = library.findByAsset(device.id, offer.assetId);
      if (existing != null && (!offer.fresh || existing.sha256 == body.sha256.toLowerCase())) {
        return _json(req.response, 200, CompleteResponse(saved: true, path: existing.relPath).toJson());
      }
      // An empty file: no piece ever came, there is nothing in it.
      if (body.size == 0) await part.create(recursive: true);
    }
    if (!await part.exists()) {
      return _json(req.response, 404, const CompleteResponse(saved: false, error: 'no_data').toJson());
    }

    final t = hub.track(_hubKey(device, offer), device.name, offer.name, body.size, deviceId: device.id);
    final length = await _parts.length(part.path);
    if (length != body.size) {
      return _json(req.response, 409, {'offset': length, 'error': 'size_mismatch'});
    }

    hub.setState(t, TransferState.verifying);
    final String hash;
    try {
      hash = await _parts.finish(part.path);
    } on FileSystemException catch (e) {
      if (!isDiskFull(e)) rethrow;
      _freeAt = DateTime.fromMillisecondsSinceEpoch(0);
      DiagLog.log('receive', '${device.name}: disk full while writing ${offer.name}');
      return _json(req.response, 507, {'error': 'disk_full', 'offset': await _parts.length(part.path)});
    }
    if (hash != body.sha256.toLowerCase()) {
      await _parts.discard(part.path);
      DiagLog.log('receive', '${device.name}: checksum mismatch, file dropped (${body.size} bytes)');
      hub.setState(t, TransferState.failed, error: tr('transfer.verify_failed'));
      return _json(req.response, 422, const CompleteResponse(saved: false, error: 'sha256_mismatch').toJson());
    }

    // Several can be done at the same moment: put in place one after the
    // other, or two of the same name could get the same place.
    return _withPart('', () => _putAway(req, device, offer, part, t, length, hash));
  }

  /// A whole, checked file goes where it belongs.
  Future<void> _putAway(
      HttpRequest req, TrustedDevice device, FileOffer offer, File part, TransferProgress t, int length, String hash) async {
    await _parts.dropMark(part.path);
    // From someone else (a friend's PC, a guest): marked for Windows.
    if (device.remote || !device.familyMember) await markFromElsewhere(part);

    // A file from another PC: photos and videos (recognised by name, or by
    // content when the name says nothing) go into the library like any
    // other; documents and everything else into their own folders.
    var srcName = offer.name;
    var srcKind = offer.kind == MediaKind.other ? MediaKind.fromName(offer.name) : offer.kind;
    if (offer.isPlainFile) {
      final inFolder = (offer.relPath ?? '').contains('/');
      var isDoc = isDocumentName(offer.name);
      if (!inFolder && srcKind == MediaKind.other && !isDoc) {
        final sniff = sniffFileType(await _head(part));
        if (sniff != null) {
          srcName = '${offer.name}.${sniff.ext}';
          srcKind = sniff.kind;
          isDoc = sniff.ext == 'pdf';
        }
      }
      if (inFolder || srcKind == MediaKind.other) {
        return _savePlainFile(req, device, offer, part, t, name: srcName, document: !inFolder && isDoc, hash: hash);
      }
    }

    // The damaged one here is replaced where it is; the list stays as it was.
    final spoilt = _spoilt.remove(_hubKey(device, offer));
    if (spoilt != null) {
      final item = library.findByAsset(device.id, offer.assetId);
      if (item != null && library.absPath(item) == spoilt && item.sha256?.toLowerCase() == hash) {
        // Its hidden second name is the damaged data too.
        await library.vault?.purge([item.relPath]);
        final mtime = await File(spoilt).lastModified().then<DateTime?>((v) => v, onError: (_) => null);
        await _renameRetry(part, spoilt);
        try {
          if (mtime != null) await File(spoilt).setLastModified(mtime);
        } catch (_) {}
        DiagLog.log('receive', '${device.name}: ${offer.name}: the damaged one was replaced');
        hub.progress(t, length);
        t.savedPath = spoilt;
        hub.setState(t, TransferState.saved);
        _announceAdded();
        return _json(req.response, 200, CompleteResponse(saved: true, path: item.relPath).toJson());
      }
    }

    // Exactly these bytes are here already (sent from another phone, from
    // a new iPhone after a restore, or sent to a phone and backed up from
    // there): keep one file; this phone's photo now points at it.
    final same = library.findSame(length, hash);
    if (same != null) {
      await part.delete();
      await library.addAlias(same, device.id, offer.assetId);
      if (offer.fresh && !identical(library.findByAsset(device.id, offer.assetId), same)) await library.newest(same);
      hub.progress(t, length);
      t.savedPath = library.absPath(same);
      hub.setState(t, TransferState.alreadyHad);
      DiagLog.log('receive', '${device.name}: ${offer.name} is already here as ${same.relPath} (same content), kept once');
      return _json(req.response, 200, CompleteResponse(saved: true, path: same.relPath).toJson());
    }

    final captured = DateTime.fromMillisecondsSinceEpoch(offer.createdMs);
    final sep = Platform.pathSeparator;
    // Family group option: one folder per person (<member>/<year>/<month>).
    final member = settings.folderPerMember ? settings.family.memberOf(device.id) : null;
    final base = member == null ? library.rootPath : '${library.rootPath}$sep${sanitizeFileName(member)}';
    var folder = '$base$sep${captured.year}$sep${captured.month.toString().padLeft(2, '0')}';
    var fileName = sanitizeFileName(srcName);
    // Live Photo video: next to its photo, same name (IMG_1234.HEIC + IMG_1234.MOV),
    // the way iPhone exports pair them.
    if (offer.fresh && !isLiveCompanion(offer.assetId)) {
      // As iPhones name an edited copy: IMG_1234 → IMG_E1234.
      final m = RegExp(r'^IMG_(\d.*)$').firstMatch(fileName);
      final dot = fileName.lastIndexOf('.');
      fileName = m != null
          ? 'IMG_E${m[1]}'
          : dot > 0
              ? '${fileName.substring(0, dot)}_edited${fileName.substring(dot)}'
              : '${fileName}_edited';
    }
    if (isLiveCompanion(offer.assetId)) {
      final photo = library.findByAsset(device.id, livePhotoIdOf(offer.assetId));
      if (photo != null) {
        final photoPath = library.absPath(photo);
        folder = File(photoPath).parent.path;
        final base = photoPath.substring(folder.length + 1);
        final dot = base.lastIndexOf('.');
        final ext = fileName.lastIndexOf('.') > 0 ? fileName.substring(fileName.lastIndexOf('.')) : '.MOV';
        fileName = '${dot > 0 ? base.substring(0, dot) : base}$ext';
      }
    }
    await Directory(folder).create(recursive: true);
    final dest = LibraryIndex.uniquePath(folder, fileName);
    await _renameRetry(part, dest);
    try {
      // Explorer and Windows Photos sort by this; make it the capture time.
      await File(dest).setLastModified(captured);
    } catch (_) {}

    final rel = dest.substring(library.rootPath.length + 1).replaceAll(sep, '/');
    await library.add(MediaItem(
      relPath: rel,
      name: rel.substring(rel.lastIndexOf('/') + 1),
      size: length,
      kind: srcKind,
      captureMs: offer.createdMs,
      receivedMs: DateTime.now().millisecondsSinceEpoch,
      sha256: hash,
      deviceId: device.id,
      deviceName: device.name,
      assetId: offer.assetId,
      private: offer.private,
    ));
    hub.progress(t, length);
    t.savedPath = dest;
    hub.setState(t, TransferState.saved);
    log?.inFile(device.id, device.name, dest, length, media: true, job: t.job?.id);
    _announceAdded();
    return _json(req.response, 200, CompleteResponse(saved: true, path: rel).toJson());
  }

  /// PC → PC ordinary file: into the "Received files" folder, keeping the
  /// sender's folder structure. Not added to the photo library.
  Future<void> _savePlainFile(
    HttpRequest req,
    TrustedDevice device,
    FileOffer offer,
    File part,
    TransferProgress t, {
    required String name,
    required bool document,
    required String hash,
  }) async {
    final sep = Platform.pathSeparator;
    final inFolder = (offer.relPath ?? '').contains('/');
    final segs = [
      for (final p in (inFolder ? offer.relPath! : name).split('/'))
        if (p.trim().isNotEmpty && p != '.' && p != '..') sanitizeFileName(p),
    ];
    if (segs.isEmpty) segs.add(sanitizeFileName(name));
    // Keepnear's installer from another of this person's PCs: in Keepnear's
    // own folder, not the library (deleted once installed).
    if (!inFolder && UpdateInbox.isSetup(segs.last) && ownPc(settings, device.id)) {
      final dest = await UpdateInbox.place(settings.dataDir, segs.last);
      await _renameRetry(part, dest);
      final len = await File(dest).length();
      await _done.add(_hubKey(device, offer), dest, len);
      hub.progress(t, len);
      t.savedPath = dest;
      hub.setState(t, TransferState.saved);
      DiagLog.log('receive', 'installer from ${device.name} kept for installing: $dest');
      return _json(req.response, 200, CompleteResponse(saved: true, path: segs.last).toJson());
    }
    final root = '${library.rootPath}$sep${await _folderName(document: document)}';
    final folder = [root, ...segs.take(segs.length - 1)].join(sep);
    await Directory(folder).create(recursive: true);
    // The damaged one makes room: into "Recently deleted", not lost (which
    // of the two is the better one cannot be known for certain).
    final spoilt = _spoilt.remove(_hubKey(device, offer));
    if (spoilt != null && await File(spoilt).exists()) {
      final gone = await trash.putFiles([spoilt]);
      DiagLog.log('receive', '${device.name}: ${offer.name}: the damaged one ${gone.isEmpty ? 'is in use, the new one goes beside it' : 'was replaced'}');
    }
    final dest = LibraryIndex.uniquePath(folder, segs.last);
    await _renameRetry(part, dest);
    try {
      if (offer.modifiedMs > 0) await File(dest).setLastModified(DateTime.fromMillisecondsSinceEpoch(offer.modifiedMs));
    } catch (_) {}
    final rel = dest.substring(root.length + 1).replaceAll(sep, '/');
    await _done.add(_hubKey(device, offer), dest, await File(dest).length(), sha256: hash);
    await files.received(dest, FileOwner(device.id, device.name, private: offer.private));
    _announceAdded();
    hub.progress(t, await File(dest).length());
    t.savedPath = dest;
    hub.setState(t, TransferState.saved);
    hub.fileSaved(dest);
    log?.inFile(device.id, device.name, dest, await File(dest).length(), media: false, job: t.job?.id);
    return _json(req.response, 200, CompleteResponse(saved: true, path: rel).toJson());
  }

  // ---------------------------------------------------------------- helpers

  /// Full path of the Documents / Other files folder (created if needed).
  Future<String> folderPath({required bool document}) async {
    final p = '${library.rootPath}${Platform.pathSeparator}${await _folderName(document: document)}';
    await Directory(p).create(recursive: true);
    return p;
  }

  /// "Documents" / "Other files" inside the library root: named the first
  /// time in the current language, then kept.
  Future<String> _folderName({required bool document}) async {
    var name = document ? settings.docsFolder : settings.otherFolder;
    if (name == null) {
      name = sanitizeFileName(tr(document ? 'folders.docs' : 'folders.other'));
      final n = name;
      await settings.update((s) => document ? s.docsFolder = n : s.otherFolder = n);
      library.ignoredFolders = {?settings.docsFolder, ?settings.otherFolder};
    }
    return name;
  }

  /// First bytes of a file (to recognise photos/videos without extension).
  Future<List<int>> _head(File f) async {
    final raf = await f.open();
    try {
      return await raf.read(16);
    } finally {
      await raf.close();
    }
  }

  /// Partial uploads are keyed by device + asset + edit time, so an
  /// interrupted transfer resumes even from a brand-new session.
  /// Windows may still hold the just-written file for a moment (virus
  /// scanner, indexer): "in use by another program". Try again a few times
  /// before giving up.
  static Future<void> _renameRetry(File part, String dest) async {
    for (var attempt = 1;; attempt++) {
      try {
        await part.rename(dest);
        return;
      } on FileSystemException catch (e) {
        if (attempt >= 8) rethrow;
        if (attempt == 1) DiagLog.log('receive', 'file busy, retrying: ${e.osError?.message ?? e.message}');
        await Future<void>.delayed(Duration(milliseconds: 250 * attempt));
      }
    }
  }

  String _partPath(TrustedDevice device, FileOffer offer) =>
      '${library.incomingDir}${Platform.pathSeparator}'
      '${shortKey('${device.id}|${offer.assetId}|${offer.modifiedMs}')}.part';

  String _hubKey(TrustedDevice device, FileOffer offer) => '${device.id}|${offer.assetId}';

  Future<Map<String, dynamic>> _readJson(HttpRequest req) async {
    final declared = req.contentLength;
    if (declared > maxJson) {
      await req.drain<void>();
      throw const _TooLarge();
    }
    final bytes = BytesBuilder(copy: false);
    var tooBig = false;
    await for (final data in req) {
      if (tooBig) continue;
      bytes.add(data);
      if (bytes.length > maxJson) tooBig = true;
    }
    if (tooBig) throw const _TooLarge();
    final j = jsonDecode(utf8.decode(bytes.takeBytes()));
    if (j is! Map<String, dynamic>) throw const FormatException('not an object');
    return j;
  }

  Future<void> _json(HttpResponse res, int status, Object body) async {
    res.statusCode = status;
    res.headers.contentType = ContentType.json;
    res.write(jsonEncode(body));
    await res.close();
  }
}
