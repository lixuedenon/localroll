// apps/desktop/lib/services/settings.dart
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:localroll_core/localroll_core.dart';
import 'package:path_provider/path_provider.dart';

import 'secret_box.dart';

/// A phone that has paired with this PC.
class TrustedDevice {
  TrustedDevice({
    required this.id,
    required this.name,
    required this.platform,
    String token = '',
    String? hashed,
    required this.pairedMs,
    this.owner,
    this.memberName,
    this.secure = false,
    this.familyMember = true,
    this.access,
    this.outsideCert,
    this.outsideOwner,
    this.outsideOn = true,
    this.remote = false,
  }) : _hash = hashed ?? (token.isEmpty ? '' : tokenHash(token));

  /// Its certificate for connecting from outside (PEM; it sends it at home,
  /// beta.207): a connection from outside must show it, or it is cut off
  /// before anything is read.
  String? outsideCert;

  /// The public key of its owner check (beta.225; handed over at home): from
  /// outside, looking at files and deleting need a signature by it.
  String? outsideOwner;

  /// Allowed from outside (Settings; default yes once it has a certificate).
  bool outsideOn;

  /// A PC paired from afar with an invitation code (beta.211): reaches
  /// this PC from outside only, may only send / receive files.
  final bool remote;

  /// SHA-256 of [outsideCert] (lower-case hex), or null.
  String? get outsideFingerprint {
    final pem = outsideCert;
    if (pem == null) return null;
    try {
      final m = RegExp(r'-----BEGIN CERTIFICATE-----([\s\S]*?)-----END CERTIFICATE-----').firstMatch(pem);
      if (m == null) return null;
      return certFingerprint(base64.decode(m.group(1)!.replaceAll(RegExp(r'\s'), '')));
    } catch (_) {
      return null;
    }
  }

  /// Only the SHA-256 of its token is kept: enough to check it, useless
  /// to anyone who copies the settings file.
  String _hash;

  /// A new token for this device (pairing, moving to HTTPS).
  void setToken(String token) => _hash = token.isEmpty ? '' : tokenHash(token);

  /// Is [token] this device's?
  bool signsIn(String token) => _hash.isNotEmpty && token.isNotEmpty && sameSecret(_hash, tokenHash(token));

  /// May it look at / manage this PC's library from afar. Null = the
  /// default: family members may look, guests may not.
  LibraryAccess? access;

  LibraryAccess get libraryAccess => access ?? (familyMember ? LibraryAccess.view : LibraryAccess.none);

  final String id;
  String name;
  final String platform;

  /// Family group (true): what it sends is received straight away — the
  /// family's backups. Guest (false): each transfer waits for "Accept" here.
  bool familyMember;
  final int pairedMs;

  /// Talks to us over HTTPS only (paired that way, or moved to it); plain
  /// HTTP with this device's token is refused.
  bool secure;

  /// Family group: the person's name as typed on the phone.
  String? owner;

  /// Family group: member name chosen on this PC (wins over [owner]).
  String? memberName;

  FamilyDevice get family =>
      FamilyDevice(id: id, deviceName: name, pairedMs: pairedMs, owner: owner, memberOverride: memberName);

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'platform': platform,
        'tokenHash': _hash,
        'pairedMs': pairedMs,
        if (owner != null) 'owner': owner,
        if (memberName != null) 'memberName': memberName,
        if (secure) 'secure': true,
        if (!familyMember) 'guest': true,
        if (access != null) 'access': access!.name,
        if (outsideCert != null) 'outsideCert': outsideCert,
        if (outsideOwner != null) 'outsideOwner': outsideOwner,
        if (!outsideOn) 'outsideOff': true,
        if (remote) 'remote': true,
      };

  factory TrustedDevice.fromJson(Map<String, dynamic> j) => TrustedDevice(
        id: j['id'] as String,
        name: j['name'] as String? ?? 'Phone',
        platform: j['platform'] as String? ?? 'unknown',
        // Older settings kept the token itself: hashed now, dropped on save.
        hashed: j['tokenHash'] as String?,
        token: j['tokenHash'] == null ? (j['token'] as String? ?? '') : '',
        pairedMs: (j['pairedMs'] as num?)?.toInt() ?? 0,
        owner: j['owner'] as String?,
        memberName: j['memberName'] as String?,
        secure: j['secure'] == true,
        // Paired before guests existed: family.
        familyMember: j['guest'] != true,
        access: LibraryAccess.parse(j['access']),
        outsideCert: j['outsideCert'] as String?,
        outsideOwner: j['outsideOwner'] as String?,
        outsideOn: j['outsideOff'] != true,
        remote: j['remote'] == true,
      );
}

