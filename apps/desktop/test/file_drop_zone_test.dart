// apps/desktop/test/file_drop_zone_test.dart
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:localroll_desktop/ui/file_drop_zone.dart';

void main() {
  testWidgets('files go to the zone under the pointer only: innermost, not covered', (tester) async {
    final nav = GlobalKey<NavigatorState>();
    Widget zone(String name, Widget child) => FileDropZone(key: ValueKey(name), onDrop: (_) {}, builder: (_, _) => child);
    await tester.pumpWidget(MaterialApp(
      navigatorKey: nav,
      home: Scaffold(
        body: Row(children: [
          Expanded(
            child: zone(
              'outer',
              Center(child: SizedBox(width: 100, height: 100, child: zone('inner', Container(color: Colors.blue)))),
            ),
          ),
          const Expanded(child: SizedBox.expand()),
        ]),
      ),
    ));
    final context = nav.currentContext!;
    Object? state(String name) => tester.state(find.byKey(ValueKey(name), skipOffstage: false));
    final inner = tester.getCenter(find.byKey(const ValueKey('inner')));

    expect(FileDropZone.at(context, inner), same(state('inner')));
    // Empty space inside a zone is the zone's too.
    expect(FileDropZone.at(context, const Offset(5, 5)), same(state('outer')));
    // No zone there: the player's.
    expect(FileDropZone.at(context, const Offset(700, 300)), isNull);

    // Another page on top: the zones behind take nothing.
    nav.currentState!.push(MaterialPageRoute<void>(builder: (_) => const Scaffold(body: SizedBox.expand())));
    await tester.pumpAndSettle();
    expect(FileDropZone.at(context, inner), isNull);
  });
}
