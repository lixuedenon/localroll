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
import 'package:localroll_core/localroll_core.dart' show LiveLink, LiveTarget, connectBack, joinSockets, lrHttpClient;
import 'package:localroll_desktop/server/transfer_server.dart' show PhoneEndpoint;
import 'package:localroll_desktop/services/net_helper.dart';
import 'package:localroll_desktop/services/network.dart';
import 'package:localroll_desktop/services/peers.dart';
import 'package:localroll_desktop/services/remote_invite.dart';
import 'package:localroll_desktop/services/settings.dart';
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

  test('a phone away from home: it connects back and gets the file (beta.223)', () async {
    final a = await TestPc.start();
    // Stands in for the phone's receiver (same protocol, own certificate).
    final phone = await TestPc.start();
    final dir = await Directory.systemTemp.createTemp('lr_phone_cert');
    final cert = await PcOutsideCert.load(dir);
    final id = phone.settings.deviceId;
    const tokenAtA = 'phone-token-at-a-0123456789abcdefghijkl', secret = 'secret-for-a-0123456789abcdefghijklmnop';
    await a.settings.update((s) => s.trusted[id] =
        TrustedDevice(id: id, name: 'Phone', platform: 'ios', token: tokenAtA, pairedMs: 1, secure: true, outsideCert: cert.$1));
    await phone.settings.update((s) => s.trusted[a.settings.deviceId] =
        TrustedDevice(id: a.settings.deviceId, name: 'A', platform: 'windows', token: secret, pairedMs: 1, secure: true));
    final door = (await a.server.openOutside())!;
    Future<Socket> dial(String _, int _) async {
      final s = await Socket.connect(InternetAddress.loopbackIPv4, door);
      s.add(ascii.encode('KN p2p:203.0.113.7\n'));
      return s;
    }

    var backs = 0;
    var knowsBack = false;
    final met = <Object?>[];
    LiveLink link() => LiveLink(
          deviceId: id,
          onConnected: (_) {},
          onMessage: (m) {
            if (m.type == 'met') met.add(m.json['p2p']);
            if (m.type != 'rev') return;
            backs++;
            final http = lrHttpClient(pin: a.tls.fingerprint, clientCert: cert, dial: dial);
            unawaited(connectBack(http: http, host: 'afar.keepnear', port: 1, id: m.json['id'] as String, deviceId: id, token: tokenAtA, entry: phone.port)
                .catchError((Object _) {})
                .whenComplete(http.close));
          },
        )
          ..session = 'one'
          ..extraQuery = (() => {'rport': '${phone.port}', 'rfp': phone.tls.fingerprint, 'rtk': secret, if (knowsBack) 'rback': '1'})
          ..target = () async =>
              LiveTarget(host: 'afar.keepnear', port: 1, token: tokenAtA, secure: true, pin: a.tls.fingerprint, clientCert: cert, dial: dial);
    remoteReach = RemoteReach(
      way: ({String? p2p, bool patient = false}) async => throw const NetError('no'),
      notDirect: (_) => false,
      cert: () => null,
      reverse: a.server.reverseSocket,
      linked: a.server.hasLiveLink,
    );
    final send = PeerSender(settings: a.settings, peers: PeerDirectory(settings: a.settings, server: a.server))
      ..stuckAway = ((x) => a.server.phoneAway(x)?.canSend == false)
      ..isOnline = ((x) => a.server.phoneEndpoint(x) != null);
    send.phoneTarget = (x) {
      final ep = a.server.phoneEndpoint(x);
      return ep == null
          ? null
          : PeerPc(id: x, name: 'Phone', hosts: [ep.host], port: ep.port, token: ep.token ?? '', pairedMs: 1, lastHost: ep.host, fingerprint: ep.fingerprint);
    };
    var l = link()..start();
    try {
      // An older phone away: not said to be ready; what is sent waits.
      await eventually(() => a.server.hasLiveLink(id), within: const Duration(seconds: 20));
      expect(a.server.phoneEndpoint(id), isNull);
      expect(a.server.phoneAway(id)?.canSend, isFalse);
      final f = File('${dir.path}${Platform.pathSeparator}to_phone.jpg');
      await f.writeAsBytes(bytesOf(20 * 1024 * 1024, 7));
      final j = send.add(PeerPc(id: id, name: 'Phone', hosts: const [], port: 0, token: '', pairedMs: 1),
          [SendFile.plain(f, 'to_phone.jpg', toLibrary: true)!], 'test', toPhone: true, platform: 'ios');
      expect((j.state, j.away), (SendJobState.held, true));

      // It is updated and comes back: the same file goes there now.
      await l.stop();
      await eventually(() => !a.server.hasLiveLink(id), within: const Duration(seconds: 10));
      knowsBack = true;
      l = link()..session = 'two';
      l.start();
      await eventually(() => a.server.phoneEndpoint(id) != null, within: const Duration(seconds: 20));
      expect((a.server.phoneAway(id)?.canSend, a.server.phoneEndpoint(id)!.host), (true, PhoneEndpoint.backHost));
      // Switched on / off on the PC: a linked phone hears it at once (beta.224).
      a.server.p2pAddress = 'k@https://one.example/';
      a.server.p2pAddress = null;
      await eventually(() => met.length == 2, within: const Duration(seconds: 5));
      expect(met, ['k@https://one.example/', null]);
      send.online(id, justCame: true);
      await eventually(() => j.over, within: const Duration(seconds: 60));
      expect((j.state, j.sentFiles, j.way), (SendJobState.done, 1, 'from afar'), reason: j.error);
      expect(backs, greaterThan(0));
      final got = phone.library.items.where((i) => i.name == 'to_phone.jpg').single;
      expect(await File(phone.library.absPath(got)).readAsBytes(), await f.readAsBytes());
    } finally {
      remoteReach = null;
      await l.stop();
      send.dispose();
      await a.server.closeOutside();
      await a.close();
      await phone.close();
      try {
        await dir.delete(recursive: true);
      } catch (_) {}
    }
  });

  test('says it is a PC paired at home (beta.250): only with proof', () async {
    final a = await TestPc.start(), b = await TestPc.start();
    await PcOutsideCert.load(a.settings.dataDir);
    final aDoor = (await a.server.openOutside())!;
    final key = 'ab' * 32;
    a.server
      ..invites = RemoteInvites(a.settings.dataDir)
      ..p2pAddress = '$key@https://one.example/';
    remoteReach = RemoteReach(
      way: ({String? p2p, bool patient = false}) async => (_, _) async {
        final s = await Socket.connect(InternetAddress.loopbackIPv4, aDoor);
        s.add(ascii.encode('KN p2p:203.0.113.9\n'));
        return s;
      },
      notDirect: (_) => false,
      cert: () => PcOutsideCert.now,
      reverse: a.server.reverseSocket,
      linked: a.server.hasLiveLink,
    );
    final dirB = PeerDirectory(settings: b.settings, server: b.server);
    final idA = a.settings.deviceId, idB = b.settings.deviceId;
    const signIn = 'home-sign-in-0123456789abcdefghijklmnopq';
    try {
      // A knows this id as its laptop, a family member.
      await a.settings.update((s) => s.trusted[idB] =
          TrustedDevice(id: idB, name: 'Laptop', platform: 'windows', token: signIn, pairedMs: 1, secure: true));
      // Someone else under that id: refused, nobody is even asked.
      await expectLater(dirB.joinRemote(a.server.newInvite()!, onWaiting: (_, _) {}, cancelled: () => false),
          throwsA(isA<PeerError>().having((e) => e.code, 'code', 'already_paired')));
      expect(a.server.pairRequests.value, isEmpty);
      expect(a.settings.trusted[idB]!.signsIn(signIn), isTrue);

      // The laptop itself has the sign-in from pairing at home.
      await b.settings.update((s) => s.peers[idA] = PeerPc(
          id: idA, name: 'A', hosts: const ['192.168.1.5'], port: 1, token: signIn, pairedMs: 1, fingerprint: a.tls.fingerprint));
      List<String>? shown;
      final joined = dirB.joinRemote(a.server.newInvite()!, onWaiting: (e, _) => shown = e, cancelled: () => false);
      await eventually(() => a.server.pairRequests.value.isNotEmpty);
      final p = a.server.pairRequests.value.single;
      await eventually(() => shown != null);
      expect(p.known, isTrue);
      expect(p.emoji, shown);
      await a.server.answerPair(p, allow: true);
      expect(await joined, isNotNull);
      final t = a.settings.trusted[idB]!;
      expect((t.name, t.familyMember, t.remote), (b.settings.deviceName, true, false));
    } finally {
      dirB.dispose();
      await a.close();
      await b.close();
    }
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
      way: ({String? p2p, bool patient = false}) async {
        ways.add(p2p);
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
      expect((peer.remote, peer.afar), (true, true));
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
