// apps/mobile/test/outside_routes_test.dart
import 'package:flutter_test/flutter_test.dart';
import 'package:localroll_mobile/services/direct_link.dart';
import 'package:localroll_mobile/services/mobile_settings.dart';
import 'package:localroll_mobile/services/outside.dart';

PairedDesktop pc(String id, {String? p2p, String? state, String? host, int? port}) => PairedDesktop(
    id: id, name: id, hosts: const ['192.168.1.5'], port: 1, token: 't', fingerprint: 'f', p2p: p2p, p2pState: state, outHost: host, outPort: port);

void main() {
  tearDown(() => DirectLink.instance.forTest = null);

  test('directly first, the open port after it', () {
    DirectLink.instance.forTest = true;
    final a = pc('a', p2p: 'x@y', host: '1.2.3.4', port: 5);
    expect(outsideRoutes([a], a).map((r) => r.label), ['direct', '1.2.3.4:5']);
    final b = pc('b', p2p: 'x@y');
    expect(outsideRoutes([b], b).map((r) => r.label), ['direct']);
    expect(b.outsideKnown, isTrue);
  });

  test('the PC said "off" at home: tried all the same, shown as told', () {
    DirectLink.instance.forTest = true;
    final b = pc('b', p2p: 'x@y', state: 'off');
    expect(outsideRoutes([b], b).map((r) => r.label), ['direct']);
    expect((b.outsideKnown, b.directReady), (true, false));
  });

  test('linked at home counts only while the link stands', () {
    Outside.instance.linked('b', home: true);
    expect(Outside.instance.home('b'), isTrue);
    Outside.instance.linked('b', home: false);
    expect(Outside.instance.home('b'), isFalse);
  });

  test('switched off here or not ticked on the PC: not that way', () {
    final a = pc('a', p2p: 'x@y', host: '1.2.3.4', port: 5);
    DirectLink.instance.forTest = false;
    expect(outsideRoutes([a], a).map((r) => r.label), ['1.2.3.4:5']);
    DirectLink.instance.forTest = true;
    final b = pc('b', p2p: 'x@y', state: 'tick');
    expect(outsideRoutes([b], b), isEmpty);
    expect(b.outsideKnown, isFalse);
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
