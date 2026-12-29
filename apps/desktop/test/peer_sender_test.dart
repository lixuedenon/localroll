// apps/desktop/test/peer_sender_test.dart
//
// PC → PC sending end to end: the sender of one test PC sends real files to
// the receiver of another, over pinned HTTPS on this machine.
// The first test makes two TLS keys (pure Dart RSA, slow on a busy CI
// machine): more time than the default 30 s.
@Timeout(Duration(minutes: 3))
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:localroll_core/localroll_core.dart';
import 'package:localroll_desktop/server/transfer_server.dart';
import 'package:localroll_desktop/services/backup_vault.dart';
import 'package:localroll_desktop/services/peers.dart';
import 'package:localroll_desktop/services/receive_hub.dart';
import 'package:localroll_desktop/services/settings.dart';

import 'support/harness.dart';

void main() {
  late TestPc a;
  late TestPc b;
  late PeerSender sender;
  late PeerPc bAsSeenByA;
  late Directory src;

  setUp(() async {
    TestPc.free = 100 * 1024 * 1024 * 1024;
    a = await TestPc.start();
    b = await TestPc.start();
    // Paired as "Allow" would do it: B trusts A's token, A pins B's certificate.
    const token = 'token-a-at-b-0123456789abcdefghijklmnop';
    await b.settings.update((s) => s.trusted[a.settings.deviceId] = TrustedDevice(
          id: a.settings.deviceId,
          name: 'PC A',
          platform: 'windows',
          token: token,
          pairedMs: 1,
          secure: true,
        ));
    bAsSeenByA = PeerPc(
      id: b.settings.deviceId,
      name: 'PC B',
      hosts: const ['127.0.0.1'],
      port: b.port,
      token: token,
      pairedMs: 1,
      fingerprint: b.tls.fingerprint,
    );
    await a.settings.update((s) => s.peers[bAsSeenByA.id] = bAsSeenByA);
    sender = PeerSender(settings: a.settings, peers: PeerDirectory(settings: a.settings, server: a.server));
    src = await Directory.systemTemp.createTemp('lr_send_src');
  });

  tearDown(() async {
    sender.dispose();
    await a.close();
    await b.close();
    try {
      await src.delete(recursive: true);
    } catch (_) {}
  });

  Future<File> make(String rel, List<int> data) async {
    final f = File('${src.path}${Platform.pathSeparator}${rel.replaceAll('/', Platform.pathSeparator)}');
    await f.parent.create(recursive: true);
    await f.writeAsBytes(data);
    return f;
  }

  Future<SendJob> run(List<SendFile> files) async {
    final j = sender.add(bAsSeenByA, files, 'test');
    await eventually(() => j.over, within: const Duration(seconds: 30));
    return j;
  }

  test('files, a document and a folder arrive where they belong', () async {
    final photo = await make('beach.jpg', bytesOf(200 * 1024, 1));
    final doc = await make('notes.pdf', [...'%PDF-1.4'.codeUnits, ...bytesOf(5000, 2)]);
    final inFolder = await make('Trip/day1/map.zip', bytesOf(3000, 3));
    final j = await run([
      SendFile.plain(photo, 'beach.jpg', toLibrary: true)!,
      SendFile.plain(doc, 'notes.pdf')!,
      SendFile.plain(inFolder, 'Trip/day1/map.zip')!,
    ]);
    expect(j.state, SendJobState.done, reason: j.error);
    expect(j.sentFiles, 3);

    // The photo is in B's library…
    expect(b.library.items.where((i) => i.name == 'beach.jpg'), hasLength(1));
    // …the document and the folder are beside it, not in the library view.
    final all = Directory(b.library.rootPath).listSync(recursive: true).whereType<File>().map((f) => f.path).toList();
    expect(all.where((p) => p.endsWith('notes.pdf')), hasLength(1));
    final map = all.where((p) => p.endsWith('map.zip')).single;
    expect(map.replaceAll('\\', '/'), contains('/Trip/day1/map.zip'));
    expect(await File(map).readAsBytes(), await inFolder.readAsBytes());
  });

  test('sending the same again: skipped, nothing doubled', () async {
    final f = await make('a.jpg', bytesOf(1000));
    final first = await run([SendFile.plain(f, 'a.jpg', toLibrary: true)!]);
    expect(first.state, SendJobState.done);
    final again = await run([SendFile.plain(f, 'a.jpg', toLibrary: true)!]);
    expect(again.state, SendJobState.done);
    expect(again.skippedFiles, 1);
    expect(b.library.items, hasLength(1));
  });

  test('a big file goes in several chunks and arrives intact', () async {
    final data = bytesOf(LrProtocol.chunkSize * 2 + 12345, 5);
    final f = await make('video.mp4', data);
    // Progress moves within a chunk too (beta.219), never past the end.
    final seen = <int>{};
    void look() => seen.addAll(sender.jobs.map((j) => j.sentBytes));
    sender.addListener(look);
    final j = await run([SendFile.plain(f, 'video.mp4', toLibrary: true)!]);
    sender.removeListener(look);
    expect(j.state, SendJobState.done, reason: j.error);
    expect(seen.where((n) => n > data.length), isEmpty);
    expect(j.sentBytes, data.length);
    final item = b.library.items.single;
    expect(await File(b.library.absPath(item)).readAsBytes(), data);
  });

  test('the receiving PC shows the whole transfer, as far as the sender says (beta.234)', () async {
    final files = [
      for (var i = 0; i < 3; i++) SendFile.plain(await make('Trip/$i.bin', bytesOf(LrProtocol.chunkSize + 1000 * i, 20 + i)), 'Trip/$i.bin')!,
    ];
    final all = files.fold<int>(0, (n, f) => n + f.size);
    final seen = <(String, int, int, int)>{};
    var most = 0;
    void look() {
      for (final j in b.server.hub.jobs) {
        seen.add((j.title, j.files, j.bytes, j.done));
        if (j.sent > most) most = j.sent;
      }
    }

    b.server.hub.addListener(look);
    final j = sender.add(bAsSeenByA, files, 'Trip');
    await eventually(() => j.over, within: const Duration(seconds: 60));
    b.server.hub.removeListener(look);
    expect(j.state, SendJobState.done, reason: j.error);
    expect(seen.map((x) => (x.$1, x.$2, x.$3)).toSet(), {('Trip', 3, all)});
    expect(seen.map((x) => x.$4).reduce((x, y) => x > y ? x : y), 2, reason: 'two were done while the third came');
    expect(most, greaterThan(all ~/ 2));
    expect(most, lessThanOrEqualTo(all));
    // Over: gone soon.
    await eventually(() => b.server.hub.jobs.isEmpty, within: const Duration(seconds: 5));
  });

  test('how is your way to the router? answered to an own PC only (beta.234)', () async {
    final c = LrClient(host: '127.0.0.1', port: b.port, deviceId: a.settings.deviceId, token: 'token-a-at-b-0123456789abcdefghijklmnop', secure: true, pin: b.tls.fingerprint);
    final own = b.settings.trusted[a.settings.deviceId]!;
    try {
      final r = await c.way();
      expect(r['asked'], isA<int>(), reason: '${own.name}: $r');
    } on LrHttpError catch (e) {
      expect(e.code, 'not_allowed');
    }
    c.close();
  });

  test('B is short of space: the job fails with "disk_full", nothing half-sent', () async {
    TestPc.free = 300 * 1024 * 1024;
    final f = await make('big.bin', bytesOf(1000));
    // Pretend it is big: B only looks at the announced size.
    final big = SendFile(
      path: f.path,
      name: 'big.mov',
      assetId: 'file:big',
      kind: MediaKind.video,
      createdMs: 1,
      modifiedMs: 1,
      size: 200 * 1024 * 1024,
    );
    final j = await run([big]);
    expect(j.state, SendJobState.failed);
    expect(j.error, 'disk_full');
    expect(b.library.items, isEmpty);
  });

  test('B declines with a reason: A shows it', () async {
    await b.server.setFamily(a.settings.deviceId, false);
    void listen() {
      for (final x in b.server.incomingAsks.value) {
        b.server.answerIncoming(x, const AskAnswer(accept: false, reason: 'Busy'));
      }
    }

    b.server.incomingAsks.addListener(listen);
    final f = await make('a.jpg', bytesOf(100));
    final j = await run([SendFile.plain(f, 'a.jpg', toLibrary: true)!]);
    b.server.incomingAsks.removeListener(listen);
    expect(j.state, SendJobState.failed);
    expect(j.error, 'declined');
    expect(j.reason, 'Busy');
  });

  test('B shows a different certificate: A refuses to send', () async {
    await a.settings.update((s) => s.peers[bAsSeenByA.id]!.fingerprint = 'ab' * 32);
    final f = await make('a.jpg', bytesOf(100));
    final j = await run([SendFile.plain(f, 'a.jpg', toLibrary: true)!]);
    expect(j.state, SendJobState.failed);
    expect(j.error, 'cert_changed');
    expect(b.library.items, isEmpty);
  });

  test('a file changed after it was chosen: reported, not sent wrong', () async {
    final f = await make('a.jpg', bytesOf(100));
    final sf = SendFile.plain(f, 'a.jpg', toLibrary: true)!;
    await f.writeAsBytes(bytesOf(150));
    final j = await run([sf]);
    expect(j.failedFiles, 1);
    expect(j.error, 'file_changed');
    expect(b.library.items, isEmpty);
  });

  group('a file that is not there when its turn comes', () {
    setUp(() => PeerSender.retryLost = const Duration(milliseconds: 600));
    tearDown(() => PeerSender.retryLost = const Duration(seconds: 3));

    test('back a moment later: goes; renamed: goes under its name now; gone: said by name', () async {
      final sep = Platform.pathSeparator;
      final ok = await make('trip/ok.txt', bytesOf(100, 1));
      final back = await make('trip/back.txt', bytesOf(200, 2));
      final old = await make('trip/old.txt', bytesOf(300, 3));
      final gone = await make('trip/gone.txt', bytesOf(400, 4));
      final files = [for (final f in [ok, back, old, gone]) SendFile.plain(f, 'trip/${f.path.split(sep).last}')!];
      final data = await back.readAsBytes();
      final time = back.lastModifiedSync();
      await back.delete();
      await old.rename('${old.parent.path}${sep}new.txt');
      await gone.delete();
      final going = run(files);
      await Future<void>.delayed(const Duration(milliseconds: 900));
      await back.writeAsBytes(data);
      await back.setLastModified(time);
      final j = await going;
      expect(j.state, SendJobState.failed);
      expect(j.sentFiles, 3);
      expect(j.arrivedBytes, 600);
      expect(j.failedFiles, 1);
      expect(j.failures.single.file.relPath, 'trip/gone.txt');
      expect(j.failures.single.code, 'file_missing');
      Future<List<String>> there() async => [
            await for (final e in Directory(b.library.rootPath).list(recursive: true))
              if (e is File && e.path.contains('${sep}trip$sep')) e.path.split(sep).last,
          ]..sort();
      expect(await there(), ['back.txt', 'new.txt', 'ok.txt']);

      // Put back by the user: only that one goes.
      await gone.writeAsBytes(bytesOf(450, 4));
      final again = await sender.resendFailed(j, 'gone.txt');
      await eventually(() => again.over, within: const Duration(seconds: 30));
      expect(again.state, SendJobState.done);
      expect(again.files, hasLength(1));
      expect(again.arrivedBytes, 450);
      expect(await there(), ['back.txt', 'gone.txt', 'new.txt', 'ok.txt']);
    });

    test('Windows: in use by another program: goes when it is let go, the others do not wait', () async {
      final busy = await make('busy.txt', bytesOf(200, 5));
      final free = await make('free.txt', bytesOf(100, 6));
      final files = [SendFile.plain(busy, 'x/busy.txt')!, SendFile.plain(free, 'x/free.txt')!];
      final hold = await Process.start('powershell', ['-NoProfile', '-Command', "\$f=[IO.File]::Open('${busy.path}','Open','ReadWrite','None'); 'held'; Start-Sleep 60"]);
      await hold.stdout.first;
      final going = run(files);
      await Future<void>.delayed(const Duration(milliseconds: 900));
      hold.kill();
      final j = await going;
      expect(j.state, SendJobState.done, reason: '${j.failures}');
      expect(j.sentFiles, 2);
    }, skip: !Platform.isWindows);
  });

  test('B offline: waits (kept across restarts), then goes when B is online', () async {
    var online = false;
    sender.isOnline = (_) => online;
    final f = await make('wait.jpg', bytesOf(300, 4));
    final gone = await make('gone.jpg', bytesOf(300, 5));
    final j = sender.add(bAsSeenByA, [SendFile.plain(f, 'wait.jpg', toLibrary: true)!, SendFile.plain(gone, 'gone.jpg', toLibrary: true)!], 'later');
    expect(j.state, SendJobState.held);
    expect(sender.busy, isFalse); // background reading isn't held up by it
    // LocalRoll closed and opened again: still waiting.
    await eventually(() => File('${a.settings.dataDir.path}${Platform.pathSeparator}send_waiting.json').existsSync());
    final again = PeerSender(settings: a.settings, peers: PeerDirectory(settings: a.settings, server: a.server))
      ..isOnline = (_) => online;
    await again.loadHeld();
    expect(again.jobs.single.state, SendJobState.held);
    expect(again.jobs.single.files, hasLength(2));
    sender.cancel(j);
    // Deleted meanwhile: left out, said so.
    await gone.delete();
    online = true;
    again.online(bAsSeenByA.id);
    final k = again.jobs.single;
    await eventually(() => k.over, within: const Duration(seconds: 30));
    expect(k.state, SendJobState.done, reason: k.error);
    expect(k.sentFiles, 1);
    expect(k.goneFiles, 1);
    expect(b.library.items.single.name, 'wait.jpg');
    again.dispose();
  });

  // ------------------------------------------- beta.229: big folders

  String partOf(SendFile f) => '${b.library.incomingDir}${Platform.pathSeparator}'
      '${shortKey('${a.settings.deviceId}|${f.assetId}|${f.modifiedMs}')}.part';

  test('the receiving PC was restarted: what arrived is not sent again', () async {
    final files = [
      for (var i = 0; i < 3; i++) SendFile.plain(await make('Trip/$i.bin', bytesOf(5000 + i, i)), 'Trip/$i.bin')!,
    ];
    expect((await run(files)).sentFiles, 3);
    await b.server.stop();
    final again = TransferServer(
        settings: b.settings, library: b.library, hub: ReceiveHub(), tls: b.tls, freeSpace: (_) async => TestPc.free);
    await again.start();
    addTearDown(() async {
      await again.stop();
      again.dispose();
    });
    final seen = PeerPc(
        id: bAsSeenByA.id, name: 'PC B', hosts: const ['127.0.0.1'], port: again.port, token: bAsSeenByA.token, pairedMs: 1, fingerprint: b.tls.fingerprint);
    await a.settings.update((s) => s.peers[seen.id] = seen);
    final j = sender.add(seen, files, 'test');
    await eventually(() => j.over, within: const Duration(seconds: 30));
    expect(j.state, SendJobState.done, reason: j.error);
    expect(j.skippedFiles, 3);
    final all = Directory(b.library.rootPath).listSync(recursive: true).whereType<File>().where((f) => f.path.contains('Trip'));
    expect(all, hasLength(3));
  });

  test('many small files, some with the same name: all arrive, each as it is', () async {
    final files = <SendFile>[];
    final want = <String>[];
    for (var i = 0; i < 40; i++) {
      final data = bytesOf(20000 + i * 37, i);
      want.add('${data.length}');
      // The same name from different folders, into the library.
      files.add(SendFile.plain(await make('d$i/IMG_0001.jpg', data), 'IMG_0001.jpg', toLibrary: true)!);
    }
    final j = await run(files);
    expect(j.state, SendJobState.done, reason: j.error);
    expect(j.sentFiles, 40);
    expect(j.sentBytes, j.totalBytes);
    final got = [for (final i in b.library.items) '${File(b.library.absPath(i)).lengthSync()}'];
    expect(got.toSet(), want.toSet());
    expect(got, hasLength(40));
  });

  test('what was there from before is damaged: sent again by itself', () async {
    final data = bytesOf(900 * 1024, 7);
    final f = SendFile.plain(await make('film.bin', data), 'film.bin')!;
    final part = File(partOf(f));
    await part.parent.create(recursive: true);
    await part.writeAsBytes(List.filled(300 * 1024, 0));
    final j = await run([f]);
    expect(j.state, SendJobState.done, reason: j.error);
    expect(j.sentFiles, 1);
    expect(j.sentBytes, data.length);
    final got = Directory(b.library.rootPath).listSync(recursive: true).whereType<File>().where((x) => x.path.endsWith('film.bin'));
    expect(await got.single.readAsBytes(), data);
  });

  test('the line is cut again and again: goes on, arrives as it is', () async {
    // Between the two PCs: cuts everything after each 9 MB.
    var through = 0, cuts = 0;
    final open = <Socket>{};
    final proxy = await ServerSocket.bind('127.0.0.1', 0);
    proxy.listen((s) async {
      final Socket t;
      try {
        t = await Socket.connect('127.0.0.1', b.port);
      } catch (_) {
        return s.destroy();
      }
      open.addAll([s, t]);
      s.done.ignore();
      t.done.ignore();
      s.listen((d) {
        through += d.length;
        if (through > 9 * 1024 * 1024 && cuts < 3) {
          through = 0;
          cuts++;
          for (final x in open.toList()) {
            x.destroy();
          }
          open.clear();
          return;
        }
        try {
          t.add(d);
        } catch (_) {}
      }, onError: (_) => t.destroy(), onDone: t.destroy);
      t.listen((d) {
        // B says where its HTTPS is: here too.
        final text = latin1.decode(d);
        final said = '"tlsPort":${b.port}';
        final out = text.contains(said) ? latin1.encode(text.replaceAll(said, '"tlsPort":${proxy.port}')) : d;
        try {
          s.add(out);
        } catch (_) {}
      }, onError: (_) => s.destroy(), onDone: s.destroy);
    });
    addTearDown(proxy.close);
    final data = bytesOf(40 * 1024 * 1024 + 321, 11);
    final f = SendFile.plain(await make('long.bin', data), 'long.bin')!;
    final seen = PeerPc(
        id: bAsSeenByA.id, name: 'PC B', hosts: const ['127.0.0.1'], port: proxy.port, token: bAsSeenByA.token, pairedMs: 1, fingerprint: b.tls.fingerprint);
    await a.settings.update((s) => s.peers[seen.id] = seen);
    final j = sender.add(seen, [f], 'test');
    await eventually(() => j.over, within: const Duration(seconds: 90));
    expect(j.state, SendJobState.done, reason: j.error);
    expect(cuts, 3);
    expect(j.sentBytes, data.length);
    final got = Directory(b.library.rootPath).listSync(recursive: true).whereType<File>().where((x) => x.path.endsWith('long.bin'));
    final arrived = await got.single.readAsBytes();
    expect(arrived.length, data.length);
    expect(await sha256OfFile(got.single), await sha256OfFile(File(f.path)));
  });

  test('two PCs at the same time: one does not wait for the other', () async {
    final c = await TestPc.start();
    addTearDown(c.close);
    await c.settings.update((s) => s.trusted[a.settings.deviceId] = TrustedDevice(
        id: a.settings.deviceId, name: 'PC A', platform: 'windows', token: bAsSeenByA.token, pairedMs: 1, secure: true));
    final cSeen = PeerPc(
        id: c.settings.deviceId, name: 'PC C', hosts: const ['127.0.0.1'], port: c.port, token: bAsSeenByA.token, pairedMs: 1, fingerprint: c.tls.fingerprint);
    await a.settings.update((s) => s.peers[cSeen.id] = cSeen);
    final f = SendFile.plain(await make('both.bin', bytesOf(20 * 1024 * 1024, 4)), 'both.bin')!;
    var together = false;
    void look() => together |= sender.jobs.where((j) => j.active).length == 2;
    sender.addListener(look);
    final one = sender.add(bAsSeenByA, [f], 'x'), two = sender.add(cSeen, [f], 'x');
    await eventually(() => one.over && two.over, within: const Duration(seconds: 60));
    sender.removeListener(look);
    expect(one.state, SendJobState.done, reason: one.error);
    expect(two.state, SendJobState.done, reason: two.error);
    expect(together, isTrue);
  });

  test('a piece damaged on the way is refused; the next one may come first', () async {
    final client = LrClient(
        host: '127.0.0.1', port: b.port, deviceId: a.settings.deviceId, token: bAsSeenByA.token, secure: true, pin: b.tls.fingerprint);
    addTearDown(client.close);
    final data = bytesOf(2000, 8);
    final f = SendFile.plain(await make('p.bin', data), 'p.bin')!;
    final s = await client.createSession(SessionRequest(files: [f.offer('f0')]));
    expect(s.fast, isTrue);
    String sum(List<int> d) => (StreamingSha256()..add(d)).finish();
    final one = data.sublist(0, 1200), two = data.sublist(1200);
    await expectLater(client.putChunk(s.sessionId, 'f0', 0, 2000, one, sum: sum(two)),
        throwsA(isA<LrHttpError>().having((e) => e.code, 'code', 'piece_damaged').having((e) => e.body['offset'], 'offset', 0)));
    final second = client.putChunk(s.sessionId, 'f0', 1200, 2000, two, sum: sum(two), ahead: true);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(await client.putChunk(s.sessionId, 'f0', 0, 2000, one, sum: sum(one)), 1200);
    expect(await second, 2000);
    expect((await client.complete(s.sessionId, 'f0', CompleteRequest(size: 2000, sha256: sum(data)))).saved, isTrue);
  });

  // ------------------------------------------- beta.230: only what is damaged

  Future<File> arrived(String name) async => Directory(b.library.rootPath)
      .listSync(recursive: true)
      .whereType<File>()
      .singleWhere((f) => f.path.endsWith('${Platform.pathSeparator}$name') && !f.path.contains('.localroll'));

  test('a folder received by an older version, one damaged since: only that one is sent', () async {
    final data = [for (var i = 0; i < 3; i++) bytesOf(300000 + i, i)];
    final files = [
      for (var i = 0; i < 3; i++) SendFile.plain(await make('Clips/$i.mp4', data[i]), 'Clips/$i.mp4')!,
    ];
    expect((await run(files)).sentFiles, 3);
    // No notes, as after an older version.
    await b.server.stop();
    File('${b.settings.dataDir.path}${Platform.pathSeparator}received_done.jsonl').deleteSync();
    final bad = await arrived('1.mp4');
    final time = await bad.lastModified();
    await bad.writeAsBytes([...data[1].sublist(0, 1000), ...List.filled(data[1].length - 1000, 0)]);
    await bad.setLastModified(time);
    final again = TransferServer(
        settings: b.settings, library: b.library, hub: ReceiveHub(), tls: b.tls, freeSpace: (_) async => TestPc.free);
    await b.settings.update((s) => s.trusted[a.settings.deviceId]!.familyMember = true);
    await again.start();
    addTearDown(() async {
      await again.stop();
      again.dispose();
    });
    final seen = PeerPc(
        id: bAsSeenByA.id, name: 'PC B', hosts: const ['127.0.0.1'], port: again.port, token: bAsSeenByA.token, pairedMs: 1, fingerprint: b.tls.fingerprint);
    await a.settings.update((s) => s.peers[seen.id] = seen);
    final j = sender.add(seen, files, 'test');
    await eventually(() => j.over, within: const Duration(seconds: 30));
    expect(j.state, SendJobState.done, reason: j.error);
    expect(j.sentFiles, 1);
    expect(j.skippedFiles, 2);
    for (var i = 0; i < 3; i++) {
      expect(await (await arrived('$i.mp4')).readAsBytes(), data[i]);
    }
    // The damaged one is not lost.
    expect(again.trash.entries, hasLength(1));
  });

  test('a video in the library went bad: replaced where it is, listed once', () async {
    final data = bytesOf(400000, 5);
    final f = SendFile.plain(await make('v.mp4', data), 'v.mp4', toLibrary: true)!;
    expect((await run([f])).sentFiles, 1);
    final item = b.library.items.single;
    final path = b.library.absPath(item);
    await File(path).writeAsBytes(List.filled(data.length, 0));
    final j = await run([f]);
    expect(j.state, SendJobState.done, reason: j.error);
    expect(j.sentFiles, 1);
    expect(b.library.items, hasLength(1));
    expect(await File(path).readAsBytes(), data);
    // Whole now: nothing is sent.
    expect((await run([f])).skippedFiles, 1);
  });

  test('changed on the receiving PC on purpose: left alone, the new one beside it', () async {
    final data = bytesOf(5000, 6);
    final files = [SendFile.plain(await make('Doc/n.txt', data), 'Doc/n.txt')!];
    expect((await run(files)).sentFiles, 1);
    final mine = await arrived('n.txt');
    await mine.writeAsBytes(List.filled(5000, 65));
    await mine.setLastModified(DateTime(2030));
    expect((await run(files)).sentFiles, 1);
    expect(await mine.readAsBytes(), List.filled(5000, 65));
    expect(mine.parent.listSync(), hasLength(2));
  });

  test('Windows, second hidden names on: a damaged video and a damaged file in a folder are replaced', () async {
    if (!Platform.isWindows) return;
    final v = await BackupVault.open(b.library.rootPath, b.settings.dataDir);
    expect(v, isNotNull);
    b.library.setVault(v, null);
    b.library.listFiles = () async {
      b.server.files.forget();
      return [for (final f in await b.server.files.list()) ?b.server.files.relOf(f.path)];
    };
    final one = bytesOf(400000, 5), two = bytesOf(300000, 6);
    final files = [
      SendFile.plain(await make('v.mp4', one), 'v.mp4', toLibrary: true)!,
      SendFile.plain(await make('Trip/w.mp4', two), 'Trip/w.mp4')!,
    ];
    expect((await run(files)).sentFiles, 2);
    await b.library.syncVault();
    // Time for the hidden folder to be locked.
    await Future<void>.delayed(const Duration(seconds: 8));
    for (final (name, n) in [('v.mp4', one.length), ('w.mp4', two.length)]) {
      final f = await arrived(name);
      final t = await f.lastModified();
      await f.writeAsBytes(List.filled(n, 0));
      await f.setLastModified(t);
    }
    final j = await run(files);
    expect(j.state, SendJobState.done, reason: j.error);
    expect(j.sentFiles, 2);
    expect(await (await arrived('v.mp4')).readAsBytes(), one);
    expect(await (await arrived('w.mp4')).readAsBytes(), two);
    expect((await run(files)).skippedFiles, 2);
    // Kept again, the whole one now.
    await b.library.syncVault();
    expect(v!.has(b.library.items.single.relPath), isTrue);
  });

  // ------------------------------------------- beta.231: stopped half way

  Future<SendJob> halfWay(String name) async {
    final f = SendFile.plain(await make(name, bytesOf(60 * 1024 * 1024, 3)), name)!;
    final j = sender.add(bAsSeenByA, [f], 'test');
    await eventually(() => b.server.hub.transfers.any((t) => t.fileName == name && t.received > 3 * 1024 * 1024),
        within: const Duration(seconds: 30));
    return j;
  }

  test('cancelled by the sender: the receiver knows at once, keeps the half for a day', () async {
    final j = await halfWay('big.bin');
    sender.cancel(j);
    final t = b.server.hub.transfers.firstWhere((t) => t.fileName == 'big.bin');
    await eventually(() => t.state == TransferState.stopped);
    expect(t.why, StopWhy.cancelled);
    expect(b.server.hub.transfers.any((t) => t.going), isFalse);
    List<String> left() => [for (final e in Directory(b.library.incomingDir).listSync()) e.path.split('.').last]..sort();
    await eventually(() => left().contains('off'));
    // Still there when sent again: goes on from the half, and is whole.
    await b.library.tidy();
    expect(left(), contains('part'));
    sender.resend(j);
    final k = sender.jobs.firstWhere((x) => x.title == 'test');
    await eventually(() => k.over, within: const Duration(seconds: 60));
    expect(k.state, SendJobState.done, reason: k.error);
    expect(k.hadBytes, greaterThan(0));
    expect(left().where((e) => e != 'part'), isEmpty);
  });

  test('this PC went off in the middle: goes on by itself when Keepnear opens again; a paused one stays paused (beta.235)', () async {
    final said = <bool>[];
    sender.onUnfinished = (on) async => said.add(on);
    final j = await halfWay('off.bin');
    final other = sender.add(bAsSeenByA, [SendFile.plain(await make('later.bin', bytesOf(5000, 8)), 'later.bin')!], 'later');
    sender.pause(other);
    final kept = File('${a.settings.dataDir.path}${Platform.pathSeparator}send_waiting.json');
    await eventually(() {
      try {
        return kept.readAsStringSync().contains('"paused"');
      } on FileSystemException {
        return false; // being written this moment (Windows)
      }
    });
    expect(said.last, isTrue);
    // As the power going would leave it: only what is on the disk is known.
    await Future<void>.delayed(const Duration(milliseconds: 300));
    final asLeft = kept.readAsStringSync();
    sender.cancel(j);
    await eventually(() => j.over);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    kept.writeAsStringSync(asLeft);
    final again = PeerSender(settings: a.settings, peers: PeerDirectory(settings: a.settings, server: a.server))
      ..isOnline = ((_) => true)
      ..onUnfinished = ((on) async => said.add(on));
    await again.loadHeld();
    final k = again.jobs.firstWhere((x) => x.id == j.id);
    expect(k.fromBefore, isTrue);
    await eventually(() => k.over, within: const Duration(seconds: 60));
    expect(k.state, SendJobState.done, reason: k.error);
    expect(k.hadBytes, greaterThan(0), reason: 'not from the beginning');
    final p = again.jobs.firstWhere((x) => x.id == other.id);
    expect((p.paused, p.over), (true, true));
    expect(Directory(b.library.rootPath).listSync(recursive: true).where((f) => f.path.endsWith('later.bin')), isEmpty);
    // Nothing going on any more: no reason to open by itself.
    await eventually(() => !said.last);
    again.resume(p);
    final q = again.jobs.firstWhere((x) => x.id == other.id);
    await eventually(() => q.over, within: const Duration(seconds: 30));
    expect(q.state, SendJobState.done, reason: q.error);
    await eventually(() => !kept.existsSync());
    again.dispose();
  });

  test('cancelled for good: the half goes after a day, others stay', () async {
    final dir = Directory(b.library.incomingDir)..createSync(recursive: true);
    File f(String n) => File('${dir.path}${Platform.pathSeparator}$n')..writeAsStringSync('x');
    f('a.part');
    f('a.part.ok');
    f('a.part.off').setLastModifiedSync(DateTime.now().subtract(const Duration(hours: 25)));
    f('b.part');
    f('b.part.off');
    f('c.part').setLastModifiedSync(DateTime.now().subtract(const Duration(days: 6)));
    f('d.part').setLastModifiedSync(DateTime.now().subtract(const Duration(days: 8)));
    await b.library.tidy();
    final left = [for (final e in dir.listSync()) e.path.split(Platform.pathSeparator).last]..sort();
    expect(left, ['b.part', 'b.part.off', 'c.part']);
  });

  test('paused: said so, and goes on when resumed', () async {
    final j = await halfWay('pause.bin');
    sender.pause(j);
    final t = b.server.hub.transfers.firstWhere((t) => t.fileName == 'pause.bin');
    await eventually(() => t.state == TransferState.stopped);
    expect(t.why, StopWhy.paused);
    sender.resume(j);
    await eventually(() => t.state == TransferState.saved, within: const Duration(seconds: 60));
    // (The sender hears of it a moment later than the receiver has it.)
    await eventually(() => sender.jobs.every((x) => x.over));
  });

  test('the sender vanished: not "in progress" for ever, goes on when data comes', () async {
    final hub = ReceiveHub(brokenAfter: const Duration(milliseconds: 1500));
    addTearDown(hub.dispose);
    final t = hub.track('k', 'PC A', 'x.bin', 100, deviceId: 'a');
    hub.progress(t, 40);
    expect(t.going, isTrue);
    await eventually(() => t.state == TransferState.stopped);
    expect(t.why, StopWhy.broken);
    expect(hub.shown(t), isTrue);
    hub.progress(t, 50);
    expect(t.state, TransferState.receiving);
    // All here, the sender still counts its checksum: that is not broken.
    hub.progress(t, 100);
    await Future<void>.delayed(const Duration(seconds: 3));
    expect(t.state, TransferState.receiving);
  });
}
