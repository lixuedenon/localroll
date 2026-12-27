// apps/mobile/test/outside_routes_test.dart
import 'package:flutter_test/flutter_test.dart';
import 'package:localroll_mobile/services/direct_link.dart';
import 'package:localroll_mobile/services/mobile_settings.dart';
import 'package:localroll_mobile/services/outside.dart';

PairedDesktop pc(String id, {String? p2p, String? state}) => PairedDesktop(
    id: id, name: id, hosts: const ['192.168.1.5'], port: 1, token: 't', fingerprint: 'f', p2p: p2p, p2pState: state);

void main() {
  tearDown(() => DirectLink.instance.forTest = null);

  test('directly, or not at all', () {
    DirectLink.instance.forTest = true;
    final b = pc('b', p2p: 'x@y');
    expect(outsideRoute(b)?.label, 'direct');
    expect(b.outsideKnown, isTrue);
    expect(outsideRoute(pc('c')), isNull);
    // What an older version kept about a router port is dropped.
    final old = PairedDesktop.fromJson({...pc('d').toJson(), 'outHost': '1.2.3.4', 'outPort': 5});
    expect((old.outsideKnown, old.toJson().containsKey('outHost')), (false, false));
  });

  test('the PC said "off" at home: tried all the same, shown as told', () {
    DirectLink.instance.forTest = true;
    final b = pc('b', p2p: 'x@y', state: 'off');
    expect(outsideRoute(b)?.label, 'direct');
    expect((b.outsideKnown, b.directReady), (true, false));
  });

  test('linked at home counts only while the link stands', () {
    Outside.instance.linked('b', home: true);
    expect(Outside.instance.home('b'), isTrue);
    Outside.instance.linked('b', home: false);
    expect(Outside.instance.home('b'), isFalse);
  });

  test('switched off here: not that way; not allowed on the PC when last heard: tried all the same (beta.228)', () {
    final a = pc('a', p2p: 'x@y');
    DirectLink.instance.forTest = false;
    expect(outsideRoute(a), isNull);
    DirectLink.instance.forTest = true;
    final b = pc('b', p2p: 'x@y', state: 'tick');
    expect(outsideRoute(b)?.label, 'direct');
    expect((b.outsideKnown, b.directReady), (true, false));
  });

  test('kept with the PC', () {
    final a = PairedDesktop.fromJson(pc('a', p2p: 'x@y', state: 'off').toJson());
    expect((a.p2p, a.p2pState), ('x@y', 'off'));
  });

  test('why it failed', () {
    expect(outsideKind(Exception('no direct way')), OutsideFail.noDirect);
    expect(outsideKind(Exception('not found: deadline has elapsed')), OutsideFail.notFound);
  });
}
