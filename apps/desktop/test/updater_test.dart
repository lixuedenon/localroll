// apps/desktop/test/updater_test.dart
//
// A newer Keepnear taken from another own PC.

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:localroll_core/localroll_core.dart';
import 'package:localroll_desktop/services/peers.dart';
import 'package:localroll_desktop/services/settings.dart';
import 'package:localroll_desktop/services/updater.dart';

import 'support/harness.dart';

void main() {
  const token = 'token-0123456789abcdefghijklmnopqrstuv';
  late TestPc home, other;
  late Updater atHome, here;
  late HttpServer web;
  late List<int> setup;
  var downloads = 0;
  var version = 'v0.1.0-beta.231';
  var webOn = true, spoil = false;

  Updater updater(TestPc pc, String mine) => Updater(
        settings: pc.settings,
        peers: PeerDirectory(settings: pc.settings, server: pc.server),
        mine: mine,
        releases: Uri.parse('http://127.0.0.1:${web.port}/latest'),
      );

  setUp(() async {
    downloads = 0;
    version = 'v0.1.0-beta.231';
    webOn = true;
    spoil = false;
    setup = bytesOf(3 * 1024 * 1024 + 5, 9);
    final digest = (StreamingSha256()..add(setup)).finish();
    web = await HttpServer.bind('127.0.0.1', 0);
    web.listen((r) async {
      if (!webOn) {
        r.response.statusCode = 500;
      } else if (r.uri.path == '/latest') {
        r.response.write(jsonEncode({
          'tag_name': version,
          'assets': [
            {'name': 'x.apk', 'size': 1},
            {
              'name': 'Keepnear-Setup.exe',
              'size': setup.length,
              'digest': 'sha256:$digest',
              'browser_download_url': 'http://127.0.0.1:${web.port}/setup',
            },
          ],
        }));
      } else {
        downloads++;
        r.response.add(spoil ? List.filled(setup.length, 1) : setup);
      }
      await r.response.close();
    });
    home = await TestPc.start();
    other = await TestPc.start();
    for (final (a, b) in [(home, other), (other, home)]) {
      await a.settings.update((s) {
        s.trusted[b.settings.deviceId] = TrustedDevice(
            id: b.settings.deviceId, name: 'PC', platform: 'windows', token: token, pairedMs: 1, secure: true);
        s.peers[b.settings.deviceId] = PeerPc(
            id: b.settings.deviceId, name: 'PC', hosts: const ['127.0.0.1'], port: b.port, token: token, pairedMs: 1, fingerprint: b.tls.fingerprint);
      });
    }
    atHome = updater(home, 'v0.1.0-beta.231');
    here = updater(other, 'v0.1.0-beta.230');
    home.server.updater = atHome;
  });
  tearDown(() async {
    await home.close();
    await other.close();
    await web.close(force: true);
  });

  test('found without going online, fetched from the other PC, checked', () async {
    await here.check(quiet: true);
    expect(here.step, UpdateStep.found);
    expect(here.version, 'v0.1.0-beta.231');
    expect(downloads, 0);
    await here.fetch();
    expect(here.step, UpdateStep.ready);
    expect(await here.file!.readAsBytes(), setup);
    expect(downloads, 1);
    // The next PC: nothing is downloaded again.
    here.later();
    await here.file!.delete();
    await here.check();
    expect(here.step, UpdateStep.found);
    await here.fetch();
    expect(here.step, UpdateStep.ready);
    expect(downloads, 1);
  });

  test('nothing newer; never an older one', () async {
    final same = updater(other, 'v0.1.0-beta.231');
    await same.check();
    expect(same.step, UpdateStep.latest);
    final newer = updater(other, 'v0.1.0-beta.240');
    await newer.check();
    expect(newer.step, UpdateStep.latest);
    await newer.fetch(github: true);
    expect(newer.step, UpdateStep.latest);
    expect(newer.file, isNull);
  });

  test('a damaged download is not kept', () async {
    spoil = true;
    await here.fetch(github: true);
    expect(here.step, UpdateStep.failed);
    expect(await here.kept(), isNull);
  });

  test('the other PC is off, or cannot go online', () async {
    webOn = false;
    final same = updater(other, 'v0.1.0-beta.231');
    await same.check();
    expect(same.step, UpdateStep.unknown);
    await home.server.stop();
    await here.check();
    expect(here.step, UpdateStep.nobody);
  });

  test('a friend\'s PC gets nothing', () async {
    await home.settings.update((s) => s.trusted[other.settings.deviceId]!.familyMember = false);
    final (status, _) = await home.call('GET', LrProtocol.pathUpdate, id: other.settings.deviceId, token: token);
    expect(status, 403);
    final (file, _) = await home.call('GET', '${LrProtocol.pathUpdate}/file', id: other.settings.deviceId, token: token);
    expect(file, 403);
  });

  test('version numbers', () {
    expect(betaNumber('v0.1.0-beta.230'), 230);
    expect(betaNumber('dev.12'), isNull);
    expect(betaNumber('v0.1.0-beta.230; rm'), isNull);
    expect(shortVersion('v0.1.0-beta.230'), 'beta.230');
  });
}
