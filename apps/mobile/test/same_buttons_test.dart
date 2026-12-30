// apps/mobile/test/same_buttons_test.dart
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:localroll_mobile/l10n/l10n.dart';
import 'package:localroll_mobile/services/clip_maker.dart';
import 'package:localroll_mobile/services/discovery.dart';
import 'package:localroll_mobile/services/mobile_settings.dart';
import 'package:localroll_mobile/services/my_library.dart';
import 'package:localroll_mobile/ui/my_library_page.dart';
import 'package:localroll_mobile/ui/open_file.dart';
import 'package:localroll_mobile/ui/select_actions.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  testWidgets('received files: the same buttons chosen and open; undo (beta.248)', (t) async {
    t.view.physicalSize = const Size(360 * 3, 740 * 3);
    t.view.devicePixelRatio = 3;
    addTearDown(t.view.reset);
    applyLocale(const Locale('de')); // long words
    SharedPreferences.setMockInitialValues({});
    final dir = Directory.systemTemp.createTempSync('lr_same');
    addTearDown(() => dir.deleteSync(recursive: true));
    final m = t.binding.defaultBinaryMessenger;
    m.setMockMethodCallHandler(const MethodChannel('plugins.flutter.io/path_provider'), (_) async => '${dir.path}/app');
    MyLibrary.rootDir = () async => Directory('${dir.path}/mine');
    final lib = MyLibrary.instance;
    final settings = (await t.runAsync(MobileSettings.load))!;
    final discovery = DesktopDiscovery();
    ClipEnv.settings = settings;
    ClipEnv.discovery = discovery;
    addTearDown(() => ClipEnv.settings = ClipEnv.discovery = null);
    await t.runAsync(() async {
      for (final n in ['one.txt', 'two.txt']) {
        final f = File('${dir.path}/mine/$n');
        await f.create(recursive: true);
        await f.writeAsString('hello $n');
        await lib.addFile(f.path, MyKind.document, fromId: 'pc', fromName: 'PC');
      }
    });

    /// Real file work, then the frames it leads to.
    Future<void> settle() async {
      for (var i = 0; i < 6; i++) {
        await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 40)));
        await t.pump(const Duration(milliseconds: 200));
      }
    }

    Finder bar(String key) => find.descendant(of: find.byType(ActionBar), matching: find.text(tr(key)));

    // Held down on Home: open with that one chosen.
    final one = lib.items.firstWhere((i) => i.name == 'one.txt');
    await t.pumpWidget(MaterialApp(home: MyLibraryPage(settings: settings, discovery: discovery, pick: one.id)));
    await settle();
    for (final k in ['send.to_dots', 'sel.share', 'sel.delete', 'sel.more', 'home.clear_selection']) {
      expect(bar(k), findsOneWidget, reason: k);
    }
    expect(t.takeException(), isNull);
    await t.tap(bar('home.clear_selection'));
    await settle();
    expect(find.byType(ActionBar), findsNothing);

    // Held down in the list, deleted, taken back.
    await t.longPress(find.text('one.txt'));
    await settle();
    await t.tap(bar('sel.delete'));
    await settle();
    await t.tap(find.text(tr('mylib.delete')).last);
    await settle();
    expect(lib.items.map((i) => i.name), ['two.txt']);
    expect(lib.trash.length, 1);
    await t.tap(find.text(tr('ink.undo')));
    await settle();
    expect(lib.items.length, 2);
    expect(File('${dir.path}/mine/one.txt').existsSync(), isTrue);

    // Open: the same four; deleting goes back to the list.
    await t.tap(find.text('two.txt'));
    await settle();
    expect(find.byType(TextViewPage), findsOneWidget);
    for (final k in ['send.to_dots', 'sel.share', 'sel.delete', 'sel.more']) {
      expect(bar(k), findsOneWidget, reason: k);
    }
    await t.tap(bar('sel.delete'));
    await settle();
    await t.tap(find.text(tr('mylib.delete')).last);
    await settle();
    await settle();
    expect(find.byType(TextViewPage), findsNothing);
    expect(find.byType(MyLibraryPage), findsOneWidget);
    expect(lib.items.map((i) => i.name), ['one.txt']);
    expect(find.text(tr('ink.undo')), findsOneWidget);

    // Not one of these (a file of the PC): nothing to delete.
    final pc = File('${dir.path}/pc.txt')..writeAsStringSync('x');
    await t.pumpWidget(MaterialApp(home: Scaffold(bottomNavigationBar: FileBar(path: pc.path, name: 'pc.txt'))));
    await settle();
    expect(bar('sel.delete'), findsNothing);
    expect(bar('sel.share'), findsOneWidget);
    expect(t.takeException(), isNull);
    await t.pump(const Duration(seconds: 10));
  });
}
