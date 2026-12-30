// apps/desktop/test/copy_in_test.dart
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:localroll_desktop/l10n/l10n.dart';
import 'package:localroll_desktop/services/copy_in.dart';
import 'package:localroll_desktop/ui/copy_in_ui.dart';

void main() {
  test('the same document is not put in twice (beta.241)', () async {
    final d = await Directory.systemTemp.createTemp('lr_copyin');
    final sep = Platform.pathSeparator;
    final lib = await Directory('${d.path}${sep}Docs').create();
    final a = await File('${d.path}${sep}a.pdf').writeAsString('hello');
    expect(await CopyIn.sameIn(lib.path, a, 5), isNull);
    await File('${lib.path}${sep}other.pdf').writeAsString('jello');
    expect(await CopyIn.sameIn(lib.path, a, 5), isNull, reason: 'only as long');
    final b = await a.copy('${lib.path}${sep}renamed.pdf');
    expect(await CopyIn.sameIn(lib.path, a, 5), b.path);
    expect(await CopyIn.sameIn('${d.path}${sep}none', a, 5), isNull);
    await d.delete(recursive: true);
  });

  testWidgets('"Put into library": only for outside files; waits; then says so; back when the copy is gone (beta.241)', (t) async {
    applyLocale(const Locale('de'));
    final d = Directory.systemTemp.createTempSync('lr_copyin');
    final there = File('${d.path}/in.mp4')..writeAsStringSync('x');
    var work = Completer<CopyInResult?>();
    var asked = 0;
    Future<void> show({bool outside = true, String path = '/tmp/Reise.mp4'}) => t.pumpWidget(MaterialApp(
          home: Scaffold(body: Row(children: [
            CopyInButton.of(key: UniqueKey(), path: path, outside: outside, copy: () {
              asked++;
              return work.future;
            }),
          ])),
        ));
    await show(outside: false);
    expect(find.byType(FilledButton), findsNothing);
    await show();
    await t.tap(find.text(tr('copyin.put')));
    await t.pump();
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    await t.tap(find.text(tr('copyin.put')), warnIfMissed: false);
    expect(asked, 1);
    work.complete(null); // did not work: can be tried again
    await t.pump();
    await t.pump();
    expect(find.text(tr('copyin.put')), findsOneWidget);
    work = Completer();
    await t.tap(find.text(tr('copyin.put')));
    CopyInButton.copies['/tmp/reise.mp4'] = there.path;
    work.complete(CopyInResult());
    await t.pump();
    await t.pump();
    expect(find.text(tr('copyin.in')), findsOneWidget);
    await show();
    expect(find.text(tr('copyin.in')), findsOneWidget, reason: 'opened again');
    there.deleteSync();
    await show();
    expect(find.text(tr('copyin.put')), findsOneWidget);
    d.deleteSync(recursive: true);
  });
}
