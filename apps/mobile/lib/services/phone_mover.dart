// apps/mobile/lib/services/phone_mover.dart
import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:localroll_core/localroll_core.dart';
import 'package:path_provider/path_provider.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import '../l10n/l10n.dart';
import 'background_transfer.dart';
import 'desktop_client.dart';
import 'discovery.dart';
import 'file_sender.dart';
import 'mobile_settings.dart';
import 'outside.dart';
import 'phone_extras.dart';
import 'reminders.dart';
import 'send_turns.dart';
import 'uploader.dart';

enum MoveState { ready, running, done, stopped, failed }

enum MoveStep { extras, photos, files }

/// A whole phone (beta.252), to another phone ([phone]: contacts, calendar,
/// reminders, photos with their albums, files go into the same places there)
/// or to the PC ([pc]: kept for a new phone, see PhoneRestore). One after
/// the other, each part the way it always goes: waiting for the network,
/// going on after a stop, nothing twice. Nothing is deleted here.
class PhoneMover extends ChangeNotifier {
  PhoneMover({required this.settings, required this.discovery, this.phone, this.pc, PhoneExtras? extras})
      : extras = extras ?? PhoneExtras.instance,
        assert((phone == null) != (pc == null));

  final MobileSettings settings;
  final DesktopDiscovery discovery;
  final NearbyPhone? phone;
  final PairedDesktop? pc;
  final PhoneExtras extras;

  String get targetName => phone?.name ?? pc!.name;
  bool get toAndroid => phone != null && phone!.platform == 'android';

  // ------------------------------------------------------------ what goes

  bool photos = true;
  final Set<Extra> wanted = {...Extra.values};
  final Map<Extra, ExtraAccess> access = {};

  /// How many there are (absent: not known).
  final Map<Extra, int> counts = {};
  List<AssetEntity> assets = const [];

  /// To the PC: those it has already.
  int there = 0;
  int photoBytes = 0;
  List<(PickedFolder, List<FolderFile>?)> folders = const [];
  bool looking = false;

  /// Files the other phone has nothing to open with: not sent.
  List<FolderFile> get useless => toAndroid
      ? [
          for (final (_, l) in folders)
            for (final f in l ?? const <FolderFile>[])
              if (appleOnlyFiles.contains(extensionOf(f.name))) f,
        ]
      : const [];

  List<FolderFile> get _files {
    final no = useless.toSet();
    return [for (final (_, l) in folders) for (final f in l ?? const <FolderFile>[]) if (!no.contains(f)) f];
  }

  int get fileCount => _files.length;
  int get fileBytes => _files.fold(0, (n, f) => n + f.size);
  int get bytes => (photos ? photoBytes : 0) + fileBytes;

  /// Room on the other phone; -1: not known.
  int room = -1;

  Future<void> look() async {
    looking = true;
    notifyListeners();
    try {
      await _look();
    } catch (e) {
      // What was found so far can still go.
      DiagLog.log('move', 'looking: $e');
    }
    looking = false;
    notifyListeners();
  }

  Future<void> _look() async {
    for (final e in Extra.values) {
      await _count(e);
    }
    if ((await PhotoManager.requestPermissionExtend()).hasAccess) {
      final n = await PhotoManager.getAssetCount(type: RequestType.common);
      final all = n == 0 ? const <AssetEntity>[] : await PhotoManager.getAssetListRange(start: 0, end: n, type: RequestType.common);
      final sent = pc == null ? const <String>{} : settings.sentTo(pc!.id);
      assets = [for (final a in all) if (!sent.contains(a.id)) a];
      there = all.length - assets.length;
      _all = all;
      notifyListeners();
      final sizes = await BackgroundTransfer.originalSizes([for (final a in assets) a.id]);
      photoBytes = sizes.values.fold(0, (a, b) => a + b);
    }
    await _lookFolders();
  }

  List<AssetEntity> _all = const [];

  Future<void> _count(Extra e, {bool ask = false}) async {
    final a = access[e] = await extras.access(e, ask: ask);
    if (a == ExtraAccess.yes) counts[e] = (await extras.read(e))?.length ?? 0;
    if (a == ExtraAccess.none || a == ExtraAccess.no) wanted.remove(e);
    notifyListeners();
  }

  Future<void> _lookFolders() async {
    folders = [for (final f in await extras.folders()) (f, await extras.filesIn(f))];
    notifyListeners();
  }

  /// Ticked / unticked. Not allowed before: the system's settings.
  Future<void> want(Extra e, bool on) async {
    if (on && access[e] == ExtraAccess.no) {
      await extras.openSettings();
      return;
    }
    on ? wanted.add(e) : wanted.remove(e);
    notifyListeners();
  }

