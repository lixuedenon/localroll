// apps/mobile/test/phone_move_test.dart
//
// beta.252: a whole phone to another phone (asked once, as what it is;
// contacts first, photos with their albums, files as files; again: nothing
// twice), and a backup back from the PC (goes on after a break, checked,
// nothing twice).
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:localroll_core/localroll_core.dart';
import 'package:localroll_mobile/services/desktop_client.dart';
import 'package:localroll_mobile/services/discovery.dart';
import 'package:localroll_mobile/services/file_sender.dart';
import 'package:localroll_mobile/services/media_saver.dart';
import 'package:localroll_mobile/services/mobile_settings.dart';
import 'package:localroll_mobile/services/net_wait.dart';
import 'package:localroll_mobile/services/phone_extras.dart';
import 'package:localroll_mobile/services/phone_mover.dart';
import 'package:localroll_mobile/services/phone_restore.dart';
import 'package:localroll_mobile/services/phone_server.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Me implements PhoneIdentity {
  @override
  String get deviceId => 'me';
  @override
  String get deviceName => 'Li';
}

class _Saver extends MediaSaver {
  final Map<String, FileOffer> saved = {};
  final Map<String, List<int>> data = {};
  @override
  Future<SavedTo> save(File file, FileOffer offer, {Sender from = const Sender('', ''), bool liveComing = false}) async {
    final k = offer.relPath ?? offer.name;
    expect(saved.containsKey(k), isFalse, reason: '$k arrived twice');
    saved[k] = offer;
    data[k] = await file.readAsBytes();
    await file.delete();
    final plain = offer.target == LrProtocol.targetFiles;
    if (!plain) onStored?.call(offer, AssetEntity(id: 'new-${offer.assetId}', typeInt: 1, width: 1, height: 1));
    return plain ? SavedTo.files : SavedTo.album;
  }

  @override
  Future<void> flushAll() async {}
}

class _Asset extends AssetEntity {
  _Asset(String id, this.f) : super(id: id, typeInt: 1, width: 10, height: 10, createDateSecond: 1000, modifiedDateSecond: 1000);
  final File f;
  @override
  Future<String> get titleAsync async => '$id.JPG';
  @override
  Future<File?> get originFile async => f;
}

class _Extras extends PhoneExtras {
  _Extras(this.pack, this.dir);
  final PhonePack pack;
  final Directory dir;
  int putCount = 0;
  @override
  Future<ExtraAccess> access(Extra what, {bool ask = false}) async => ExtraAccess.yes;
  @override
  Future<PhonePack> collect(DeviceInfo me, Set<Extra> wanted, {List<String> albums = const [], Map<String, List<int>> photos = const {}}) async =>
      PhonePack(from: me, atMs: DateTime.now().millisecondsSinceEpoch, contacts: pack.contacts, albums: pack.albums, photos: pack.photos);
  @override
  Future<File?> open(FolderFile f) async => File('${dir.path}/${f.name}');
  @override
  Future<PackResult> putIn(PhonePack p, {required String title, required String remindersTitle}) async {
    putCount++;
    return PackResult()..added[Extra.contacts] = p.contacts.length;
  }
}