/// Another PC this one can send to (PC ↔ PC). [token] is what that PC
/// gave us; it trusts us under our deviceId.
class PeerPc {
  PeerPc({
    required this.id,
    required this.name,
    required this.hosts,
    required this.port,
    required this.token,
    required this.pairedMs,
    this.lastHost,
    this.icon,
    this.color,
    this.avatar = 0,
    this.fingerprint,
    this.p2p,
  });

  final String id;
  String name;
  List<String> hosts;

  /// Its lasting address for a direct connection without any open port
  /// (beta.217): "id@server it is met at", used by the network helper.
  String? p2p;
  bool get remote => p2p != null;

  /// Only ever from afar (paired with a code, never at home). A PC paired
  /// at home may have an outside address too (beta.213: a laptop taken
  /// out) — tried when home fails.
  bool get afar => remote && hosts.isEmpty;
  int port;
  String token;

  /// The other PC's certificate (HTTPS); null for a pairing made before
  /// encryption — moved over on the next contact.
  String? fingerprint;
  final int pairedMs;
  String? lastHost;
  String? icon;
  int? color;
  int avatar;

  /// Addresses to try, the one that worked last time first.
  List<String> get tryHosts => {?lastHost, ...hosts}.toList();

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'hosts': hosts,
        'port': port,
        // Sealed by Windows for this account (see SecretBox).
        'tokenSealed': SecretBox.seal(token),
        'pairedMs': pairedMs,
        if (lastHost != null) 'lastHost': lastHost,
        if (icon != null) 'icon': icon,
        if (color != null) 'color': color,
        if (avatar != 0) 'avatar': avatar,
        if (fingerprint != null) 'fingerprint': fingerprint,
        if (p2p != null) 'p2p': p2p,
      };

  factory PeerPc.fromJson(Map<String, dynamic> j) => PeerPc(
        id: j['id'] as String,
        name: j['name'] as String? ?? 'PC',
        hosts: (j['hosts'] as List? ?? const []).cast<String>(),
        port: (j['port'] as num?)?.toInt() ?? LrProtocol.defaultPort,
        // Unreadable here (settings copied from another account or PC):
        // empty — that PC then has to be paired again.
        token: j['tokenSealed'] is String ? (SecretBox.open(j['tokenSealed'] as String) ?? '') : (j['token'] as String? ?? ''),
        pairedMs: (j['pairedMs'] as num?)?.toInt() ?? 0,
        lastHost: j['lastHost'] as String?,
        icon: j['icon'] as String?,
        color: (j['color'] as num?)?.toInt(),
        avatar: (j['avatar'] as num?)?.toInt() ?? 0,
        fingerprint: j['fingerprint'] as String?,
        p2p: j['p2p'] as String?,
      );
}

/// Persistent app settings, stored as JSON in the app-support folder.
class AppSettings extends ChangeNotifier {
  AppSettings._(this._file);

  final File _file;

  late String deviceId;
  late String deviceName;
  late String libraryPath;
  int port = LrProtocol.defaultPort;

  /// Optional explicit path to ffmpeg.exe (otherwise auto-detected).
  String? ffmpegPath;

  /// UI language code (see supportedLanguages); null = follow Windows.
  String? language;

  /// How this PC looks on phones: icon key (DeviceLook.icons), colour, and
  /// custom picture version (0 = none, file: avatar.png next to settings).
  late String iconKey;
  late int colorValue;
  int avatarVersion = 0;

  /// How many items each library folder had (kept outside the library, so
  /// an unplugged drive is recognised as such).
  File get libraryStateFile => File('${_file.parent.path}${Platform.pathSeparator}library_state.json');

  File get avatarFile => File('${_file.parent.path}${Platform.pathSeparator}avatar.png');

  /// Windows computer name — the "keep the original name" choice.
  static String get originalName => _defaultDeviceName();
  final Map<String, TrustedDevice> trusted = {};

  /// This PC's certificate fingerprint (set at start-up, not saved here).
  String? tlsFingerprint;

  /// Folder of settings.json (certificate files live next to it).
  Directory get dataDir => _file.parent;

  /// Other PCs this one can send to.
  final Map<String, PeerPc> peers = {};

  /// Files from other PCs that are not photos/videos live in two folders
  /// inside the library root, named once in the language of the day and
  /// then kept (renaming would split them): documents (PDF, Office…) and
  /// everything else (archives, whole folders…). Not part of the photo
  /// library view.
  String? docsFolder;
  String? otherFolder;

