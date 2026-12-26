// apps/desktop/test/remote_direct_test.dart
//
// Two PCs in different homes without any open port (beta.217): the code,
// "Allow", files both ways — over a stand-in for the network helper, which
// hands each connection to the other PC's outside entry as the real one does.
@Timeout(Duration(minutes: 3))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:localroll_core/localroll_core.dart' show joinSockets;
import 'package:localroll_desktop/services/net_helper.dart';
import 'package:localroll_desktop/services/network.dart';
import 'package:localroll_desktop/services/peers.dart';
import 'package:localroll_desktop/services/remote_invite.dart';
import 'package:localroll_desktop/services/tls_identity.dart';

import 'support/harness.dart';

void main() {
  test('within this home or from outside, by the address', () async {
    expect(await inSameHome(InternetAddress('192.168.1.67')), isTrue);
    expect(await inSameHome(InternetAddress('fe80::1')), isTrue);
    expect(await inSameHome(InternetAddress('172.56.126.177')), isFalse);
    expect(await inSameHome(InternetAddress('100.70.1.2')), isFalse);
    expect(await inSameHome(InternetAddress('2607:fb90:bd26:b3e3::1')), isFalse);
  });

  test('paired with a code from a home without an open port; files go both ways', () async {
    final a = await TestPc.start();
    final b = await TestPc.start();
    await PcOutsideCert.load(a.settings.dataDir);
    final ways = <String?>[];
    final lines = <Socket>[];
    final aDoor = (await a.server.openOutside())!;
    final key = 'ab' * 32;
    // What is between the two homes: can really be cut (closing the
    // sockets given to TLS does nothing).
    final between = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    between.listen((x) async {
      final y = await Socket.connect(InternetAddress.loopbackIPv4, aDoor);
      lines.addAll([x, y]);
      unawaited(joinSockets(x, y));
    });
    a.server
      ..invites = RemoteInvites(a.settings.dataDir)
      ..p2pAddress = '$key@https://one.example/';
    var found = true;
    remoteReach = RemoteReach(
      way: ({String? p2p, String? host, int? port, bool patient = false}) async {
        ways.add(p2p);
        expect(host, isNull);
        if (!found) throw const NetError('no direct way');
        expect(p2p!.split('@').first, key);
        return (_, _) async {
          final s = await Socket.connect(InternetAddress.loopbackIPv4, between.port);
          s.add(ascii.encode('KN p2p:203.0.113.9\n'));
          return s;
        };
      },
      notDirect: (_) => !found,
      cert: () => PcOutsideCert.now,
      reverse: a.server.reverseSocket,
      linked: a.server.hasLiveLink,
    );
    final dirA = PeerDirectory(settings: a.settings, server: a.server);
    final dirB = PeerDirectory(settings: b.settings, server: b.server);
    final sendA = PeerSender(settings: a.settings, peers: dirA);
    final sendB = PeerSender(settings: b.settings, peers: dirB);
    final src = await Directory.systemTemp.createTemp('lr_direct_src');
    try {
      // No port open, so none in the code.
      final code = a.server.newInvite()!;
      expect(RemoteInviteCode.parse(code)!.hasPort, isFalse);

      // The networks let nothing through: said as such.
      found = false;
      await expectLater(
        dirB.joinRemote(code, onWaiting: (_, _) {}, cancelled: () => false),
        throwsA(isA<PeerError>().having((e) => e.code, 'code', 'no_direct')),
      );
      found = true;

      // The same code still works (it was not used up); A allows.
      final joined = dirB.joinRemote(code, onWaiting: (_, _) {}, cancelled: () => false);
      await eventually(() => a.server.pairRequests.value.isNotEmpty);
      await a.server.answerPair(a.server.pairRequests.value.single, allow: true);
      final peer = (await joined)!;
      expect((peer.remote, peer.afar, peer.hasPort), (true, true, false));
      final idA = a.settings.deviceId, idB = b.settings.deviceId;
      // Not asked for each transfer in this test.
      a.settings.trusted[idB]!.familyMember = true;
      b.settings.trusted[idA]!.familyMember = true;

      // B sends to A.
      final f = File('${src.path}${Platform.pathSeparator}from_b.jpg');
      await f.writeAsBytes(bytesOf(3 * 1024 * 1024, 1));
      final j = sendB.add(peer, [SendFile.plain(f, 'from_b.jpg', toLibrary: true)!], 'test');
      await eventually(() => j.over, within: const Duration(seconds: 40));
      expect(j.state, SendJobState.done, reason: j.error);
      expect(a.library.items.where((i) => i.name == 'from_b.jpg'), hasLength(1));

      // B links up; A is met elsewhere now: B takes the new address over.
      a.server.p2pAddress = '$key@https://two.example/';
      dirB.acquire();
      await eventually(() => a.server.hasLiveLink(idB), within: const Duration(seconds: 20));
      await eventually(() => b.settings.peers[idA]!.p2p == '$key@https://two.example/', within: const Duration(seconds: 10));

      // A sends to B: B connects back to it over the link.
      final g = File('${src.path}${Platform.pathSeparator}from_a.jpg');
      await g.writeAsBytes(bytesOf(2 * 1024 * 1024, 2));
      final k = sendA.add(a.settings.peers[idB]!, [SendFile.plain(g, 'from_a.jpg', toLibrary: true)!], 'test');
      await eventually(() => k.over, within: const Duration(seconds: 40));
      expect(k.state, SendJobState.done, reason: k.error);
      expect(b.library.items.where((i) => i.name == 'from_a.jpg'), hasLength(1));
      expect(ways.last, '$key@https://two.example/');

      // The line breaks half way: noticed at once, and it goes on by
      // itself when they are linked again (beta.218: it waited 2 minutes).
      final big = File('${src.path}${Platform.pathSeparator}big_a.jpg');
      await big.writeAsBytes(bytesOf(96 * 1024 * 1024, 3));
      final m = sendA.add(a.settings.peers[idB]!, [SendFile.plain(big, 'big_a.jpg', toLibrary: true)!], 'test');
      await eventually(() => m.sentBytes > 0, within: const Duration(seconds: 40));
      final cut = m.sentBytes < m.totalBytes;
      final atCut = m.sentBytes;
      for (final l in lines.toList()) {
        l.destroy();
      }
      await eventually(() => m.brokenAt != null, within: const Duration(seconds: 10));
      await eventually(() => m.over, within: const Duration(seconds: 60));
      expect((m.brokenAt, m.sentFiles, m.skippedFiles, m.sentBytes), (null, 1, 0, m.totalBytes));
      expect(cut, isTrue);
      // From where it was, not from the start.
      expect(m.resumedFrom * m.totalBytes, greaterThanOrEqualTo(atCut * 0.99));
      expect(m.state, SendJobState.done, reason: m.error);
      expect(b.library.items.where((i) => i.name == 'big_a.jpg'), hasLength(1));

      // A turns out to be in B's own network while B sends to it from afar:
      // the rest goes there, in one piece (beta.222).
      PeerSender.lookNearer = Duration.zero;
      final near = File('${src.path}${Platform.pathSeparator}near_b.jpg');
      await near.writeAsBytes(bytesOf(96 * 1024 * 1024, 4));
      final toA = b.settings.peers[idA]!;
      final n = sendB.add(toA, [SendFile.plain(near, 'near_b.jpg', toLibrary: true)!], 'test');
      await eventually(() => n.sentBytes > 0, within: const Duration(seconds: 40));
      expect(n.way, 'from afar');
      toA
        ..port = a.port
        ..hosts = ['127.0.0.1'];
      await eventually(() => n.over, within: const Duration(seconds: 60));
      expect((n.state, n.sentFiles, n.sentBytes), (SendJobState.done, 1, n.totalBytes), reason: n.error);
      expect(n.way, 'in this network (127.0.0.1)');
      expect(a.library.items.where((i) => i.name == 'near_b.jpg'), hasLength(1));

      // Still linked as if from afar: the next one goes there at once.
      final again = File('${src.path}${Platform.pathSeparator}near_c.jpg');
      await again.writeAsBytes(bytesOf(1024 * 1024, 5));
      final o = sendB.add(toA, [SendFile.plain(again, 'near_c.jpg', toLibrary: true)!], 'test');
      await eventually(() => o.over, within: const Duration(seconds: 40));
      expect((o.state, o.way), (SendJobState.done, 'in this network (127.0.0.1)'), reason: o.error);
      dirB.release();
    } finally {
      PeerSender.lookNearer = const Duration(seconds: 10);
      remoteReach = null;
      await between.close();
      sendA.dispose();
      sendB.dispose();
      dirA.dispose();
      dirB.dispose();
      await a.server.closeOutside();
      await b.server.closeOutside();
      await a.close();
      await b.close();
      try {
        await src.delete(recursive: true);
      } catch (_) {}
    }
  });
}
