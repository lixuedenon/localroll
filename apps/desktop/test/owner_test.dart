// apps/desktop/test/owner_test.dart
//
// From outside, the PC wants its phone's owner to confirm (beta.225), and
// "reach it from outside" goes off by itself.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:basic_utils/basic_utils.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:localroll_core/localroll_core.dart';
import 'package:localroll_desktop/server/owner_passes.dart';
import 'package:localroll_desktop/services/net_helper.dart';
import 'package:localroll_desktop/services/settings.dart';
import 'package:localroll_desktop/services/tls_identity.dart';
import 'package:localroll_desktop/ui/files_view.dart' show isProgram;

import 'support/harness.dart';

(ECPrivateKey, String) newKey([String curve = 'prime256v1']) {
  final k = CryptoUtils.generateEcKeyPair(curve: curve);
  final pem = CryptoUtils.encodeEcPublicKeyToPem(k.publicKey as ECPublicKey);
  return (k.privateKey as ECPrivateKey, pem.split('\n').where((l) => !l.startsWith('-')).join().trim());
}

String sign(ECPrivateKey k, String text) =>
    CryptoUtils.ecSignatureToBase64(CryptoUtils.ecSign(k, Uint8List.fromList(utf8.encode(text)), algorithmName: 'SHA-256/ECDSA'));

