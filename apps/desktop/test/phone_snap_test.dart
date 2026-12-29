// apps/desktop/test/phone_snap_test.dart
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:localroll_core/localroll_core.dart';
import 'package:localroll_desktop/services/phone_snap.dart';
import 'package:localroll_desktop/services/settings.dart';

import 'support/harness.dart';

void main() {
  const token = 'phone-token-0123456789abcdefghijklmnopqrstuv';
  final jpeg = [0xFF, 0xD8, 0xFF, 0xE0, ...List.filled(500, 7), 0xFF, 0xD9];

  Future<(int, Map<String, dynamic>)> post(TestPc a, String path, {String id = 'phone', String t = token, List<int>? bytes, Object? json}) async {
    final h = lrHttpClient(pin: a.tls.fingerprint);
    try {
      final r = await h.postUrl(Uri.parse('https://127.0.0.1:${a.server.port}$path'));
      r.headers.set(LrProtocol.headerDeviceId, id);
      r.headers.set(LrProtocol.headerToken, t);
      r.headers.contentType = json != null ? ContentType.json : ContentType.binary;
      r.add(json != null ? utf8.encode(jsonEncode(json)) : bytes!);
      final res = await r.close();
      return (res.statusCode, jsonDecode(await utf8.decodeStream(res)) as Map<String, dynamic>);
    } finally {
      h.close(force: true);
    }
  }

  test('a photo asked for: told over the link, "open", the photo; only from that phone, only once (beta.240)', () async {
    final a = await TestPc.start();
    for (final id in ['phone', 'other', 'old']) {
      await a.settings.update((s) => s.trusted[id] = TrustedDevice(id: id, name: id, platform: 'ios', token: token, pairedMs: 1, secure: true));
    }
    final got = <LiveMessage>[];
    LiveLink link(String id, {bool snaps = true}) => LiveLink(deviceId: id, onMessage: got.add, onConnected: (_) {})
      ..extraQuery = (() => {if (snaps) 'snap': '1'})
      ..target = () async => LiveTarget(host: '127.0.0.1', port: a.server.port, token: token, secure: true, pin: a.tls.fingerprint);
    final p = link('phone')..start(), old = link('old', snaps: false)..start();
    try {
      for (var i = 0; i < 100 && !(p.connected && old.connected && a.server.canSnap('phone')); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 30));
      }
      expect((a.server.canSnap('phone'), a.server.canSnap('old'), a.server.canSnap('other')), (true, false, false));
      expect(a.server.askSnap('old', use: 'app'), isNull);

      var open = 0;
      final w = a.server.askSnap('phone', use: 'app', app: 'Word', onOpen: () => open++)!;
      for (var i = 0; i < 100 && !got.any((m) => m.type == 'snap'); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      final m = got.lastWhere((m) => m.type == 'snap');
      expect((m.id, m.json['use'], m.json['app']), (w.id, 'app', 'Word'));

      final path = '${LrProtocol.pathSnap}/${w.id}';
      expect((await post(a, path, id: 'other', bytes: jpeg)).$1, 404);
      expect((await post(a, path, json: {'open': true})).$1, 200);
      expect(open, 1);
      expect((await post(a, path, bytes: [1, 2, 3, 4, 5, 6])).$1, 400, reason: 'not a photo');
      expect((await post(a, path, bytes: jpeg)).$1, 200);
      expect(await w.photo.future, jpeg);
      expect((await post(a, path, bytes: jpeg)).$1, 404);

      // "No", and called off here.
      final no = a.server.askSnap('phone', use: 'pdf')!;
      await post(a, '${LrProtocol.pathSnap}/${no.id}', json: {'no': true});
      expect(await no.photo.future, isNull);
      final off = a.server.askSnap('phone', use: 'pdf')!;
      a.server.dropSnap(off);
      expect(await off.photo.future, isNull);
      for (var i = 0; i < 100 && !got.any((m) => m.type == 'snapover'); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(got.lastWhere((m) => m.type == 'snapover').id, off.id);
    } finally {
      await p.stop();
      await old.stop();
      await a.close();
    }
  });

  test('words in a phone\'s photo: read here, the photo not kept (beta.240)', () async {
    final a = await TestPc.start();
    await a.settings.update((s) => s.trusted['phone'] = TrustedDevice(id: 'phone', name: 'P', platform: 'android', token: token, pairedMs: 1, secure: true));
    try {
      expect((await post(a, LrProtocol.pathOcr, bytes: jpeg)).$1, 409, reason: 'nothing to read with');
      String? at;
      a.server.readPicture = (p) async {
        at = p;
        expect(File(p).readAsBytesSync(), jpeg);
        return '停水通知';
      };
      final r = await post(a, LrProtocol.pathOcr, bytes: jpeg);
      expect((r.$1, r.$2['text']), (200, '停水通知'));
      expect(File(at!).existsSync(), isFalse);
      expect((await post(a, LrProtocol.pathOcr, bytes: [1, 2, 3])).$1, 400);
      expect((await post(a, LrProtocol.pathOcr, id: 'stranger', bytes: jpeg)).$1, 401);
    } finally {
      await a.close();
    }
  });

  test('a program\'s everyday name', () {
    expect(PhoneSnap.programName('WINWORD.EXE', 'Microsoft Word'), 'Word');
    expect(PhoneSnap.programName('notepad.exe', 'Notepad'), 'Notepad');
    expect(PhoneSnap.programName('odd.exe', ''), 'odd');
  });
}