  /// The tools' results folder inside the library ("Keepnear Tools"),
  /// named once like the two above. Part of the library view.
  String? toolsFolder;

  /// Where Package for AI puts its folders (null: Documents\Keepnear 给 AI).
  String? aiPackFolder;

  /// "Other files on this PC": folders added to the usual ones, and
  /// folders left out.
  List<String> pcFilesExtra = [];
  List<String> pcFilesSkip = [];

  /// Phones allowed to control this PC "always": device id → last used
  /// (ms). Unused for 30 days: allowed no more.
  Map<String, int> remoteAlways = {};

  /// Where the tools' results go: library / beside / both (ToolSaveTo).
  String toolSaveTo = 'library';

  /// Downloads from the web: at most this video height (0: the best), and
  /// the sound's format (mp3 / m4a / orig), as chosen last.
  int webHeight = 1080;
  String webAudio = 'mp3';

  /// Which office program does the Office conversions first: auto / office
  /// / wps / libre (OfficeEngines).
  String officeEngine = 'auto';

  /// Conversions made before beta.115 (_converted) were added to the library.
  bool convertedShown = false;

  /// The key for "Snip & read text" anywhere in Windows (SnipKey name).
  String snipKey = 'ctrlAltX';

  /// "Take it with the phone" anywhere in Windows (a SnapKey's name).
  String snapKey = 'ctrlAltP';

  /// Receive from paired devices without asking. Off: each device's first
  /// transfer waits for "Accept" on this PC (then 30 minutes free).
  bool autoAccept = true;

  /// Read the text in photos and files (on this PC only) so it can be searched.
  bool textSearch = true;

  /// Home shows "What I can do" (until the person says they know).
  bool showFeatures = true;

  /// Search by what pictures show (needs the downloaded model; off until
  /// the person turns it on).
  bool pictureSearch = false;

  /// The person was asked once about picture search (yes or "later").
  bool pictureAsked = false;

  /// "People": faces in photos grouped by person, on this PC only (off
  /// until the person turns it on).
  bool faces = false;

  /// Library: arrivals up to this time were already looked at ("Just
  /// received" banner hidden for them).
  int recentSeenMs = 0;

  /// Library: "newest arrival first, or by date taken" was read
  /// ("Got it", beta.218): the hint is not shown again.
  bool sortHintSeen = false;

  /// PCs the user chose to "Forget": not offered under "Nearby" any more.
  final Set<String> hiddenPeers = {};

  /// Family group: store originals as <member>/<year>/<month> instead of
  /// <year>/<month>.
  bool folderPerMember = false;

  /// Mouse resting on a video in the library plays it (muted).
  bool hoverPreview = true;

  /// Library thumbnail size: 0 small, 1 medium, 2 large.
  int thumbSize = 1;

  /// Library layout: true = days run on in one grid (a small date label on
  /// each day's first square); false = each day starts a new row.
  bool libraryCompact = true;

  /// The screen pen's tools in LocalRoll's own window, shrunk to a bar (the
  /// old way); else a floating panel of its own and LocalRoll stays as it is.
  bool oldPenBar = false;

  /// The PDF editor's right side (hints, changes, saving) shown.
  bool editSideOpen = true;

  /// Compact library: date labels by 0 day, 1 month, 2 year (month and year
  /// also use smaller squares).
  int libraryZoom = 0;

  /// Paired phones in the family group, grouped into family members.
  /// (PCs and guests are listed separately.)
  FamilyDirectory get family => FamilyDirectory(
      trusted.values.where((t) => !isDesktopPlatform(t.platform) && t.familyMember).map((t) => t.family));

  static Future<AppSettings> load() async => loadFrom(await getApplicationSupportDirectory());

