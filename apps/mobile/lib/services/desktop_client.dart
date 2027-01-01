// apps/mobile/lib/services/desktop_client.dart
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:localroll_core/localroll_core.dart';

import '../l10n/l10n.dart';

class LrHttpException implements Exception {
  LrHttpException(this.status, this.body);

  final int status;
  final Map<String, dynamic> body;

  /// Localized text for the server's error code ('wrong_pin', …).
  String get message => serverErrorText(body['error'] as String? ?? 'HTTP $status');

  @override
  String toString() => message;
}

/// What a PC says about being reached from outside.
class OutsideAnswer {
  const OutsideAnswer({this.port, this.p2p, this.allowed = true});

  final (String, int)? port;
  final String? p2p;

  /// This phone is ticked there.
  final bool allowed;
}

/// Thin HTTP client for the desktop receiver (plain dart:io, no extra deps).
class DesktopClient {
  /// Plain HTTP unless [secure]. Over HTTPS only the certificate [pin] is
  /// accepted; without a pin (first contact while pairing) the certificate
  /// seen is accepted and kept in [seenFingerprint] — see core tls.dart.
  DesktopClient({
    required this.host,
    required this.port,
    this.deviceId,
    this.token,
    this.secure = false,
    this.pin,
    this.clientCert,
    this.dial,
  }) {
    _http = secure
        ? lrHttpClient(pin: pin, onCertificate: (fp) => seenFingerprint = fp, clientCert: clientCert, dial: dial)
        : (HttpClient()
          ..connectionTimeout = const Duration(seconds: 4)
          ..idleTimeout = const Duration(seconds: 30));
  }

  final String host;
  final int port;
  final String? deviceId;
  final String? token;
  final bool secure;
  final String? pin;

  /// Shown to the PC (reaching it from outside).
  final (String, String)? clientCert;

  /// Opens the connection another way (directly, beta.221).
  final Future<Socket> Function(String host, int port)? dial;

  /// Reached through the internet (not this Wi-Fi).
  bool get outside => clientCert != null;

  /// Certificate the PC showed (HTTPS only).
  String? seenFingerprint;

  late final HttpClient _http;

  void close() => _http.close(force: true);

  Future<Map<String, dynamic>> _send(
    String method,
    String path, {
    Object? json,
    List<int>? bytes,
    Map<String, String>? query,
    Duration timeout = const Duration(seconds: 20),
  }) async {
    var uri = Uri(scheme: secure ? 'https' : 'http', host: host, port: port, path: path);
    if (query != null) uri = uri.replace(queryParameters: query);
    final req = await _http.openUrl(method, uri).timeout(timeout);
    if (deviceId != null) req.headers.set(LrProtocol.headerDeviceId, deviceId!);
    if (token != null) req.headers.set(LrProtocol.headerToken, token!);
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
    final body = text.isEmpty ? <String, dynamic>{} : jsonDecode(text) as Map<String, dynamic>;
    if (res.statusCode >= 400) throw LrHttpException(res.statusCode, body);
    return body;
  }

  Future<DeviceInfo> info({Duration timeout = const Duration(seconds: 3)}) async =>
      DeviceInfo.fromJson(await _send('GET', LrProtocol.pathInfo, timeout: timeout));

  /// At home: hands over this phone's certificate for outside, and asks
  /// where the PC is reached from outside ({host, port}; null when that is
  /// off or the PC is older) — and where it is met directly (beta.221).
  /// Null: it did not answer.
  Future<OutsideAnswer?> outsideEndpoint(String certPem, {String? ownerKey}) async {
    try {
      final j = await _send('POST', LrProtocol.pathOutside, json: {'cert': certPem, 'owner': ?ownerKey}, timeout: const Duration(seconds: 5));
      final d = j['p2p'];
      return OutsideAnswer(
        p2p: d is String && d.length < 300 ? d : null,
        allowed: j['allowed'] != false,
      );
    } catch (_) {
      return null;
    }
  }

  Future<PairResponse> pair(DeviceInfo me, String pin) async =>
      PairResponse.fromJson(await _send('POST', LrProtocol.pathPair,
          json: PairRequest(device: me, pin: pin).toJson()));

