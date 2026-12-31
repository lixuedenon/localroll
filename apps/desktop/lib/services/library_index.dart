// apps/desktop/lib/services/library_index.dart
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:localroll_core/localroll_core.dart';

import 'backup_vault.dart';

/// One received file in the library.
class MediaItem {
  MediaItem({
    required this.relPath,
    required this.name,
    required this.size,
    required this.kind,
    required this.captureMs,
    required this.receivedMs,
    this.sha256,
    this.deviceId,
    this.deviceName,
    this.assetId,
    this.private = false,
    List<String>? also,
  }) : also = also ?? [];

  /// Path relative to the library root, always with '/' separators.
  /// Changes when the file is moved inside the library (in Explorer).
  String relPath;
  String name;
  final int size;
  final MediaKind kind;
  final int captureMs;
  final int receivedMs;
  final String? sha256;
  final String? deviceId;
  final String? deviceName;
  final String? assetId;

  /// Family group: "only me" — hidden from the family view.
  bool private;

  /// The same photo sent again under another phone / id ("device|asset"):
  /// a new iPhone restored from a backup, a photo sent from the PC to a
  /// phone and backed up from there, the same picture from two family
  /// phones. One file is kept; each of these finds it.
  final List<String> also;

  /// Sent by [id] (first, or again later as the same photo).
  bool ownedBy(String id) => deviceId == id || also.any((k) => k.startsWith('$id|'));

  DateTime get captureTime => DateTime.fromMillisecondsSinceEpoch(captureMs);
  String get extension => extensionOf(name);

  Map<String, dynamic> toJson() => {
        'relPath': relPath,
        'name': name,
        'size': size,
        'kind': kind.name,
        'captureMs': captureMs,
        'receivedMs': receivedMs,
        if (sha256 != null) 'sha256': sha256,
        if (deviceId != null) 'deviceId': deviceId,
        if (deviceName != null) 'deviceName': deviceName,
        if (assetId != null) 'assetId': assetId,
        if (private) 'private': true,
        if (also.isNotEmpty) 'also': also,
      };

  factory MediaItem.fromJson(Map<String, dynamic> j) => MediaItem(
        relPath: j['relPath'] as String,
        name: j['name'] as String,
        size: (j['size'] as num).toInt(),
        kind: MediaKind.parse(j['kind'] as String?),
        captureMs: (j['captureMs'] as num).toInt(),
        receivedMs: (j['receivedMs'] as num?)?.toInt() ?? 0,
        sha256: j['sha256'] as String?,
        deviceId: j['deviceId'] as String?,
        deviceName: j['deviceName'] as String?,
        assetId: j['assetId'] as String?,
        private: j['private'] == true,
        also: [for (final k in (j['also'] as List? ?? const [])) if (k is String) k],
      );
}

/// JSON index of everything in the library folder.
///
/// Layout of the library root:
///   2026/10/IMG_1234.HEIC        received originals, by capture month
///   _converted/<preset>/...      conversion outputs
///   .localroll/index.json        this index
///   .localroll/incoming/         partial uploads (resumable)
///   .localroll/cache/            thumbnails and HEIC previews
///
/// The folder is watched while the app runs, so changes made in Explorer
/// show up right away:
///   * deleted → phones are told "no backup any more" (many at once: ask first);
///   * moved / renamed inside the library → same item, new path;
///   * restored from the Recycle Bin → the item comes back as it was;
///   * copied in from elsewhere → added to the library.
/// "Can't find it" is never taken as "deleted" when the whole folder is
/// unreachable (external drive unplugged): see [offline].
/// Why the library folder can't be reached.
enum LibraryLoss {
  none,

  /// Its drive is gone (external drive unplugged): wait for it.
  unplugged,

  /// The drive is there but the folder is not: deleted or moved.
  gone,
}

class LibraryIndex extends ChangeNotifier {
  LibraryIndex(this.rootPath, {this.stateFile});

  String rootPath;

  /// Remembers (outside the library) how many items each library folder
  /// had, so a missing folder is recognised as "unplugged", not "new".
  final File? stateFile;
  final List<MediaItem> _items = [];

  /// Items that were in the library and are gone now (deleted in LocalRoll
  /// or in Explorer). Phones ask for theirs to warn the user; a file that
  /// comes back (Recycle Bin) is matched here and restored.
  final List<_Tombstone> _deleted = [];
  Timer? _saveTimer;

  /// device|assetId -> item, rebuilt whenever the list changes.
  Map<String, MediaItem>? _byAssetCache;

  /// size|sha256 -> item (finding the same photo sent again).
  Map<String, MediaItem>? _byContentCache;

  void _dropCaches() {
    _byAssetCache = null;
    _byContentCache = null;
  }

  /// The library folder can't be reached (external drive unplugged, folder
  /// moved or renamed). Nothing is received and nothing is marked deleted
  /// until it is back.
  bool offline = false;

  /// When [offline]: unplugged drive, or the folder itself deleted / moved.
  LibraryLoss loss = LibraryLoss.none;

  /// This library folder's own id (kept in .localroll/library_id). A new
  /// one means a new library: phones re-check what they think is on it.
  String libraryId = '';

  /// Many files vanished at once (folder moved? mistake?): they wait here,
  /// hidden, until the user confirms. Phones are not told before that.
  List<MediaItem> pendingMissing = const [];

  /// Hidden second names of the files (see [BackupVault]): a file deleted
  /// in Explorer can be brought back.
  BackupVault? vault;

  /// Why there is no [vault] ([BackupVault.offReason]); null when it is on
  /// or not opened yet.
  String? vaultOff;

  /// The vault (re)opened for this library.
  void setVault(BackupVault? v, String? off) {
    vault = v;
    vaultOff = v == null ? (off ?? 'err') : null;
    notifyListeners();
  }

