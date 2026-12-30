// apps/desktop/test/library_filter_test.dart
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:localroll_core/localroll_core.dart' hide LibraryPage;
import 'package:localroll_desktop/app_services.dart';
import 'package:localroll_desktop/l10n/l10n.dart';
import 'package:localroll_desktop/services/library_filter.dart';
import 'package:localroll_desktop/services/library_index.dart';
import 'package:localroll_desktop/services/settings.dart';
import 'package:localroll_desktop/ui/format.dart';
import 'package:localroll_desktop/ui/library_filter_bar.dart';
import 'package:localroll_desktop/ui/library_page.dart';

const mb = 1 << 20;

/// LOOK=folder: pictures of the page are kept there.
final String? look = Platform.environment['LOOK'];

void main() {
  test('conditions: rows all fit, within a row any does; days by either date (beta.246)', () {
    final now = DateTime(2026, 12, 30, 9);
    bool fits(LibraryFilter f, {String name = 'a.mp4', DateTime? taken, DateTime? received, int size = 5 * mb, String from = 'anna'}) => f.fits(
        type: LibType.ofName(name), taken: taken ?? now, received: received ?? now, size: size, sender: from, now: now);

    expect([for (final n in ['A.PDF', 'b.docx', 'c.csv', 'd.pptx', 'e.txt', 'f.mp3', 'g.7z', 'h.exe', 'i.HEIC', 'j.mov']) LibType.ofName(n)],
        [LibType.pdf, LibType.word, LibType.excel, LibType.slides, LibType.text, LibType.audio, LibType.zip, LibType.other, LibType.photo, LibType.video]);

    final f = LibraryFilter();
    expect(f.isEmpty, isTrue);
    expect(fits(f), isTrue);
    f.types.addAll([LibType.video, LibType.pdf]);
    f.sizes.add(LibSize.to1g);
    expect(fits(f), isFalse);
    expect(fits(f, size: 100 * mb), isTrue);
    expect(fits(f, size: 1 << 30), isFalse);
    expect(fits(f, name: 'x.pdf', size: 200 * mb), isTrue);
    expect(fits(f, name: 'x.jpg', size: 200 * mb), isFalse);
    f.senders.add('ben');
    expect(fits(f, size: 200 * mb), isFalse);
    expect(f.count, 4);
    f.clear();

    f.when = LibWhen.lastYear;
    expect(fits(f, taken: DateTime(2025, 12, 31, 23, 59)), isTrue);
    expect(fits(f, taken: DateTime(2026)), isFalse);
    f.byReceived = true;
    expect(fits(f, taken: DateTime(2025, 6)), isFalse);
    f.when = LibWhen.week;
    expect(fits(f, received: DateTime(2026, 12, 24)), isTrue);
    expect(fits(f, received: DateTime(2026, 12, 23, 23)), isFalse);
    f
      ..when = LibWhen.range
      ..first = DateTime(2026, 3, 1)
      ..last = DateTime(2026, 3, 2);
    expect(fits(f, received: DateTime(2026, 3, 2, 22)), isTrue);
    expect(fits(f, received: DateTime(2026, 3, 3)), isFalse);
  });

  testWidgets('the library page: three named buttons, conditions, chips, select these, order (beta.246)', (t) async {
    if (look != null) {
      for (final (n, p) in [('Roboto', '/home/claude/scratch/sc.otf'), ('FlutterTest', '/home/claude/scratch/sc.otf'), ('MaterialIcons', '/opt/fl/flutter/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf')]) {
        await t.runAsync(() => (FontLoader(n)..addFont(File(p).readAsBytes().then(ByteData.sublistView))).load());
      }
    }
    applyLocale(Locale(look == null ? 'de' : 'zh')); // long words
    t.view.physicalSize = const Size(1690, 860);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    final sep = Platform.pathSeparator;
    final dir = Directory.systemTemp.createTempSync('lr_libf');
    t.binding.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('plugins.flutter.io/path_provider'), (_) async => dir.path);
    late AppServices s;
    await t.runAsync(() async {
      final set = await AppSettings.loadFrom(Directory('${dir.path}${sep}data'));
      set
        ..libraryPath = '${dir.path}${sep}Library'
        ..docsFolder = 'Docs'
        ..otherFolder = 'Other';
      final lib = LibraryIndex(set.libraryPath, stateFile: set.libraryStateFile);
      final now = DateTime.now().millisecondsSinceEpoch;
      const day = 86400000;
      for (final (n, size, ago, from) in [
        ('beach.jpg', 3 * mb, 0, 'Anna'),
        ('dog.mp4', 180 * mb, 2, 'Anna'),
        ('party.mp4', 620 * mb, 500, 'Ben'),
        ('short.mp4', 8 * mb, 500, 'Ben'),
        ('screenshot_1.png', mb ~/ 2, 1, 'Ben'),
      ]) {
        lib.add(MediaItem(relPath: '2026/$n', name: n, size: size, kind: MediaKind.fromName(n), captureMs: now - ago * day, receivedMs: now, deviceId: from, deviceName: from, assetId: n));
      }
      for (final n in ['Docs${sep}lease.pdf', 'Docs${sep}plan.docx', 'Other${sep}song.mp3']) {
        final f = File('${set.libraryPath}$sep$n');
        await f.parent.create(recursive: true);
        await f.writeAsBytes(List.filled(2 * mb, 1));
      }
      s = AppServices.still(set, lib);
    });
    await t.pumpWidget(MaterialApp(home: Scaffold(body: LibraryPage(services: s))));
    Future<void> settle([int n = 12]) async {
      for (var i = 0; i < n; i++) {
        await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
        await t.pump(const Duration(milliseconds: 60));
      }
    }

    Future<void> snap(String n) async {
      if (look == null) return;
      await t.runAsync(() async {
        final i = await (t.binding.renderViews.first.debugLayer! as OffsetLayer).toImage(Offset.zero & t.view.physicalSize);
        File('$look/$n.png').writeAsBytesSync((await i.toByteData(format: ui.ImageByteFormat.png))!.buffer.asUint8List());
      });
    }

    Finder choice(String label) => find.widgetWithText(LibChoice, label);
    Future<void> press(Finder f) async {
      await t.ensureVisible(f);
      await t.tap(f);
      await settle(3);
    }

    List<String> cellNames() => find.byWidgetPredicate((w) => w.runtimeType.toString() == '_Box').evaluate().map((e) => '${e.widget.key}').toList();
    String result(int n, int size) => tr('pick.result', {'count': n, 'size': formatBytes(size)});

    await settle();
    expect(t.takeException(), isNull);
    expect(find.byType(LibBarButton), findsNWidgets(3));
    await snap('plain');
    // One row: the quick choices beside the search box.
    double y(Finder f) => t.getCenter(f).dy;
    final docsTab = find.text(tr('library.filter_docs'));
    expect((y(docsTab) - y(find.byType(TextField))).abs(), lessThan(look == null ? 60 : 4));
    final photos = t.getTopLeft(find.byWidgetPredicate((w) => w.runtimeType.toString() == '_Box').first);
    await press(find.text(tr('libf.filter')));
    expect(t.takeException(), isNull);
    await press(choice(tr('library.filter_videos')));
    // The same as the quick choice "Videos": no row of chips, nothing moves.
    expect(find.byType(LibraryChosen), findsNothing);
    expect(cellNames(), hasLength(3));
    expect(t.getTopLeft(find.byWidgetPredicate((w) => w.runtimeType.toString() == '_Box').first), photos);
    await press(choice('100 MB – 1 GB'));
    expect(find.text(result(2, 800 * mb)), findsOneWidget);
    await press(find.textContaining('Ben · '));
    expect(find.text(result(1, 620 * mb)), findsOneWidget);
    await snap('filter');

    // Taken off by their chips; documents too.
    await press(find.descendant(of: find.byType(LibraryChosen), matching: find.textContaining('Ben · ')));
    expect(find.text(result(2, 800 * mb)), findsOneWidget);
    await press(find.text(tr('libf.clear')));
    expect(find.byType(LibraryChosen), findsNothing);
    await press(choice('PDF'));
    await press(choice(tr('libf.audio')));
    expect(find.text(result(2, 4 * mb)), findsOneWidget);
    // A click beside the list closes it, and opens nothing.
    await t.tapAt(const Offset(80, 700));
    await settle(3);
    expect(find.byType(LibraryFilterPanel), findsNothing);
    expect(find.byType(LibraryPage), findsOneWidget);

    // "Select these" = exactly those.
    await press(find.text(tr('pick.select')));
    expect(find.text(tr('lib.selected_size', {'count': 2, 'size': formatBytes(4 * mb)})), findsOneWidget);
    expect(t.takeException(), isNull);
    await press(find.byIcon(Icons.close).first);

    // Smart album by name, without the picture model.
    await press(find.text(tr('libf.clear')));
    await press(find.text(tr('libf.filter')));
    await press(choice(tr('smart.screens')));
    expect(find.text(result(1, mb ~/ 2)), findsOneWidget);
    await press(find.text(tr('libf.clear')));

    // On the Documents tab a condition stays with documents.
    await press(docsTab);
    expect(find.byType(LibraryChosen), findsNothing);
    await press(choice('1 – 10 MB'));
    expect(find.text(result(2, 4 * mb)), findsOneWidget);
    await press(find.text(tr('libf.clear')));

    // By size: the largest first.
    await press(find.text(tr('libf.view')));
    await press(choice(tr('pcfiles.biggest')));
    await snap('view');
    expect(t.takeException(), isNull);
    final cells = find.byWidgetPredicate((w) => w.runtimeType.toString() == '_Box').evaluate().map((e) => '${e.widget.key}').toList();
    expect(cells.first, contains('party.mp4'));
    expect(cells[1], contains('dog.mp4'));
    await press(find.text(tr('aipack.more')));
    await snap('more');
    expect(find.byType(LibraryViewPanel), findsNothing);
    expect(t.takeException(), isNull);
    await press(find.text(tr('libf.copies')));
    expect(find.text(tr('libf.no_copies')), findsOneWidget);
    expect(find.byType(LibraryMorePanel), findsNothing);

    // Nothing found: look on the whole PC.
    await t.enterText(find.byType(TextField), 'qqzz');
    await settle(3);
    expect(find.text(tr('pcfiles.find_btn')), findsOneWidget);
    await t.enterText(find.byType(TextField), '');

    // A narrow window: two rows, everything still there.
    t.view.physicalSize = const Size(900, 700);
    await settle(3);
    expect(t.takeException(), isNull);
    expect(y(docsTab), greaterThan(y(find.byType(TextField)) + 20));
    await press(find.text(tr('libf.filter')));
    expect(t.takeException(), isNull);
    await snap('narrow');

    await t.pumpWidget(const SizedBox());
    await settle(3);
    for (var i = 0; i < 8; i++) {
      await settle(2);
      await t.pump(const Duration(seconds: 16));
    }
    dir.deleteSync(recursive: true);
  });
}
