// packages/core/lib/src/hashing.dart
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;

/// Incremental SHA-256. [make]: a faster one from the system, where there is
/// one (Windows, set by the PC app; beta.229) — the Dart one does about
/// 90 MB/s, less than a good network.
abstract class Sha256Stream {
  factory Sha256Stream() => make?.call() ?? StreamingSha256();

  static Sha256Stream Function()? make;

  void add(List<int> bytes);

  /// Hex digest.
  String finish();

  /// Not needed any more ([finish] was not called).
  void drop();
}

/// Adds [bytes] a little at a time, so a big block never holds up the window.
Future<void> addSlowly(Iterable<Sha256Stream> to, Uint8List bytes) async {
  const step = 512 * 1024;
  for (var at = 0; at < bytes.length; at += step) {
    final end = at + step < bytes.length ? at + step : bytes.length;
    final part = Uint8List.sublistView(bytes, at, end);
    for (final h in to) {
      h.add(part);
    }
    if (end < bytes.length) await Future<void>.delayed(Duration.zero);
  }
}

/// Incremental SHA-256: feed chunks with [add], read the hex digest with [finish].
class StreamingSha256 implements Sha256Stream {
  StreamingSha256() {
    _input = crypto.sha256.startChunkedConversion(_sink);
  }

  final _DigestSink _sink = _DigestSink();
  late final ByteConversionSink _input;
  bool _closed = false;

  @override
  void add(List<int> bytes) {
    if (_closed) throw StateError('StreamingSha256 already finished');
    _input.add(bytes);
  }

  @override
  void drop() {}

  @override
  String finish() {
    if (!_closed) {
      _input.close();
      _closed = true;
    }
    return _sink.value.toString();
  }
}

class _DigestSink implements Sink<crypto.Digest> {
  crypto.Digest? _value;

  crypto.Digest get value => _value ?? (throw StateError('digest not ready'));

  @override
  void add(crypto.Digest data) => _value = data;

  @override
  void close() {}
}

/// Hex SHA-256 of a file, streamed so multi-GB videos do not load into memory.
Future<String> sha256OfFile(File file) async {
  final hasher = Sha256Stream();
  final buf = Uint8List(512 * 1024);
  final raf = await file.open();
  try {
    while (true) {
      final n = await raf.readInto(buf);
      if (n <= 0) break;
      hasher.add(Uint8List.sublistView(buf, 0, n));
    }
  } catch (_) {
    hasher.drop();
    rethrow;
  } finally {
    await raf.close();
  }
  return hasher.finish();
}

/// Short stable key for a string (first 16 hex chars of its SHA-256).
String shortKey(String input) =>
    crypto.sha256.convert(utf8.encode(input)).toString().substring(0, 16);
