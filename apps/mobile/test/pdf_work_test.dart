// apps/mobile/test/pdf_work_test.dart
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:localroll_mobile/l10n/l10n.dart';
import 'package:localroll_mobile/services/discovery.dart';
import 'package:localroll_mobile/services/media_saver.dart';
import 'package:localroll_mobile/services/mobile_settings.dart';
import 'package:localroll_mobile/services/my_library.dart';
import 'package:localroll_mobile/ui/arrange_pages.dart';
import 'package:localroll_mobile/ui/home_look.dart';
import 'package:localroll_mobile/ui/pdf_work_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  late Directory dir;
  final jpg = Uint8List.fromList(img.encodeJpg(img.Image(width: 210, height: 297)..clear(img.ColorRgb8(255, 255, 255))));
  setUp(() {
    dir = Directory.systemTemp.createTempSync('lr_pdf');
    PdfWorkPage.lastSignature = null;
  });
  tearDown(() => dir.deleteSync(recursive: true));

  void phone(WidgetTester t, [String lang = 'de']) {
    t.view.physicalSize = const Size(360 * 3, 740 * 3);
    t.view.devicePixelRatio = 3;
    addTearDown(t.view.reset);
    applyLocale(Locale(lang)); // long words
  }

  Future<MobileSettings> ready(WidgetTester t, {int pages = 2}) async {
    phone(t);
    SharedPreferences.setMockInitialValues({});
    final m = t.binding.defaultBinaryMessenger;
    m.setMockMethodCallHandler(const MethodChannel('plugins.flutter.io/path_provider'), (_) async => dir.path);
    MyLibrary.rootDir = MediaSaver.filesFolder;
    m.setMockMethodCallHandler(const MethodChannel('localroll/pdf'), (c) async => c.method == 'count' ? pages : jpg);
    return (await t.runAsync(MobileSettings.load))!;
  }

  Future<void> until(WidgetTester t, bool Function() ok) async {
    for (var i = 0; i < 500 && !ok(); i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
      await t.pump(const Duration(milliseconds: 40));
    }
    expect(ok(), isTrue);
  }

  bool seen(String key, [Map<String, Object> args = const {}]) => find.text(tr(key, args)).evaluate().isNotEmpty;

  /// From a page before it, so that leaving can be seen.
  Future<void> open(WidgetTester t, MobileSettings s, String path) async {
    await t.pumpWidget(MaterialApp(
      home: Builder(
        builder: (c) => TextButton(
          onPressed: () => Navigator.of(c).push(MaterialPageRoute(builder: (_) => PdfWorkPage(settings: s, discovery: DesktopDiscovery(), files: [path]))),
          child: const Text('go'),
        ),
      ),
    ));
    await t.tap(find.text('go'));
    await until(t, () => find.byType(AspectRatio).evaluate().isNotEmpty);
    await t.pump(const Duration(milliseconds: 500));
  }

  Future<void> sign(WidgetTester t) async {
    await t.tap(find.text(tr('ptool.sign')));
    await t.pump();
    await t.pump(const Duration(milliseconds: 400));
    await t.timedDragFrom(t.getCenter(find.byType(AlertDialog)) - const Offset(60, 20), const Offset(110, 30), const Duration(milliseconds: 200));
    await t.pump();
    await t.tap(find.text(tr('sig.ok')));
    await until(t, () => seen('pdfw.ok'));
  }

  testWidgets('sign on the page itself: moved, sized, undone, a big Save; someone else\'s file stays as it is (beta.242)', (t) async {
    final s = await ready(t);
    final src = File('${dir.path}/Vertrag.pdf')..writeAsStringSync('theirs');
    await open(t, s, src.path);
    expect(seen('ptool.save'), isFalse);
    expect(find.text('1 / 2'), findsOneWidget);

    await sign(t);
    expect(find.byType(Slider), findsOneWidget);
    await t.drag(find.byType(Slider), const Offset(40, 0));
    await t.pump();
    await t.dragFrom(const Offset(180, 300), const Offset(-60, -80));
    await t.pump();
    await t.tap(find.text(tr('pdfw.ok')));
    await t.pump();
    expect(seen('ptool.save'), isTrue);
    expect(seen('pdfw.unsaved'), isTrue);

    // Taken back step by step: moved, sized, laid.
    for (var i = 0; i < 3; i++) {
      await t.tap(find.byIcon(Icons.undo_rounded));
      await t.pump();
    }
    expect(seen('ptool.save'), isFalse);

    // Again; leaving asks; saved from there.
    await t.tap(find.text(tr('ptool.sign')));
    await t.pump();
    await t.pump(const Duration(milliseconds: 400));
    expect(seen('pdfw.last_sign'), isTrue);
    await t.tap(find.text(tr('pdfw.last_sign')));
    await until(t, () => seen('pdfw.ok'));
    await t.tap(find.byIcon(Icons.arrow_back_rounded));
    await t.pump();
    await t.pump(const Duration(milliseconds: 400));
    expect(seen('pdfw.leave_title'), isTrue);
    expect(t.takeException(), isNull);
    await t.tap(find.text(tr('ptool.save')).last);
    await until(t, () => find.text('go').evaluate().isNotEmpty);
    expect(src.readAsStringSync(), 'theirs');
    final made = dir.listSync(recursive: true).whereType<File>().where((f) => f.path.endsWith('Vertrag ${tr('pdfw.changed_name')}.pdf') && !f.path.contains('lr_tools')).toList();
    expect(made.length, 1);
    expect(String.fromCharCodes(made.single.readAsBytesSync().take(4)), '%PDF');

    // That copy is ours: saved into itself, no third file.
    await open(t, s, made.single.path);
    await until(t, () => seen('pdfw.saved'));
    final size = made.single.lengthSync();
    await t.tap(find.byIcon(Icons.more_vert));
    await t.pump();
    await t.pump(const Duration(milliseconds: 400));
    await t.tap(find.text(tr('ptool.delete_page')));
    await t.pump();
    await t.pump(const Duration(milliseconds: 400));
    await t.tap(find.text(tr('ptool.save')));
    await until(t, () => !seen('ptool.save') && made.single.lengthSync() != size);
    expect(made.single.parent.listSync().length, 1);
    await t.pump(const Duration(seconds: 5));
  });

  testWidgets('leaving without saving, or staying (beta.242)', (t) async {
    final s = await ready(t, pages: 1);
    await open(t, s, (File('${dir.path}/a.pdf')..writeAsStringSync('x')).path);
    await sign(t);
    Future<void> back() async {
      await t.binding.handlePopRoute();
      await t.pump();
      await t.pump(const Duration(milliseconds: 400));
    }

    await back();
    await t.tap(find.text(tr('pdfw.leave_stay')));
    await t.pump(const Duration(milliseconds: 400));
    expect(find.byType(PdfWorkPage), findsOneWidget);
    await back();
    await t.tap(find.text(tr('pdfw.leave_nosave')));
    await until(t, () => find.byType(PdfWorkPage).evaluate().isEmpty);
  });

  testWidgets('pages in order: dragged, turned, taken out, added (beta.242)', (t) async {
    phone(t);
    List<ArrangeItem>? got;
    ArrangeItem item(String n) => ArrangeItem(data: n, look: () async => jpg);
    await t.pumpWidget(MaterialApp(
      home: Builder(
        builder: (c) => TextButton(
          onPressed: () async => got = await Navigator.of(c).push(MaterialPageRoute<List<ArrangeItem>>(
            builder: (_) => ArrangePagesPage(items: [item('a'), item('b'), item('c')], addLabel: tr('pdfw.add_photos'), doneLabel: tr('pdfw.make'), onAdd: () async => [item('d')]),
          )),
          child: const Text('go'),
        ),
      ),
    ));
    await t.tap(find.text('go'));
    await t.pumpAndSettle();
    final g = await t.startGesture(t.getCenter(find.text('1')) - const Offset(40, 60));
    await t.pump(const Duration(milliseconds: 400));
    await g.moveTo(t.getCenter(find.text('2')) - const Offset(40, 60));
    await t.pump();
    await g.up();
    await t.pumpAndSettle();
    await t.tap(find.byIcon(Icons.rotate_right_rounded).first); // now b
    await t.pump();
    await t.tap(find.byIcon(Icons.close_rounded).at(2)); // c
    await t.pump();
    await t.tap(find.text(tr('pdfw.add_photos')));
    await t.pumpAndSettle();
    expect(t.takeException(), isNull);
    await t.tap(find.text(tr('pdfw.make')));
    await t.pumpAndSettle();
    expect([for (final i in got!) '${i.data}${i.turns}'], ['b1', 'a0', 'd0']);
  });

  testWidgets('Home: names in full, also with large letters (beta.242)', (t) async {
    phone(t);
    for (final lang in ['de', 'ru', 'zh', 'ar']) {
      applyLocale(Locale(lang));
      await t.pumpWidget(MediaQuery(
        data: const MediaQueryData(size: Size(360, 740), textScaler: TextScaler.linear(1.3)),
        child: MaterialApp(
          useInheritedMediaQuery: true,
          home: Scaffold(
            body: ListView(padding: const EdgeInsets.all(16), children: [
              HomeBackupRow(title: tr('home.left', {'count': 1234}), sub: tr('home.auto_is_off'), done: false, button: tr('home.backup_short'), onButton: () {}, onTap: () {}),
              HomeTiles(tiles: [
                for (final k in ['ptool.pdf', 'ptool.editImage', 'ptool.compress', 'home.act_send', 'home.cleanup'])
                  HomeTile(Icons.abc, Colors.blue, tr(k), k == 'home.cleanup' ? tr('home.tile_free_sub', {'size': '1.3 GB'}) : tr('${k}_sub'), () {}),
              ]),
            ]),
          ),
        ),
      ));
      await t.pump();
      expect(t.takeException(), isNull, reason: lang);
    }
  });
}