  /// Of [pendingMissing], those whose data is still kept ([vault]).
  int get missingKept {
    final v = vault;
    return v == null ? 0 : pendingMissing.where((i) => v.has(i.relPath)).length;
  }

  /// Every file gets its hidden second name; names of files gone from
  /// the library go (not those waiting for the "deleted?" answer).
  Future<void> syncVault() async {
    final v = vault;
    if (v == null || offline || _reconciling) return;
    await v.sync([for (final i in _items) i.relPath], {for (final i in pendingMissing) i.relPath});
    // Documents / Other files (not in the index): listed by their owner.
    final list = listFiles;
    if (list == null || offline) return;
    final rels = await list();
    if (rels == null || offline || vault != v) return;
    if (await v.syncFiles(rels)) notifyListeners();
  }

  /// Paths (inside the library) of the files kept outside the index —
  /// Documents, Other files, the tools' other results — or null when they
  /// can't be listed now. Set by the app.
  Future<List<String>?> Function()? listFiles;

  /// Something changed in the Documents / Other folders (seen by the
  /// folder watch, a few seconds later). Set by the app.
  void Function()? onOtherFiles;

  /// Documents / Other files deleted outside Keepnear, data still kept.
  List<String> get filesGone => vault?.filesGone ?? const [];

  /// Waiting for "were these deleted?": photos / videos and files.
  int get missingAll => pendingMissing.length + filesGone.length;

  /// Of [missingAll], those whose data is still kept.
  int get keptAll => missingKept + filesGone.length;

  /// Files deleted in Explorer, kept in the vault: back in their place.
  Future<void> restoreMissing() async {
    final v = vault;
    if (v == null) return;
    v.restore([for (final i in pendingMissing) i.relPath]);
    if (v.filesGone.isNotEmpty) {
      v.restoreFiles();
      onOtherFiles?.call();
    }
    await reconcile();
  }

  /// More missing files than this in one go → ask before treating as deleted.
  static const int askAbove = 30;

  StreamSubscription<FileSystemEvent>? _watch;
  final Set<String> _dirtyDirs = {};
  Timer? _debounce;
  Timer? _offlineRetry;
  bool _reconciling = false;
  bool _again = false;

  /// What the library shows. The video half of a Live Photo is not listed on
  /// its own — it belongs to its photo (see [liveFor]). Files waiting for the
  /// "were these deleted?" answer are hidden.
  List<MediaItem> get items {
    final pending = pendingMissing.toSet();
    return List.unmodifiable(_items.where((i) =>
        !pending.contains(i) && (i.assetId == null || !isLiveCompanion(i.assetId!) || _orphan(i))));
  }

  /// A Live Photo video whose photo is gone is shown as a normal video.
  bool _orphan(MediaItem companion) => findByAsset(companion.deviceId ?? '', livePhotoIdOf(companion.assetId!)) == null;

  /// The Live Photo video that belongs to [photo], if it was received.
  MediaItem? liveFor(MediaItem photo) {
    if (photo.kind != MediaKind.image) return null;
    // Its video may have come from any of the phones that sent the photo.
    for (final key in [
      if (photo.deviceId != null && photo.assetId != null) '${photo.deviceId}|${photo.assetId}',
      ...photo.also,
    ]) {
      final bar = key.indexOf('|');
      if (bar <= 0) continue;
      final v = findByAsset(key.substring(0, bar), liveCompanionId(key.substring(bar + 1)));
      if (v != null) return v;
    }
    return null;
  }

  /// [items] plus their Live Photo videos (for delete / export).
  List<MediaItem> withLive(Iterable<MediaItem> items) => [
        for (final i in items) ...[i, ?liveFor(i)],
      ];

  String get _sep => Platform.pathSeparator;
  String get metaDir => '$rootPath$_sep.localroll';
  String get incomingDir => '$metaDir${_sep}incoming';
  String get cacheDir => '$metaDir${_sep}cache';
  File get _indexFile => File('$metaDir${_sep}index.json');

  /// Absolute path of an item.
  String absPath(MediaItem item) => _abs(item.relPath);
  String _abs(String rel) => '$rootPath$_sep${rel.replaceAll('/', _sep)}';

  Future<void> load() async {
    await _stopWatching();
    _items.clear();
    _deleted.clear();
    pendingMissing = const [];
    _dropCaches();
    if (!await _rootUsable()) {
      _goOffline();
      return;
    }
    offline = false;
    loss = LibraryLoss.none;
    _offlineRetry?.cancel();
    await Directory(incomingDir).create(recursive: true);
    libraryId = await _loadLibraryId();
    await Directory(cacheDir).create(recursive: true);
    _backupHeld = false;
    if (await _indexFile.exists()) {
      try {
        _readIndex(await _indexFile.readAsString());
      } catch (e) {
        // Damaged (power cut, disk error): never start empty — that would
        // lose which phone each photo came from. Keep the damaged file and
        // take the newest copy that reads.
        DiagLog.log('library', 'index.json unreadable: $e');
        try {
          await _indexFile.rename('${_indexFile.path}.damaged-${DateTime.now().millisecondsSinceEpoch}');
        } catch (_) {}
        final from = await _recover();
        DiagLog.log('library', from == null ? 'no copy to restore from' : 'restored ${_items.length} items from $from');
        // Nothing could be restored: leave the copy outside the library
        // alone (it may still help later).
        _backupHeld = from == null;
        await flush();
      }
    }
    // What arrived after the list was last written (power cut, crash).
    final late = await _readArrived();
    _sort();
    if (late > 0) {
      DiagLog.log('library', '$late arrivals were not in the list yet, taken from the arrivals log');
      _scheduleSave();
    }
    // Catch up with what changed while the app was closed.
    await reconcile();
    _startWatching();
    notifyListeners();
    unawaited(_writeBackup(force: true));
    unawaited(tidy());
  }

