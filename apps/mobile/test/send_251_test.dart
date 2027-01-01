// apps/mobile/test/send_251_test.dart
//
// beta.251: files wait for a lost network like photos do; what is sent by
// hand goes first; the first time to a phone the symbols are compared; what
// waited for a PC does not use mobile data unasked.
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:localroll_core/localroll_core.dart';
import 'package:localroll_mobile/services/background_transfer.dart';
import 'package:localroll_mobile/services/desktop_client.dart';
import 'package:localroll_mobile/services/discovery.dart';
import 'package:localroll_mobile/services/file_sender.dart';
import 'package:localroll_mobile/services/media_saver.dart';
import 'package:localroll_mobile/services/mobile_settings.dart';
import 'package:localroll_mobile/services/net_wait.dart';
import 'package:localroll_mobile/services/outside.dart';
import 'package:localroll_mobile/services/pending_sends.dart';
import 'package:localroll_mobile/services/phone_server.dart';
import 'package:localroll_mobile/services/send_turns.dart';
import 'package:localroll_mobile/services/uploader.dart';
import 'package:localroll_mobile/ui/meet_phone.dart';
import 'package:localroll_mobile/ui/waiting_box.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Me implements PhoneIdentity {
  @override
  String get deviceId => 'me';
  @override
  String get deviceName => 'Li';
}

