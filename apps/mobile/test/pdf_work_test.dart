// apps/mobile/test/pdf_work_test.dart
import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:localroll_ink/localroll_ink.dart';
import 'package:localroll_mobile/l10n/l10n.dart';
import 'package:localroll_mobile/services/discovery.dart';
import 'package:localroll_mobile/services/media_saver.dart';
import 'package:localroll_mobile/services/mobile_settings.dart';
import 'package:localroll_mobile/services/my_library.dart';
import 'package:localroll_mobile/services/pdf_layers.dart';
import 'package:localroll_mobile/ui/arrange_pages.dart';
import 'package:localroll_mobile/ui/home_look.dart';
import 'package:localroll_mobile/ui/ink_editor_page.dart';
import 'package:localroll_mobile/ui/pdf_work_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  late Directory dir;
  final jpg = Uint8List.fromList(img.encodeJpg(img.Image(width: 210, height: 297)..clear(img.ColorRgb8(255, 255, 255))));
  setUpAll(() async {
    for (final f in ['DateHand', 'DateHandCn']) {
      await (FontLoader(f)..addFont(File('assets/fonts/$f.ttf').readAsBytes().then(ByteData.sublistView))).load();
    }
  });
  setUp(() {
    dir = Directory.systemTemp.createTempSync('lr_pdf');
    SignKept.drop();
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

  Future<void> sign(WidgetTester t, {bool date = false}) async {
    await t.tap(find.text(tr('ptool.sign')));
    await until(t, () => seen('pdfw.first_sign'));
    await t.pump(const Duration(milliseconds: 400));
    if (date) {
      await t.tap(find.text(tr('pdfw.with_date')));
      await t.pump(const Duration(milliseconds: 300));
    }
    await t.tap(find.text(tr('pdfw.first_sign')));
    await until(t, () => find.byType(AlertDialog).evaluate().isNotEmpty);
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
    await until(t, () => seen('pdfw.last_sign'));
    await t.pump(const Duration(milliseconds: 400));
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

  testWidgets('drawn, signed and dated: after saving and opening again each can still be taken off; goes with the PDF (beta.244)', (t) async {
    final s = await ready(t, pages: 1);
    final src = File('${dir.path}/Miete.pdf')..writeAsStringSync('theirs, clean');
    await open(t, s, src.path);

    // Two curved strokes: taken back one by one.
    await t.tap(find.text(tr('pdfw.draw')));
    await until(t, () => find.byType(InkEditorPage).evaluate().isNotEmpty);
    await t.pump(const Duration(milliseconds: 500));
    Future<void> curve(double y) async {
      final g = await t.startGesture(Offset(100, y));
      for (final o in [const Offset(20, -30), const Offset(30, -20), const Offset(30, 20), const Offset(20, 30)]) {
        await g.moveBy(o);
        await t.pump(const Duration(milliseconds: 20));
      }
      await g.up();
      await t.pump(const Duration(milliseconds: 500));
    }

    await curve(250);
    await curve(350);
    await t.tap(find.text(tr('ink.done')));
    await until(t, () => find.byType(InkEditorPage).evaluate().isEmpty);
    await t.pump(const Duration(milliseconds: 500));
    final undo = find.byIcon(Icons.undo_rounded);
    await t.tap(undo);
    await t.pump();
    expect(undo, findsOneWidget); // the first one is still there
    await t.tap(undo);
    await t.pump();
    expect(undo, findsNothing);

    await t.tap(find.text(tr('pdfw.draw')));
    await until(t, () => find.byType(InkEditorPage).evaluate().isNotEmpty);
    await t.pump(const Duration(milliseconds: 500));
    await curve(250);
    await curve(350);
    await t.tap(find.text(tr('ink.done')));
    await until(t, () => find.byType(InkEditorPage).evaluate().isEmpty);
    await t.pump(const Duration(milliseconds: 500));
    await sign(t, date: true);
    await t.tap(find.text(tr('pdfw.ok')));
    await t.pump();
    await t.tap(find.text(tr('ptool.save')));
    await until(t, () => !seen('ptool.save'));
    await t.pump(const Duration(seconds: 5));

    final made = dir.listSync(recursive: true).whereType<File>().firstWhere((f) => f.path.endsWith('Miete ${tr('pdfw.changed_name')}.pdf') && !f.path.contains('lr_tools'));
    expect(src.readAsStringSync(), 'theirs, clean');
    var kept = (await t.runAsync<List<WorkPage>?>(() => PdfLayers.open(made.path)))!;
    expect(File(kept.single.path).readAsStringSync(), 'theirs, clean');
    expect(kept.single.laid.length, 2);
    expect(kept.single.laid[1].day!.day, DateTime.now().day);
    expect(kept.single.laid[1].hand, isTrue);
    // Large enough to be found, beside the signature and inside the page.
    final name = kept.single.laid[0].rect(210 / 297), date = kept.single.laid[1].rect(210 / 297);
    expect(date.height, closeTo(0.048 * 210 / 297, 0.004));
    expect(date.left, greaterThan(name.right));
    expect(date.right, lessThan(1));
    expect([for (final n in kept.single.notes) n.inks.length], [2]);

    // Opened again: touching the curve itself picks it.
    SignKept.drop();
    await t.tap(find.byIcon(Icons.arrow_back_rounded));
    await until(t, () => find.byType(PdfWorkPage).evaluate().isEmpty);
    await open(t, s, made.path);
    final first = kept.single.notes.single.inks.first;
    final box = t.getRect(find.byType(AspectRatio).last);
    final p = first.points[first.points.length ~/ 2];
    await t.tapAt(box.topLeft + Offset(p.dx * box.width, p.dy * box.height));
    await t.pump();
    expect(seen('pdfw.del_mark'), isTrue);
    await t.tap(find.text(tr('pdfw.del_mark')));
    await t.pump();
    await t.tap(find.text(tr('ptool.save')));
    await until(t, () => !seen('ptool.save'));
    await t.pump(const Duration(seconds: 5));
    kept = (await t.runAsync<List<WorkPage>?>(() => PdfLayers.open(made.path)))!;
    expect(kept.single.notes.single.inks.length, 1);
    expect(kept.single.laid.length, 2);

    // Renamed: still there. Deleted for good: nothing is left behind.
    final layers = Directory('${dir.path}/pdf_layers');
    final item = MyLibrary.instance.items.firstWhere((i) => made.path.endsWith(i.name));
    await t.runAsync(() async {
      await MyLibrary.instance.rename(item, 'Neu.pdf');
      await MyLibrary.instance.reconcile();
      expect(layers.listSync().length, 1);
      expect(await PdfLayers.open((await MyLibrary.instance.pathOf(item))!), isNotNull);
      await MyLibrary.instance.delete([item]);
      await MyLibrary.instance.reconcile();
      expect(layers.listSync().length, 1);
      await MyLibrary.instance.purge([item]);
      expect(layers.listSync(), isEmpty);
    });
    // The signature is kept for next time, until it is removed.
    expect(File('${dir.path}/signature.png').existsSync(), isTrue);
    await t.runAsync(SignKept.forget);
    expect(File('${dir.path}/signature.png').existsSync(), isFalse);
  });

  testWidgets('date: other look, by hand, removed (beta.244)', (t) async {
    final s = await ready(t, pages: 1);
    await open(t, s, (File('${dir.path}/a.pdf')..writeAsStringSync('x')).path);
    await t.tap(find.byIcon(Icons.more_vert));
    await t.pump();
    await t.pump(const Duration(milliseconds: 400));
    await t.tap(find.text(tr('pdfw.date_today')));
    await until(t, () => seen('pdfw.date_hand'));
    expect(t.takeException(), isNull);
    final now = DateTime.now();
    // Written by hand, unless printed letters are wanted (beta.246).
    bool hand() => t.widget<FilterChip>(find.widgetWithText(FilterChip, tr('pdfw.hand_font'))).selected;
    expect(hand(), isTrue);
    await t.tap(find.text(tr('pdfw.hand_font')));
    await until(t, () => !hand());
    expect(await SignKept.hand(), isFalse);
    await t.tap(find.text(tr('pdfw.hand_font')));
    await until(t, hand);
    await t.ensureVisible(find.text(DateLook.text(now, 1)));
    await t.pump(const Duration(milliseconds: 400));
    await t.tap(find.text(DateLook.text(now, 1)));
    await until(t, () => t.widget<ChoiceChip>(find.widgetWithText(ChoiceChip, DateLook.text(now, 1))).selected);
    expect(await SignKept.look(), 1);
    await t.tap(find.text(tr('pdfw.date_hand')));
    await until(t, () => find.byType(AlertDialog).evaluate().isNotEmpty);
    await t.pump(const Duration(milliseconds: 400));
    await t.timedDragFrom(t.getCenter(find.byType(AlertDialog)) - const Offset(60, 20), const Offset(110, 30), const Duration(milliseconds: 200));
    await t.pump();
    await t.tap(find.descendant(of: find.byType(AlertDialog), matching: find.text(tr('pdfw.ok'))));
    await until(t, () => find.byType(Slider).evaluate().isNotEmpty);
    await t.tap(find.byIcon(Icons.delete_outline_rounded));
    await t.pump();
    expect(find.byType(Slider), findsNothing);
    expect(File('${dir.path}/signature.png').existsSync(), isFalse);
  });

  testWidgets('drawing: undo, eraser, clear all (beta.244)', (t) async {
    phone(t);
    List<Note>? out;
    await t.pumpWidget(MaterialApp(
      home: Builder(
        builder: (c) => TextButton(
          onPressed: () async => out = await Navigator.of(c).push(MaterialPageRoute<List<Note>>(builder: (_) => InkEditorPage(notes: [], aspect: 0.7, background: const ColoredBox(color: Colors.white)))),
          child: const Text('go'),
        ),
      ),
    ));
    await t.tap(find.text('go'));
    await t.pumpAndSettle();
    Future<void> line(double y) async {
      await t.timedDragFrom(Offset(80, y), const Offset(180, 0), const Duration(milliseconds: 200));
      await t.pump(const Duration(milliseconds: 500));
    }

    for (final y in [200.0, 260.0, 320.0]) {
      await line(y);
    }
    await t.tap(find.text(tr('ink.undo')));
    await t.pump();
    await line(320);
    await t.tap(find.text(tr('ink.eraser')));
    await t.pump();
    // One wipe down through two of them; one step brings both back.
    await t.timedDragFrom(const Offset(160, 170), const Offset(0, 110), const Duration(milliseconds: 100));
    await t.pump(const Duration(milliseconds: 500));
    await t.tap(find.text(tr('ink.undo')));
    await t.pump();
    await t.tapAt(const Offset(160, 262));
    await t.pump(const Duration(milliseconds: 500));
    await t.tap(find.text(tr('ink.more')));
    await t.pump();
    expect(t.takeException(), isNull);
    await t.tap(find.text(tr('ink.clear')));
    await t.pump();
    await t.tap(find.text(tr('ink.undo')));
    await t.pump();
    await t.tap(find.text(tr('ink.done')));
    await t.pumpAndSettle();
    expect(out!.single.inks.length, 2);
  });

  testWidgets('one mark, then it is picked: nothing more by a second tap; grip; pen goes on (beta.247)', (t) async {
    phone(t);
    List<Note>? out;
    await t.pumpWidget(MaterialApp(
      home: Builder(
        builder: (c) => TextButton(
          onPressed: () async => out = await Navigator.of(c).push(MaterialPageRoute<List<Note>>(builder: (_) => InkEditorPage(notes: [], aspect: 0.7, background: const ColoredBox(color: Colors.white)))),
          child: const Text('go'),
        ),
      ),
    ));
    await t.tap(find.text('go'));
    await t.pumpAndSettle();
    Future<void> tap(Offset o) async {
      await t.tapAt(o);
      await t.pump(const Duration(milliseconds: 500));
    }

    Future<void> tool(String k) async {
      await t.ensureVisible(find.text(tr(k)));
      await t.pump(const Duration(milliseconds: 300));
      await t.tap(find.text(tr(k)));
      await t.pump(const Duration(milliseconds: 300));
    }

    bool picked() => find.text(tr('ink.hint_picked')).evaluate().isNotEmpty;

    await tool('ink.more');
    await tool('ink.tool_check');
    final sheet = t.getRect(find.byType(AspectRatio).last);
    await tap(const Offset(180, 250));
    expect(picked(), isTrue);
    expect(t.getRect(find.byType(AspectRatio).last), sheet); // nothing jumps
    await tap(const Offset(180, 250)); // on it: stays picked
    expect(picked(), isTrue);
    await tap(const Offset(90, 400)); // beside it: let go of, nothing drawn
    expect(picked(), isFalse);
    await tap(const Offset(90, 400));

    // A frame, drawn; moved by its hollow middle; larger and turned by the grip.
    await tool('ink.tool_rect');
    await t.timedDragFrom(const Offset(100, 330), const Offset(80, 60), const Duration(milliseconds: 200));
    await t.pump(const Duration(milliseconds: 500));
    expect(picked(), isTrue);
    await t.timedDragFrom(const Offset(140, 360), const Offset(40, 0), const Duration(milliseconds: 200));
    await t.pump(const Duration(milliseconds: 500));
    // Middle now (180, 360), its corner about (222, 392): pulled to below.
    await t.timedDragFrom(const Offset(222, 392), const Offset(-42, 74), const Duration(milliseconds: 200));
    await t.pump(const Duration(milliseconds: 500));

    // A tool in the hand and one tapped that is there: picked instead.
    await tool('ink.tool_cross');
    await tap(const Offset(180, 250));
    expect(picked(), isTrue);

    // The pen goes on.
    await tool('ink.tool_pen');
    for (final y in [180.0, 200.0]) {
      await t.timedDragFrom(Offset(80, y), const Offset(100, 0), const Duration(milliseconds: 200));
      await t.pump(const Duration(milliseconds: 500));
    }
    await t.tap(find.text(tr('ink.done')));
    await t.pumpAndSettle();
    final inks = out!.single.inks;
    expect([for (final m in inks) m.tool], [InkTool.check, InkTool.rect, InkTool.pen, InkTool.pen]);
    final f = inks[1];
    expect(f.dx, greaterThan(0.08));
    expect(f.scale, closeTo(106 / 53, 0.15));
    expect(f.rotation, closeTo(math.pi / 2 - math.atan2(32, 42), 0.1));
  });

  testWidgets('the whole file is deleted from the menu; one that is not kept here has no such item (beta.248)', (t) async {
    final s = await ready(t);
    final path = await t.runAsync(() async {
      final f = File('${(await MediaSaver.filesFolder()).path}/del.pdf');
      await f.create(recursive: true);
      await f.writeAsBytes(const [1, 2, 3]);
      await MyLibrary.instance.addFile(f.path, MyKind.document, fromId: 'pc', fromName: 'PC');
      return f.path;
    });
    await open(t, s, path!);
    await until(t, () => find.byIcon(Icons.more_vert).evaluate().isNotEmpty);
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 200)));
    await t.pump(const Duration(milliseconds: 300));
    await t.tap(find.byIcon(Icons.more_vert));
    await t.pump();
    await t.pump(const Duration(milliseconds: 500));
    expect(seen('ptool.delete_page'), isTrue);
    await t.tap(find.text(tr('pdfw.del_file')));
    await t.pump();
    await t.pump(const Duration(milliseconds: 500));
    await t.tap(find.text(tr('mylib.delete')).last);
    await until(t, () => find.byType(PdfWorkPage).evaluate().isEmpty);
    expect(File(path).existsSync(), isFalse);
    expect(MyLibrary.instance.trash.any((i) => i.name == 'del.pdf'), isTrue);

    final other = File('${dir.path}/pc.pdf')..writeAsBytesSync(const [1]);
    await open(t, s, other.path);
    await until(t, () => find.byIcon(Icons.more_vert).evaluate().isNotEmpty);
    await t.tap(find.byIcon(Icons.more_vert));
    await t.pump();
    await t.pump(const Duration(milliseconds: 500));
    expect(seen('ptool.delete_page'), isTrue);
    expect(seen('pdfw.del_file'), isFalse);
    await t.pump(const Duration(seconds: 10));
  });

  testWidgets('what is on a page turns with it (beta.244)', (t) async {
    await t.runAsync(() async {
      const w = 300, h = 420;
      final date = await DateLook.picture(DateTime(2026, 12, 29), 0);
      InkMark m(InkTool tool, List<Offset> p) => InkMark(id: InkMark.newId(), tool: tool, color: 0xFFFF0000, width: 0.014, points: p);
      final page = WorkPage('x', 0, laid: [Laid(date, const Offset(0.3, 0.8), 0.4)], notes: [
        Note(id: 'n', name: '', inks: [
          m(InkTool.pen, const [Offset(0.1, 0.1), Offset(0.4, 0.15), Offset(0.5, 0.3)])..dx = 0.1,
          m(InkTool.rect, const [Offset(0.6, 0.1), Offset(0.9, 0.3)])..rotation = 0.4,
          m(InkTool.text, const [Offset(0.2, 0.5)])..text = 'Lola',
          m(InkTool.check, const [Offset(0.8, 0.6)])..scale = 1.5,
        ]),
      ]);
      Future<Uint8List> shot(int width, int height, void Function(Canvas c) draw) async {
        final r = ui.PictureRecorder();
        draw(Canvas(r));
        final i = await r.endRecording().toImage(width, height);
        return (await i.toByteData())!.buffer.asUint8List();
      }

      final want = await shot(h, w, (c) {
        c
          ..translate(h.toDouble(), 0)
          ..rotate(math.pi / 2);
        paintWork(c, Size(w.toDouble(), h.toDouble()), page);
      });
      page.turnLayers(w / h);
      final got = await shot(h, w, (c) => paintWork(c, Size(h.toDouble(), w.toDouble()), page));
      var off = 0, ink = 0;
      for (var i = 3; i < want.length; i += 4) {
        if (want[i] > 128) ink++;
        if ((want[i] - got[i]).abs() > 128) off++;
      }
      expect(ink, greaterThan(1500));
      expect(off, lessThan(ink * 0.06));
    });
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