  // -------------------------------------------------- whole phones (beta.252)

  /// A phone: room there for what moves (-1: it does not say). Throws
  /// [LrHttpException] 404 from an older version.
  Future<int> moveRoom() async => ((await _send('GET', LrProtocol.pathMove))['free'] as num?)?.toInt() ?? -1;

  /// The phones backed up on this PC; [PhoneBackupInfo] and whether this
  /// phone may take it without asking.
  Future<List<(PhoneBackupInfo, bool)>> phoneBackups() async => [
        for (final j in (await _send('GET', LrProtocol.pathPhones, timeout: const Duration(seconds: 60)))['phones'] as List? ?? const [])
          if (j is Map<String, dynamic>) (PhoneBackupInfo.fromJson(j), j['mine'] == true),
      ];

  /// Keeps [pack] (a packed [PhonePack]) there; the folder for its files.
  Future<String> putPhone(List<int> pack) async => '${(await _send('PUT', LrProtocol.pathPhones, bytes: pack, timeout: const Duration(minutes: 3)))['folder']}';

  static String _phone(String id, String what) => '${LrProtocol.pathPhones}/${Uri.encodeComponent(id)}/$what';

  /// The person at the PC allows it (up to 2 minutes).
  Future<bool> askPhone(String id) async => (await _send('POST', _phone(id, 'ask'), timeout: const Duration(seconds: 140)))['ok'] == true;

  Future<(List<PhoneBackupItem>, List<(String, int, int)>)> phoneItems(String id) async {
    final j = await _send('GET', _phone(id, 'items'), timeout: const Duration(minutes: 2));
    return (
      [for (final x in j['media'] as List) PhoneBackupItem.fromJson(x as List)],
      [for (final x in j['files'] as List) ((x as List)[0] as String, (x[1] as num).toInt(), (x[2] as num).toInt())],
    );
  }

  Future<PhonePack?> phonePack(String id) async {
    final b = BytesBuilder(copy: false);
    final ok = await _get(_phone(id, 'pack'), const {}, 0, (c) => b.add(c));
    return ok ? PhonePack.unpack(b.takeBytes()) : null;
  }

  Future<void> phoneTaken(String id, List<(String, String)> pairs) async => _send('POST', _phone(id, 'taken'), json: {
        'pairs': [for (final (a, b) in pairs) [a, b]],
      }, timeout: const Duration(minutes: 1));

  /// A photo ([asset], [live]: its moving part) or file ([rel]) of that
  /// backup into [to], going on from what is there. False: not there.
  Future<bool> phoneFile(String id, File to, {String? asset, bool live = false, String? rel, void Function(int bytes)? onBytes, bool Function()? stop}) async {
    final from = await to.exists() ? await to.length() : 0;
    final sink = to.openWrite(mode: FileMode.append);
    try {
      var n = from, flushed = from;
      return await _get(_phone(id, 'file'), {'a': ?asset, if (live) 'live': '1', 'f': ?rel}, from, (c) async {
        if (stop?.call() ?? false) throw const SocketException('stopped');
        sink.add(c);
        n += c.length;
        if (n - flushed > 4 * 1024 * 1024) {
          flushed = n;
          await sink.flush();
        }
        onBytes?.call(n);
      });
    } finally {
      await sink.close();
    }
  }

  Future<bool> _get(String path, Map<String, String> query, int from, FutureOr<void> Function(List<int> chunk) onData) async {
    final uri = Uri(scheme: secure ? 'https' : 'http', host: host, port: port, path: path, queryParameters: query.isEmpty ? null : query);
    final req = await _http.openUrl('GET', uri).timeout(const Duration(seconds: 20));
    if (deviceId != null) req.headers.set(LrProtocol.headerDeviceId, deviceId!);
    if (token != null) req.headers.set(LrProtocol.headerToken, token!);
    if (from > 0) req.headers.set(HttpHeaders.rangeHeader, 'bytes=$from-');
    final res = await req.close().timeout(const Duration(seconds: 30));
    if (res.statusCode == 416) {
      // All of it is here already.
      await res.drain<void>();
      return true;
    }
    if (res.statusCode == 404) {
      await res.drain<void>();
      return false;
    }
    if (res.statusCode != 200 && res.statusCode != 206 || (from > 0 && res.statusCode == 200)) {
      final text = await utf8.decoder.bind(res.timeout(const Duration(seconds: 20))).join();
      Map<String, dynamic> body = const {};
      try {
        body = jsonDecode(text) as Map<String, dynamic>;
      } catch (_) {}
      throw LrHttpException(res.statusCode, body);
    }
    await for (final c in res.timeout(const Duration(seconds: 30))) {
      await onData(c);
    }
    return true;
  }

