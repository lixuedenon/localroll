// apps/mobile/test/send_sheet_test.dart
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:localroll_mobile/l10n/l10n.dart';
import 'package:localroll_mobile/services/discovery.dart';
import 'package:localroll_mobile/services/mobile_settings.dart';
import 'package:localroll_mobile/ui/device_strip.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  testWidgets('Send: the clipboard to several devices, not to a PC that is off (beta.238)', (tester) async {
    tester.view.physicalSize = const Size(390 * 3, 844 * 3);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    applyLocale(const Locale('en'));
    SharedPreferences.setMockInitialValues({});
    final dir = Directory.systemTemp.createTempSync('lr_send');
    final m = tester.binding.defaultBinaryMessenger;
    m.setMockMethodCallHandler(const MethodChannel('plugins.flutter.io/path_provider'), (_) async => dir.path);
    m.setMockMethodCallHandler(SystemChannels.platform, (c) async => c.method == 'Clipboard.getData' ? {'text': 'Three o\'clock at the hall'} : null);
    PairedDesktop pc(String id) => PairedDesktop(id: id, name: 'PC $id', hosts: const ['192.168.1.2'], port: 53530, token: 't');
    final settings = (await tester.runAsync(() async {
      final s = await MobileSettings.load();
      for (final id in ['c', 'b', 'a']) {
        await s.upsertDesktop(pc(id));
      }
      return s;
    }))!;
    final found = DesktopDiscovery()
      ..phones = const [NearbyPhone(id: 'p', name: 'Phone', platform: 'android', hosts: ['192.168.1.9'], port: 1)]
      ..reached('a', true)
      ..reached('b', true);

    SendChoice? got;
    await tester.pumpWidget(MaterialApp(
      home: Builder(
        builder: (c) => TextButton(onPressed: () async => got = await showSendSheet(c, settings, found), child: const Text('open')),
      ),
    ));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(find.text(tr('send.kind_clip')), findsOneWidget);
    // Photos may wait for a PC that is off.
    CheckboxListTile row(String name) => tester.widget(find.ancestor(of: find.text(name), matching: find.byType(CheckboxListTile)));
    expect(row('PC c').onChanged, isNotNull);

    await tester.tap(find.text(tr('send.kind_clip')));
    await tester.pumpAndSettle();
    expect(find.text('Three o\'clock at the hall'), findsOneWidget);
    expect(row('PC c').onChanged, isNull);
    expect(row('Phone').onChanged, isNotNull, reason: 'phones take text since beta.239');
    expect(row('PC a').value, isTrue, reason: 'the first one, chosen already');
    await tester.tap(find.text('PC b'));
    await tester.pumpAndSettle();
    await tester.tap(find.text(tr('send.to_n', {'n': 2})));
    await tester.pumpAndSettle();
    expect(got?.kind, SendKind.clipboard);
    expect([for (final t in got!.targets) (t as PairedDesktop).id], ['a', 'b']);
    expect(got?.clip?.text, 'Three o\'clock at the hall');
    expect(tester.takeException(), isNull);
    dir.deleteSync(recursive: true);
  });
}
