// packages/core/lib/src/protocol.dart

/// Constants of the LocalRoll LAN transfer protocol (HTTP/1.1, JSON + raw bytes).
///
/// See docs/ARCHITECTURE.md for the full request flow.
class LrProtocol {
  LrProtocol._();

  /// Bumped on breaking protocol changes.
  static const int version = 1;

  /// Default TCP port of the desktop receiver. Deliberately different from
  /// LocalSend (53317) so both apps can run side by side.
  static const int defaultPort = 53530;

  /// DNS-SD / Bonjour service type advertised by the desktop app.
  static const String serviceType = '_localroll._tcp';

  /// Size of one upload chunk. Each chunk is one HTTP PUT, so a dropped
  /// connection loses at most this much work.
  static const int chunkSize = 8 * 1024 * 1024;

  static const String pathInfo = '/api/v1/info';
  static const String pathPair = '/api/v1/pair';
  static const String pathSessions = '/api/v1/sessions';

  /// `POST ?id=…` — a PC in another home connects back (beta.213): the
  /// answer (101) hands the connection over, then it carries this PC's own
  /// TLS to that PC (it has no open port, this one has).
  static const String pathReverse = '/api/v1/reverse';

  /// Tap-to-pair: POST starts a request, GET /{id} polls it until the user
  /// clicks Allow / Deny on the PC.
  static const String pathPairRequest = '/api/v1/pair-request';

  /// Between two phones, the first time: both show the same symbols
  /// (beta.251).
  static const String pathMeet = '/api/v1/meet';

  /// A phone: can what another phone holds move here, and how much room is
  /// there (beta.252; 404: an older version).
  static const String pathMove = '/api/v1/move';

  /// A PC: what phones backed up as a whole — contacts, calendar, albums,
  /// and which photos and files are theirs (beta.252).
  static const String pathPhones = '/api/v1/phones';

  /// [FileOffer.target] of a [PhonePack].
  static const String targetPack = 'pack';

  /// What changed on the PC since `?since=<ms>` for the asking phone (files
  /// deleted there), so the phone can warn that they are no longer backed up.
  static const String pathChanges = '/api/v1/changes';

  /// The PC's custom picture (PNG), if it has one. No auth (like /info).
  static const String pathAvatar = '/api/v1/avatar';

  /// How long a tap-to-pair request waits for a click on the PC.
  static const Duration pairApprovalTimeout = Duration(minutes: 2);

  /// Safe cleanup: the PC re-reads and re-hashes the files it holds for the
  /// given assets so the phone only deletes what is provably on the PC.
  static const String pathVerify = '/api/v1/verify';

  /// POST {assetIds, private}: family visibility of items this phone sent.
  static const String pathVisibility = '/api/v1/visibility';

  /// Over HTTPS, with the token from an older plain-HTTP pairing: the PC
  /// answers with a new token and from then on refuses plain HTTP for this
  /// device (the old token may have been seen on the network).
  static const String pathUpgrade = '/api/v1/upgrade';

  /// POST {text}: a piece of text (pasted / typed) shown on the other side
  /// in a small text window. Signed in, at most [maxText] characters.
  static const String pathText = '/api/v1/text';

  /// Phone → PC (beta.240): a photo in, the words in it out ({"text"}).
  static const String pathOcr = '/api/v1/tools/ocr';

  /// Phone → PC (beta.240): the photo this PC asked for, at
  /// `/api/v1/snap/<id>` (or {"no": true}: not taken; {"open": true}: the
  /// camera is open).
  static const String pathSnap = '/api/v1/snap';

  /// The other side's clipboard text (GET; trusted devices only).
  static const String pathClipboard = '/api/v1/clipboard';

  /// Phone → PC: how much the phone still has to back up there (shown on
  /// the PC: "230 not backed up yet, reported today 18:02").
  static const String pathBackupStatus = '/api/v1/backup-status';

  /// Phone → PC: a Word / Excel / PowerPoint file in the body (?name=…);
  /// the answer is the PDF the PC's Office made (phones can't).
  static const String pathOfficePdf = '/api/v1/tools/office-pdf';
  static const int maxText = 1000000;

  /// "I'm here" / "I'm leaving" (signed in). The answer lists the other
  /// paired devices this PC sees online, so phones learn about each other.
  static const String pathPresence = '/api/v1/presence';

  /// mDNS TXT: 'kind' = [kindPhone] for phones that can receive (PCs leave
  /// it out). Phones only accept while LocalRoll is open on them.
  static const String txtKind = 'kind';
  static const String kindPhone = 'phone';

  /// Live presence link (WebSocket, signed in): see live.dart.
  static const String pathLive = '/api/v1/live';