void main() {
  test('passes: the right key, once, for this purpose, not for ever', () {
    var now = DateTime(2026, 12, 26, 12);
    final (priv, pub) = newKey();
    final d = TrustedDevice(id: 'phone', name: 'P', platform: 'ios', pairedMs: 1, secure: true)..outsideOwner = pub;
    final o = OwnerPasses(clock: () => now);
    String? go(String what, {ECPrivateKey? by, String pc = 'pc', String? signedFor}) {
      final n = o.ask(d, what);
      return o.answer(d, pcId: 'pc', what: what, nonce: n,
          sig: sign(by ?? priv, OwnerCheck.message(pcId: pc, deviceId: 'phone', what: signedFor ?? what, nonce: n)));
    }

    expect(go(OwnerCheck.read, by: newKey().$1), isNull);
    expect(go(OwnerCheck.read, pc: 'other'), isNull);
    expect(go(OwnerCheck.change, signedFor: OwnerCheck.read), isNull);
    // The same answer twice.
    final n = o.ask(d, OwnerCheck.read);
    final s = sign(priv, OwnerCheck.message(pcId: 'pc', deviceId: 'phone', what: OwnerCheck.read, nonce: n));
    expect(o.answer(d, pcId: 'pc', what: OwnerCheck.read, nonce: n, sig: s), isNotNull);
    expect(o.answer(d, pcId: 'pc', what: OwnerCheck.read, nonce: n, sig: s), isNull);

    final read = go(OwnerCheck.read)!;
    expect(o.allows(d, OwnerCheck.change, read), isFalse);
    expect(o.allows(TrustedDevice(id: 'x', name: 'x', platform: 'ios', pairedMs: 1), OwnerCheck.read, read), isFalse);
    for (var i = 0; i < 6; i++) {
      now = now.add(const Duration(minutes: 9));
      expect(o.allows(d, OwnerCheck.read, read), isTrue);
    }
    now = now.add(const Duration(minutes: 9)); // over an hour in all
    expect(o.allows(d, OwnerCheck.read, read), isFalse);

    final change = go(OwnerCheck.change)!;
    expect(o.allows(d, OwnerCheck.change, change), isTrue);
    expect(o.allows(d, OwnerCheck.change, change), isFalse);

    expect(OwnerPasses.key('nonsense'), isNull);
    expect(OwnerPasses.key(newKey('secp384r1').$2), isNull);
  });

  test('from outside: files and clipboard after confirming, sending without', () async {
    final a = await TestPc.start();
    final dir = await Directory.systemTemp.createTemp('lr_owner');
    final cert = await PcOutsideCert.load(dir);
    const token = 'phone-token-0123456789abcdefghijklmnopqrstuv';
    final (priv, pub) = newKey();
    await a.settings.update((s) => s.trusted['phone'] =
        TrustedDevice(id: 'phone', name: 'Phone', platform: 'ios', token: token, pairedMs: 1, secure: true, outsideCert: cert.$1));
    final door = (await a.server.openOutside())!;
    Future<Socket> dial(String _, int _) async {
      final s = await Socket.connect(InternetAddress.loopbackIPv4, door);
      s.add(ascii.encode('KN p2p:203.0.113.7\n'));
      return s;
    }

    final asked = <String>[];
    var yes = true;
    final gate = OwnerGate(
      pcId: a.settings.deviceId,
      deviceId: 'phone',
      sign: (what, message) async {
        asked.add(what);
        if (!yes) throw const OwnerRefused('cancelled');
        return sign(priv, message);
      },
    );
    final c = LrClient(host: 'afar.keepnear', port: 1, deviceId: 'phone', token: token, secure: true, pin: a.tls.fingerprint, clientCert: cert, dial: dial, gate: gate);
    final home = LrClient(host: '127.0.0.1', port: a.port, deviceId: 'phone', token: token, secure: true, pin: a.tls.fingerprint);
    try {
      // No key handed over yet: no looking, nothing asked.
      await expectLater(c.library(), throwsA(isA<LrHttpError>().having((e) => e.code, 'code', 'owner_unset')));
      expect(asked, isEmpty);
      final r = await a.call('POST', LrProtocol.pathOutside, id: 'phone', token: token, json: {'cert': cert.$1, 'owner': pub});
      expect((r.$1, a.settings.trusted['phone']!.outsideOwner), (200, pub));
      expect(TrustedDevice.fromJson(a.settings.trusted['phone']!.toJson()).outsideOwner, pub);

      yes = false;
      await expectLater(c.library(), throwsA(isA<OwnerRefused>()));
      yes = true;
      asked.clear();
      // Several at the same time: asked once; then not again for a while.
      await Future.wait([c.library(), c.library(), c.library()]);
      await c.library();
      expect(asked, [OwnerCheck.read]);
      // A pass for looking is none for deleting; each deletion is asked.
      a.settings.trusted['phone']!.access = LibraryAccess.manage;
      await c.libraryDelete(['none.jpg']);
      await c.libraryDelete(['none.jpg']);
      expect(asked, [OwnerCheck.read, OwnerCheck.change, OwnerCheck.change]);
      // Only asked from outside so far, no live link: known to be away
      // (every list says so, beta.226); at home again: here.
      expect((a.server.isOnline('phone'), a.server.isFromOutside('phone')), (true, true));
      // Sending, and everything at home, goes without.
      asked.clear();
      await c.createSession(SessionRequest(files: [FileOffer(id: 'f1', name: 'a.jpg', kind: MediaKind.image, assetId: 'a1', createdMs: 1, modifiedMs: 1, size: 3)]));
      await home.library();
      expect(asked, isEmpty);
      expect(a.server.isFromOutside('phone'), isFalse);
    } finally {
      c.close();
      home.close();
      await a.server.closeOutside();
      await a.close();
      await dir.delete(recursive: true);
    }
  });

  test('not allowed: turned away without a wrong try counted, in again at once when allowed; all cut (beta.228)', () async {
    final a = await TestPc.start();
    final dir = await Directory.systemTemp.createTemp('lr_cut');
    final cert = await PcOutsideCert.load(dir);
    const token = 'phone-token-0123456789abcdefghijklmnopqrstuv';
    final d = TrustedDevice(id: 'phone', name: 'Phone', platform: 'android', token: token, pairedMs: 1, secure: true, outsideCert: cert.$1);
    await a.settings.update((s) {
      s.trusted['phone'] = d;
      s.trusted['friend'] = TrustedDevice(id: 'friend', name: 'F', platform: 'windows', pairedMs: 1, secure: true, remote: true);
    });
    final stopped = <String>[];
    a.server.onOutsideBlocked = stopped.add;
    final net = NetHelper(dir)..server = a.server;
    Future<bool> comesIn() async {
      final door = (await a.server.openOutside())!;
      final c = LrClient(host: 'afar.keepnear', port: 1, deviceId: 'phone', token: token, secure: true, pin: a.tls.fingerprint, clientCert: cert, dial: (_, _) async {
        final s = await Socket.connect(InternetAddress.loopbackIPv4, door);
        s.add(ascii.encode('KN p2p:203.0.113.9\n'));
        return s;
      });
      try {
        await c.createSession(SessionRequest(files: [FileOffer(id: 'f1', name: 'a.jpg', kind: MediaKind.image, assetId: 'a1', createdMs: 1, modifiedMs: 1, size: 3)]));
        return true;
      } catch (_) {
        return false;
      } finally {
        c.close();
      }
    }

    try {
      expect(await comesIn(), isTrue);
      await net.allowFromOutside(d, false);
      for (var i = 0; i < 7; i++) {
        expect(await comesIn(), isFalse);
      }
      expect(stopped, isEmpty);
      await net.allowFromOutside(d, true);
      expect(await comesIn(), isTrue);

      await net.cutAll(['friend']);
      expect((d.outsideOn, a.settings.trusted.keys.toList(), a.server.p2pAddress), (false, ['phone'], null));
      expect(await comesIn(), isFalse);
      final home = LrClient(host: '127.0.0.1', port: a.port, deviceId: 'phone', token: token, secure: true, pin: a.tls.fingerprint);
      await home.library();
      home.close();
    } finally {
      net.dispose();
      await a.server.closeOutside();
      await a.close();
      await dir.delete(recursive: true);
    }
  });

  test('off by itself after days without anybody, said until seen', () async {
    final a = await TestPc.start();
    final dir = await Directory.systemTemp.createTemp('lr_idle');
    try {
      final net = NetHelper(dir)..server = a.server;
      net.dir.createSync(recursive: true);
      net.exe.writeAsStringSync('stand-in');
      File('${net.dir.path}${Platform.pathSeparator}outside').writeAsStringSync('43729'); // from an older version
      final t = DateTime.now();
      expect((net.outsideOn, net.offAfterDays), (true, 7));
      await net.checkIdle(now: t); // counted from now
      await net.checkIdle(now: t.add(const Duration(days: 6, hours: 23)));
      expect((net.outsideOn, net.closedByItself), (true, null));
      net.offAfterDays = 0;
      await net.checkIdle(now: t.add(const Duration(days: 90)));
      expect(net.outsideOn, isTrue);
      net.offAfterDays = 1;
      await net.checkIdle(now: t.add(const Duration(days: 1, minutes: 1)));
      expect((net.outsideOn, net.closedByItself), (false, 1));
      net.closedSeen();
      expect(net.closedByItself, isNull);
      net.dispose();
    } finally {
      await a.close();
      await dir.delete(recursive: true);
    }
  });

  test('installers only from own PCs; what counts as a program', () async {
    final a = await TestPc.start();
    TrustedDevice d(String id, {String platform = 'windows', bool family = true, bool remote = false}) =>
        TrustedDevice(id: id, name: 'same name', platform: platform, pairedMs: 1, familyMember: family, remote: remote);
    try {
      a.settings.trusted.addAll({'own': d('own'), 'friend': d('friend', family: false, remote: true), 'guest': d('guest', family: false), 'phone': d('phone', platform: 'ios')});
      expect([for (final id in ['own', 'friend', 'guest', 'phone', 'nobody']) ownPc(a.settings, id)], [true, false, false, false, false]);
      expect([for (final n in ['Keepnear-Setup.EXE', 'photo.jpg.scr', 'x.lnk', 'a.pdf', 'b.docx', 'noext']) isProgram(n)], [true, true, true, false, false, false]);
    } finally {
      await a.close();
    }
  });
}
