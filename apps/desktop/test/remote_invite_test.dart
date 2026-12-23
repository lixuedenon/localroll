// apps/desktop/test/remote_invite_test.dart
import 'package:flutter_test/flutter_test.dart';
import 'package:localroll_desktop/services/remote_invite.dart';

void main() {
  final direct = '${'ab' * 32}@https://use1-1.relay.example/';
  RemoteInviteCode code({String host = '', int port = 1, String? p2p}) =>
      RemoteInviteCode(host: host, port: port, fingerprint: 'cd' * 32, id: 'pc1', name: '青岚江畔', secret: 's' * 32, p2p: p2p);

  test('a code without an open port, as a chat app may break it up', () {
    final text = code(p2p: direct).encode();
    final c = RemoteInviteCode.parse('你好：\n${text.substring(0, 60)}\n${text.substring(60)}')!;
    expect(c.hasPort, isFalse);
    expect(c.p2p, direct);
    expect(c.name, '青岚江畔');
  });

  test('with an open port too, and from an older Keepnear', () {
    final both = RemoteInviteCode.parse(code(host: '1.2.3.4', port: 43729, p2p: direct).encode())!;
    expect((both.host, both.port, both.p2p), ('1.2.3.4', 43729, direct));
    final old = RemoteInviteCode.parse(code(host: '1.2.3.4', port: 43729).encode())!;
    expect((old.hasPort, old.p2p), (true, null));
  });

  test('nowhere to go, or not an address: not a code', () {
    expect(RemoteInviteCode.parse(code().encode()), isNull);
    expect(RemoteInviteCode.parse(code(p2p: 'x y\nKNOUT').encode()), isNull);
  });
}