  /// "Forget this PC": ask the PC to drop its trust in this phone.
  Future<void> unpair() async => _send('DELETE', LrProtocol.pathPair, timeout: const Duration(seconds: 3));

  /// Family group: who may see items this phone already sent.
  Future<void> setVisibility(List<String> assetIds, {required bool private}) async => _send(
        'POST',
        LrProtocol.pathVisibility,
        json: VisibilityRequest(assetIds: assetIds, private: private).toJson(),
      );

  /// Family group: everything this phone ever sent (photos, videos, files)
  /// visible to the family or "only me". Returns how many changed (older
  /// PCs: 0).
  Future<int> setVisibilityAll({required bool private}) async {
    final r = await _send(
      'POST',
      LrProtocol.pathVisibility,
      json: VisibilityRequest(assetIds: const [], private: private, all: true).toJson(),
    );
    return (r['updated'] as num?)?.toInt() ?? 0;
  }

  /// Assets of this phone deleted on the PC since [sinceMs].
  Future<ChangesResponse> changes(int sinceMs) async => ChangesResponse.fromJson(
      await _send('GET', LrProtocol.pathChanges, query: {'since': '$sinceMs'}, timeout: const Duration(seconds: 5)));

  /// "I'm here" ([online]) or "I'm leaving". Returns the other devices the
  /// PC sees online (older PCs: an empty list).
  /// [session] is new each time the app opens (or returns after leaving).
  /// [name] / [owner]: this phone's name and its person's name now (the PC
  /// shows a rename at once).
  Future<List<OnlineDevice>> presence({
    required bool online,
    String? session,
    String? name,
    String? owner,
    Duration timeout = const Duration(seconds: 5),
  }) async {
    try {
      return OnlineDevice.listFrom(await _send('POST', LrProtocol.pathPresence,
          json: {'online': online, 'session': ?session, 'name': ?name, 'owner': ?owner}, timeout: timeout));
    } on LrHttpException catch (e) {
      if (e.status == 404) return const [];
      rethrow;
    }
  }

  /// [file] (Word / Excel / PowerPoint) made into a PDF by the PC's Office:
  /// the PDF's bytes. Throws [LrHttpException] (409: no Office there).
  Future<List<int>> officeToPdf(File file, String name) async {
    final uri = Uri(scheme: secure ? 'https' : 'http', host: host, port: port, path: LrProtocol.pathOfficePdf, queryParameters: {'name': name});
    final req = await _http.openUrl('POST', uri).timeout(const Duration(seconds: 20));
    if (deviceId != null) req.headers.set(LrProtocol.headerDeviceId, deviceId!);
    if (token != null) req.headers.set(LrProtocol.headerToken, token!);
    req.headers.contentType = ContentType.binary;
    req.contentLength = await file.length();
    await req.addStream(file.openRead());
    final res = await req.close().timeout(const Duration(minutes: 4));
    final bytes = <int>[];
    await for (final c in res.timeout(const Duration(minutes: 4))) {
      bytes.addAll(c);
    }
    if (res.statusCode >= 400) {
      Map<String, dynamic> body = const {};
      try {
        body = jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
      } catch (_) {}
      throw LrHttpException(res.statusCode, body);
    }
    return bytes;
  }

  /// The words in a photo, read by the PC (beta.240). Throws
  /// [LrHttpException] (404: an older PC; 409: its Windows can't read).
  Future<String> readText(List<int> jpeg) async =>
      (await _send('POST', LrProtocol.pathOcr, bytes: jpeg, timeout: const Duration(seconds: 90)))['text'] as String? ?? '';