  /// Settings kept in [dir] (tests use a temporary folder).
  static Future<AppSettings> loadFrom(Directory dir) async {
    await dir.create(recursive: true);
    final s = AppSettings._(File('${dir.path}${Platform.pathSeparator}settings.json'));
    Map<String, dynamic> j = {};
    if (await s._file.exists()) {
      try {
        j = jsonDecode(await s._file.readAsString()) as Map<String, dynamic>;
      } catch (_) {
        // Corrupt settings: start fresh rather than refusing to launch.
      }
    }
    s.deviceId = j['deviceId'] as String? ?? randomId(16);
    s.deviceName = j['deviceName'] as String? ?? _defaultDeviceName();
    s.libraryPath = j['libraryPath'] as String? ?? _defaultLibraryPath();
    s.docsFolder = j['docsFolder'] as String?;
    s.otherFolder = j['otherFolder'] as String?;
    s.toolsFolder = j['toolsFolder'] as String?;
    s.aiPackFolder = j['aiPackFolder'] as String?;
    s.pcFilesExtra = [for (final e in (j['pcFilesExtra'] as List? ?? const [])) if (e is String) e];
    s.pcFilesSkip = [for (final e in (j['pcFilesSkip'] as List? ?? const [])) if (e is String) e];
    s.remoteAlways = {
      for (final e in ((j['remoteAlways'] as Map?) ?? const {}).entries)
        if (e.key is String && e.value is num) e.key as String: (e.value as num).toInt(),
    };
    s.toolSaveTo = j['toolSaveTo'] as String? ?? 'library';
    s.webHeight = (j['webHeight'] as num?)?.toInt() ?? 1080;
    s.webAudio = j['webAudio'] as String? ?? 'mp3';
    s.officeEngine = j['officeEngine'] as String? ?? 'auto';
    s.convertedShown = j['convertedShown'] == true;
    s.snipKey = j['snipKey'] as String? ?? 'ctrlAltX';
    s.snapKey = j['snapKey'] as String? ?? 'ctrlAltP';
    s.recentSeenMs = (j['recentSeenMs'] as num?)?.toInt() ?? 0;
    s.sortHintSeen = j['sortHintSeen'] == true;
    s.autoAccept = j['autoAccept'] != false;
    s.textSearch = j['textSearch'] != false;
    s.showFeatures = j['showFeatures'] != false;
    s.pictureSearch = j['pictureSearch'] == true;
    s.pictureAsked = j['pictureAsked'] == true;
    s.faces = j['faces'] == true;
    s.hiddenPeers.addAll((j['hiddenPeers'] as List? ?? const []).cast<String>());
    s.port = (j['port'] as num?)?.toInt() ?? LrProtocol.defaultPort;
    s.ffmpegPath = j['ffmpegPath'] as String?;
    s.language = j['language'] as String?;
    // First run: pick a look at random (changeable in Settings).
    s.iconKey = j['iconKey'] as String? ?? DeviceLook.randomIcon();
    s.colorValue = (j['colorValue'] as num?)?.toInt() ?? DeviceLook.randomColor();
    s.avatarVersion = (j['avatarVersion'] as num?)?.toInt() ?? 0;
    s.folderPerMember = j['folderPerMember'] == true;
    s.hoverPreview = j['hoverPreview'] != false;
    s.thumbSize = ((j['thumbSize'] as num?)?.toInt() ?? 1).clamp(0, 2);
    s.libraryCompact = j['libraryCompact'] != false;
    s.oldPenBar = j['oldPenBar'] == true;
    s.editSideOpen = j['editSideOpen'] != false;
    s.libraryZoom = ((j['libraryZoom'] as num?)?.toInt() ?? 0).clamp(0, 2);
    if (s.avatarVersion != 0 && !await s.avatarFile.exists()) s.avatarVersion = 0;
    for (final t in (j['trusted'] as List? ?? const [])) {
      final d = TrustedDevice.fromJson(t as Map<String, dynamic>);
      s.trusted[d.id] = d;
    }
    for (final p in (j['peers'] as List? ?? const [])) {
      try {
        final d = PeerPc.fromJson(p as Map<String, dynamic>);
        s.peers[d.id] = d;
      } catch (_) {}
    }
    await s.save();
    return s;
  }

  DeviceInfo get deviceInfo => DeviceInfo(
        id: deviceId,
        name: deviceName,
        platform: Platform.operatingSystem,
        icon: iconKey,
        color: colorValue,
        avatar: avatarVersion,
        protocolVersion: LrProtocol.version,
        tlsPort: tlsFingerprint == null ? null : port,
        fingerprint: tlsFingerprint,
      );

  Future<void> _saving = Future.value();

  /// One after the other: two at once used the same temporary file, and one
  /// of them failed (beta.229).
  Future<void> save() {
    final mine = _saving.then((_) => _saveNow());
    _saving = mine.catchError((_) {});
    return mine;
  }

