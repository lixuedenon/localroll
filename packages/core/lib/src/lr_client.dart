// packages/core/lib/src/lr_client.dart
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'media_kind.dart';
import 'models.dart';
import 'owner_gate.dart';
import 'protocol.dart';
import 'tls.dart';

/// The other side answered with an error. [code] is the stable error code
/// ('not_paired', 'library_offline', …) or 'HTTP <status>'.
class LrHttpError implements Exception {
  LrHttpError(this.status, this.body);

  final int status;
  final Map<String, dynamic> body;

  String get code => body['error'] as String? ?? 'HTTP $status';

  @override
  String toString() => code;
}

/// HTTP client for a LocalRoll receiver (plain dart:io). Used PC → PC; the
/// phone app has its own copy with translated errors.
class LrClient {
  /// Plain HTTP unless [secure]. Over HTTPS, [pin] is the only certificate
  /// accepted; without a pin (first contact while pairing) the certificate
  /// seen is reported to [onCertificate] and kept in [seenFingerprint].
  LrClient({
    required this.host,
    required this.port,
    this.deviceId,
    this.token,
    this.secure = false,
    this.pin,
    void Function(String fingerprint)? onCertificate,
    this.clientCert,
    this.dial,
    this.gate,
  }) {
    _http = secure
        ? lrHttpClient(
            pin: pin,
            clientCert: clientCert,
            dial: dial,
            onCertificate: (fp) {
              seenFingerprint = fp;
              onCertificate?.call(fp);
            },
          )
        : (HttpClient()
          ..connectionTimeout = const Duration(seconds: 4)
          ..idleTimeout = const Duration(seconds: 30));
  }

  /// This device's own server port (set by a PC when its server starts):
  /// sent with signed-in requests (see [LrProtocol.headerPort]).
  static int? ownPort;

  final String host;
  final int port;
  final String? deviceId;
  final String? token;
  final bool secure;
  final String? pin;

  /// A PC paired from afar (beta.211): this PC's certificate shown to it,
  /// and the connection opened through the network helper.
  final (String, String)? clientCert;
  final Future<Socket> Function(String host, int port)? dial;

  /// A PC reached from outside by a phone: its owner confirms when asked.
  final OwnerGate? gate;

  /// Fingerprint of the certificate the server showed (HTTPS only).
  String? seenFingerprint;

  late final HttpClient _http;

  void close() => _http.close(force: true);

  /// The same place on a connection of its own (what this one is still
  /// sending does not stand in the way).
  LrClient again() => LrClient(
      host: host, port: port, deviceId: deviceId, token: token, secure: secure, pin: pin, clientCert: clientCert, dial: dial, gate: gate);

  /// How the other PC's own way to its router is (PCs since beta.234).
  Future<Map<String, dynamic>> way() => _send('GET', LrProtocol.pathWay, timeout: const Duration(seconds: 50));

  /// Tells the receiver that nothing more of this session comes: stopped by
  /// a person ([paused]: to go on later). PCs since beta.231.
  Future<void> endSession(String sessionId, {bool paused = false}) async => _send(
      'POST', '${LrProtocol.pathSessions}/$sessionId/end', json: {'paused': paused}, timeout: const Duration(seconds: 5));

  void _sign(HttpClientRequest req, String? pass) {
    if (deviceId != null) {
      req.headers.set(LrProtocol.headerDeviceId, deviceId!);
      final own = ownPort;
      if (own != null) req.headers.set(LrProtocol.headerPort, '$own');
    }
    if (token != null) req.headers.set(LrProtocol.headerToken, token!);
    if (pass != null) req.headers.set(LrProtocol.headerPass, pass);
  }

  /// [go], and once more with a pass when the PC first wants to know that
  /// the phone's owner is there.
  Future<T> _asOwner<T>(Future<T> Function(String? pass) go, {bool quiet = false}) async {
    final g = gate;
    if (g == null) return go(null);
    final used = g.pass;
    try {
      return await go(used);
    } on LrHttpError catch (e) {
      final n = e.body['n'], what = e.body['what'];
      if (e.code != 'owner_check' || n is! String || what is! String) rethrow;
      // Confirmed for another request while this one was on its way: not
      // asked a second time.
      final now = g.pass;
      if (what == OwnerCheck.read && now != null && now != used) {
        try {
          return await go(now);
        } on LrHttpError catch (e) {
          if (e.code != 'owner_check') rethrow;
        }
      }
      final pass = await g.get(what, n, (sig) async {
        final j = await _once('POST', LrProtocol.pathOwner, json: {'what': what, 'n': n, 'sig': sig});
        return j['pass'] as String;
      }, quiet: quiet);
      return go(pass);
    }
  }