  /// "Make me a family member" / "I'm leaving the family group" (signed in;
  /// joining waits for the PC's owner to agree).
  static const String pathMembership = '/api/v1/membership';

  /// PC only, from 127.0.0.1: a second copy of the app asks the running one
  /// to come to the front, then quits.
  static const String pathLocalShow = '/local/show';

  /// PC only, from 127.0.0.1: a second copy started with files (Explorer's
  /// "Open with") hands them to the running one: {"paths": [...]}.
  static const String pathLocalOpen = '/local/open';

  /// Browsing the PC's library from a phone (allowed per device on the PC):
  ///   GET  /api/v1/library?offset=&limit=&kind=     -> LibraryPage
  ///   GET  /api/v1/library/thumb?p=<item>           -> small JPEG
  ///   GET  /api/v1/library/view?p=<item>            -> JPEG for the screen
  ///   GET  /api/v1/library/file?p=<item>            -> the original (Range)
  ///   POST /api/v1/library/send   {paths}           -> PC sends them to the phone
  ///   POST /api/v1/library/delete {paths}           -> Recycle Bin (manage only)
  ///   POST /api/v1/library/visibility {paths, private} (own items only)
  static const String pathLibrary = '/api/v1/library';

  /// A phone controlling this PC (after the PC allowed it): its pages.
  static const String pathRemote = '/api/v1/remote';

  /// A paired phone asks (at home) where this PC can be reached from
  /// outside: {p2p}, or {} when that is off; hands over its certificate and
  /// its owner key (beta.206 / 225).
  static const String pathOutside = '/api/v1/outside';

  /// From outside: POST {what, n, sig} — the owner confirmed (see
  /// owner_gate.dart); the answer is a {pass}.
  static const String pathUpdate = '/api/v1/update';

  /// How this PC's way to its router is (for a slow transfer).
  static const String pathWay = '/api/v1/way';
  static const String pathOwner = '/api/v1/owner';
  static const String pathLibraryThumb = '/api/v1/library/thumb';
  static const String pathLibraryView = '/api/v1/library/view';
  static const String pathLibraryFile = '/api/v1/library/file';
  static const String pathLibrarySend = '/api/v1/library/send';
  static const String pathLibraryDelete = '/api/v1/library/delete';
  static const String pathLibraryVisibility = '/api/v1/library/visibility';

  /// Items per page when browsing (at most).
  static const int libraryPageMax = 500;

  /// Ports the PC tries, in order, if the preferred one is taken.
  static const List<int> fallbackPorts = [41530, 31530, 21530, 8530];

  /// Assets per verify request (each one is re-hashed on the PC).
  static const int verifyBatch = 100;

  /// Live Photo: the paired video (the MOV) is sent as a file of its own
  /// whose assetId is the photo's assetId plus this suffix. The PC stores it
  /// next to the photo and plays it from the photo's viewer.
  static const String liveSuffix = '#live';

  /// `/api/v1/sessions/{sessionId}/files/{fileId}` — GET status, PUT chunk.
  static String filePath(String sessionId, String fileId) =>
      '$pathSessions/${Uri.encodeComponent(sessionId)}/files/${Uri.encodeComponent(fileId)}';

  /// `/api/v1/sessions/{sessionId}/files/{fileId}/complete` — POST.
  static String completePath(String sessionId, String fileId) =>
      '${filePath(sessionId, fileId)}/complete';

  /// [FileOffer.target] for ordinary files (PC → PC): kept as files in the
  /// receiver's "Received files" folder, not in the photo library.
  static const String targetFiles = 'files';

  /// Request headers used for authentication after pairing.
  static const String headerDeviceId = 'x-lr-device';

  /// The port this device's own server listens on now (PCs): a paired PC
  /// that remembered an old one learns the new one at once.
  static const String headerPort = 'x-lr-port';
  static const String headerToken = 'x-lr-token';

  /// From outside: the PC's pass after the phone's owner confirmed.
  static const String headerPass = 'x-lr-pass';
}

/// Asset id of the video half of a Live Photo.
String liveCompanionId(String photoAssetId) => '$photoAssetId${LrProtocol.liveSuffix}';

/// True for the video half of a Live Photo.
bool isLiveCompanion(String assetId) => assetId.endsWith(LrProtocol.liveSuffix);

/// The photo's asset id for a Live Photo video (or [assetId] itself).
String livePhotoIdOf(String assetId) => isLiveCompanion(assetId)
    ? assetId.substring(0, assetId.length - LrProtocol.liveSuffix.length)
    : assetId;

/// Windows / macOS / Linux: another PC rather than a phone.
bool isDesktopPlatform(String platform) => const {'windows', 'macos', 'linux'}.contains(platform);
