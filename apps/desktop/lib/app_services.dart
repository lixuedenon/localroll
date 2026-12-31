// apps/desktop/lib/app_services.dart
import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart' show ScaffoldMessenger, SnackBar, Text;
import 'package:localroll_core/localroll_core.dart';

import 'l10n/l10n.dart';
import 'server/transfer_server.dart';
import 'services/autostart.dart';
import 'services/updater.dart';
import 'services/annotations.dart';
import 'services/backup_vault.dart';
import 'services/boot.dart';
import 'services/converter.dart';
import 'services/office_engines.dart';
import 'services/tool_outputs.dart';
import 'services/global_keys.dart';
import 'ui/tools/tools.dart' show Tool, snipFromKey;
import 'services/ffmpeg.dart';
import 'services/lan_finder.dart';
import 'services/local_word.dart';
import 'services/library_index.dart';
import 'services/network.dart';
import 'services/windows_ocr.dart';
import 'services/phone_snap.dart';
import 'services/pdf_text.dart';
import 'services/pc_files.dart';
import 'services/pc_text.dart';
import 'services/remote_control.dart';
import 'services/peers.dart';
import 'services/transfer_log.dart';
import 'services/face_engine.dart';
import 'services/face_indexer.dart';
import 'services/picture_index.dart';
import 'services/picture_model.dart';
import 'services/player_memory.dart';
import 'services/recordings.dart';
import 'services/firewall_guard.dart';
import 'services/hotspot.dart';
import 'services/phone_formats.dart';
import 'services/receive_hub.dart';
import 'services/remote_invite.dart';
import 'services/settings.dart';
import 'services/pen_slots.dart';
import 'services/stamp_library.dart';
import 'services/guest_server.dart';
import 'services/text_indexer.dart';
import 'services/tls_identity.dart';
import 'ui/pdf_thumb.dart';
import 'services/temp_files.dart';
import 'services/update_inbox.dart';
import 'services/net_helper.dart';
import 'services/web_downloads.dart';
import 'ui/app_nav.dart';

/// A paired device came online / went offline.
class PresenceEvent {
  const PresenceEvent(this.id, {required this.online, this.again = false});

  final String id;
  final bool online;

  /// Closed and opened again before it counted as gone.
  final bool again;
}

/// Owns every long-lived service; created once in main().
class AppServices {
  AppServices._({
    required this.settings,
    required this.library,
    required this.hub,
    required this.server,
    required this.ffmpeg,
    required this.converter,
  });

  /// For trying a page in a test: nothing started, nothing listening.
  @visibleForTesting
  factory AppServices.still(AppSettings settings, LibraryIndex library) {
    final hub = ReceiveHub();
    final ffmpeg = FfmpegService(settings, library);
    return AppServices._(
      settings: settings,
      library: library,
      hub: hub,
      server: TransferServer(settings: settings, library: library, hub: hub),
      ffmpeg: ffmpeg,
      converter: ConverterService(ffmpeg, library),
    );
  }

  final AppSettings settings;
  final LibraryIndex library;
  final ReceiveHub hub;
  final TransferServer server;
  final FfmpegService ffmpeg;
  final ConverterService converter;
  final MdnsAdvertiser mdns = MdnsAdvertiser();

  /// Other PCs: finding, pairing, sending.
  late final PeerDirectory peers = PeerDirectory(settings: settings, server: server);
  late final PeerSender sender = PeerSender(settings: settings, peers: peers);

  /// Newer Keepnear: from this person's other PCs, or GitHub.
  late final Updater updater = Updater(settings: settings, peers: peers);

  /// What was sent and received (the Transfers page lists it).
  late final TransferLog transferLog = TransferLog(settings.dataDir);

  /// Reads the text in photos and files in the background, for searching.
  late final TextIndexer textIndexer = TextIndexer(
    library: library,
    files: server.files,
    index: server.textIndex,
    enabled: () => settings.textSearch,
    // Quiet only: not while files go in or out, or videos are converted.
    busy: () =>
        hub.transfers.any((t) => t.state == TransferState.receiving || t.state == TransferState.verifying) ||
        sender.busy ||
        converter.pending > 0,
    convert: ffmpeg.ocrPicture,
    readPdf: PdfText.read,
  );

  /// Search by what pictures show: the model (downloaded when the person
  /// turns it on) and the background reading.
  /// The player: where videos were left, recent files (this PC only).
  /// Visitors without LocalRoll: the browser page (while the guest window is open).
  late final GuestServer guest = GuestServer(this);