  Future<Map<String, dynamic>> _send(
    String method,
    String path, {
    Object? json,
    List<int>? bytes,
    Map<String, String>? query,
    Duration timeout = const Duration(seconds: 20),
  }) =>
      _asOwner((pass) => _once(method, path, json: json, bytes: bytes, query: query, timeout: timeout, pass: pass));

  Future<Map<String, dynamic>> _once(
    String method,
    String path, {
    Object? json,
    List<int>? bytes,
    Map<String, String>? query,
    Duration timeout = const Duration(seconds: 20),
    String? pass,
  }) async {
    var uri = Uri(scheme: secure ? 'https' : 'http', host: host, port: port, path: path);
    if (query != null) uri = uri.replace(queryParameters: query);
    final req = await _http.openUrl(method, uri).timeout(timeout);
    _sign(req, pass);
    if (json != null) {
      final b = utf8.encode(jsonEncode(json));
      req.headers.contentType = ContentType.json;
      req.contentLength = b.length;
      req.add(b);
    } else if (bytes != null) {
      req.headers.contentType = ContentType.binary;
      req.contentLength = bytes.length;
      req.add(bytes);
    } else {
      req.contentLength = 0;
    }
    final res = await req.close().timeout(timeout);
    final text = await utf8.decoder.bind(res).join().timeout(timeout);
    Map<String, dynamic> body;
    try {
      body = text.isEmpty ? <String, dynamic>{} : jsonDecode(text) as Map<String, dynamic>;
    } catch (_) {
      body = {'error': 'HTTP ${res.statusCode}'};
    }
    if (res.statusCode >= 400) throw LrHttpError(res.statusCode, body);
    return body;
  }

  Future<DeviceInfo> info({Duration timeout = const Duration(seconds: 3)}) async =>
      DeviceInfo.fromJson(await _send('GET', LrProtocol.pathInfo, timeout: timeout));

  Future<void> unpair() async => _send('DELETE', LrProtocol.pathPair, timeout: const Duration(seconds: 3));

  Future<PairApprovalState> requestApproval(DeviceInfo me, {PeerGrant? peer, String? seal, String? known}) async => PairApprovalState.fromJson(
      await _send('POST', LrProtocol.pathPairRequest, json: PairApprovalRequest(device: me, peer: peer, seal: seal, known: known).toJson()));

  /// [open]: this side's random number, the first time (see [PairingNonce]).
  Future<PairApprovalState> approvalStatus(String requestId, {String? open}) async {
    try {
      return PairApprovalState.fromJson(await _send(
          'GET', '${LrProtocol.pathPairRequest}/${Uri.encodeComponent(requestId)}',
          query: open == null ? null : {'open': open},
          timeout: const Duration(seconds: 5)));
    } on LrHttpError catch (e) {
      if (e.status == 404) return PairApprovalState(requestId: requestId, status: PairApprovalStatus.expired);
      rethrow;
    }
  }

  /// The first time to a phone: "[me] wants to send to you", with the seal
  /// of this side's random number ([PairingNonce]).
  Future<({String id, String? nonce})> meet(DeviceInfo me, String seal) async {
    final j = await _send('POST', LrProtocol.pathMeet, json: {'device': me.toJson(), 'seal': seal});
    return (id: '${j['id']}', nonce: j['nonce'] as String?);
  }

  /// Opens the seal: the symbols appear there.
  Future<void> meetOpen(String id, String nonce) async =>
      _send('POST', '${LrProtocol.pathMeet}/${Uri.encodeComponent(id)}', json: {'open': nonce});

  /// Compared here ([same]); false when the other side said they differ.
  Future<bool> meetDone(String id, {required bool same}) async =>
      (await _send('POST', '${LrProtocol.pathMeet}/${Uri.encodeComponent(id)}', json: {'same': same}))['ok'] == true;

  /// Shows [text] in a small text window on the other side.
  /// To a phone (since beta.239): [from] says who we are, and its owner may
  /// be asked first ([timeout]).
  Future<void> sendText(String text, {DeviceInfo? from, Duration timeout = const Duration(seconds: 20)}) async =>
      _send('POST', LrProtocol.pathText, json: {'text': text, 'from': ?from?.toJson()}, timeout: timeout);

