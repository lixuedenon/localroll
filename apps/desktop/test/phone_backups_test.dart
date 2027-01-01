// apps/desktop/test/phone_backups_test.dart
//
// Whole phones (beta.252): kept on this PC, handed back to the same phone,
// and to another one only when allowed here.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:localroll_core/localroll_core.dart';
import 'package:localroll_desktop/server/phone_backups.dart';

import 'support/harness.dart';

void main() {
  late TestPc pc;
  late TestPhone old;
  const at = LrProtocol.pathPhones;

  List<int> pack({int contacts = 1}) => PhonePack(
        from: const DeviceInfo(id: 'phone1', name: 'Old', platform: 'ios'),
        atMs: 5,
        contacts: [for (var i = 0; i < contacts; i++) {'g': 'A$i'}],
        albums: const ['Trip'],
        photos: const {'A1': [1, 0]},
      ).pack();

  /// A file of the phone, into the folder the PC named.
  Future<void> file(TestPhone p, String rel, List<int> data) async {
    final o = FileOffer(
        id: 'x', assetId: 'folder:$rel', name: rel.split('/').last, kind: MediaKind.fromName(rel), createdMs: 9000, modifiedMs: 9000, size: data.length,
        private: true, target: LrProtocol.targetFiles, relPath: rel);
    final s = await p.client.createSession(SessionRequest(files: [o]));
    await p.client.putChunk(s.sessionId, 'x', 0, data.length, data);
    expect((await p.client.complete(s.sessionId, 'x', CompleteRequest(size: data.length, sha256: await sha(data)))).saved, isTrue);
  }

  Future<(int, List<int>)> bytes(TestPhone p, String id, Map<String, String> q, {int from = 0}) async {
    final c = lrHttpClient(pin: pc.tls.fingerprint);
    final rq = await c.openUrl('GET', Uri(scheme: 'https', host: '127.0.0.1', port: pc.port, path: '$at/$id/file', queryParameters: q));
    rq.headers.set(LrProtocol.headerDeviceId, p.id);
    rq.headers.set(LrProtocol.headerToken, p.token);
    if (from > 0) rq.headers.set('range', 'bytes=$from-');
    final r = await rq.close();
    final b = await r.fold<List<int>>([], (a, x) => a..addAll(x));
    c.close(force: true);
    return (r.statusCode, b);
  }

  setUp(() async {
    TestPc.free = 100 << 30;
    pc = await TestPc.start();
    old = await pc.pairPhone();
  });
  tearDown(() => pc.close());

  test('kept, listed, and back again: photos, moving part, files, the pack', () async {
    await old.upload('A1', bytesOf(3000), name: 'IMG_1.HEIC');
    await old.upload(liveCompanionId('A1'), bytesOf(2000, 3), name: 'IMG_1.MOV', kind: MediaKind.video);
    await old.upload('A2', bytesOf(1000, 4), name: 'MOV_2.MP4', kind: MediaKind.video, private: true);
    final (status, j) = await old.call('PUT', at, bytes: pack());
    expect(status, 200);
    final folder = j['folder'] as String;
    await file(old, '$folder/Papers/House/rent.pdf', bytesOf(400, 5));
    await file(old, '$folder/Papers/plan.jpg', bytesOf(300, 6));

    final l = (await old.call('GET', at)).$2['phones'] as List;
    final i = PhoneBackupInfo.fromJson(l.single as Map<String, dynamic>);
    expect((i.photos, i.videos, i.contacts, i.files, i.mediaBytes, i.fileBytes), (1, 1, 1, 2, 6000, 700));
    expect((l.single as Map)['mine'], isTrue);

    final items = (await old.call('GET', '$at/phone1/items')).$2;
    final media = [for (final x in items['media'] as List) PhoneBackupItem.fromJson(x as List)];
    final a1 = media.firstWhere((m) => m.assetId == 'A1');
    expect((a1.liveName, a1.liveSize, a1.sha256), ('IMG_1.MOV', 2000, await sha(bytesOf(3000))));
    expect({for (final f in items['files'] as List) (f as List)[0]}, {'Papers/House/rent.pdf', 'Papers/plan.jpg'});
    expect((await bytes(old, 'phone1', {'a': 'A1'})).$2, bytesOf(3000));
    final (code, rest) = await bytes(old, 'phone1', {'a': 'A1'}, from: 1000);
    expect(code, 206);
    expect(rest, bytesOf(3000).sublist(1000));
    expect((await bytes(old, 'phone1', {'a': 'A1', 'live': '1'})).$2, bytesOf(2000, 3));
    expect((await bytes(old, 'phone1', {'f': 'Papers/House/rent.pdf'})).$2, bytesOf(400, 5));
  });

  test('no way out of its folder', () async {
    final folder = (await old.call('PUT', at, bytes: pack())).$2['folder'] as String;
    await file(old, '$folder/a.pdf', bytesOf(10));
    for (final f in ['../a.pdf', '../../data/tls_key.pem', '/etc/passwd', r'..\x', 'C:/x', '', './a.pdf', 'a.pdf/']) {
      expect((await bytes(old, 'phone1', {'f': f})).$1, 404, reason: f);
    }
  });

  test('another phone: only when allowed here; removed again: not any more', () async {
    await old.upload('A1', bytesOf(3000), private: true);
    await old.call('PUT', at, bytes: pack());
    final fresh = await pc.pairPhone(id: 'new1', name: 'New', platform: 'android');
    for (final w in ['pack', 'items', 'file']) {
      expect((await fresh.call('GET', '$at/phone1/$w', query: {'a': 'A1'})).$1, 403, reason: w);
    }
    expect((await fresh.call('POST', '$at/phone1/taken', json: {'pairs': [['A1', 'N1']]})).$1, 403);

    final asks = pc.server.phones.asks;
    Future<Object?> ask(bool yes) async {
      final r = fresh.call('POST', '$at/phone1/ask');
      await eventually(() => asks.value.isNotEmpty);
      expect((asks.value.single.phoneName, asks.value.single.info.photos), ('New', 1));
      asks.value.single.answer.complete(yes);
      return (await r).$2['ok'];
    }

    expect(await ask(false), isFalse);
    expect((await fresh.call('GET', '$at/phone1/items')).$1, 403);
    expect(await ask(true), isTrue);
    expect((await fresh.call('GET', '$at/phone1/items')).$1, 200);
    expect((await bytes(fresh, 'phone1', {'a': 'A1'})).$2, bytesOf(3000));
    // Not the other way round.
    expect((await old.call('GET', '$at/new1/items')).$1, 403);

    // Its own now: recognised when this phone backs up.
    expect((await fresh.call('POST', '$at/phone1/taken', json: {'pairs': [['A1', 'N1'], ['nope', 'N2']]})).$2['noted'], 1);
    final s = await fresh.client.createSession(SessionRequest(files: [
      const FileOffer(id: 'f', assetId: 'N1', name: 'IMG_0001.JPG', kind: MediaKind.image, createdMs: 1, modifiedMs: 1, size: 3000),
    ]));
    expect(s.results['f']!.status, OfferStatus.duplicate);

    pc.server.phones.forget('new1');
    expect((await fresh.call('GET', '$at/phone1/pack')).$1, 403);
  });

  test('guests and computers: nothing; too old a connection: nothing', () async {
    await old.call('PUT', at, bytes: pack());
    pc.settings.trusted['phone1']!.familyMember = false;
    expect((await old.call('GET', at)).$1, 403);
    expect((await pc.call('GET', at, id: 'phone1', token: old.token, secure: false)).$1, 426);
  });

  test('a damaged pack is refused; the last ${PhoneBackups.keep} stay; a broken newest is passed over', () async {
    expect((await old.call('PUT', at, bytes: [1, 2, 3])).$1, greaterThanOrEqualTo(400));
    final f = <Object?>{};
    for (var n = 1; n <= 12; n++) {
      f.add((await old.call('PUT', at, bytes: pack(contacts: n))).$2['folder']);
    }
    expect(f.length, 1);
    final d = Directory('${pc.library.metaDir}/phones').listSync().single as Directory;
    final packs = [for (final x in d.listSync().whereType<File>()) if (x.path.endsWith('.gz')) x]..sort((a, b) => a.path.compareTo(b.path));
    expect(packs.length, PhoneBackups.keep);
    packs.last.writeAsBytesSync([0]);
    expect(PhonePack.unpack((await pc.server.phones.pack('phone1'))!).contacts.length, 11);
  });
}