  /// Fills the lists from index.json text; leaves them untouched if it
  /// can't be read.
  void _readIndex(String text) {
    final j = jsonDecode(text) as Map<String, dynamic>;
    final items = [for (final e in (j['items'] as List? ?? const [])) MediaItem.fromJson(e as Map<String, dynamic>)];
    final deleted = [for (final e in (j['deleted'] as List? ?? const [])) _Tombstone.fromJson(e as Map<String, dynamic>)];
    // Only a phone can make what it sent "sender only"; anything without a
    // sender (copied in on this PC) is open to every phone allowed to look.
    for (final i in items) {
      if (i.deviceId == null && i.private) i.private = false;
    }
    _items
      ..clear()
      ..addAll(items);
    _deleted
      ..clear()
      ..addAll(deleted);
    _dropCaches();
  }

  /// Daily copies of index.json kept next to it (newest [snapshotsKept]).
  static const int snapshotsKept = 3;

  List<File> _snapshots() {
    try {
      return Directory(metaDir)
          .listSync()
          .whereType<File>()
          .where((f) => RegExp(r'index-\d{8}\.json$').hasMatch(f.path))
          .toList()
        ..sort((a, b) => b.path.compareTo(a.path)); // newest first
    } catch (_) {
      return [];
    }
  }

  /// index.json is damaged: the newest copy that reads — a daily copy next
  /// to it, or the list kept outside the library (items only). Returns
  /// where it came from.
  Future<String?> _recover() async {
    final backup = _backupFile;
    final copies = [..._snapshots(), if (backup != null && backup.existsSync()) backup];
    DateTime when(File f) {
      try {
        return f.lastModifiedSync();
      } catch (_) {
        return DateTime.fromMillisecondsSinceEpoch(0);
      }
    }

    copies.sort((a, b) => when(b).compareTo(when(a))); // newest first
    for (final f in copies) {
      try {
        if (f.path == backup?.path) {
          final items = await _readBackup();
          if (items.isEmpty) continue;
          _items
            ..clear()
            ..addAll(items);
          _deleted.clear();
          _dropCaches();
          return 'the backup list';
        }
        _readIndex(await f.readAsString());
        return f.path.substring(f.path.lastIndexOf(_sep) + 1);
      } catch (_) {}
    }
    _items.clear();
    _deleted.clear();
    return null;
  }

  /// Once a day, before index.json is replaced: keep the old one.
  Future<void> _snapshot() async {
    try {
      if (!await _indexFile.exists()) return;
      final d = DateTime.now();
      final name = 'index-${d.year}${d.month.toString().padLeft(2, '0')}${d.day.toString().padLeft(2, '0')}.json';
      final f = File('$metaDir$_sep$name');
      if (await f.exists()) return;
      await _indexFile.copy(f.path);
      final all = _snapshots();
      for (final old in all.skip(snapshotsKept)) {
        try {
          await old.delete();
        } catch (_) {}
      }
    } catch (_) {}
  }

  /// Housekeeping in LocalRoll's own folder (never touches the photos):
  ///  * half-received files nobody resumed for [partsAfter] are removed;
  ///  * the picture cache (thumbnails, previews) is kept under [cacheMax]
  ///    by dropping what was made longest ago — it is re-made when needed.
  /// Returns how many files were removed.
  Future<int> tidy({Duration partsAfter = const Duration(days: 7), Duration cancelledAfter = const Duration(days: 1), int cacheMax = 2 * 1024 * 1024 * 1024}) async {
    var removed = 0;
    final now = DateTime.now();
    try {
      await for (final e in Directory(incomingDir).list()) {
        if (e is! File || !(e.path.endsWith('.part') || e.path.endsWith('.part.ok') || e.path.endsWith('.part.off'))) continue;
        try {
          final off = File('${e.path.substring(0, e.path.lastIndexOf('.part') + 5)}.off');
          // Cancelled by its sender: a day (sent again meanwhile, it goes on).
          final cancelled = await off.exists() && now.difference(await off.lastModified()) > cancelledAfter;
          if (cancelled && !e.path.endsWith('.part')) continue; // after the file itself, below
          if (cancelled || now.difference(await e.lastModified()) > partsAfter) {
            await e.delete();
            removed++;
            if (cancelled) {
              final mark = File('${e.path}.ok');
              if (await mark.exists()) await mark.delete();
              await off.delete();
            }
          }
        } catch (_) {}
      }
    } catch (_) {}
    try {
      final files = <(File, int, DateTime)>[];
      var total = 0;
      await for (final e in Directory(cacheDir).list()) {
        if (e is! File) continue;
        try {
          final st = await e.stat();
          files.add((e, st.size, st.modified));
          total += st.size;
        } catch (_) {}
      }
      if (total > cacheMax) {
        files.sort((a, b) => a.$3.compareTo(b.$3)); // oldest first
        final target = cacheMax * 3 ~/ 4;
        for (final (f, size, _) in files) {
          if (total <= target) break;
          try {
            await f.delete();
            total -= size;
            removed++;
          } catch (_) {}
        }
      }
    } catch (_) {}
    if (removed > 0) DiagLog.log('library', 'tidied: $removed old partial / cached files removed');
    return removed;
  }

  /// Switches to another library folder.
  Future<void> changeRoot(String newRoot) async {
    if (!offline) await flush();
    rootPath = newRoot;
    await load();
  }