  /// The other side's clipboard text (null: empty, or an older version).
  Future<String?> clipboard() async {
    try {
      final j = await _send('GET', LrProtocol.pathClipboard, timeout: const Duration(seconds: 5));
      final t = j['text'];
      return t is String && t.isNotEmpty ? t : null;
    } on OwnerRefused {
      rethrow;
    } on LrHttpError catch (e) {
      if (e.code.startsWith('owner_')) rethrow;
      return null;
    } catch (_) {
      return null;
    }
  }

  /// Cheap signed-in request: fails with 401 when the other side no longer
  /// knows us.
  Future<void> ping() async =>
      _send('GET', LrProtocol.pathChanges, query: {'since': '${DateTime.now().millisecondsSinceEpoch}'}, timeout: const Duration(seconds: 5));

  /// "I'm here" ([online]) or "I'm leaving". Returns who else the other side
  /// sees online. Older receivers (no such route) just get a [ping].
  Future<List<OnlineDevice>> presence({required bool online, String? name, Duration timeout = const Duration(seconds: 5)}) async {
    try {
      return OnlineDevice.listFrom(await _send('POST', LrProtocol.pathPresence,
          json: {'online': online, 'name': ?name}, timeout: timeout));
    } on LrHttpError catch (e) {
      if (e.status != 404) rethrow;
      if (online) await ping();
      return const [];
    }
  }

  /// Join ([family] true; waits up to 2 minutes for the other side's owner
  /// to agree) or leave its family group. Returns the membership now.
  Future<bool> membership({required bool family}) async =>
      (await _send('POST', LrProtocol.pathMembership, json: {'family': family}, timeout: const Duration(minutes: 3)))['family'] ==
      true;

  /// HTTPS only: trade a token from an old plain-HTTP pairing for a new one.
  Future<String> upgrade() async =>
      (await _send('POST', LrProtocol.pathUpgrade, json: const <String, dynamic>{}))['token'] as String;

  Future<SessionResponse> createSession(SessionRequest request) async => SessionResponse.fromJson(
      await _send('POST', LrProtocol.pathSessions, json: request.toJson(), timeout: const Duration(minutes: 3)));

  Future<int> status(String sessionId, String fileId) async {
    final j = await _send('GET', LrProtocol.filePath(sessionId, fileId));
    return (j['offset'] as num).toInt();
  }

  /// Is what the receiver has in place of this file the same as ours? Only
  /// where [OfferResult.check]. Without [sha256]: it starts reading its copy
  /// (we read ours meanwhile). Null: still reading, ask again.
  Future<bool?> compare(String sessionId, String fileId, {String? sha256}) async {
    final j = await _send(
      'POST',
      '${LrProtocol.filePath(sessionId, fileId)}/compare',
      json: {'sha256': ?sha256},
      timeout: const Duration(minutes: 1),
    );
    return j['same'] as bool?;
  }

  /// Another own PC: which Keepnear runs there, which installer it keeps,
  /// and ([look]) the newest it can find (PCs since beta.230).
  Future<Map<String, dynamic>> updateInfo({required bool look}) =>
      _send('GET', LrProtocol.pathUpdate, query: {if (look) 'look': '1'}, timeout: const Duration(seconds: 60));

  /// "Get an installer newer than beta [than] ready": how far it is.
  Future<Map<String, dynamic>> updateGive(int than) =>
      _send('POST', LrProtocol.pathUpdate, json: {'than': than}, timeout: const Duration(seconds: 60));

  /// The installer itself.
  Future<HttpClientResponse> updateFile() =>
      open(Uri(scheme: secure ? 'https' : 'http', host: host, port: port, path: '${LrProtocol.pathUpdate}/file'));

  /// Uploads one chunk; returns the receiver's new offset.
  /// [sum]: SHA-256 of the chunk, checked on arrival. [ahead]: the chunk
  /// before it may still be on its way. Both only where the session is
  /// [SessionResponse.fast].
  Future<int> putChunk(String sessionId, String fileId, int offset, int total, List<int> chunk,
      {String? sum, bool ahead = false, int? done, int? sent}) async {
    final j = await _send(
      'PUT',
      LrProtocol.filePath(sessionId, fileId),
      bytes: chunk,
      query: {'offset': '$offset', 'total': '$total', 'sum': ?sum, if (ahead) 'ahead': '1', 'done': ?done?.toString(), 'sent': ?sent?.toString()},
      timeout: const Duration(minutes: 2),
    );
    return (j['offset'] as num).toInt();
  }

  /// The receiver re-hashes the whole file, so allow time for big videos.
  Future<CompleteResponse> complete(String sessionId, String fileId, CompleteRequest request) async =>
      CompleteResponse.fromJson(await _send(
        'POST',
        LrProtocol.completePath(sessionId, fileId),
        json: request.toJson(),
        timeout: const Duration(minutes: 10),
      ));