  /// What the tools made (and from what); puts results into the library.
  late final ToolRecords tools = ToolRecords(this);

  /// The network helper (separate, optional): all that goes online.
  late final NetHelper net = NetHelper(settings.dataDir);

  /// Web addresses being read and downloaded (goes on without its page).
  late final WebDownloads web = WebDownloads(this);

  /// Phones controlling this PC (allowed once on this PC).
  late final RemoteControl remote = RemoteControl(this);

  /// Photos, videos, PDF, Office and text files elsewhere on this PC.
  late final PcFiles pcFiles = PcFiles(
    libraryRoot: () => library.rootPath,
    extra: () => settings.pcFilesExtra,
    skip: () => settings.pcFilesSkip,
    cacheFile: () => File('${settings.dataDir.path}${Platform.pathSeparator}pcfiles.tsv'),
  );

  /// The "Snip & read text" key, as Settings says; false: another program
  /// already uses it.
  Future<bool> applySnipKey() async {
    final key = SnipKey.of(settings.snipKey);
    final ok = await GlobalKeys.setSnip(key, () => unawaited(snipFromKey(this)));
    Tool.snipKeyLabel = ok && key != SnipKey.off ? key.label.replaceAll(' ', '') : '';
    return ok;
  }
  /// "Take it with the phone".
  late final PhoneSnap phoneSnap = PhoneSnap(this);

  /// Its key, as Settings says; false: another program already uses it.
  Future<bool> applySnapKey() => GlobalKeys.setSnap(SnapKey.of(settings.snapKey), () => unawaited(phoneSnap.fromKey()));
  late final PcTextSearch pcText = PcTextSearch(pcFiles, () => Directory('${settings.dataDir.path}${Platform.pathSeparator}pctext'));
  late final PlayerMemory player = PlayerMemory(File('${settings.dataDir.path}${Platform.pathSeparator}player.json'));
  /// Screen recordings, explanations, clips, screenshots.
  late final Recordings recordings = Recordings(library: library, dataDir: settings.dataDir, memory: player);

  /// Drawings and annotations made in the player.
  late final NoteStore notes = NoteStore(library: library, dataDir: settings.dataDir, textIndex: server.textIndex)
    ..toolName = (t) => tr('ink.tool_${t.name}');
  late final PictureModel pictureModel = PictureModel(settings.dataDir);
  late final PictureIndexer pictureIndexer = PictureIndexer(
    library: library,
    files: server.files,
    index: server.pictureIndex,
    model: pictureModel,
    enabled: () => settings.pictureSearch,
    busy: () =>
        hub.transfers.any((t) => t.state == TransferState.receiving || t.state == TransferState.verifying) ||
        sender.busy ||
        converter.pending > 0,
    rgb: ffmpeg.rgb224,
  );

  /// "People": faces found in photos, grouped by person (the models come
  /// with LocalRoll; off until the person turns it on).
  late final FaceIndexer faceIndexer = FaceIndexer(
    library: library,
    files: server.files,
    people: server.people,
    engine: FaceEngine(),
    enabled: () => settings.faces,
    // Also not while pictures are being read for picture search.
    busy: () =>
        hub.transfers.any((t) => t.state == TransferState.receiving || t.state == TransferState.verifying) ||
        sender.busy ||
        converter.pending > 0 ||
        pictureIndexer.progress.value.state == IndexState.working,
    picture: ffmpeg.facePicture,
  );

  /// A paired phone or PC is reachable right now: it said "I'm here" or
  /// checked in within the last ~2.5 min (devices do every minute while
  /// LocalRoll is open, and say "I'm leaving" when it closes), or we
  /// reached it ourselves (other PCs).
  bool isOnline(String deviceId) => server.isOnline(deviceId) || peers.isOnline(deviceId);

  /// Paired devices online now, by id.
  Set<String> get onlineDevices => {
        for (final id in {...settings.trusted.keys, ...settings.peers.keys})
          if (isOnline(id)) id,
      };

  // ------------------------------------------------------------- presence

  final StreamController<PresenceEvent> _presence = StreamController.broadcast();

  /// Every change, one by one: a device came online, went offline, or was
  /// closed and opened again quickly ([PresenceEvent.again]).
  Stream<PresenceEvent> get presenceEvents => _presence.stream;
  Set<String> _onlineSeen = {};

