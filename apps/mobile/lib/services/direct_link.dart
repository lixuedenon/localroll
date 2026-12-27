// apps/mobile/lib/services/direct_link.dart
import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:math';

import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:localroll_core/localroll_core.dart' show DiagLog;
import 'package:shared_preferences/shared_preferences.dart';

import 'secure_store.dart';

typedef _Hear = Void Function(Int32 kind, Pointer<Utf8> text);

/// Reaching a PC from outside directly, with no port open in its router
/// (beta.221): the same code as the network helper on PCs, as a library in
/// the app (an iPhone app cannot start programs). Iroh's public servers
/// introduce phone and PC to each other; what is sent (Keepnear's own TLS)
/// goes only directly.
///
/// Off until the phone's owner switches it on; until then the library is
/// not even loaded, and switched off nothing stays connected.
class DirectLink extends ChangeNotifier {
  DirectLink._();

  static final DirectLink instance = DirectLink._();

  static const _pref = 'directOn';
  static const _secretKey = 'directSecret';

  static const _ch = MethodChannel('localroll/direct');

  /// The app has the library.
  bool get available => _lib != null;

  bool _on = false;

  /// Switched on by the owner (and possible at all).
  bool get on => _forTest ?? (_on && available);

  bool? _forTest;
  @visibleForTesting
  set forTest(bool? v) => _forTest = v;

  String? _lib;

  /// Of what the library is built from.
  String? licences;

  Future<void> load() async {
    if (Platform.isIOS) {
      final f = File('${File(Platform.resolvedExecutable).parent.path}/Frameworks/KeepnearP2P.framework/KeepnearP2P');
      if (await f.exists()) {
        _lib = f.path;
        try {
          licences = await File('${f.parent.path}/licences.txt').readAsString();
        } catch (_) {}
      }
    } else if (Platform.isAndroid) {
      try {
        licences = await _ch.invokeMethod<String>('licences');
        if (licences != null) _lib = 'libkeepnear_p2p.so';
      } catch (e) {
        _log('direct: $e');
      }
    }
    _on = (await SharedPreferences.getInstance()).getBool(_pref) ?? false;
  }

  Future<void> setOn(bool v) async {
    _on = v;
    notifyListeners();
    await (await SharedPreferences.getInstance()).setBool(_pref, v);
    DiagLog.log('outside', 'direct connection switched ${v ? 'on' : 'off'}');
    if (v) {
      unawaited(_ready().then((_) {}, onError: (Object e) => _log('direct: $e')));
    } else if (_opened) {
      _key = null;
      try {
        await _call('off');
      } catch (_) {}
    }
  }

  /// Back on screen: iOS may have closed what was open meanwhile.
  void resumed() => _stale = true;

  /// Finds the way to the PC at [address]; what then opens connections to
  /// it. Fails with "not found" or "no direct way".
  Future<Future<Socket> Function(String host, int port)> way(String address) async {
    if (!on) throw const SocketException('direct connection is off');
    await _ready();
    final r = await _call('connect', {'peer': address});
    if (_said.add('${r['address']}')) _log('direct: connected to ${r['address']}, ${r['ms']} ms');
    return (_, _) async {
      final s = await Socket.connect(InternetAddress.loopbackIPv4, _port, timeout: const Duration(seconds: 3));
      s.add(utf8.encode('KNP2P $_key $address\n'));
      return s;
    };
  }

  // ------------------------------------------------------- the library

  bool _opened = false;
  bool _stale = false;
  int _port = 0;
  String? _key;
  Future<void>? _starting;
  final Set<String> _said = {};
  int _next = 0;
  final Map<int, Completer<Map<String, dynamic>>> _waiting = {};
  late int Function(Pointer<Utf8>) _send;
  late void Function(Pointer<Utf8>) _free;

  void _log(String t) => DiagLog.log('outside', t);

  Future<void> _ready() {
    if (_key != null && !_stale) return Future.value();
    return _starting ??= _start().whenComplete(() => _starting = null);
  }

  Future<void> _start() async {
    if (!_opened) await _open();
    if (_stale) await _call('network');
    final r = await _call('start');
    _port = (r['port'] as num).toInt();
    _key = r['key'] as String;
    _stale = false;
    if (r['online'] != true) _log('direct: the servers do not answer');
  }

  Future<void> _open() async {
    final secret = await _secret();
    // Android: loaded through Java first (it is told the app's context).
    if (Platform.isAndroid) await _ch.invokeMethod<bool>('load');
    final lib = DynamicLibrary.open(_lib!);
    final open = lib.lookupFunction<Int32 Function(Pointer<Uint8>, Pointer<NativeFunction<_Hear>>),
        int Function(Pointer<Uint8>, Pointer<NativeFunction<_Hear>>)>('kn_p2p_open');
    _send = lib.lookupFunction<Int32 Function(Pointer<Utf8>), int Function(Pointer<Utf8>)>('kn_p2p_send');
    _free = lib.lookupFunction<Void Function(Pointer<Utf8>), void Function(Pointer<Utf8>)>('kn_p2p_free');
    final version = lib.lookupFunction<Pointer<Utf8> Function(), Pointer<Utf8> Function()>('kn_p2p_version');
    // Never closed: the library calls it as long as the app runs.
    final hear = NativeCallable<_Hear>.listener(_heard);
    final p = calloc<Uint8>(32);
    try {
      p.asTypedList(32).setAll(0, secret);
      final r = open(p, hear.nativeFunction);
      if (r != 0) throw SocketException('direct connection did not start ($r)');
    } finally {
      calloc.free(p);
    }
    _opened = true;
    _log('direct: library ${version().toDartString()}');
  }

  void _heard(int kind, Pointer<Utf8> p) {
    if (p == nullptr) return;
    final String t;
    try {
      t = p.toDartString();
    } finally {
      _free(p);
    }
    if (kind != 0) return _log(t);
    try {
      final j = jsonDecode(t) as Map<String, dynamic>;
      final w = _waiting.remove(j['id']);
      if (w == null) return;
      if (j['ok'] == true) {
        w.complete(j);
      } else {
        w.completeError(SocketException('${j['error'] ?? 'failed'}'));
      }
    } catch (_) {}
  }

  Future<Map<String, dynamic>> _call(String op, [Map<String, dynamic> more = const {}]) async {
    final id = ++_next;
    final w = _waiting[id] = Completer();
    final p = jsonEncode({'id': id, 'op': op, ...more}).toNativeUtf8();
    try {
      if (_send(p) != 0) throw const SocketException('direct connection is not running');
      return await w.future.timeout(const Duration(seconds: 28), onTimeout: () => throw const SocketException('not found: no answer'));
    } finally {
      malloc.free(p);
      _waiting.remove(id);
    }
  }

  /// This phone's lasting address for others (only its public half is ever
  /// told), in the keychain.
  Future<List<int>> _secret() async {
    final all = await SecureStore.readAll();
    final have = all?[_secretKey];
    if (have != null) {
      try {
        final b = base64Decode(have);
        if (b.length == 32) return b;
      } catch (_) {}
    }
    final rnd = Random.secure();
    final b = List.generate(32, (_) => rnd.nextInt(256));
    // Keychain not readable now: for this run only, never over a kept one.
    if (all != null) await SecureStore.write(_secretKey, base64Encode(b));
    return b;
  }
}