  /// Answers the PC's "take a photo for me": the photo, or how it stands.
  Future<void> snapped(String id, {List<int>? jpeg, bool open = false}) async => _send(
        'POST',
        '${LrProtocol.pathSnap}/${Uri.encodeComponent(id)}',
        bytes: jpeg,
        json: jpeg != null ? null : (open ? {'open': true} : {'no': true}),
        timeout: const Duration(seconds: 60),
      );

  /// How much this phone still has to back up to this PC (shown there).
  Future<void> backupStatus(int pending, int bytes) async {
    try {
      await _send('POST', LrProtocol.pathBackupStatus, json: {'pending': pending, 'bytes': bytes}, timeout: const Duration(seconds: 5));
    } on LrHttpException catch (e) {
      if (e.status != 404) rethrow; // an older PC
    }
  }

  /// Join ([family] true; waits up to 2 minutes for the PC's owner to agree)
  /// or leave the PC's family group. Returns the membership now.
  Future<bool> membership({required bool family}) async =>
      (await _send('POST', LrProtocol.pathMembership, json: {'family': family}, timeout: const Duration(minutes: 3)))['family'] ==
      true;

  /// Tap-to-pair: ask; the PC shows Allow / Deny.
  Future<PairApprovalState> requestApproval(DeviceInfo me, {String? seal}) async => PairApprovalState.fromJson(
      await _send('POST', LrProtocol.pathPairRequest, json: PairApprovalRequest(device: me, seal: seal).toJson()));

  /// [open]: this phone's random number, the first time (see [PairingNonce]).
  Future<PairApprovalState> approvalStatus(String requestId, {String? open}) async {
    try {
      return PairApprovalState.fromJson(
          await _send('GET', '${LrProtocol.pathPairRequest}/${Uri.encodeComponent(requestId)}',
              query: open == null ? null : {'open': open},
              timeout: const Duration(seconds: 5)));
    } on LrHttpException catch (e) {
      if (e.status == 404) return PairApprovalState(requestId: requestId, status: PairApprovalStatus.expired);
      rethrow;
    }
  }

  /// HTTPS only: trade the token of a pairing made before encryption for a
  /// new one (the PC then refuses plain HTTP from this phone).
  Future<String> upgrade() async =>
      (await _send('POST', LrProtocol.pathUpgrade, json: const <String, dynamic>{}))['token'] as String;

  /// May wait while the PC asks its user to accept (auto-receive off).
  Future<SessionResponse> createSession(SessionRequest request) async => SessionResponse.fromJson(
      await _send('POST', LrProtocol.pathSessions, json: request.toJson(), timeout: const Duration(minutes: 3)));

  Future<int> status(String sessionId, String fileId) async {
    final j = await _send('GET', LrProtocol.filePath(sessionId, fileId));
    return (j['offset'] as num).toInt();
  }

  /// Uploads one chunk; returns the server's new offset.
  Future<int> putChunk(String sessionId, String fileId, int offset, int total, List<int> chunk) async {
    final j = await _send(
      'PUT',
      LrProtocol.filePath(sessionId, fileId),
      bytes: chunk,
      query: {'offset': '$offset', 'total': '$total'},
      timeout: const Duration(minutes: 2),
    );
    return (j['offset'] as num).toInt();
  }

  /// Safe cleanup: the PC re-hashes each file it holds for these assets.
  Future<VerifyResponse> verify(List<String> assetIds) async => VerifyResponse.fromJson(await _send(
        'POST',
        LrProtocol.pathVerify,
        json: VerifyRequest(assetIds: assetIds).toJson(),
        timeout: const Duration(minutes: 5),
      ));

  /// The desktop re-hashes the whole file here, so allow time for big videos.
  Future<CompleteResponse> complete(String sessionId, String fileId, CompleteRequest request) async =>
      CompleteResponse.fromJson(await _send(
        'POST',
        LrProtocol.completePath(sessionId, fileId),
        json: request.toJson(),
        timeout: const Duration(minutes: 5),
      ));
}

/// The PC answers with stable error codes; show them in the phone's language.
String serverErrorText(String code) => translator.has('err.$code') ? tr('err.$code') : code;