  /// Right after this PC starts (or its network comes back) it finds the
  /// devices that were already on: they are shown online, but not
  /// announced as "came online" — they didn't, we did.
  DateTime _quietUntil = DateTime.now().add(const Duration(seconds: 20));

  // -------------------------------------------------------------- vault

  Timer? _vaultTimer;
  String? _vaultRoot;

  /// The library's hidden second names (see [BackupVault]): opened for the
  /// library folder (again when it moves), kept in line a few seconds
  /// after the library changes.
  Future<void> _startVault() async {
    Future<void> openFor(String root) async {
      _vaultRoot = root;
      library.setVault(await BackupVault.open(root, settings.dataDir), BackupVault.offReason);
      final v = library.vault;
      if (v != null) DiagLog.log('vault', 'on: ${v.dir}');
    }

    await openFor(library.rootPath);
    // Office / WPS lock files left in the library (e.g. one put back by
    // 恢复 before beta.186): away, once nothing that edits runs.
    unawaited(Future<void>.delayed(const Duration(seconds: 20), () => cleanLeftoverLocks([library.rootPath])));
    void soon() {
      _vaultTimer?.cancel();
      _vaultTimer = Timer(const Duration(seconds: 5), () async {
        if (library.offline) return;
        if (_vaultRoot != library.rootPath) await openFor(library.rootPath);
        await library.syncVault();
      });
    }

    // Documents / Other files / the tools' other results: kept too.
    library.listFiles = () async {
      if (library.offline) return null;
      try {
        server.files.forget();
        return [for (final f in await server.files.list()) ?server.files.relOf(f.path)];
      } catch (e) {
        DiagLog.log('vault', 'files not listed: $e');
        return null;
      }
    };
    library.onOtherFiles = () {
      server.files.changed();
      soon();
    };
    server.files.changes.addListener(soon);
    library.addListener(soon);
    await Future<void>.delayed(const Duration(seconds: 10));
    await library.syncVault();
  }

  /// Call when this PC (re)joins the network.
  void settlePresence() => _quietUntil = DateTime.now().add(const Duration(seconds: 20));

  void _recomputePresence() {
    final now = onlineDevices;
    final quiet = DateTime.now().isBefore(_quietUntil);
    for (final id in now.difference(_onlineSeen)) {
      if (!quiet) _presence.add(PresenceEvent(id, online: true));
      // What waited for it goes now.
      sender.online(id, justCame: true);
    }
    for (final id in _onlineSeen.difference(now)) {
      _presence.add(PresenceEvent(id, online: false));
    }
    _onlineSeen = now;
  }

  /// A paired phone that can receive right now (LocalRoll open on it, new
  /// enough), as a send target; null otherwise.
  PeerPc? phoneTarget(String id) {
    final t = settings.trusted[id];
    final ep = server.phoneEndpoint(id);
    if (t == null || ep == null) return null;
    return PeerPc(
      id: id,
      name: t.name,
      hosts: [ep.host],
      port: ep.port,
      // The phone's secret (it then knows the files are really from us).
      token: ep.token ?? '',
      pairedMs: t.pairedMs,
      lastHost: ep.host,
      fingerprint: ep.fingerprint,
    );
  }

  /// Paired phones, those that can receive now first.
  List<TrustedDevice> get phones => settings.trusted.values.where((t) => !isDesktopPlatform(t.platform)).toList()
    ..sort((a, b) {
      final on = (server.phoneEndpoint(b.id) != null ? 1 : 0) - (server.phoneEndpoint(a.id) != null ? 1 : 0);
      return on != 0 ? on : a.name.toLowerCase().compareTo(b.name.toLowerCase());
    });

  /// Name to show for a paired device.
  String deviceName(String id) => settings.peers[id]?.name ?? settings.trusted[id]?.name ?? id;

  /// LAN addresses shown in the QR code; refreshed on the receive page.
  final ValueNotifier<List<String>> addresses = ValueNotifier(const []);