Uint8List _bytes(int n, [int seed = 1]) => Uint8List.fromList(List.generate(n, (i) => (i * 31 + seed) & 255));

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  late Directory tmp;
  late MobileSettings settings;
  late _Saver saver;
  final pack = PhonePack(
    from: const DeviceInfo(id: 'old', name: 'Old', platform: 'ios'),
    atMs: 1,
    contacts: const [{'g': 'Anna'}],
    albums: const ['Trip', 'Cats'],
    photos: const {'A0': [1, 0, 1], 'A1': [0, 1]},
  );

  setUp(() async {
    final m = binding.defaultBinaryMessenger;
    m.setMockMethodCallHandler(const MethodChannel('localroll/background'),
        (c) async => c.method == 'start' ? 'service' : c.method == 'assetSizes' ? {for (final id in c.arguments['ids'] as List) id: 1000} : null);
    m.setMockMethodCallHandler(const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'), (c) async => c.method == 'readAll' ? <String, String>{} : null);
    for (final c in ['dev.fluttercommunity.plus/connectivity', 'com.fluttercandies/photo_manager']) {
      m.setMockMethodCallHandler(MethodChannel(c), (_) async => null);
    }
    tmp = await Directory.systemTemp.createTemp('lr_move');
    m.setMockMethodCallHandler(const MethodChannel('plugins.flutter.io/path_provider'), (_) async => tmp.path);
    SharedPreferences.setMockInitialValues({});
    settings = await MobileSettings.load();
    saver = _Saver();
    NetWait.waitStep = const Duration(milliseconds: 200);
  });
  tearDown(() => tmp.delete(recursive: true).then((_) {}, onError: (Object _) {}));

  File file(String name, int size) => File('${tmp.path}/$name')..writeAsBytesSync(_bytes(size));

  group('to another phone', () {
    late PhoneServer server;
    final asked = <IncomingAsk>[];
    var yes = true;
    setUp(() async {
      asked.clear();
      yes = true;
      server = PhoneServer(_Me(),
          saver: saver,
          dataDir: () async => Directory('${tmp.path}/d')..createSync(),
          tempDir: () async => Directory('${tmp.path}/t')..createSync(),
          advertise: false,
          ports: const [0],
          freeSpace: () async => 1 << 40);
      await server.start();
      server.asks.addListener(() {
        for (final a in server.asks.value) {
          if (!asked.contains(a)) asked.add(a);
          server.answer(a, IncomingReply(accept: yes));
        }
      });
    });
    tearDown(() => server.stop());

    NearbyPhone phone({String platform = 'android'}) =>
        NearbyPhone(id: 'me', name: 'Li', platform: platform, hosts: const ['127.0.0.1'], port: server.port, fingerprint: server.fingerprint);

    PhoneMover mover() {
      const f = PickedFolder('1', 'Papers');
      file('rent.pdf', 400);
      file('pic.jpg', 300);
      file('big.pages', 200);
      return PhoneMover(settings: settings, discovery: DesktopDiscovery(), phone: phone(), extras: _Extras(pack, tmp))
        ..assets = [for (var i = 0; i < 3; i++) _Asset('A$i', file('A$i', 3000 + i))]
        ..folders = const [
          (f, [FolderFile(f, 'House/rent.pdf', 400, 5000), FolderFile(f, 'pic.jpg', 300, 5000), FolderFile(f, 'big.pages', 200, 5000), FolderFile(f, 'gone.pdf', 99, 5000)]),
        ];
    }

    test('asked once; everything in its place; a second time nothing twice', () async {
      final m = mover();
      expect(m.useless.single.name, 'big.pages');
      await m.run();
      expect(m.error, isNull);
      expect((m.state, m.photosDone, m.photosFailed, m.filesDone), (MoveState.done, 3, 0, 2));
      expect(m.unread, ['Papers/gone.pdf']);
      expect((asked.length, asked.single.pack), (1, true));
      expect(saver.saved.keys, unorderedEquals(['A0.JPG', 'A1.JPG', 'A2.JPG', 'Papers/House/rent.pdf', 'Papers/pic.jpg']));
      FileOffer o(String k) => saver.saved[k]!;
      expect([...o('A0.JPG').albums!, o('A0.JPG').favorite], ['Trip', 'Cats', true]);
      expect(o('A2.JPG').albums, isEmpty);
      expect((o('Papers/pic.jpg').isPlainFile, o('Papers/pic.jpg').albums != null), (true, true));
      final f = (await server.waitingPacks()).single;
      expect(PhonePack.unpack(await f.readAsBytes()).contacts.single['g'], 'Anna');
      // (The saver fails on anything that comes twice.)
      final again = mover();
      await again.run();
      expect((again.state, again.error, again.photosDone), (MoveState.done, null, 3));
      expect(saver.saved.length, 5);
    }, timeout: const Timeout(Duration(minutes: 1)));

    test('"no": nothing goes', () async {
      yes = false;
      final m = mover();
      await m.run();
      expect(m.state, MoveState.failed);
      expect(saver.saved, isEmpty);
      expect(await server.waitingPacks(), isEmpty);
    });

    test('a "yes" to files does not let contacts in, nor sort anything', () async {
      FileSender s(String target) => FileSender(
          settings: settings, discovery: DesktopDiscovery(), phone: phone(), transfer: 'move1234', part: true, target: target,
          sources: [SendSource(id: 'x$target', rel: 'x.jpg', size: 300, modifiedMs: 1, open: () async => file('x.jpg', 300))]);
      await s(LrProtocol.targetFiles).run();
      expect(asked.single.pack, isFalse);
      expect(saver.saved['x.jpg']!.albums, isNull);
      yes = false;
      final p = s(LrProtocol.targetPack);
      await p.run();
      expect((p.state, asked.length, asked.last.pack), (FileSendState.failed, 2, true));
      expect(await server.waitingPacks(), isEmpty);
    });
  });

  group('back from the PC', () {
    late HttpServer pc;
    final got = <String>[];
    final taken = <List<Object?>>[];
    final content = <String, List<int>>{};
    var cutOnce = false, damageOnce = false;

    Future<String> sha(List<int> d) async => sha256OfFile(await File('${tmp.path}/sha').writeAsBytes(d));

    setUp(() async {
      got.clear();
      taken.clear();
      cutOnce = damageOnce = false;
      content
        ..clear()
        ..addAll({'A0': _bytes(900000), 'A0|live': _bytes(5000, 2), 'A1': _bytes(4000, 3), 'Papers/rent.pdf': _bytes(700, 4)});
      final media = [
        PhoneBackupItem(assetId: 'A0', name: 'IMG_0.HEIC', size: 900000, takenMs: 5, sha256: await sha(content['A0']!), liveName: 'IMG_0.MOV', liveSize: 5000, liveSha: await sha(content['A0|live']!)),
        PhoneBackupItem(assetId: 'A1', name: 'IMG_1.JPG', size: 4000, takenMs: 4, sha256: await sha(content['A1']!)),
        const PhoneBackupItem(assetId: 'A9', name: 'lost.JPG', size: 10, takenMs: 3, sha256: null),
      ];
      pc = await HttpServer.bind('127.0.0.1', 0);
      pc.listen((r) async {
        final w = r.uri.pathSegments.last, q = r.uri.queryParameters;
        final body = await utf8.decoder.bind(r).join();
        void json(Object o) {
          r.response
            ..headers.contentType = ContentType.json
            ..write(jsonEncode(o));
        }

        switch (w) {
          case 'items':
            json({'media': [for (final m in media) m.toJson()], 'files': [['Papers/rent.pdf', 700, 8000]]});
          case 'pack':
            r.response.add(pack.pack());
          case 'taken':
            taken.addAll([for (final x in jsonDecode(body)['pairs'] as List) x as List]);
            json({'noted': 1});
          case 'file':
            final k = q['f'] ?? '${q['a']}${q['live'] == '1' ? '|live' : ''}';
            final d = content[k];
            if (d == null) {
              r.response.statusCode = 404;
              json({'error': 'not_found'});
              break;
            }
            final from = int.parse(RegExp(r'bytes=(\d+)-').firstMatch(r.headers.value('range') ?? '')?.group(1) ?? '0');
            got.add('$k@$from');
            r.response.statusCode = from > 0 ? 206 : 200;
            if (from > 0) r.response.headers.set('content-range', 'bytes $from-${d.length - 1}/${d.length}');
            r.response.contentLength = d.length - from;
            if (cutOnce && k == 'A0') {
              cutOnce = false;
              final s = await r.response.detachSocket();
              s.add(d.sublist(0, 400000));
              await s.flush();
              await Future<void>.delayed(const Duration(milliseconds: 100));
              s.destroy();
              return;
            }
            if (damageOnce && k == 'A1') {
              damageOnce = false;
              r.response.add(List.filled(d.length, 7));
            } else {
              r.response.add(d.sublist(from));
            }
        }
        await r.response.close();
      });
    });
    tearDown(() => pc.close(force: true));

    PhoneRestore restore(_Extras x, {int free = 1 << 40}) => PhoneRestore(
          settings: settings,
          discovery: DesktopDiscovery(),
          pc: PairedDesktop(id: 'pc', name: 'PC', hosts: const [], port: 1, token: ''),
          info: const PhoneBackupInfo(id: 'old', name: 'Old', platform: 'ios', atMs: 1),
          extras: x,
          saver: saver,
          dataDir: () async => tmp,
          tempDir: () async => tmp,
          freeSpace: () async => free,
          connect: () async => DesktopClient(host: '127.0.0.1', port: pc.port, deviceId: 'new', token: 't', secure: false),
        );

    test('cut off and damaged on the way: goes on, checked; nothing twice', () async {
      cutOnce = damageOnce = true;
      final x = _Extras(pack, tmp);
      final r = restore(x);
      await r.client0();
      await r.load();
      expect((r.mediaOf(RestoreScope.all).length, r.mediaOf(RestoreScope.chosen).length, r.fileCount), (3, 2, 1));
      await r.run();
      expect(r.error, isNull);
      // (One is not on the PC any more.)
      expect((r.state, r.done, r.failed, x.putCount), (MoveState.done, 3, 1, 1));
      expect(got.where((g) => g.startsWith('A0@')).length, 2);
      expect(got.any((g) => g.startsWith('A0@') && g != 'A0@0'), isTrue, reason: 'went on from where it was');
      expect(got.where((g) => g == 'A1@0').length, 2);
      expect(saver.data['IMG_0.HEIC'], content['A0']);
      expect(saver.data['IMG_0.MOV'], content['A0|live']);
      expect(saver.data['IMG_1.JPG'], content['A1']);
      expect([...saver.saved['IMG_0.HEIC']!.albums!, saver.saved['IMG_0.HEIC']!.favorite], ['Trip', 'Cats', true]);
      expect(saver.data['Papers/rent.pdf'], content['Papers/rent.pdf']);
      expect({for (final t in taken) '${t[0]}>${t[1]}'}, {'A0>new-A0', 'A1>new-A1'});
      expect(settings.sentTo('pc'), containsAll(['new-A0', 'new-A1']));

      final again = restore(x);
      await again.client0();
      await again.load();
      expect((again.mediaOf(RestoreScope.all).single.assetId, again.fileCount), ('A9', 0));
    }, timeout: const Timeout(Duration(minutes: 1)));

    test('not enough room: less is offered', () async {
      final r = restore(_Extras(pack, tmp), free: PhoneRestore.keepFree + 100000);
      await r.client0();
      await r.load();
      expect(r.fits(RestoreScope.all), isFalse);
      expect(r.missing, greaterThan(0));
    });
  });
}
