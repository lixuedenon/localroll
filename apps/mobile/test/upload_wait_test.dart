// apps/mobile/test/upload_wait_test.dart
//
// The network goes away between two photos (beta.250): waited for, nothing
// fails; and what the phone remembers of each photo sent.
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:localroll_core/localroll_core.dart';
import 'package:localroll_mobile/services/desktop_client.dart';
import 'package:localroll_mobile/services/media_saver.dart';
import 'package:localroll_mobile/services/mobile_settings.dart';
import 'package:localroll_mobile/services/net_wait.dart';
import 'package:localroll_mobile/services/phone_server.dart';
import 'package:localroll_mobile/services/uploader.dart';
import 'package:photo_manager/photo_manager.dart';

class _Me implements PhoneIdentity {
  @override
  String get deviceId => 'me';
  @override
  String get deviceName => 'Me';
}

class _Saver extends MediaSaver {
  final List<String> saved = [];
  @override
  Future<SavedTo> save(File file, FileOffer offer, {Sender from = const Sender('', ''), bool liveComing = false}) async {
    saved.add(offer.assetId);
    await file.delete();
    return SavedTo.album;
  }

  @override
  Future<void> flushAll() async {}
}

class _Settings implements MobileSettings {
  @override
  DeviceInfo get deviceInfo => const DeviceInfo(id: 'sender', name: 'Sender', platform: 'ios');
  @override
  bool get shareWithFamily => true;
  @override
  dynamic noSuchMethod(Invocation i) => null;
}

class _Asset extends AssetEntity {
  _Asset(String id, this.f) : super(id: id, typeInt: 1, width: 10, height: 10, createDateSecond: 1000, modifiedDateSecond: 1000);
  final File f;
  @override
  Future<String> get titleAsync async => '$id.JPG';
  @override
  Future<File?> get originFile async => f;
}

/// A line that can be cut.
class _Line {
  late ServerSocket _s;
  final Set<Socket> _open = {};
  int port = 0;
  int to = 0;
  Future<void> up(int target) async {
    to = target;
    _s = await ServerSocket.bind('127.0.0.1', port);
    port = _s.port;
    _s.listen((a) async {
      final Socket b;
      try {
        b = await Socket.connect('127.0.0.1', to);
      } catch (_) {
        a.destroy();
        return;
      }
      _open.addAll([a, b]);
      a.listen((d) => b.add(d), onDone: b.destroy, onError: (_) => b.destroy());
      b.listen((d) => a.add(d), onDone: a.destroy, onError: (_) => a.destroy());
      a.done.ignore();
      b.done.ignore();
    });
  }

  Future<void> down() async {
    await _s.close();
    for (final s in _open) {
      s.destroy();
    }
    _open.clear();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  late Directory tmp;
  late PhoneServer server;
  late _Saver saver;
  late _Line line;
  late List<_Asset> photos;

  setUp(() async {
    for (final c in ['localroll/background', 'dev.fluttercommunity.plus/connectivity', 'com.fluttercandies/photo_manager']) {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(MethodChannel(c), (_) async => null);
    }
    tmp = await Directory.systemTemp.createTemp('lr_wait');
    saver = _Saver();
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
        server.answer(a, const IncomingReply(accept: true));
      }
    });
    line = _Line();
    await line.up(server.port);
    photos = [
      for (var i = 0; i < 6; i++) _Asset('P$i', File('${tmp.path}/p$i')..writeAsBytesSync(Uint8List.fromList(List.generate(3000 + i, (k) => (k + i) & 255)))),
    ];
    NetWait.waitStep = const Duration(milliseconds: 300);
  });
  tearDown(() async {
    await server.stop();
    try {
      await line.down();
    } catch (_) {}
    await tmp.delete(recursive: true).then((_) {}, onError: (Object _) {});
  });

  Uploader make() => Uploader(
        client: DesktopClient(host: '127.0.0.1', port: line.port, deviceId: 'sender', secure: true, pin: server.fingerprint),
        settings: _Settings(),
        desktop: PairedDesktop(id: 'x', name: 'X', hosts: const [], port: 1, token: ''),
        assets: photos,
        toPhone: true,
      );

  test('gone between two photos: waits there, then goes on; nothing failed, nothing twice', () async {
    final up = make();
    var cut = false, waited = false;
    up.addListener(() {
      if (!cut && up.doneCount == 2) {
        cut = true;
        unawaited(line.down());
      }
      if (up.waitingSince != null && !waited) {
        waited = true;
        expect(up.failedCount, 0);
        Timer(const Duration(milliseconds: 900), () => unawaited(line.up(server.port)));
      }
    });
    await up.run();
    expect(waited, isTrue);
    expect((up.doneCount + up.skippedCount, up.failedCount, up.stopReason), (6, 0, StopReason.none));
    expect(saver.saved..sort(), ['P0', 'P1', 'P2', 'P3', 'P4', 'P5']);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('not back in time: stops, the rest is "not sent", not "failed"', () async {
    final keep = NetWait.waitAtMost;
    NetWait.waitAtMost = const Duration(seconds: 1);
    final up = make();
    up.addListener(() {
      if (up.doneCount == 1 && line._open.isNotEmpty) unawaited(line.down());
    });
    await up.run();
    NetWait.waitAtMost = keep;
    expect((up.stopReason, up.failedCount), (StopReason.noNetwork, 0));
    expect(up.items.where((i) => i.state == UploadState.waiting).length, greaterThanOrEqualTo(4));
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('"Stop for now" while waiting: stops at once', () async {
    await line.down();
    final up = make();
    up.addListener(() {
      if (up.waitingSince != null) up.cancel();
    });
    await up.run();
    expect((up.stopReason, up.failedCount), (StopReason.user, 0));
    await line.up(server.port);
  }, timeout: const Timeout(Duration(minutes: 1)));

  test('what is remembered of a photo reads back; lines of older versions too', () {
    final m = SentMark(1700000000, SentMark.short('AB' * 32), SentMark.short('cd' * 32));
    final r = SentMark.parse('$m')!;
    expect((r.modified, r.sha, r.liveSha), (1700000000, 'abababababababab', 'cdcdcdcdcdcdcdcd'));
    expect(SentMark.parse('x'), isNull);
  });
}
