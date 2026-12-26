// apps/desktop/test/remote_invite_test.dart
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:localroll_desktop/services/remote_invite.dart';

void main() {
  final direct = '${'ab' * 32}@https://use1-1.relay.example/';
  RemoteInviteCode code(String p2p) =>
      RemoteInviteCode(fingerprint: 'cd' * 32, id: 'pc1', name: '青岚江畔', secret: 's' * 32, p2p: p2p);

  test('a code, as a chat app may break it up', () {
    final text = code(direct).encode();
    final c = RemoteInviteCode.parse('你好：\n${text.substring(0, 60)}\n${text.substring(60)}')!;
    expect((c.p2p, c.name), (direct, '青岚江畔'));
  });

  test('from an older Keepnear with an open port: the direct way counts; only a port leads nowhere', () {
    String old(String? e) {
      final j = {'h': '1.2.3.4', 'p': 43729, 'f': 'cd' * 32, 'i': 'pc1', 'n': 'x', 's': 's' * 32, 'e': ?e};
      return 'KN1-${base64Url.encode(utf8.encode(jsonEncode(j))).replaceAll('=', '')}';
    }

    expect(RemoteInviteCode.parse(old(direct))!.p2p, direct);
    expect(RemoteInviteCode.parse(old(null)), isNull);
  });

  test('not an address: not a code', () {
    expect(RemoteInviteCode.parse(code('x y\nKNOUT').encode()), isNull);
  });
}