class _Saver extends MediaSaver {
  final Map<String, int> saved = {};
  @override
  Future<SavedTo> save(File file, FileOffer offer, {Sender from = const Sender('', ''), bool liveComing = false}) async {
    expect(saved.containsKey(offer.name), isFalse, reason: 'arrived twice');
    saved[offer.name] = await file.length();
    await file.delete();
    return SavedTo.files;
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

/// A line that can be cut.
class _Line {
  ServerSocket? _s;
  final Set<Socket> _open = {};
  int port = 0;
  Future<void> up(int to) async {
    final s = _s = await ServerSocket.bind('127.0.0.1', port);
    port = s.port;
    s.listen((a) async {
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
    await _s?.close();
    _s = null;
    for (final s in _open) {
      s.destroy();
    }
    _open.clear();
  }
}

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  late Directory tmp;
  late PhoneServer server;
  late _Saver saver;
  late _Line line;
  late MobileSettings settings;
  final native = <String>[];

  setUp(() async {
    native.clear();
    final m = binding.defaultBinaryMessenger;
    m.setMockMethodCallHandler(const MethodChannel('localroll/background'), (c) async {
      native.add(c.method);
      return c.method == 'start' ? 'service' : c.method == 'assetSizes' ? {for (final id in c.arguments['ids'] as List) id: 1000} : null;
    });
    m.setMockMethodCallHandler(const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'), (c) async => c.method == 'readAll' ? <String, String>{} : null);
    for (final c in ['dev.fluttercommunity.plus/connectivity', 'com.fluttercandies/photo_manager']) {
      m.setMockMethodCallHandler(MethodChannel(c), (_) async => null);
    }
    tmp = await Directory.systemTemp.createTemp('lr_251');
    m.setMockMethodCallHandler(const MethodChannel('plugins.flutter.io/path_provider'), (_) async => tmp.path);
    SharedPreferences.setMockInitialValues({});
    settings = await MobileSettings.load();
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
    NetWait.waitStep = const Duration(milliseconds: 300);
  });
  tearDown(() async {
    await server.stop();
    await line.down();
    // (The log may still be writing its last lines there.)
    await tmp.delete(recursive: true).then((_) {}, onError: (Object _) {});
  });

  NearbyPhone phone({String? vouched}) =>
      NearbyPhone(id: 'me', name: 'Li', platform: 'ios', hosts: const ['127.0.0.1'], port: line.port, fingerprint: vouched);
  File file(String name, int size) => File('${tmp.path}/$name')..writeAsBytesSync(Uint8List.fromList(List.generate(size, (k) => k & 255)));

  group('files', () {
    test('network gone in the middle: waits, goes on; every file once', () async {
      final s = FileSender(
          settings: settings, discovery: DesktopDiscovery(), phone: phone(vouched: server.fingerprint), files: [file('a.pdf', 40000), file('b.pdf', 9000000), file('c.pdf', 50000)]);
      var cut = false, waited = false;
      s.addListener(() {
        if (!cut && s.current == 'b.pdf' && s.sentBytes > 50000) {
          cut = true;
          unawaited(line.down());
        }
        if (s.waitingSince != null && !waited) {
          waited = true;
          expect(BackgroundTransfer.active, isTrue);
          expect(SendTurns.instance.taken, isTrue);
          Timer(const Duration(milliseconds: 900), () => unawaited(line.up(server.port)));
        }
      });
      await s.run();
      expect(s.error, isNull);
      expect((waited, s.state, s.done + s.skipped), (true, FileSendState.done, 3));
      expect(saver.saved, {'a.pdf': 40000, 'b.pdf': 9000000, 'c.pdf': 50000});
      expect(BackgroundTransfer.active || SendTurns.instance.taken, isFalse);
      expect(native.where((x) => x == 'start' || x == 'stop'), ['start', 'stop']);
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('"Stop for now", then on again: the rest, nothing twice', () async {
      final s = FileSender(settings: settings, discovery: DesktopDiscovery(), phone: phone(vouched: server.fingerprint), files: [file('a.pdf', 40000), file('b.pdf', 30000)]);
      void f() {
        if (s.done == 1 && s.waitingSince == null) unawaited(line.down());
        if (s.waitingSince != null) s.cancel();
      }

      s.addListener(f);
      await s.run();
      expect((s.state, saver.saved.length), (FileSendState.stopped, 1));
      s.removeListener(f);
      await line.up(server.port);
      await s.run();
      expect((s.state, s.skipped, s.done, saver.saved.length), (FileSendState.done, 1, 1, 2));
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('a phone never compared: nothing is sent', () async {
      final s = FileSender(settings: settings, discovery: DesktopDiscovery(), phone: phone(), files: [file('a.pdf', 400)]);
      await s.run();
      expect(s.state, FileSendState.failed);
      expect(saver.saved, isEmpty);
    });
  });

  group('turns', () {
    Uploader photos(String n, {required bool byItself}) => Uploader(
          client: DesktopClient(host: '127.0.0.1', port: line.port, deviceId: settings.deviceId, secure: true, pin: server.fingerprint),
          settings: settings,
          desktop: PairedDesktop(id: 'x', name: 'X', hosts: const [], port: 1, token: ''),
          assets: [for (var i = 0; i < 4; i++) _Asset('$n$i', file('$n$i', 3000 + i))],
          toPhone: true,
          byItself: byItself,
        );

    test('by hand first; the protection ends with the last', () async {
      final auto = photos('A', byItself: true), hand = photos('H', byItself: false);
      Future<void>? h;
      var whileHand = 0, stood = false;
      auto.addListener(() {
        if (auto.doneCount == 1) h ??= hand.run();
        stood = stood || auto.aside;
      });
      hand.addListener(() {
        if (hand.running && hand.doneCount == 1) whileHand = auto.doneCount;
        if (hand.running && hand.doneCount == 4) {
          expect(auto.doneCount, lessThanOrEqualTo(whileHand + 1));
          expect(native.contains('stop'), isFalse);
        }
      });
      await auto.run();
      await h;
      expect((auto.doneCount, hand.doneCount, stood), (4, 4, true));
      expect(native.where((x) => x == 'stop').length, 1);
    }, timeout: const Timeout(Duration(minutes: 1)));

    test('what goes by itself: one at a time, an error does not stop the next', () async {
      final log = <String>[];
      Future<void> job(String n) => SendTurns.instance.oneByOne(() async {
            log.add('$n+');
            await Future<void>.delayed(const Duration(milliseconds: 20));
            log.add('$n-');
            if (n == 'a') throw StateError('x');
          });
      await Future.wait([job('a').catchError((Object _) {}), job('b')]);
      expect(log, ['a+', 'a-', 'b+', 'b-']);
    });
  });

  group('the first time to a phone', () {
    Future<bool?> meet(WidgetTester t, {bool same = true, bool differThere = false, NearbyPhone? to}) async {
      bool? got;
      await t.pumpWidget(MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (c) => TextButton(
              onPressed: () async => got = await meetPhone(c, settings, to ?? phone()),
              child: const Text('go'),
            ),
          ),
        ),
      ));
      await t.tap(find.text('go'));
      Future<void> until(bool Function() ok) async {
        for (var i = 0; i < 100 && !ok(); i++) {
          await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
          await t.pump(const Duration(milliseconds: 50));
        }
      }

      await until(() => got != null || find.byType(AlertDialog).evaluate().isNotEmpty);
      if (got != null) return got;
      final there = server.meeting.value!;
      expect(there.emoji.length, 3);
      expect(find.text(there.emoji.join('   ')), findsOneWidget);
      if (differThere) server.meetDiffers(there);
      await t.tap(find.byType(same ? FilledButton : TextButton).last);
      await until(() => got != null);
      expect(server.meeting.value, isNull);
      return got;
    }

    testWidgets('the same symbols on both; asked once only', (t) async {
      expect(await meet(t), isTrue);
      expect(settings.phonePin('me'), server.fingerprint);
      expect(await meet(t), isTrue);
      expect(find.byType(AlertDialog), findsNothing);
    });

    testWidgets('"different", here or there: not known, nothing goes', (t) async {
      expect(await meet(t, same: false), isFalse);
      expect(settings.phonePin('me'), isNull);
      expect(await meet(t, differThere: true), isFalse);
      expect(settings.phonePin('me'), isNull);
    });

    testWidgets('another certificate than last time: asked again', (t) async {
      await settings.setPhonePin('me', 'ab' * 32);
      expect(await meet(t), isTrue);
      expect(settings.phonePin('me'), server.fingerprint);
    });

    testWidgets('vouched for by a paired PC: not asked', (t) async {
      expect(await meet(t, to: phone(vouched: server.fingerprint)), isTrue);
      expect(settings.phonePin('me'), isNull);
    });

    test('someone in between: another certificate, other symbols', () async {
      final c = LrClient(host: '127.0.0.1', port: server.port, deviceId: 'a', secure: true, pin: server.fingerprint);
      final n = PairingNonce.make();
      final m = await c.meet(const DeviceInfo(id: 'a', name: 'A', platform: 'ios'), PairingNonce.seal(n));
      // Another number than the sealed one: refused.
      await expectLater(c.meetOpen(m.id, PairingNonce.make()), throwsA(isA<LrHttpError>()));
      expect(server.meeting.value, isNull);
      final m2 = await c.meet(const DeviceInfo(id: 'a', name: 'A', platform: 'ios'), PairingNonce.seal(n));
      await c.meetOpen(m2.id, n);
      expect(pairingEmoji(m2.id, fingerprint: 'cd' * 32, asking: n, asked: m2.nonce!), isNot(server.meeting.value!.emoji));
      c.close();
    });
  });

  group('waited for a PC', () {
    late PendingSends p;
    var cell = true;
    Future<void> settle() => Future<void>.delayed(const Duration(milliseconds: 200));
    setUp(() async {
      cell = true;
      await settings.upsertDesktop(PairedDesktop(id: 'pc', name: 'PC', hosts: const ['127.0.0.1'], port: 1, token: 't'));
      await settings.addPending('pc', ['P1', 'P2', 'V1']);
      p = PendingSends(settings, DesktopDiscovery()..reached('pc', true), onCellular: () async => cell, assetOf: (id) async => _Asset(id, File('x')));
    });
    tearDown(() => p.stop());

    test('mobile data, "ask me": asked, not sent; "wait": not asked again until Wi-Fi was there', () async {
      expect(settings.cellPolicy, CellPolicy.ask);
      await p.check();
      await settle();
      final a = p.asks['pc']!;
      expect((a.count, a.bytes), (3, 3000));
      p.later('pc');
      await p.check();
      await settle();
      expect(p.asks, isEmpty);
      expect(settings.pendingFor('pc').length, 3);
      expect(native.contains('start'), isFalse);
    });

    testWidgets('the card on Home', (t) async {
      await t.runAsync(() async {
        await p.check();
        await settle();
      });
      await t.pumpWidget(MaterialApp(home: Scaffold(body: WaitingCard(sends: p))));
      expect(find.byType(FilledButton), findsOneWidget);
      await t.tap(find.byType(OutlinedButton));
      await t.pump();
      expect(find.byType(FilledButton), findsNothing);
    });
  });
}