  static Future<AppServices> create() async {
    Boot.step.value = 'settings';
    final settings = await AppSettings.load();
    OfficeEngines.preferred = settings.officeEngine;
    Boot.mark('settings', next: 'library');
    final library = LibraryIndex(settings.libraryPath, stateFile: settings.libraryStateFile);
    // Documents / other files from PCs live beside the photos, not in the library view.
    library.ignoredFolders = {?settings.docsFolder, ?settings.otherFolder};
    await library.load();
    Boot.mark('library (${library.items.length} items)', next: 'certificate');
    final hub = ReceiveHub();
    // HTTPS certificate (made on first start, a few seconds once).
    TlsIdentity? tls;
    try {
      tls = await TlsIdentity.load(settings.dataDir);
      settings.tlsFingerprint = tls.fingerprint;
    } catch (e) {
      debugPrint('TLS certificate unavailable, plain HTTP only: $e');
    }
    Boot.mark('certificate', next: 'network');
    final server = TransferServer(settings: settings, library: library, hub: hub, tls: tls);
    final ffmpeg = FfmpegService(settings, library);
    final converter = ConverterService(ffmpeg, library);
    final s = AppServices._(
      settings: settings,
      library: library,
      hub: hub,
      server: server,
      ffmpeg: ffmpeg,
      converter: converter,
    );
    server.updater = s.updater;
    // Presence: another PC said "I'm here" / "I'm leaving" — update the PC
    // list at once; phones get the full "who is online" list back.
    server.onPresence = (id, online) {
      if (!settings.peers.containsKey(id)) return;
      if (online) {
        unawaited(s.peers.checkNow(id));
      } else {
        s.peers.markGone(id);
      }
    };
    server.onAtHome = (id) {
      if (settings.peers.containsKey(id)) unawaited(s.peers.lookHome(id));
    };
    server.onlineNow = () => s.onlineDevices;
    unawaited(s._startVault());
    s.net.server = server;
    // PCs in other homes (beta.211): invitation codes given out here, and
    // how this PC reaches such a PC — through the network helper, showing
    // this PC's certificate.
    server.invites = RemoteInvites(settings.dataDir);
    // Its own certificate for that (beta.212; made in the background the
    // first time — the TLS one reads as expired when checked by date).
    unawaited(PcOutsideCert.load(settings.dataDir).catchError((Object e) {
      DiagLog.log('tls', 'outside certificate: $e');
      return ('', '');
    }));
    remoteReach = RemoteReach(
      way: s.net.wayTo,
      notDirect: s.net.notDirect,
      cert: () => PcOutsideCert.now,
      reverse: server.reverseSocket,
      linked: server.hasLiveLink,
      linkedFar: server.linkedFromOutside,
    );
    s.net.start();
    s.sender.phoneTarget = s.phoneTarget;
    s.sender.formatter = PhoneFormatter(ffmpeg);
    // A phone can be sent to while LocalRoll is open on it; a PC while it answers.
    s.sender.isOnline = (id) => s.settings.peers.containsKey(id) ? s.isOnline(id) : s.phoneTarget(id) != null;
    s.sender.stuckAway = (id) => s.server.phoneAway(id)?.canSend == false;
    s.sender.onUnfinished = AutoStart.once;
    await s.sender.loadHeld();
    await s.transferLog.load();
    server.log = s.transferLog;
    // Sends that ended go into the history (a paused one is not over yet).
    s.sender.addListener(() {
      for (final j in s.sender.jobs) {
        if (!j.over || j.paused || j.started == null && j.state == SendJobState.cancelled) continue;
        s.transferLog.outDone(
          jobId: j.id,
          deviceId: j.peer.id,
          name: j.peer.name,
          title: j.title,
          started: j.started ?? j.finished ?? DateTime.now(),
          files: j.files.length,
          done: j.sentFiles + j.skippedFiles,
          bytes: j.sentBytes,
          already: j.skippedFiles,
          media: j.files.where((f) => f.kind != MediaKind.other).length,
          result: switch (j.state) {
            SendJobState.done => 'ok',
            SendJobState.cancelled => 'cancelled',
            _ => j.sentFiles + j.skippedFiles > 0 ? 'partial' : 'failed',
          },
          paths: [for (final f in j.files) f.path],
        );
      }
    });
    s.sender.onTextSent = (p, text) => s.transferLog.outText(p.id, p.name, text);
    await s.player.load();
    await s.tools.load();
    // Tool results: the library's tools folder (its other files are listed
    // with the received files); conversions go there too.
    server.files.toolsDir = () => toolsFolderOf(s);
    // A PDF that arrives gets its first-page picture at once (a moment
    // later: a virus scanner may be reading it), not only when shown.
    server.files.onArrived = (path) {
      if (!path.toLowerCase().endsWith('.pdf')) return;
      DiagLog.log('ui', 'pdf arrived: making its preview');
      unawaited(Future<void>.delayed(const Duration(seconds: 1), () => PdfThumbs.of(path, library.cacheDir)));
    };
    converter.outPathFor = (src, ext) => toolOutPath(s, src, '', ext);
    converter.onDone = (src, out) => unawaited(s.tools.saved([out], tool: 'convert', sources: {out: src}));
    unawaited(s.tools.showOldConversions());
    unawaited(s.applySnipKey());
    if (PhoneSnap.supported) {
      s.phoneSnap.start();
      unawaited(s.applySnapKey());
    }
    // A phone's photo → the words in it, by Windows' own reader.
    s.server.readPicture = (path) async => WindowsOcr.supported ? await s.textIndexer.ocr.read(path) : null;
    await StampLibrary.instance.load(s.settings.dataDir);
    await PenSlots.instance.load(s.settings.dataDir, StampLibrary.instance.recent);
    unawaited(UpdateInbox.tidy(s.settings.dataDir));
    // Installers another of this person's PCs sent before beta.197 (into the
    // library): into "Recently deleted", said once.
    unawaited(Future<void>.delayed(const Duration(seconds: 20), () async {
      final paths = [
        for (final f in await server.files.list())
          if (UpdateInbox.isSetup(f.path.split(Platform.pathSeparator).last) && ownPc(s.settings, f.owner?.deviceId ?? '')) f.path,
      ];
      if (paths.isEmpty) return;
      await server.trash.putFiles(paths);
      DiagLog.log('update', 'old installers in the library moved to Recently deleted: ${paths.length}');
      final ctx = AppNav.instance.navigatorKey.currentContext;
      if (ctx != null && ctx.mounted) {
        ScaffoldMessenger.maybeOf(ctx)?.showSnackBar(SnackBar(content: Text(tr('update.old_cleared', {'n': paths.length}))));
      }
    }));
    await s.recordings.load();
    s.recordings.watch(s.sender);
    server.hiddenRecording = s.recordings.hiddenFrom;
    unawaited(s.recordings.moveOld());
    unawaited(s.notes.scan());
    library.addListener(() => unawaited(s.notes.scan()));
    unawaited(ffmpeg.trimFileCache());
    // A phone browsing this library: pictures, and "save to my phone".
    server.thumbnail = ffmpeg.thumbnail;
    server.display = ffmpeg.display;
    server.fileThumbnail = (path) async {
      final name = path.split(Platform.pathSeparator).last;
      if (name.toLowerCase().endsWith('.pdf')) return PdfThumbs.of(path, library.cacheDir);
      final kind = MediaKind.fromName(name);
      final root = '${library.rootPath}${Platform.pathSeparator}';
      if ((kind != MediaKind.image && kind != MediaKind.video) ||
          !ffmpeg.available ||
          !path.toLowerCase().startsWith(root.toLowerCase())) {
        return null;
      }
      final st = await File(path).stat();
      // Not in the library list; described just enough for ffmpeg's cache.
      return ffmpeg.thumbnail(MediaItem(
        relPath: path.substring(root.length).replaceAll(Platform.pathSeparator, '/'),
        name: name,
        size: st.size,
        kind: kind,
        captureMs: st.modified.millisecondsSinceEpoch,
        receivedMs: 0,
      ));
    };
    // A phone controlling this PC: "Other files on this PC" and their pictures.
    server.remote = s.remote.handle;
    server.onRemoved = (id) {
      s.remote.forget(id);
      for (final j in s.sender.jobs.toList()) {
        if (!j.over && j.peer.id == id) s.sender.cancel(j);
      }
    };
    s.remote.thumb = (path) async {
      final name = path.split(Platform.pathSeparator).last;
      if (name.toLowerCase().endsWith('.pdf')) return PdfThumbs.of(path, library.cacheDir);
      final kind = MediaKind.fromName(name);
      if ((kind != MediaKind.image && kind != MediaKind.video) || !ffmpeg.available) return null;
      final st = await File(path).stat();
      return ffmpeg.thumbnailFile(path, size: st.size, modifiedMs: st.modified.millisecondsSinceEpoch, video: kind == MediaKind.video);
    };
    server.sendToPhone = (d, items) async {
      final target = s.phoneTarget(d.id);
      if (target == null) throw StateError('phone not receiving');
      final files = [for (final i in library.withLive(items)) ?SendFile.fromLibrary(library, i)];
      if (files.isEmpty) return 0;
      s.sender.add(target, files, tr('send.n_items', {'count': items.length}),
          toPhone: true, convert: true, platform: d.platform);
      return items.length;
    };
    // Changes are compared on every notification (each link opening or
    // closing notifies on its own), so quick off/on is not lost.
    server.addListener(s._recomputePresence);
    s.peers.addListener(s._recomputePresence);
    server.arrivals.listen((id) => s._presence.add(PresenceEvent(id, online: true, again: true)));
    Boot.mark('devices and player memory', next: 'network');
    await s.startNetworking();
    Boot.mark('network', next: 'tools');
    // Keep in touch with paired PCs all the time (not only on the Send
    // page), so both sides know who is online.
    s.peers.acquire();
    s._onlineSeen = s.onlineDevices;
    await ffmpeg.locate();
    Boot.mark('ffmpeg', next: 'ready');
    // "Recently deleted": what is older than 30 days goes for good (now,
    // and every few hours while LocalRoll runs).
    unawaited(server.trash.purgeOld());
    s.textIndexer.start();
    s.pictureIndexer.start();
    s.faceIndexer.start();
    server.pictureSearch = s.pictureIndexer.find;
    server.indexing = () => [s.textIndexer.progress, s.pictureIndexer.progress, s.faceIndexer.progress]
        .any((p) => p.value.state == IndexState.working || p.value.state == IndexState.paused);
    Timer.periodic(const Duration(hours: 6), (_) {
      unawaited(server.trash.purgeOld());
      unawaited(library.tidy());
    });
    return s;
  }