  // ------------------------------------------------------------ browsing

  /// One page of the PC's library. [kind]: photos / videos / received files
  /// ([MediaKind.other]); null = everything. [byReceived]: newest arrival
  /// first (default: newest taken first).
  /// [query]: only what has these words in its text or name (PCs before
  /// beta.66 ignore it and return everything).
  Future<LibraryPage> library({int offset = 0, int limit = 200, MediaKind? kind, bool byReceived = false, String? query}) async =>
      LibraryPage.fromJson(await _send('GET', LrProtocol.pathLibrary, query: {
        'offset': '$offset',
        'limit': '$limit',
        if (kind != null) 'kind': kind.name,
        if (byReceived) 'sort': 'received',
        if (query != null && query.trim().isNotEmpty) 'q': query.trim(),
      }));

  /// Small picture for the grid (JPEG bytes).
  Future<Uint8List> libraryThumb(String path) => _bytes(LrProtocol.pathLibraryThumb, path);

  /// Picture for the screen (JPEG bytes, any format turned into one).
  Future<Uint8List> libraryView(String path) =>
      _bytes(LrProtocol.pathLibraryView, path, timeout: const Duration(minutes: 1));

  /// The PC sends these to this phone (converted to what it plays), the
  /// usual way: they arrive in the album. Returns how many were queued.
  Future<int> librarySend(List<String> paths) async =>
      ((await _send('POST', LrProtocol.pathLibrarySend, json: {'paths': paths}))['queued'] as num?)?.toInt() ?? 0;

  /// To the PC's Recycle Bin (needs "manage"). Returns how many are gone.
  Future<int> libraryDelete(List<String> paths) async =>
      ((await _send('POST', LrProtocol.pathLibraryDelete, json: {'paths': paths}, timeout: const Duration(minutes: 5)))['deleted']
              as num?)
          ?.toInt() ??
      0;

  /// "Only me" on / off for this phone's own items. Returns how many changed.
  Future<int> libraryVisibility(List<String> paths, {required bool private}) async =>
      ((await _send('POST', LrProtocol.pathLibraryVisibility, json: {'paths': paths, 'private': private}))['updated'] as num?)
          ?.toInt() ??
      0;

  /// Where an item's original can be read (for players that fetch by URL,
  /// through a local relay that adds the sign-in and checks the certificate).
  Uri libraryFileUri(String path) =>
      Uri(scheme: secure ? 'https' : 'http', host: host, port: port, path: LrProtocol.pathLibraryFile, queryParameters: {'p': path});

  /// Signed-in GET of [uri] with optional Range, as a streamed response.
  Future<HttpClientResponse> open(Uri uri, {String? range}) => _asOwner((pass) async {
        final res = await _open(uri, range, pass);
        // The reason is in the body.
        if (gate != null && res.statusCode == HttpStatus.forbidden) {
          Map<String, dynamic> body;
          try {
            body = jsonDecode(await utf8.decoder.bind(res).join().timeout(const Duration(seconds: 10))) as Map<String, dynamic>;
          } catch (_) {
            body = {'error': 'HTTP ${res.statusCode}'};
          }
          throw LrHttpError(res.statusCode, body);
        }
        return res;
      });

  Future<HttpClientResponse> _open(Uri uri, String? range, String? pass) async {
    final req = await _http.getUrl(uri).timeout(const Duration(seconds: 20));
    _sign(req, pass);
    if (range != null) req.headers.set(HttpHeaders.rangeHeader, range);
    return req.close().timeout(const Duration(seconds: 20));
  }

  Future<Uint8List> _bytes(String path, String item, {Duration timeout = const Duration(seconds: 30)}) =>
      _asOwner((pass) => _bytesOnce(path, item, timeout, pass), quiet: true);

  Future<Uint8List> _bytesOnce(String path, String item, Duration timeout, String? pass) async {
    final uri = Uri(scheme: secure ? 'https' : 'http', host: host, port: port, path: path, queryParameters: {'p': item});
    final req = await _http.getUrl(uri).timeout(timeout);
    _sign(req, pass);
    final res = await req.close().timeout(timeout);
    final b = BytesBuilder(copy: false);
    await res.forEach(b.add).timeout(timeout);
    final bytes = b.takeBytes();
    if (res.statusCode >= 400) {
      Map<String, dynamic> body;
      try {
        body = jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
      } catch (_) {
        body = {'error': 'HTTP ${res.statusCode}'};
      }
      throw LrHttpError(res.statusCode, body);
    }
    return bytes;
  }
}