  /// A missing folder that used to hold items is "unplugged / moved" — never
  /// re-created empty (that would hide the problem). A missing folder that
  /// never had anything (first run) is created.
  Future<bool> _rootUsable() async {
    if (await Directory(rootPath).exists()) return true;
    if (await _knownCount() > 0) return false;
    try {
      await Directory(rootPath).create(recursive: true);
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<int> _knownCount() async {
    final f = stateFile;
    if (f == null || !await f.exists()) return 0;
    try {
      final j = jsonDecode(await f.readAsString()) as Map<String, dynamic>;
      return (j[rootPath.toLowerCase()] as num?)?.toInt() ?? 0;
    } catch (_) {
      return 0;
    }
  }

  Future<void> _saveKnownCount() async {
    final f = stateFile;
    if (f == null) return;
    try {
      Map<String, dynamic> j = {};
      if (await f.exists()) j = jsonDecode(await f.readAsString()) as Map<String, dynamic>;
      j[rootPath.toLowerCase()] = _items.length;
      await f.writeAsString(jsonEncode(j));
    } catch (_) {}
  }

  File get _idFile => File('$metaDir${_sep}library_id');

  Future<String> _loadLibraryId() async {
    try {
      if (await _idFile.exists()) {
        final id = (await _idFile.readAsString()).trim();
        if (id.isNotEmpty) return id;
      }
      final id = shortKey('${DateTime.now().microsecondsSinceEpoch}|$rootPath');
      await _idFile.writeAsString(id, flush: true);
      return id;
    } catch (_) {
      return '';
    }
  }

  /// Drive letter root (C:\) of the library, if it has one.
  String? get _driveRoot {
    final m = RegExp(r'^([A-Za-z]:[\\/])').firstMatch(rootPath);
    return m?.group(1);
  }

  void _goOffline() {
    offline = true;
    unawaited(() async {
      final drive = _driveRoot;
      final driveThere = drive == null ? Directory(rootPath).parent.existsSync() : await Directory(drive).exists();
      final l = driveThere ? LibraryLoss.gone : LibraryLoss.unplugged;
      if (l != loss) {
        loss = l;
        notifyListeners();
      }
    }());
    _stopWatching();
    // Check again every 20 s; when the drive is back everything resumes.
    _offlineRetry?.cancel();
    _offlineRetry = Timer.periodic(const Duration(seconds: 20), (_) async {
      if (await Directory(rootPath).exists()) {
        _offlineRetry?.cancel();
        await load();
      }
    });
    notifyListeners();
  }

  // --------------------------------------------------------------- repair

  /// A copy of the item list kept outside the library (in the app's own
  /// folder), so a deleted library folder can still tell phones what is
  /// no longer on this PC.
  File? get _backupFile {
    final f = stateFile;
    if (f == null) return null;
    return File('${f.parent.path}${_sep}library_backup_${shortKey(rootPath.toLowerCase())}.json');
  }

  DateTime _lastBackup = DateTime.fromMillisecondsSinceEpoch(0);

  /// The index was damaged and nothing could be restored: the copy outside
  /// the library is not overwritten with an empty list.
  bool _backupHeld = false;

  Future<void> _writeBackup({bool force = false}) async {
    final f = _backupFile;
    if (f == null || offline) return;
    if (_backupHeld) {
      if (_items.isEmpty) return;
      _backupHeld = false;
    }
    if (!force && DateTime.now().difference(_lastBackup) < const Duration(minutes: 2)) return;
    _lastBackup = DateTime.now();
    try {
      final tmp = File('${f.path}.tmp');
      await tmp.writeAsString(jsonEncode({'items': _items.map((i) => i.toJson()).toList()}));
      await tmp.rename(f.path);
    } catch (_) {}
  }

  Future<List<MediaItem>> _readBackup() async {
    final f = _backupFile;
    if (f == null || !await f.exists()) return const [];
    try {
      final j = jsonDecode(await f.readAsString()) as Map<String, dynamic>;
      return [for (final e in (j['items'] as List? ?? const [])) MediaItem.fromJson(e as Map<String, dynamic>)];
    } catch (_) {
      return const [];
    }
  }

  /// The folder is gone for good: make it again, empty. What was in it is
  /// recorded as "no longer on this PC" (from the backup list, when there
  /// is one), so phones show those items as not backed up and can send them
  /// again. Returns how many items were recorded so.
  Future<int> recreate() async {
    final before = await _readBackup();
    await Directory(rootPath).create(recursive: true);
    await load();
    final now = DateTime.now().millisecondsSinceEpoch;
    var n = 0;
    for (final i in before) {
      if (i.deviceId == null || i.assetId == null) continue;
      _deleted.add(_Tombstone(i.deviceId!, i.assetId!, now, i));
      n++;
    }
    if (n > 0) deletions.value++;
    await flush();
    await _writeBackup(force: true);
    notifyListeners();
    return n;
  }

  /// Does [folder] hold a LocalRoll library (moved here)?
  static Future<bool> isLibraryFolder(String folder) async {
    final sep = Platform.pathSeparator;
    return File('$folder$sep.localroll${sep}index.json').exists();
  }

  /// "Try again" from the banner.
  Future<void> retry() async {
    if (offline) {
      await load();
    } else {
      await reconcile();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _offlineRetry?.cancel();
    _saveTimer?.cancel();
    _debounce?.cancel();
    _stopWatching();
    super.dispose();
  }

  /// Closed: a check still running (a folder change seen just before)
  /// finishes quietly.
  bool _disposed = false;

  // ------------------------------------------------------------- watching

  void _startWatching() {
    try {
      _watch = Directory(rootPath).watch(recursive: true).listen(
        _onFsEvent,
        onError: (_) => _checkRoot(),
        onDone: _checkRoot,
      );
    } catch (_) {}
  }

  Future<void> _stopWatching() async {
    _debounce?.cancel();
    _dirtyDirs.clear();
    final w = _watch;
    _watch = null;
    await w?.cancel();
  }

  Future<void> _checkRoot() async {
    if (!await Directory(rootPath).exists()) _goOffline();
  }

  Timer? _otherTimer;

  void _onFsEvent(FileSystemEvent e) {
    for (final path in [e.path, if (e is FileSystemMoveEvent) e.destination]) {
      if (path == null) continue;
      final rel = _rel(path);
      if (rel == null) continue;
      if (_ignored(rel)) {
        // Documents / Other files (not hidden ones): told, a moment later.
        if (!rel.split('/').any((seg) => seg.startsWith('.')) && onOtherFiles != null) {
          _otherTimer?.cancel();
          _otherTimer = Timer(const Duration(seconds: 3), () => onOtherFiles?.call());
        }
        continue;
      }
      // Re-check the folder it happened in (a deleted folder's items are
      // all under its parent).
      final slash = rel.lastIndexOf('/');
      _dirtyDirs.add(slash < 0 ? '' : rel.substring(0, slash));
    }
    if (_dirtyDirs.isEmpty) return;
    _debounce?.cancel();
    _debounce = Timer(const Duration(seconds: 2), () {
      final scopes = Set.of(_dirtyDirs);
      _dirtyDirs.clear();
      reconcile(scopes: scopes);
    });
  }

  String? _rel(String path) {
    final prefix = '$rootPath$_sep';
    if (path.length <= prefix.length || !path.toLowerCase().startsWith(prefix.toLowerCase())) return null;
    return path.substring(prefix.length).replaceAll(_sep, '/');
  }

  /// Top-level folders that hold other kinds of files (documents and other
  /// files from PCs): kept out of the photo library.
  Set<String> ignoredFolders = {};

  /// Our own folders and hidden ones are not part of the library.
  bool _ignored(String rel) {
    if (rel.split('/').any((seg) => seg.startsWith('.')) || rel == '_converted' || rel.startsWith('_converted/')) {
      return true;
    }
    final top = (rel.contains('/') ? rel.substring(0, rel.indexOf('/')) : rel).toLowerCase();
    return ignoredFolders.any((f) => f.toLowerCase() == top);
  }

  // ------------------------------------------------------------- reconcile

  /// Brings the index in line with the folder ([scopes]: only these
  /// sub-folders, '' = everything; null = full check).
  Future<void> reconcile({Set<String>? scopes}) async {
    if (_reconciling) {
      _again = true;
      if (scopes != null) _dirtyDirs.addAll(scopes);
      return;
    }
    _reconciling = true;
    try {
      if (!await Directory(rootPath).exists()) {
        _goOffline();
        return;
      }
      final dirs = (scopes == null || scopes.contains('')) ? const <String>[''] : scopes.toList();
      bool inScope(String rel) => dirs.any((s) => s.isEmpty || rel == s || rel.startsWith('$s/'));

      // 1. Indexed files that are gone.
      final missing = [
        for (final i in _items)
          if (inScope(i.relPath) && !File(absPath(i)).existsSync()) i,
      ];

      // 2. Media files in the folder that the index doesn't know.
      final known = {for (final i in _items) i.relPath.toLowerCase()};
      final found = <String>[];
      for (final dir in dirs) {
        final d = Directory(dir.isEmpty ? rootPath : _abs(dir));
        if (!await d.exists()) continue;
        try {
          await for (final e in d.list(recursive: true, followLinks: false)) {
            if (e is! File) continue;
            final rel = _rel(e.path);
            if (rel == null || _ignored(rel) || MediaKind.fromName(rel) == MediaKind.other) continue;
            if (known.add(rel.toLowerCase())) found.add(rel);
          }
        } catch (_) {}
      }

      var changed = false;
      // 3. Moved or renamed inside the library: same name or size → same item.
      for (final rel in List.of(found)) {
        final size = _sizeOf(rel);
        final name = rel.substring(rel.lastIndexOf('/') + 1).toLowerCase();
        MediaItem? match;
        for (final m in missing) {
          if (m.size == size && m.name.toLowerCase() == name) {
            match = m;
            break;
          }
        }
        match ??= missing.where((m) => m.size == size && size > 0).length == 1
            ? missing.firstWhere((m) => m.size == size)
            : null;
        if (match != null) {
          match
            ..relPath = rel
            ..name = rel.substring(rel.lastIndexOf('/') + 1);
          missing.remove(match);
          found.remove(rel);
          changed = true;
        }
      }
      // 4. Restored from the Recycle Bin: back where it was → as it was.
      for (final rel in List.of(found)) {
        final size = _sizeOf(rel);
        for (var k = _deleted.length - 1; k >= 0; k--) {
          final it = _deleted[k].item;
          if (it != null && it.relPath.toLowerCase() == rel.toLowerCase() && it.size == size) {
            _items.add(MediaItem.fromJson(it.toJson())..relPath = rel);
            _deleted.removeAt(k);
            found.remove(rel);
            changed = true;
            break;
          }
        }
      }
      // 5. Copied in from elsewhere: add to the library — once it is
      // written. A file changed in the last 3 s that is still growing (a
      // video a tool is making) is looked at again a little later, so no
      // picture is asked of half a file.
      final now = DateTime.now().millisecondsSinceEpoch;
      final later = <String>{};
      final recent = <String, int>{};
      for (final rel in found) {
        try {
          final st = await File(_abs(rel)).stat();
          if (now - st.modified.millisecondsSinceEpoch < 3000) recent[rel] = st.size;
        } catch (_) {}
      }
      if (recent.isNotEmpty) await Future<void>.delayed(const Duration(milliseconds: 500));
      for (final rel in found) {
        try {
          final f = File(_abs(rel));
          final stat = await f.stat();
          if (recent.containsKey(rel) && recent[rel] != stat.size) {
            final slash = rel.lastIndexOf('/');
            later.add(slash < 0 ? '' : rel.substring(0, slash));
            continue;
          }
          final name = rel.substring(rel.lastIndexOf('/') + 1);
          _items.add(MediaItem(
            relPath: rel,
            name: name,
            size: stat.size,
            kind: MediaKind.fromName(name),
            captureMs: stat.modified.millisecondsSinceEpoch,
            receivedMs: now,
          ));
          changed = true;
        } catch (_) {}
      }

      // 6. Gone: a few → deleted (phones are told). Many at once → ask first.
      // Kept in the vault (deleted in Explorer, data still there): always
      // asked — put back, or deleted for good.
      final v = vault;
      final kept = v == null ? const <MediaItem>[] : [for (final i in missing) if (v.has(i.relPath)) i];
      final plain = [for (final i in missing) if (!kept.contains(i)) i];
      final stillPending = pendingMissing.where((i) => !File(absPath(i)).existsSync() && _items.contains(i)).toList();
      final waiting = {...stillPending, ...plain}.toList();
      if (waiting.length > askAbove || (stillPending.isNotEmpty && plain.isNotEmpty)) {
        pendingMissing = {...waiting, ...kept}.toList();
      } else {
        pendingMissing = {...stillPending, ...kept}.toList();
        if (plain.isNotEmpty) {
          _forget(plain);
          changed = true;
        }
      }
      if (kept.isNotEmpty) DiagLog.log('vault', '${kept.length} deleted outside Keepnear, still kept: asking');

      if (changed) {
        _sort();
        _scheduleSave();
      }
      notifyListeners();
      if (later.isNotEmpty) {
        _dirtyDirs.addAll(later);
        _debounce?.cancel();
        _debounce = Timer(const Duration(seconds: 3), () {
          final scopes = Set.of(_dirtyDirs);
          _dirtyDirs.clear();
          unawaited(reconcile(scopes: scopes));
        });
      }
    } finally {
      _reconciling = false;
      if (_again) {
        _again = false;
        final scopes = Set.of(_dirtyDirs);
        _dirtyDirs.clear();
        unawaited(reconcile(scopes: scopes.isEmpty ? null : scopes));
      }
    }
  }

  int _sizeOf(String rel) {
    try {
      return File(_abs(rel)).lengthSync();
    } catch (_) {
      return -1;
    }
  }

  /// The user confirmed: the vanished files really were deleted.
  void confirmMissing() {
    final gone = pendingMissing.where((i) => !File(absPath(i)).existsSync()).toList();
    pendingMissing = const [];
    if (gone.isNotEmpty) _forget(gone);
    // Their kept data goes too: the space is freed.
    if (gone.isNotEmpty) unawaited(vault?.purge([for (final i in gone) i.relPath]));
    if (filesGone.isNotEmpty) unawaited(vault?.purgeFilesGone());
    _scheduleSave();
    notifyListeners();
  }

  /// The item at [relPath] ("2024/05/IMG_1.HEIC"), or null. Only items in
  /// the index are found — never an arbitrary path.
  MediaItem? findByRel(String relPath) {
    if (_byRelRev != _rev) {
      _byRel = {for (final i in _items) i.relPath: i};
      _byRelRev = _rev;
    }
    final i = _byRel[relPath];
    return i != null && i.relPath == relPath ? i : null;
  }

  Map<String, MediaItem> _byRel = const {};
  int _byRelRev = -1;

  /// Bumped on every change (see [notifyListeners]).
  int _rev = 0;

  @override
  void notifyListeners() {
    if (_disposed) return;
    _rev++;
    super.notifyListeners();
  }

  MediaItem? findByAsset(String deviceId, String assetId) {
    var map = _byAssetCache;
    if (map == null) {
      map = _byAssetCache = {};
      for (final i in _items) {
        _keyed(map, i);
      }
    }
    return map['$deviceId|$assetId'];
  }

  /// Edited on the phone and sent again: both are kept, the id means the
  /// newer one.
  static void _keyed(Map<String, MediaItem> map, MediaItem i) {
    for (final k in [...i.also, if (i.deviceId != null && i.assetId != null) '${i.deviceId}|${i.assetId}']) {
      final other = map[k];
      if (other == null || other.receivedMs <= i.receivedMs) map[k] = i;
    }
  }

  /// An item with exactly these bytes (same size and SHA-256) whose file is
  /// still there, or null.
  MediaItem? findSame(int size, String sha256) {
    final map = _byContentCache ??= {
      for (final i in _items)
        if (i.sha256 != null) '${i.size}|${i.sha256}': i,
    };
    final i = map['$size|${sha256.toLowerCase()}'];
    return i != null && File(absPath(i)).existsSync() ? i : null;
  }

  /// Edited on the phone and then back to what [item] holds: from now on
  /// the photo's id means this one again.
  Future<void> newest(MediaItem item) =>
      add(MediaItem.fromJson({...item.toJson(), 'receivedMs': DateTime.now().millisecondsSinceEpoch}));

  /// [deviceId] sent [item]'s photo again as [assetId]: remember it there
  /// (no second file). Phones then see it as backed up, and cleanup checks
  /// the one file.
  /// Done when it is written down (see [_note]).
  Future<void> addAlias(MediaItem item, String deviceId, String assetId) {
    final key = '$deviceId|$assetId';
    if ((item.deviceId == deviceId && item.assetId == assetId) || item.also.contains(key)) return Future.value();
    item.also.add(key);
    _dropCaches();
    final noted = _note({'k': key, 'p': item.relPath});
    _scheduleSave(noted: true);
    notifyListeners();
    return noted;
  }

  /// Done when it is written down (see [_note]): only then may the sender
  /// be told "saved".
  Future<void> add(MediaItem item) {
    // Same path, or the same photo whose old file is gone (sent again after
    // a deletion that is still waiting for confirmation).
    bool replaced(MediaItem i) =>
        i.relPath.toLowerCase() == item.relPath.toLowerCase() ||
        (item.assetId != null &&
            i.deviceId == item.deviceId &&
            i.assetId == item.assetId &&
            !File(absPath(i)).existsSync());
    final before = _items.length;
    _items.removeWhere(replaced);
    if (pendingMissing.isNotEmpty) pendingMissing = pendingMissing.where((i) => !replaced(i)).toList();
    // In its place (newest first), without sorting everything again.
    var lo = 0, hi = _items.length;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      _items[mid].captureMs >= item.captureMs ? lo = mid + 1 : hi = mid;
    }
    if (_items.length != before) _dropCaches();
    _items.insert(lo, item);
    if (_byAssetCache case final map?) _keyed(map, item);
    if (item.sha256 != null) _byContentCache?['${item.size}|${item.sha256}'] = item;
    final noted = _note({'a': item.toJson()});
    _scheduleSave(noted: true);
    notifyListeners();
    return noted;
  }

  // ------------------------------------------------- arrivals, written down
  //
  // Until beta.249 the list was only written once nothing had arrived for
  // half a second: a power cut during a long backup lost which phone all of
  // it came from. Writing the whole list for every photo would be slow (29
  // MB for 100 000 photos), so each arrival is one line at the end of a
  // small file; the next whole save makes that file unnecessary.

  int _logNo = 0;
  int _logged = 0;
  final List<String> _lines = [];
  Future<void> _notes = Future.value();

  File _logFile(int n) => File('$metaDir${_sep}arrived-$n.log');

  /// Writes [line] down for good. Several at the same moment share one
  /// write.
  Future<void> _note(Map<String, dynamic> line) {
    if (offline || _disposed) return Future.value();
    _lines.add('${jsonEncode(line)}\n');
    return _notes = _notes.then((_) async {
      if (_lines.isEmpty) return; // written with the one before
      final text = _lines.join();
      _logged += _lines.length;
      _lines.clear();
      try {
        await _logFile(_logNo).writeAsString(text, mode: FileMode.append, flush: true);
      } catch (e) {
        DiagLog.log('library', 'the arrivals log could not be written: $e');
        _dirtySince ??= DateTime.fromMillisecondsSinceEpoch(0);
        _scheduleSave();
      }
    });
  }

  List<(int, File)> _logs() {
    try {
      return [
        for (final f in Directory(metaDir).listSync().whereType<File>())
          if (RegExp(r'arrived-(\d+)\.log$').firstMatch(f.path) case final m?) (int.parse(m[1]!), f),
      ]..sort((a, b) => a.$1.compareTo(b.$1));
    } catch (_) {
      return const [];
    }
  }

  /// Puts what the arrivals log holds into the list; how many were missing.
  Future<int> _readArrived() async {
    final logs = _logs();
    _logNo = logs.isEmpty ? 0 : logs.last.$1 + 1;
    _logged = 0;
    if (logs.isEmpty) return 0;
    final byRel = {for (final i in _items) i.relPath.toLowerCase(): i};
    var n = 0;
    for (final (_, f) in logs) {
      List<String> lines;
      try {
        lines = utf8.decode(await f.readAsBytes(), allowMalformed: true).split('\n');
      } catch (_) {
        continue;
      }
      for (final line in lines) {
        if (line.isEmpty) continue;
        try {
          final j = jsonDecode(line) as Map<String, dynamic>;
          if (j['a'] case final Map<String, dynamic> a) {
            final item = MediaItem.fromJson(a);
            final had = byRel[item.relPath.toLowerCase()];
            if (had != null && had.receivedMs >= item.receivedMs) continue;
            if (had != null) _items.remove(had);
            byRel[item.relPath.toLowerCase()] = item;
            _items.add(item);
            n++;
          } else if (j['k'] case final String key) {
            final item = byRel[(j['p'] as String).toLowerCase()];
            if (item == null || item.also.contains(key)) continue;
            item.also.add(key);
            n++;
          }
        } catch (_) {
          // The last line of a run that ended suddenly: that photo was
          // never confirmed, the phone sends it again.
        }
      }
    }
    _dropCaches();
    return n;
  }

  /// A file moved or renamed by LocalRoll itself (inside the library).
  void moved(MediaItem item, String relPath) {
    item.relPath = relPath;
    item.name = relPath.split('/').last;
    _scheduleSave();
    notifyListeners();
  }

  /// Family group: mark items (and their Live Photo videos) "only me" or
  /// visible to the family.
  void setPrivate(Iterable<MediaItem> items, bool value) {
    for (final i in withLive(items)) {
      i.private = value;
    }
    visibility.value++;
    _scheduleSave();
    notifyListeners();
  }

  /// Items put back (restored from LocalRoll's "Recently deleted"; the
  /// files are already in place): in the library again, and no longer
  /// reported to phones as deleted.
  void undelete(List<MediaItem> items) {
    for (final item in items) {
      final keys = {
        if (item.assetId != null) '${item.deviceId ?? ''}|${item.assetId}',
        ...item.also,
      };
      _deleted.removeWhere((t) =>
          (t.assetId.isNotEmpty && keys.contains('${t.deviceId}|${t.assetId}')) ||
          (t.item != null && t.item!.relPath.toLowerCase() == item.relPath.toLowerCase() && t.item!.size == item.size));
      bool same(MediaItem i) => i.relPath.toLowerCase() == item.relPath.toLowerCase();
      _items.removeWhere(same);
      pendingMissing = pendingMissing.where((i) => !same(i)).toList();
      _items.add(item);
    }
    if (items.isEmpty) return;
    visibility.value++;
    _sort();
    _scheduleSave();
    notifyListeners();
  }

  /// Removes items from the index (the caller already deleted the files).
  void removeItems(Iterable<MediaItem> items) {
    _forget(items);
    _scheduleSave();
    notifyListeners();
  }

  void _forget(Iterable<MediaItem> items) {
    final set = items.toSet();
    _remember(set);
    _items.removeWhere(set.contains);
    _dropCaches();
  }

  /// Goes up each time who may see items changes ("only me" on / off, an
  /// item restored): phones browsing the library load it again.
  final ValueNotifier<int> visibility = ValueNotifier(0);

  /// Goes up each time items are recorded as deleted (the server tells the
  /// linked phones at once).
  final ValueNotifier<int> deletions = ValueNotifier(0);

  void _remember(Iterable<MediaItem> items) {
    if (items.isNotEmpty) deletions.value++;
    final now = DateTime.now().millisecondsSinceEpoch;
    for (final i in items) {
      _deleted.add(_Tombstone(i.deviceId ?? '', i.assetId ?? '', now, i));
      // The phones that sent it again are told too (the item itself is
      // kept once, above, for a Recycle Bin restore).
      for (final k in i.also) {
        final bar = k.indexOf('|');
        if (bar > 0) _deleted.add(_Tombstone(k.substring(0, bar), k.substring(bar + 1), now));
      }
    }
    // Keep the list bounded (a year, at most 10 000 entries).
    final cutoff = now - const Duration(days: 365).inMilliseconds;
    _deleted.removeWhere((t) => t.ms < cutoff);
    if (_deleted.length > 10000) _deleted.removeRange(0, _deleted.length - 10000);
  }

  /// Asset ids of [deviceId] deleted here after [sinceMs] — unless the same
  /// asset was received again since.
  List<String> deletedSince(String deviceId, int sinceMs) => [
        for (final t in _deleted)
          if (t.deviceId == deviceId &&
              t.assetId.isNotEmpty &&
              t.ms > sinceMs &&
              !isLiveCompanion(t.assetId) &&
              findByAsset(deviceId, t.assetId) == null)
            t.assetId,
      ];

  void _sort() {
    _items.sort((a, b) => b.captureMs.compareTo(a.captureMs));
    _dropCaches();
  }

  DateTime? _dirtySince;

  /// [noted]: written down already ([_note]), so the whole list has time
  /// until it is quiet. Anything else is saved within ten seconds, also
  /// while photos keep coming.
  void _scheduleSave({bool noted = false}) {
    if (_disposed) return;
    if (!noted || _logged > 3000) _dirtySince ??= DateTime.now();
    final since = _dirtySince;
    final waited = since != null && DateTime.now().difference(since) > const Duration(seconds: 10);
    if (waited && _saveTimer != null) return; // about to be saved
    _saveTimer?.cancel();
    _saveTimer = Timer(waited ? Duration.zero : const Duration(milliseconds: 500), () {
      // A save in the background must never take the app down (folder
      // gone a moment ago, disk error): it is logged and tried next time.
      flush().catchError((Object e) => DiagLog.log('library', 'saving the index failed: $e'));
    });
  }

  /// Saves run one after another: two at once would race on index.json.tmp.
  Future<void> _saving = Future.value();

  Future<void> flush() {
    _saveTimer?.cancel();
    _saveTimer = null;
    _dirtySince = null;
    final next = _saving.then((_) => _flushNow());
    _saving = next.catchError((Object _) {});
    return next;
  }

  Future<void> _flushNow() async {
    if (offline) return; // never write an empty index onto a missing drive
    await Directory(metaDir).create(recursive: true);
    await _snapshot();
    final tmp = File('${_indexFile.path}.tmp');
    await _notes;
    // The list as it is now; what arrives from here on goes into a new log.
    final text = jsonEncode({
      'version': 1,
      'items': _items.map((i) => i.toJson()).toList(),
      'deleted': _deleted.map((t) => t.toJson()).toList(),
    });
    final next = ++_logNo;
    _logged = 0;
    await tmp.writeAsString(text, flush: true);
    await tmp.rename(_indexFile.path);
    for (final (n, f) in _logs()) {
      if (n >= next) continue;
      try {
        await f.delete();
      } catch (_) {}
    }
    await _saveKnownCount();
    await _writeBackup();
  }

  /// Picks a free file name inside [folder] (adds " (1)", " (2)" … if needed).
  static String uniquePath(String folder, String fileName) {
    final sep = Platform.pathSeparator;
    var candidate = '$folder$sep$fileName';
    if (!File(candidate).existsSync()) return candidate;
    final dot = fileName.lastIndexOf('.');
    final stem = dot > 0 ? fileName.substring(0, dot) : fileName;
    final ext = dot > 0 ? fileName.substring(dot) : '';
    for (var n = 1;; n++) {
      candidate = '$folder$sep$stem ($n)$ext';
      if (!File(candidate).existsSync()) return candidate;
    }
  }
}

class _Tombstone {
  const _Tombstone(this.deviceId, this.assetId, this.ms, [this.item]);

  final String deviceId;
  final String assetId;
  final int ms;

  /// The item as it was, so a file restored from the Recycle Bin comes back
  /// with its phone, capture time and checksum.
  final MediaItem? item;

  Map<String, dynamic> toJson() => {
        'd': deviceId,
        'a': assetId,
        't': ms,
        if (item != null) 'i': item!.toJson(),
      };

  factory _Tombstone.fromJson(Map<String, dynamic> j) => _Tombstone(
        j['d'] as String? ?? '',
        j['a'] as String? ?? '',
        (j['t'] as num).toInt(),
        j['i'] == null ? null : MediaItem.fromJson(j['i'] as Map<String, dynamic>),
      );
}
