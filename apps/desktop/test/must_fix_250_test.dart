// apps/desktop/test/must_fix_250_test.dart
//
// The PC's side of the eleven things put right in beta.250.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:localroll_core/localroll_core.dart';
import 'package:localroll_desktop/services/library_index.dart';
import 'package:localroll_desktop/services/local_word.dart';
import 'package:localroll_desktop/services/settings.dart';

import 'support/harness.dart';

MediaItem item(int n) => MediaItem(
      relPath: '2026/12/p$n.jpg',
      name: 'p$n.jpg',
      size: 10,
      kind: MediaKind.image,
      captureMs: 1000 + n,
      receivedMs: 1000 + n,
      sha256: 'sha$n',
      deviceId: 'phone',
      assetId: 'A$n',
    );

void main() {
  group('library list', () {
    late Directory tmp;
    late String root;
    late File state;
    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('lr_250');
      root = '${tmp.path}/Library';
      state = File('${tmp.path}/state.json');
    });
    tearDown(() async => tmp.delete(recursive: true).then((_) {}, onError: (_) {}));

    Future<void> put(LibraryIndex lib, int n) async {
      final f = File('$root/2026/12/p$n.jpg');
      await f.parent.create(recursive: true);
      await f.writeAsBytes(List.filled(10, n));
      await lib.add(item(n));
    }

    test('power cut in the middle of a long backup: nothing of it is forgotten', () async {
      final lib = LibraryIndex(root, stateFile: state);
      await lib.load();
      for (var n = 0; n < 12; n++) {
        await put(lib, n);
      }
      await lib.addAlias(lib.findByAsset('phone', 'A3')!, 'phone2', 'B3');
      // As the disk is this moment (nothing was quiet yet).
      final cut = Directory('${tmp.path}/cut');
      await Process.run('cp', ['-r', root, cut.path]);
      // … its last line written half.
      final log = cut.listSync(recursive: true).whereType<File>().firstWhere((f) => f.path.contains('arrived-'));
      await log.writeAsString('{"a":{"relPath":"2026/12/p99', mode: FileMode.append);
      final state2 = File('${tmp.path}/state2.json');
      final after = LibraryIndex(cut.path, stateFile: state2);
      await after.load();
      expect(after.items.length, 12);
      expect(after.findByAsset('phone', 'A7')?.sha256, 'sha7');
      expect(after.findByAsset('phone2', 'B3')?.relPath, '2026/12/p3.jpg');
      expect([for (final i in after.items) i.captureMs], [for (var n = 11; n >= 0; n--) 1000 + n]);
      await after.flush();
      after.dispose();
      lib.dispose();
    });

    test('quiet: the whole list is saved and the small files go; read again it is the same', () async {
      final lib = LibraryIndex(root, stateFile: state);
      await lib.load();
      for (var n = 0; n < 5; n++) {
        await put(lib, n);
      }
      await eventually(() => !Directory('$root/.localroll').listSync().any((f) => f.path.contains('arrived-')));
      final j = jsonDecode(await File('$root/.localroll/index.json').readAsString()) as Map;
      expect((j['items'] as List).length, 5);
      await put(lib, 5);
      await lib.flush();
      lib.dispose();
      final again = LibraryIndex(root, stateFile: state);
      await again.load();
      expect(again.items.length, 6);
      again.dispose();
    });

    test('a change of another kind is saved while photos keep coming', () async {
      final lib = LibraryIndex(root, stateFile: state);
      await lib.load();
      await put(lib, 0);
      await lib.flush();
      lib.setPrivate(lib.items, true);
      var saved = false;
      for (var n = 1; n < 60 && !saved; n++) {
        await put(lib, n);
        await Future<void>.delayed(const Duration(milliseconds: 250));
        saved = (await File('$root/.localroll/index.json').readAsString()).contains('"private":true');
      }
      expect(saved, isTrue);
      lib.dispose();
    }, timeout: const Timeout(Duration(minutes: 1)));
  });

  group('server', () {
    late TestPc pc;
    setUp(() async => pc = await TestPc.start());
    tearDown(() async => pc.close());

    Future<CompleteResponse> fresh(TestPhone p, String asset, List<int> data, {int modified = 9, String name = 'IMG_0001.JPG'}) async {
      final o = FileOffer(id: 'f', assetId: asset, name: name, kind: MediaKind.image, createdMs: 1700000000000, modifiedMs: modified, size: data.length, fresh: true);
      final s = await p.client.createSession(SessionRequest(files: [o]));
      expect(s.results['f']!.status, OfferStatus.ready);
      await p.client.putChunk(s.sessionId, 'f', 0, data.length, data);
      return p.client.complete(s.sessionId, 'f', CompleteRequest(size: data.length, sha256: await sha(data)));
    }

    Future<VerifiedAsset> verify(TestPhone p) async {
      final (st, j) = await p.call('POST', LrProtocol.pathVerify, json: const VerifyRequest(assetIds: ['A']).toJson());
      expect(st, 200);
      return VerifyResponse.fromJson(j).items.single;
    }

    test('edited after the backup: both versions kept, the newer one is what counts', () async {
      final p = await pc.pairPhone();
      final a = bytesOf(5000), b = bytesOf(6000, 7);
      await p.upload('A', a);
      await fresh(p, 'A', b);
      expect({for (final i in pc.library.items) i.name}, {'IMG_0001.JPG', 'IMG_E0001.JPG'});
      var v = await verify(p);
      expect((v.ok, v.sha256), (true, await sha(b)));
      expect(v.receivedMs, isNotNull);
      // Back to the original: that one counts again, no third file.
      await fresh(p, 'A', a, modified: 10);
      expect(pc.library.items.length, 2);
      v = await verify(p);
      expect(v.sha256, await sha(a));
      expect(await File(pc.abs(pc.library.findByAsset('phone1', 'A')!.relPath)).readAsBytes(), a);
    });

    test('an empty file arrives, as a file', () async {
      final other = await pc.pairPhone(id: 'pc2', platform: 'windows');
      final o = FileOffer(id: 'f', assetId: 'file:x', name: 'empty.log', kind: MediaKind.other, createdMs: 1, modifiedMs: 1, size: 0, target: LrProtocol.targetFiles, relPath: 'Folder/empty.log');
      final s = await other.client.createSession(SessionRequest(files: [o]));
      final done = CompleteRequest(size: 0, sha256: await sha(const []));
      expect((await other.client.complete(s.sessionId, 'f', done)).saved, isTrue);
      final made = Directory(pc.library.rootPath).listSync(recursive: true).whereType<File>().where((f) => f.path.endsWith('empty.log')).toList();
      expect(made.length, 1);
      expect(made.single.lengthSync(), 0);
      // The answer lost: asked again, still one.
      expect((await other.client.complete(s.sessionId, 'f', done)).saved, isTrue);
      expect((await other.client.createSession(SessionRequest(files: [o]))).results['f']!.status, OfferStatus.duplicate);
    });

    test('removed: its link closes, what it was sending stops, nothing it was allowed stays', () async {
      final p = await pc.pairPhone();
      final other = await pc.pairPhone(id: 'phone2');
      final live = await p.live(), live2 = await other.live();
      await eventually(() => live.messages.isNotEmpty && live2.messages.isNotEmpty);
      final gone = <String>[];
      pc.server.onRemoved = gone.add;
      final o = FileOffer(id: 'f', assetId: 'V', name: 'v.mp4', kind: MediaKind.video, createdMs: 1, modifiedMs: 1, size: 100000);
      final s = await p.client.createSession(SessionRequest(files: [o]));
      await p.client.putChunk(s.sessionId, 'f', 0, 100000, bytesOf(5000));
      await pc.settings.update((x) => x.trusted.remove('phone1')); // any of the six places
      await eventually(() => live.ws.closeCode != null);
      expect(gone, ['phone1']);
      expect(pc.server.isOnline('phone1'), isFalse);
      await eventually(() => live2.messages.any((m) => m.type == 'down'));
      await expectLater(p.client.putChunk(s.sessionId, 'f', 5000, 100000, bytesOf(5000)), throwsA(isA<LrHttpError>()));
      // Paired anew with the same id: another device as far as rights go.
      gone.clear();
      await pc.pairPhone(id: 'phone2');
      expect(gone, ['phone2']);
      await live2.close();
    });

    Future<TestPhone> friend() async {
      final f = await pc.pairPhone(id: 'friend', name: 'Friend', platform: 'windows');
      await pc.settings.update((s) {
        s.trusted['friend'] = TrustedDevice(
            id: 'friend', name: 'My name for it', platform: 'windows', token: f.token, pairedMs: s.trusted['friend']!.pairedMs, secure: true, familyMember: false, access: LibraryAccess.none, remote: true);
      });
      return f;
    }

    test("a friend's PC hears nothing of this home, and cannot rename itself", () async {
      final home = await pc.pairPhone(name: 'Home iPhone');
      final hl = await home.live();
      final f = await friend();
      final l = await f.live();
      await eventually(() => l.messages.any((m) => m.type == 'hello'));
      expect(jsonEncode([for (final m in l.messages) m.json]), isNot(contains('Home iPhone')));
      final (st, body) = await f.call('POST', LrProtocol.pathPresence, json: {'online': true, 'name': 'My laptop', 'owner': 'Xue'});
      expect(st, 200);
      expect(body['online'], isEmpty);
      expect(pc.settings.trusted['friend']!.name, 'My name for it');
      await hl.close();
      final again = await home.live(session: 's2');
      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect([for (final m in l.messages) m.type], isNot(contains('up')));
      for (final path in [LrProtocol.pathClipboard, LrProtocol.pathLibrary, LrProtocol.pathChanges]) {
        expect((await f.call('GET', path)).$1, 403);
      }
      await again.close();
      await l.close();
    });

    test('a guest cannot read the clipboard; its text is shown as from a guest', () async {
      final p = await pc.pairPhone();
      await pc.server.setFamily('phone1', false);
      final (st, body) = await p.call('GET', LrProtocol.pathClipboard);
      expect((st, body['error']), (403, 'clipboard_closed'));
      await p.client.sendText('hello');
      expect(pc.server.hub.texts.single.guest, isTrue);
    });

    test('symbols: both numbers count; an older version is refused; a wrong opening too', () async {
      final c = LrClient(host: '127.0.0.1', port: pc.port, secure: true, pin: pc.tls.fingerprint);
      const me = DeviceInfo(id: 'new', name: 'New', platform: 'ios');
      final old = <String>[];
      pc.server.onOldPairing = old.add;
      await expectLater(c.requestApproval(me), throwsA(isA<LrHttpError>().having((e) => e.status, 'status', 426)));
      expect(old, ['New']);

      final n = PairingNonce.make();
      final st = await c.requestApproval(me, seal: PairingNonce.seal(n));
      expect(pc.server.pairRequests.value, isEmpty, reason: 'nothing to show before the seal is open');
      await c.approvalStatus(st.requestId, open: n);
      final p = pc.server.pairRequests.value.single;
      expect(p.emoji, pairingEmoji(st.requestId, fingerprint: pc.tls.fingerprint, asking: n, asked: st.nonce!));

      final st2 = await c.requestApproval(me, seal: PairingNonce.seal(n));
      expect(st2.nonce, isNot(st.nonce));
      await expectLater(c.approvalStatus(st2.requestId, open: PairingNonce.make()), throwsA(isA<LrHttpError>()));
      expect((await c.approvalStatus(st2.requestId)).status, PairApprovalStatus.expired);

      await pc.server.answerPair(p, allow: true);
      expect((await c.approvalStatus(st.requestId)).token, isNotNull);
      c.close();
    });

    test('"open this file": only with the word of this start, never from a web page', () async {
      pc.server.localWord = 'w' * 40;
      final opened = <String>[];
      pc.server.onOpenRequested = opened.addAll;
      Future<int> ask({String? word, String? origin, String path = LrProtocol.pathLocalOpen}) async {
        final http = HttpClient();
        final r = await http.post('127.0.0.1', pc.port, path);
        if (word != null) r.headers.set(LocalWord.header, word);
        if (origin != null) r.headers.set('origin', origin);
        r.headers.contentType = ContentType.json;
        r.write(jsonEncode({'paths': ['C:/a.mp4']}));
        final res = await r.close();
        await res.drain<void>();
        http.close();
        return res.statusCode;
      }

      expect(await ask(), 403);
      expect(await ask(word: 'x'), 403);
      expect(await ask(word: 'w' * 40, origin: 'https://evil.example'), 403);
      expect(await ask(path: LrProtocol.pathLocalShow), 403);
      expect(opened, isEmpty);
      expect(await ask(word: 'w' * 40), 200);
      expect(opened, ['C:/a.mp4']);
    });
  });
}
