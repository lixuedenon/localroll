// apps/desktop/lib/services/fast_hash.dart
//
// SHA-256 from Windows itself (bcrypt.dll): several times faster than the
// Dart one, so checking a file no longer takes longer than sending it.

import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:localroll_core/localroll_core.dart';

/// From now on every [Sha256Stream] is the Windows one. Anything odd: the
/// Dart one stays. Returns whether it is in use.
bool useWindowsHash() {
  if (!Platform.isWindows) return false;
  try {
    final lib = _BCrypt();
    // Trust it only after it gives the known digest of "abc".
    final h = _WinSha256(lib)..add(const [97, 98, 99]);
    if (h.finish() != 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad') return false;
    Sha256Stream.make = () => _WinSha256(lib);
    return true;
  } catch (e) {
    DiagLog.log('hash', 'the Windows one cannot be used: $e');
    return false;
  }
}

class _BCrypt {
  _BCrypt() {
    final dll = DynamicLibrary.open('bcrypt.dll');
    final open = dll.lookupFunction<Int32 Function(Pointer<Pointer<Void>>, Pointer<Utf16>, Pointer<Utf16>, Uint32),
        int Function(Pointer<Pointer<Void>>, Pointer<Utf16>, Pointer<Utf16>, int)>('BCryptOpenAlgorithmProvider');
    create = dll.lookupFunction<
        Int32 Function(Pointer<Void>, Pointer<Pointer<Void>>, Pointer<Uint8>, Uint32, Pointer<Uint8>, Uint32, Uint32),
        int Function(Pointer<Void>, Pointer<Pointer<Void>>, Pointer<Uint8>, int, Pointer<Uint8>, int, int)>('BCryptCreateHash');
    data = dll.lookupFunction<Int32 Function(Pointer<Void>, Pointer<Uint8>, Uint32, Uint32),
        int Function(Pointer<Void>, Pointer<Uint8>, int, int)>('BCryptHashData');
    end = dll.lookupFunction<Int32 Function(Pointer<Void>, Pointer<Uint8>, Uint32, Uint32),
        int Function(Pointer<Void>, Pointer<Uint8>, int, int)>('BCryptFinishHash');
    destroy = dll.lookupFunction<Int32 Function(Pointer<Void>), int Function(Pointer<Void>)>('BCryptDestroyHash');
    final out = calloc<Pointer<Void>>();
    final name = 'SHA256'.toNativeUtf16();
    try {
      _ok(open(out, name, nullptr, 0));
      alg = out.value;
    } finally {
      calloc.free(out);
      calloc.free(name);
    }
  }

  /// Kept open for as long as the program runs.
  late final Pointer<Void> alg;
  late final int Function(Pointer<Void>, Pointer<Pointer<Void>>, Pointer<Uint8>, int, Pointer<Uint8>, int, int) create;
  late final int Function(Pointer<Void>, Pointer<Uint8>, int, int) data;
  late final int Function(Pointer<Void>, Pointer<Uint8>, int, int) end;
  late final int Function(Pointer<Void>) destroy;

  static const int room = 256 * 1024;

  /// Shared: a hash is only ever fed on one thread, one call at a time.
  final Pointer<Uint8> buf = malloc<Uint8>(room);
}

void _ok(int status) {
  if (status < 0) throw StateError('bcrypt ${(status & 0xffffffff).toRadixString(16)}');
}

class _WinSha256 implements Sha256Stream {
  _WinSha256(this._b) {
    final out = calloc<Pointer<Void>>();
    try {
      _ok(_b.create(_b.alg, out, nullptr, 0, nullptr, 0, 0));
      _h = out.value;
    } finally {
      calloc.free(out);
    }
  }

  final _BCrypt _b;
  Pointer<Void> _h = nullptr;
  String? _done;

  @override
  void add(List<int> bytes) {
    if (_h == nullptr) throw StateError('already finished');
    final src = bytes is Uint8List ? bytes : Uint8List.fromList(bytes);
    final to = _b.buf.asTypedList(_BCrypt.room);
    for (var at = 0; at < src.length;) {
      final n = src.length - at < _BCrypt.room ? src.length - at : _BCrypt.room;
      to.setRange(0, n, src, at);
      _ok(_b.data(_h, _b.buf, n, 0));
      at += n;
    }
  }

  @override
  String finish() {
    final before = _done;
    if (before != null) return before;
    if (_h == nullptr) throw StateError('dropped');
    _ok(_b.end(_h, _b.buf, 32, 0));
    final hex = [for (final v in _b.buf.asTypedList(32)) v.toRadixString(16).padLeft(2, '0')].join();
    drop();
    return _done = hex;
  }

  @override
  void drop() {
    if (_h == nullptr) return;
    _b.destroy(_h);
    _h = nullptr;
  }
}