  /// Back from the system's settings: allowed now?
  Future<void> lookAgain() async {
    if (state != MoveState.ready) return;
    for (final e in Extra.values) {
      if (access[e] == ExtraAccess.no && await extras.access(e) == ExtraAccess.yes) {
        wanted.add(e);
        await _count(e);
      }
    }
  }

  Future<void> addFolder() async {
    if (await extras.pickFolder() == null) return;
    await _lookFolders();
  }

  Future<void> dropFolder(PickedFolder f) async {
    await extras.dropFolder(f);
    await _lookFolders();
  }

  // ------------------------------------------------------------- sending

  MoveState state = MoveState.ready;
  MoveStep step = MoveStep.extras;
  final Set<MoveStep> finished = {};
  String? error;

  /// What is going now (one of them).
  Uploader? uploader;
  FileSender? sender;
  BackgroundMode backgroundMode = BackgroundMode.none;

  int photosDone = 0, photosFailed = 0, filesDone = 0;
  final List<String> unread = [];
  bool _cancel = false;

  bool get waiting => uploader?.waitingSince != null || sender?.waitingSince != null;
  void retryNow() {
    uploader?.retryNow();
    sender?.retryNow();
  }

  void cancel() {
    _cancel = true;
    uploader?.cancel();
    sender?.cancel();
    notifyListeners();
  }

  /// The same for this pair of phones every time: what is there already is
  /// not sent again.
  String get _transfer => 'move${shortKey('${settings.deviceId}|${phone?.id ?? pc!.id}')}';

  /// Starts, or goes on after a stop.
  Future<void> run() async {
    if (state == MoveState.running) return;
    state = MoveState.running;
    _cancel = false;
    error = null;
    photosDone = photosFailed = filesDone = 0;
    unread.clear();
    notifyListeners();
    SendTurns.instance.begin();
    try {
      await WakelockPlus.enable();
    } catch (_) {}
    unawaited(Reminders.instance.askOnce());
    backgroundMode = await BackgroundTransfer.start(this, byHand: true, channel: tr('bg.channel'), title: tr('bg.title'), text: targetName);
    try {
      // Asked for now, by what was ticked.
      for (final e in [...wanted]) {
        if (access[e] == ExtraAccess.ask) await _count(e, ask: true);
      }
      if (_cancel) throw const _Stopped();
      step = MoveStep.extras;
      notifyListeners();
      final (albums, sorted) = photos ? await PhoneExtras.sortedPhotos(_all) : (const <String>[], const <String, List<int>>{});
      final pack = await extras.collect(settings.deviceInfo, wanted, albums: albums, photos: sorted);
      final folder = await _sendPack(pack);
      finished.add(MoveStep.extras);
      if (photos && assets.isNotEmpty) await _sendPhotos(pack);
      finished.add(MoveStep.photos);
      if (fileCount > 0) await _sendFiles(folder);
      finished.add(MoveStep.files);
      state = MoveState.done;
      if (pc != null) await settings.setWholeBackup(pc!.id);
    } on _Stopped catch (e) {
      error = e.why;
      state = e.why == null ? MoveState.stopped : MoveState.failed;
    } catch (e) {
      error = e is LrHttpException ? e.message : '$e'.replaceFirst('Exception: ', '');
      state = MoveState.failed;
    } finally {
      uploader = null;
      sender = null;
      DiagLog.log('move', 'to $targetName${phone == null ? '' : ' (phone)'}: ${state.name}, $photosDone photos, $filesDone files${error == null ? '' : ' — $error'}');
      if (!_cancel) await Reminders.instance.ended(to: targetName, done: photosDone + filesDone, complete: state == MoveState.done);
      SendTurns.instance.end();
      if (await BackgroundTransfer.stop(this, success: state == MoveState.done)) {
        try {
          await WakelockPlus.disable();
        } catch (_) {}
        try {
          await PhotoManager.clearFileCache();
        } catch (_) {}
      }
      notifyListeners();
    }
  }

  int get _batch => (photos ? assets.length : 0) + fileCount + 1;

  Future<DesktopClient> _connect() async {
    final p = phone;
    if (p == null) return connectToDesktop(settings, pc!, discovered: discovery.found);
    return await connectToPhone(settings, p) ?? (throw Exception(tr('send.phone_gone', {'name': p.name})));
  }

