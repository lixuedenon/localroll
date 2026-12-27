// apps/desktop/test/part_file_test.dart
//
// Half-received files: what is taken arrives on the disk whole and in
// order, and after a sudden end it goes on from what was really there.

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:localroll_core/localroll_core.dart';
import 'package:localroll_desktop/server/done_files.dart';
import 'package:localroll_desktop/server/part_file.dart';
import 'package:localroll_desktop/services/fast_hash.dart';

Uint8List bytes(int n, int seed) => Uint8List.fromList([for (var i = 0; i < n; i++) (i * 31 + seed + (i >> 9)) & 0xff]);

void main() {
  late Directory dir;
  late String path;
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('lr_part');
    path = '${dir.path}${Platform.pathSeparator}x.part';
  });
  tearDown(() => dir.delete(recursive: true));

  test('taken piece by piece: whole, in order, with its checksum', () async {
    final parts = PartFiles();
    final all = bytes(3 * 1024 * 1024 + 77, 1);
    for (var at = 0; at < all.length; at += 700000) {
      final p = await parts.open(path);
      expect(p.at, at);
      await p.add(Uint8List.sublistView(all, at, at + 700000 > all.length ? all.length : at + 700000));
    }
    expect(await parts.length(path), all.length);
    final hash = await parts.finish(path);
    expect(await File(path).readAsBytes(), all);
    expect(hash, await sha256OfFile(File(path)));
    // Can be moved away: nobody holds it.
    await File(path).rename('$path.moved');
    await parts.closeAll();
  });

  test('put aside and taken up again: goes on, the checksum is right', () async {
    final all = bytes(1500000, 2);
    final a = PartFiles();
    await (await a.open(path)).add(Uint8List.sublistView(all, 0, 500000));
    await a.closeAll();
    final b = PartFiles();
    expect(await b.length(path), 500000);
    await (await b.open(path)).add(Uint8List.sublistView(all, 500000));
    expect(await b.finish(path), await sha256OfFile(File(path)));
    expect(await File(path).readAsBytes(), all);
  });

  test('power cut: longer than what is noted as safe — goes on from the note', () async {
    final all = bytes(2000, 3);
    // The length grew, but the last part never reached the disk (empty);
    // the note's own end is damaged too.
    await File(path).writeAsBytes([...all.sublist(0, 1200), ...List.filled(800, 0)]);
    await PartFile.markOf(path).writeAsBytes([...'${'1000'.padLeft(16, '0')}\n'.codeUnits, ...List.filled(17, 0)]);
    final parts = PartFiles();
    expect(await parts.length(path), 1000);
    final p = await parts.open(path);
    expect(p.at, 1000);
    await p.add(Uint8List.sublistView(all, 1000));
    await parts.finish(path);
    expect(await File(path).readAsBytes(), all);
    await parts.discard(path);
    expect(dir.listSync(), isEmpty);
  });

  test('big file: noted now and then; the note never cuts a finished one', () async {
    final parts = PartFiles();
    final piece = Uint8List(8 * 1024 * 1024);
    for (var i = 0; i < 10; i++) {
      await (await parts.open(path)).add(piece);
    }
    final hash = await parts.finish(path);
    expect(PartFile.markOf(path).existsSync(), isTrue);
    expect(await PartFile.lengthOf(path), 10 * piece.length);
    expect(await parts.finish(path), hash);
    await parts.closeAll();
  });

  test('what arrived is known after a restart, unless it is gone or changed', () async {
    final list = File('${dir.path}${Platform.pathSeparator}done.jsonl');
    final a = File('${dir.path}${Platform.pathSeparator}a.txt')..writeAsStringSync('hello');
    final b = File('${dir.path}${Platform.pathSeparator}b.txt')..writeAsStringSync('hello');
    final one = DoneFiles(list);
    await one.add('ka', a.path, 5);
    await one.add('kb', b.path, 5);
    list.writeAsStringSync('["half', mode: FileMode.append);
    b.writeAsStringSync('changed');
    final two = DoneFiles(list);
    expect(await two.where('ka'), a.path);
    expect(await two.where('kb'), isNull);
    a.deleteSync();
    expect(await two.where('ka'), isNull);
  });

  test('the Windows checksum says the same as the Dart one', () async {
    if (!Platform.isWindows) return;
    final all = bytes(3 * 1024 * 1024 + 5, 9);
    final dart = StreamingSha256()..add(all);
    addTearDown(() => Sha256Stream.make = null);
    expect(useWindowsHash(), isTrue);
    final win = Sha256Stream();
    expect(win, isNot(isA<StreamingSha256>()));
    await addSlowly([win], all);
    expect(win.finish(), dart.finish());
    expect((Sha256Stream()..add(const [])).finish(), StreamingSha256().finish());
  });
}
