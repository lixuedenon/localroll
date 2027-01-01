// apps/desktop/test/guest_251_test.dart
//
// The guest page (beta.251): only small requests before the code, never
// more than was accepted, room looked at first; and what the download page
// says about a video on its way.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:localroll_desktop/app_services.dart';
import 'package:localroll_desktop/services/guest_server.dart';
import 'package:localroll_desktop/services/library_index.dart';
import 'package:localroll_desktop/services/net_helper.dart';
import 'package:localroll_desktop/services/settings.dart';
import 'package:localroll_desktop/services/web_downloads.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  late Directory tmp;
  late GuestServer g;
  int? free = 50 << 30;
  final asked = <GuestOffer>[], noRoom = <GuestOffer>[];
  final client = HttpClient();

  setUp(() async {
    free = 50 << 30;
    asked.clear();
    noRoom.clear();
    tmp = await Directory.systemTemp.createTemp('lr_guest');
    final set = await AppSettings.loadFrom(Directory('${tmp.path}/data'));
    set
      ..libraryPath = '${tmp.path}/Library'
      ..docsFolder = 'Docs'
      ..otherFolder = 'Other';
    final lib = LibraryIndex(set.libraryPath, stateFile: set.libraryStateFile);
    await lib.load();
    g = GuestServer(AppServices.still(set, lib), freeSpace: (_) async => free)
      ..ask = ((o) async {
        asked.add(o);
        return true;
      })
      ..noRoom = noRoom.add;
    expect(await g.start(), isTrue);
  });
  tearDown(() async {
    await g.stop(expired: true);
    await tmp.delete(recursive: true).then((_) {}, onError: (Object _) {});
  });

  Future<(int, Map<String, dynamic>)> send(String method, String path, List<int> body, {bool chunked = false}) async {
    final rq = await client.openUrl(method, Uri.parse('http://127.0.0.1:${g.port}$path'));
    if (!chunked) rq.contentLength = body.length;
    try {
      rq.add(body);
      final r = await rq.close();
      return (r.statusCode, jsonDecode(await utf8.decoder.bind(r).join()) as Map<String, dynamic>);
    } on SocketException {
      return (0, const <String, dynamic>{});
    } on HttpException {
      return (0, const <String, dynamic>{});
    }
  }

  Future<String> join() async => (await send('POST', '/api/join', utf8.encode(jsonEncode({'code': g.code, 'name': 'Lin'})))).$2['token'] as String;
  Future<(int, Map<String, dynamic>)> offer(String t, List<(String, int)> files) =>
      send('POST', '/api/offer?t=$t', utf8.encode(jsonEncode({'files': [for (final (n, s) in files) {'name': n, 'size': s}]})));
  List<String> there() => [for (final f in tmp.listSync(recursive: true).whereType<File>()) if (f.path.contains('Library')) f.path.split('/').last];

  test('before the code: nothing big is taken in', () async {
    for (final chunked in [false, true]) {
      final (status, _) = await send('POST', '/api/join', utf8.encode('{"code":"${g.code}","name":"${'x' * 200000}"}'), chunked: chunked);
      expect(status, anyOf(400, 0));
    }
    expect(g.guests, isEmpty);
    expect(await join(), isNotEmpty);
  });

  test('two files of one name and size as said: both arrive', () async {
    final t = await join();
    final (_, j) = await offer(t, [('a.zip', 5), ('a.zip', 7)]);
    expect(asked.single.free, isNotNull);
    expect((await send('PUT', '/api/up?t=$t&b=${j['batch']}&n=a.zip', List.filled(7, 1))).$1, 200);
    expect((await send('PUT', '/api/up?t=$t&b=${j['batch']}&n=a.zip', List.filled(5, 1))).$1, 200);
    expect((await send('PUT', '/api/up?t=$t&b=${j['batch']}&n=a.zip', List.filled(5, 1))).$1, 403);
    expect(there().where((n) => n.endsWith('.zip')).length, 2);
  });

  test('more than was accepted: cut off, nothing stays', () async {
    final t = await join();
    for (final chunked in [false, true]) {
      final (_, j) = await offer(t, [('b.zip', 1000)]);
      final (status, _) = await send('PUT', '/api/up?t=$t&b=${j['batch']}&n=b.zip', List.filled(900000, 1), chunked: chunked);
      expect(status, anyOf(413, 0));
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
    expect(there().where((n) => n.contains('b.zip')), isEmpty);
    expect(g.received, isEmpty);
  });

  test('no room: not asked, both sides told; what is still to come counts', () async {
    final t = await join();
    free = 1 << 30;
    var (_, j) = await offer(t, [('c.zip', 2 << 30)]);
    expect((j['ok'], j['space'], asked.length, noRoom.length), (false, true, 0, 1));
    (_, j) = await offer(t, [('d.zip', 500 << 20)]);
    expect(j['ok'], isTrue);
    (_, j) = await offer(t, [('e.zip', 500 << 20)]);
    expect(j['space'], isTrue);
  });

  test('a download: what its line knows', () {
    final s = WebStep({'step': 2, 'done': 412, 'total': 655, 'speed': 8, 'eta': 30});
    expect((s.step, s.done, s.total, s.eta), (2, 412, 655, 30));
    expect(WebStep({'pct': 40.0, 'text': ''}).step, 0);
    expect(const NetError('x').kept, isFalse);
    expect(const NetError('x', network: false).kept, isFalse);
    expect(const NetError('x', network: true).kept, isTrue);
    expect(const NetError('x', at: 63).kept, isTrue);
    expect((WebItem('u')..audio = true..fmt = 'orig').steps, 2);
  });
}