  Future<void> _saveNow() async {
    final tmp = File('${_file.path}.tmp');
    await tmp.writeAsString(const JsonEncoder.withIndent('  ').convert({
      'deviceId': deviceId,
      'deviceName': deviceName,
      'libraryPath': libraryPath,
      if (docsFolder != null) 'docsFolder': docsFolder,
      if (otherFolder != null) 'otherFolder': otherFolder,
      if (toolsFolder != null) 'toolsFolder': toolsFolder,
      if (aiPackFolder != null) 'aiPackFolder': aiPackFolder,
      if (pcFilesExtra.isNotEmpty) 'pcFilesExtra': pcFilesExtra,
      if (pcFilesSkip.isNotEmpty) 'pcFilesSkip': pcFilesSkip,
      if (remoteAlways.isNotEmpty) 'remoteAlways': remoteAlways,
      'toolSaveTo': toolSaveTo,
      'webHeight': webHeight,
      'webAudio': webAudio,
      'officeEngine': officeEngine,
      if (convertedShown) 'convertedShown': true,
      'snipKey': snipKey,
      'snapKey': snapKey,
      'hiddenPeers': hiddenPeers.toList(),
      'recentSeenMs': recentSeenMs,
      if (sortHintSeen) 'sortHintSeen': true,
      'autoAccept': autoAccept,
      'textSearch': textSearch,
      'showFeatures': showFeatures,
      'pictureSearch': pictureSearch,
      'pictureAsked': pictureAsked,
      'faces': faces,
      'port': port,
      'ffmpegPath': ffmpegPath,
      'language': language,
      'iconKey': iconKey,
      'colorValue': colorValue,
      'avatarVersion': avatarVersion,
      'folderPerMember': folderPerMember,
      'hoverPreview': hoverPreview,
      'thumbSize': thumbSize,
      'libraryCompact': libraryCompact,
      'oldPenBar': oldPenBar,
      'editSideOpen': editSideOpen,
      'libraryZoom': libraryZoom,
      'trusted': trusted.values.map((t) => t.toJson()).toList(),
      'peers': peers.values.map((p) => p.toJson()).toList(),
    }));
    await tmp.rename(_file.path);
  }

  /// Re-reads paired phones from settings.json (merging, never dropping).
  Future<void> reloadTrusted() async {
    try {
      final j = jsonDecode(await _file.readAsString()) as Map<String, dynamic>;
      for (final t in (j['trusted'] as List? ?? const [])) {
        final d = TrustedDevice.fromJson(t as Map<String, dynamic>);
        trusted[d.id] = d;
      }
    } catch (_) {}
  }

  /// The port the running copy listens on (read-only peek; never writes).
  static Future<int?> savedPort() async {
    try {
      final dir = await getApplicationSupportDirectory();
      final f = File('${dir.path}${Platform.pathSeparator}settings.json');
      final j = jsonDecode(await f.readAsString()) as Map<String, dynamic>;
      return (j['port'] as num?)?.toInt();
    } catch (_) {
      return null;
    }
  }

  /// Holds an exclusive lock for the life of the process so only one
  /// LocalRoll runs at a time (two copies would split paired phones and
  /// ports between them). Returns false if another copy holds it.
  static Future<bool> acquireInstanceLock() async {
    try {
      final dir = await getApplicationSupportDirectory();
      await dir.create(recursive: true);
      final raf = await File('${dir.path}${Platform.pathSeparator}instance.lock').open(mode: FileMode.write);
      await raf.lock(FileLock.exclusive);
      _instanceLock = raf; // keep open: the OS releases it when we exit
      return true;
    } on FileSystemException {
      return false;
    } catch (_) {
      return true; // can't tell; don't block startup
    }
  }

  // Held only to keep the lock open; never read.
  // ignore: unused_field
  static RandomAccessFile? _instanceLock;

  Future<void> update(void Function(AppSettings s) change) async {
    change(this);
    await save();
    notifyListeners();
  }

  static String _defaultDeviceName() {
    try {
      return Platform.localHostname;
    } catch (_) {
      return 'My PC';
    }
  }

  static String _defaultLibraryPath() {
    final home = Platform.environment['USERPROFILE'] ?? Platform.environment['HOME'] ?? '.';
    final sep = Platform.pathSeparator;
    return '$home${sep}Pictures${sep}LocalRoll';
  }
}

final Random _rng = Random.secure();

/// Random URL-safe id of [length] characters.
String randomId(int length) {
  const chars = 'abcdefghijklmnopqrstuvwxyz0123456789';
  return List.generate(length, (_) => chars[_rng.nextInt(chars.length)]).join();
}

/// Random 6-digit PIN.
String randomPin() => (_rng.nextInt(900000) + 100000).toString();

/// Is device [id] one of this person's own PCs: paired at home, in the
/// family group — not a friend's (beta.225)? Only from such a PC a Keepnear
/// installer is offered to be installed.
bool ownPc(AppSettings s, String id) {
  final t = s.trusted[id];
  return t != null && !t.remote && t.familyMember && isDesktopPlatform(t.platform);
}