  /// Contacts and the rest go first: the other side is asked once, for all.
  /// Returns the folder for the files on the PC.
  Future<String> _sendPack(PhonePack pack) async {
    final bytes = pack.pack();
    if (pc != null) {
      final c = await _connect();
      try {
        return await c.putPhone(bytes);
      } on LrHttpException catch (e) {
        if (e.status == 404) throw _Stopped(tr('np.pc_old', {'name': targetName}));
        rethrow;
      } finally {
        c.close();
      }
    }
    final f = File('${(await getTemporaryDirectory()).path}/phone.pack');
    await f.writeAsBytes(bytes, flush: true);
    final again = settings.movedBefore(phone!.id);
    final s = FileSender(
      settings: settings,
      discovery: discovery,
      phone: phone,
      part: true,
      target: LrProtocol.targetPack,
      transfer: _transfer,
      batch: _batch,
      // (What is there already would count twice.)
      sizeHint: again ? null : this.bytes,
      sources: [
        SendSource(id: 'pack:${pack.atMs}', rel: 'phone.pack', size: bytes.length, modifiedMs: pack.atMs, open: () async => f),
      ],
    );
    await _go(s);
    await settings.setMovedBefore(phone!.id);
    try {
      await f.delete();
    } catch (_) {}
    return '';
  }

  Future<void> _go(FileSender s) async {
    sender = s..addListener(_changed);
    notifyListeners();
    try {
      await s.run();
    } finally {
      s.removeListener(_changed);
      sender = null;
    }
    if (s.state != FileSendState.done) {
      if (_cancel) throw const _Stopped();
      throw _Stopped([s.error ?? tr('files.failed'), ?s.reason].join('\n'));
    }
  }

  void _changed() {
    if (uploader case final u?) photosDone = u.doneCount + u.skippedCount;
    notifyListeners();
  }

  Future<void> _sendPhotos(PhonePack pack) async {
    step = MoveStep.photos;
    final dataOk = await Outside.onCellular();
    final p = phone;
    final up = Uploader(
      client: await _connect(),
      settings: settings,
      desktop: pc ?? PairedDesktop(id: p!.id, name: p.name, hosts: p.hosts, port: p.port, token: ''),
      assets: assets,
      toPhone: p != null,
      part: true,
      sorted: p == null ? null : pack,
      transfer: p == null ? null : _transfer,
      batch: _batch,
      reconnect: () => findAgain(settings, discovery, pc: pc, phone: p, dataOk: dataOk, onlyPhotos: false),
    );
    uploader = up..addListener(_changed);
    notifyListeners();
    try {
      await up.run();
    } finally {
      up.removeListener(_changed);
      up.client.close();
      uploader = null;
    }
    photosDone = up.doneCount + up.skippedCount;
    photosFailed = up.failedCount;
    if (_cancel) throw const _Stopped();
    final why = switch (up.stopReason) {
      StopReason.noNetwork => tr('transfer.stopped_network'),
      StopReason.phoneFull || StopReason.pcFull => tr('np.full', {'name': targetName}),
      StopReason.none => null,
      _ => tr('files.failed'),
    };
    if (why != null) throw _Stopped(why);
    if (up.doneCount + up.skippedCount + up.failedCount < up.items.length) throw _Stopped(tr('err.background_expired'));
  }

  Future<void> _sendFiles(String folder) async {
    step = MoveStep.files;
    notifyListeners();
    // Two folders of one name: told apart.
    final names = <String, String>{};
    for (final (f, _) in folders) {
      var n = f.name;
      for (var k = 2; names.containsValue(n); k++) {
        n = '${f.name} ($k)';
      }
      names[f.id] = n;
    }
    final all = <SendSource>[];
    for (final f in _files) {
      var size = f.size;
      if (size == 0) {
        // Empty, or only in iCloud so far: fetched to know.
        final c = await extras.open(f);
        if (c != null) {
          size = await c.length();
          await PhoneExtras.done(c);
        }
        if (_cancel) throw const _Stopped();
      }
      all.add(SendSource(
        id: 'folder:${shortKey('${f.folder.id}|${f.rel}|$size|${f.modifiedMs}')}',
        rel: [if (folder.isNotEmpty) folder, names[f.folder.id]!, f.rel].join('/'),
        size: size,
        modifiedMs: f.modifiedMs,
        open: () => extras.open(f),
        close: PhoneExtras.done,
      ));
    }
    // A few hundred at a time: one question to the other side stays small.
    const some = 300;
    for (var i = 0; i < all.length; i += some) {
      final s = FileSender(
        settings: settings,
        discovery: discovery,
        desktop: pc,
        phone: phone,
        part: true,
        private: pc == null ? null : true,
        transfer: _transfer,
        batch: _batch,
        sources: all.sublist(i, i + some > all.length ? all.length : i + some),
      );
      await _go(s);
      filesDone += s.done + s.skipped;
      unread.addAll(s.unread);
    }
  }
}

class _Stopped implements Exception {
  const _Stopped([this.why]);

  /// Null: by the person.
  final String? why;
}