  Future<void> startNetworking() async {
    settlePresence();
    server.localWord = await LocalWord.make();
    await server.start();
    await refreshAddresses();
    if (server.running) {
      await mdns.start(name: settings.deviceName, deviceId: settings.deviceId, port: server.port);
      // Heard when another PC of ours asks who is here (beta.219).
      peers.onNetworkChanged = () {
        unawaited(refreshAddresses());
        net.networkChanged();
      };
      Hotspot.instance.onChanged = net.networkChanged;
      FirewallGuard.instance.directExe = () => net.directExe;
      unawaited(LanFinder.instance.open(() => server.running ? server.port : 0));
    }
  }

  Future<void> refreshAddresses() async {
    try {
      addresses.value = await localIPv4Addresses();
    } catch (_) {
      addresses.value = const [];
    }
  }

  /// Name / icon / colour / picture changed: save and re-announce on the LAN
  /// (phones read the new look from /info and /avatar).
  Future<void> updateIdentity({
    String? name,
    String? icon,
    int? color,
    Uint8List? avatarPng,
    bool removeAvatar = false,
  }) async {
    if (avatarPng != null) await settings.avatarFile.writeAsBytes(avatarPng, flush: true);
    if (removeAvatar && await settings.avatarFile.exists()) await settings.avatarFile.delete();
    await settings.update((s) {
      if (name != null && name.trim().isNotEmpty) s.deviceName = name.trim();
      if (icon != null) s.iconKey = icon;
      if (color != null) s.colorValue = color;
      if (avatarPng != null) s.avatarVersion = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      if (removeAvatar) s.avatarVersion = 0;
    });
    if (server.running) {
      await mdns.start(name: settings.deviceName, deviceId: settings.deviceId, port: server.port);
    }
  }

  /// Clean exit: unregister from mDNS (so phones don't see a stale PC) and
  /// close the listening socket.
  /// Quick, in parallel, each step capped: the window is already hidden
  /// when this runs, so the user never waits on it. The library index is
  /// saved first (a pending save must not be lost on exit).
  Future<void> shutdown() async {
    await net.stop();
    Future<void> capped(Future<void> Function() f, int ms) async {
      try {
        await f().timeout(Duration(milliseconds: ms));
      } catch (_) {}
    }

    player.saveOpen?.call();
    await Future.wait([
      capped(library.flush, 3000),
      capped(player.flush, 1000),
      capped(recordings.flush, 1000),
      capped(peers.sayBye, 1300), // other PCs show us offline at once
    ]);
    peers.release();
    await Future.wait([
      capped(mdns.stop, 800),
      capped(() async => LanFinder.instance.close(), 200),
      capped(server.stop, 800),
    ]);
  }

  Future<void> changeLibrary(String path) async {
    await settings.update((s) => s.libraryPath = path);
    await library.changeRoot(path);
  }
}
