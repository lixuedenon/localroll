// apps/mobile/test/file_bar_test.dart
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:localroll_ink/localroll_ink.dart';
import 'package:localroll_mobile/l10n/l10n.dart';
import 'package:localroll_mobile/services/clip_maker.dart';
import 'package:localroll_mobile/services/discovery.dart';
import 'package:localroll_mobile/services/mobile_settings.dart';
import 'package:localroll_mobile/services/phone_server.dart';
import 'package:localroll_mobile/ui/incoming.dart';
import 'package:localroll_mobile/ui/open_file.dart';
import 'package:localroll_mobile/ui/tools_page.dart';
import 'package:localroll_core/localroll_core.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  void phone(WidgetTester t) {
    t.view.physicalSize = const Size(360 * 3, 740 * 3);
    t.view.devicePixelRatio = 3;
    addTearDown(t.view.reset);
  }

  testWidgets('an open file offers what fits it (beta.239)', (tester) async {
    phone(tester);
    applyLocale(const Locale('de')); // long words
    SharedPreferences.setMockInitialValues({});
    final dir = Directory.systemTemp.createTempSync('lr_bar');
    addTearDown(() => dir.deleteSync(recursive: true));
    tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('plugins.flutter.io/path_provider'), (_) async => dir.path);
    ClipEnv.settings = (await tester.runAsync(MobileSettings.load))!;
    ClipEnv.discovery = DesktopDiscovery();
    addTearDown(() {
      ClipEnv.settings = null;
      ClipEnv.discovery = null;
    });
    Future<void> show(String name) => tester.pumpWidget(MaterialApp(home: Scaffold(bottomNavigationBar: FileBar(path: '/x/$name', name: name))));
    await show('a.pdf');
    expect(find.text(tr('open.sign')), findsOneWidget);
    expect(find.text(tr('open.to_pdf')), findsNothing);
    await show('a.docx');
    expect(find.text(tr('open.sign')), findsNothing);
    expect(find.text(tr('open.to_pdf')), findsOneWidget);
    expect(find.text(tr('sel.send')), findsOneWidget);
    expect(tester.takeException(), isNull);
    expect(PhoneTool.onHome, [PhoneTool.photosPdf, PhoneTool.compress, PhoneTool.editImage]);
  });

  testWidgets('blur and ID photo: no free crop, no colour (beta.239)', (tester) async {
    phone(tester);
    applyLocale(const Locale('en'));
    final jpg = Uint8List.fromList(img.encodeJpg(img.Image(width: 60, height: 80)));
    PhotoEdit? saved;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: PhotoEditor(bytes: jpg, plain: true, texts: (k) => tr('pe.$k'), onSave: (_, e) async => saved = e)),
    ));
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 200)));
    await tester.pump();
    expect(find.text(tr('pe.crop')), findsNothing);
    expect(find.text(tr('pe.adjust')), findsNothing);
    await tester.tap(find.text(tr('pe.id_photos')));
    await tester.pump();
    await tester.tap(find.text(tr('pe.id_us')));
    await tester.pump();
    expect(find.text(tr('pe.id_hint')), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.runAsync(() async {
      await tester.tap(find.text(tr('pe.save')));
      for (var i = 0; i < 100 && saved == null; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
    });
    await tester.pump();
    expect((saved?.outW, saved?.outH), (1200, 1200));
  });

  testWidgets('text that arrived: read, kept, a web address opened (beta.239)', (tester) async {
    phone(tester);
    applyLocale(const Locale('en'));
    String? kept;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (c) => TextButton(
            onPressed: () => showIncomingText(
              c,
              IncomingText(const DeviceInfo(id: 'a', name: 'Study', platform: 'windows'), 'Look: https://example.com/map\n${'long line ' * 400}'),
              onKeep: (t) async {
                kept = t;
                return true;
              },
            ),
            child: const Text('go'),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('go'));
    await tester.pumpAndSettle();
    expect(find.text('https://example.com/map'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.tap(find.text(tr('incoming.keep')));
    await tester.pumpAndSettle();
    expect(kept, startsWith('Look:'));
  });
}
