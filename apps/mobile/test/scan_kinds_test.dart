// apps/mobile/test/scan_kinds_test.dart
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:localroll_mobile/l10n/l10n.dart';
import 'package:localroll_mobile/services/card_sheet.dart';
import 'package:localroll_mobile/services/discovery.dart';
import 'package:localroll_mobile/services/mobile_settings.dart';
import 'package:localroll_mobile/services/read_text.dart';
import 'package:localroll_mobile/services/snap_queue.dart';
import 'package:localroll_mobile/ui/corners_page.dart';
import 'package:localroll_mobile/ui/scan_card_page.dart';
import 'package:localroll_mobile/ui/scan_text_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('lr_kinds'));
  tearDown(() => dir.deleteSync(recursive: true));

  Future<MobileSettings> open(WidgetTester t) async {
    t.view.physicalSize = const Size(360 * 3, 740 * 3);
    t.view.devicePixelRatio = 3;
    addTearDown(t.view.reset);
    applyLocale(const Locale('de')); // long words
    SharedPreferences.setMockInitialValues({});
    t.binding.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('plugins.flutter.io/path_provider'), (_) async => dir.path);
    return (await t.runAsync(() async {
      final s = await MobileSettings.load();
      await s.upsertDesktop(PairedDesktop(id: 'pc', name: 'Studierzimmer', hosts: ['192.168.1.2'], port: 53530, token: 't'));
      return s;
    }))!;
  }

  String jpg(String name, int w, int h, [int shade = 200]) {
    final f = File('${dir.path}/$name')..writeAsBytesSync(img.encodeJpg(img.Image(width: w, height: h)..clear(img.ColorRgb8(shade, shade, 120))));
    return f.path;
  }

  Future<void> settle(WidgetTester t, bool Function() ready) async {
    for (var i = 0; i < 100 && !ready(); i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 40)));
      await t.pump(const Duration(milliseconds: 40));
    }
  }

  testWidgets('text: read, put right, another photo added below; why not (beta.240)', (tester) async {
    final s = await open(tester);
    final d = DesktopDiscovery()..reached('pc', true);
    final p = jpg('a.jpg', 40, 60);
    final answers = <Object>['Eins', const ReadTextFailed('stext.pc_off', 'Studierzimmer'), 'Zwei'];
    await tester.pumpWidget(MaterialApp(
      home: ScanTextPage(settings: s, discovery: d, photo: () async => p, read: (_, _, _) async {
        final a = answers.removeAt(0);
        if (a is String) return a;
        throw a;
      }),
    ));
    await tester.pump();
    await tester.pump();
    expect(find.text('Eins'), findsOneWidget);
    expect(find.text(tr('sel.send_to', {'name': 'Studierzimmer'})), findsOneWidget);
    await tester.tap(find.text(tr('stext.more')));
    await tester.pump();
    await tester.pump();
    expect(find.text(tr('stext.pc_off', {'pc': 'Studierzimmer'})), findsOneWidget);
    expect(find.text('Eins'), findsOneWidget, reason: 'what was read stays');
    await tester.tap(find.text(tr('stext.more')));
    await tester.pump();
    await tester.pump();
    expect(find.text('Eins\n\nZwei'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  test('a card is laid in its true size; other shapes fit (beta.240)', () {
    final a = CardSheet.place(1000, 631, 0, 2), b = CardSheet.place(1000, 631, 1, 2);
    expect(a.width / 300 * 25.4, closeTo(85.6, 0.1));
    expect(a.overlaps(b), isFalse);
    for (final r in [CardSheet.place(1000, 1400, 0, 2), CardSheet.place(1000, 1400, 1, 2), CardSheet.place(2000, 700, 0, 1)]) {
      expect((Offset.zero & CardSheet.page).contains(r.topLeft) && (Offset.zero & CardSheet.page).contains(r.bottomRight), isTrue);
    }
    expect(CardSheet.place(1000, 1400, 0, 2).overlaps(CardSheet.place(1000, 1400, 1, 2)), isFalse);
  });

  testWidgets('a card: both sides and the words across them on one page (beta.240)', (tester) async {
    final s = await open(tester);
    final front = jpg('f.jpg', 1000, 631), back = jpg('b.jpg', 1000, 631, 90);
    var n = 0;
    await tester.pumpWidget(MaterialApp(home: ScanCardPage(settings: s, discovery: DesktopDiscovery(), scan: (_) async => n++ == 0 ? front : back)));
    expect(find.text(tr('send.go')), findsNothing);
    await tester.tap(find.text(tr('card.front')));
    await settle(tester, () => find.text(tr('send.go')).evaluate().isNotEmpty);
    await tester.tap(find.text(tr('card.back')));
    await settle(tester, () => find.text(tr('card.again')).evaluate().length == 2);
    expect(find.text(tr('card.again')), findsNWidgets(2));
    expect(tester.takeException(), isNull);

    int inked(List<int> png) {
      var k = 0;
      for (final p in img.decodePng(Uint8List.fromList(png))!) {
        if (p.r > p.g + 25 && p.r > p.b + 25) k++;
      }
      return k;
    }

    final plain = (await tester.runAsync(() => CardSheet.draw([back])))!, noted = (await tester.runAsync(() => CardSheet.draw([back], note: 'only for this')))!;
    expect(inked(noted), greaterThan(inked(plain) + 5000));
  });

  testWidgets('corners: found ones shown, moved by hand (beta.240)', (tester) async {
    await open(tester);
    final p = jpg('a.jpg', 300, 400);
    await tester.pumpWidget(MaterialApp(
      home: CornersPage(path: p, find: (_) async => const [math.Point(0.2, 0.2), math.Point(0.8, 0.2), math.Point(0.8, 0.8), math.Point(0.2, 0.8)]),
    ));
    await settle(tester, () => find.byType(CustomPaint).evaluate().isNotEmpty && find.byType(CircularProgressIndicator).evaluate().isEmpty);
    expect(find.text(tr('corner.found')), findsOneWidget);
    await tester.drag(find.byType(Image), const Offset(-30, -60), warnIfMissed: false);
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  testWidgets('photos to the PC wait while it is off, in order, and are gone once there (beta.240)', (tester) async {
    final s = await open(tester);
    await tester.runAsync(() async {
      final d = DesktopDiscovery();
      final pc = s.byId('pc')!;
      final root = Directory('${dir.path}/snaps');
      var on = false;
      final sent = <String>[];
      SnapQueue queue() => SnapQueue(s, d, root: () async => root, send: (_, f) async {
            if (!on) return false;
            sent.add(f.uri.pathSegments.last);
            return true;
          });
      final q = queue();
      await q.load();
      for (var i = 0; i < 3; i++) {
        await q.add(pc, File(jpg('x$i.jpg', 8, 8)));
      }
      expect((q.waiting('pc'), q.sent('pc')), (3, 0));
      expect(File('${dir.path}/x0.jpg').existsSync(), isFalse);
      q.dispose();
      // Keepnear opened again: goes on by itself when the PC is there.
      on = true;
      d.reached('pc', true);
      final again = queue();
      await again.load();
      for (var i = 0; i < 100 && again.sent('pc') < 3; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(again.waiting('pc'), 0);
      expect(sent, [...sent]..sort());
      expect(sent.length, 3);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(root.listSync(recursive: true).whereType<File>(), isEmpty);
      again.dispose();
    });
  });
}
