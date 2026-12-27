// apps/desktop/lib/server/port_mux.dart
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:localroll_core/localroll_core.dart' show certFingerprint;

/// One TCP port, two protocols: HTTPS and plain HTTP.
///
/// The first byte of a TLS connection is always 0x16 (handshake); an HTTP
/// request starts with a letter ("GET", "PUT"…). Each connection is sorted
/// on that byte and handed to [secure] or [plain] — use each as the socket
/// source of its own HttpServer (`HttpServer.listenOn`).
///
/// Why not two ports: Windows Firewall rules and the QR codes / pairings of
/// phones already in use all name one port; older phones keep working over
/// plain HTTP while updated ones switch to HTTPS on the same port.
class PortMux {
  PortMux._(this._server, this._context) {
    plain = SocketSource._(_server);
    secure = SocketSource._(_server);
    _server.listen(_accept, onError: (Object _) {}, onDone: () {
      plain._close();
      secure._close();
    });
  }

  static Future<PortMux> bind(Object address, int port, SecurityContext? context) async =>
      PortMux._(await ServerSocket.bind(address, port), context);

  final ServerSocket _server;
  final SecurityContext? _context;
  late final SocketSource plain;
  late final SocketSource secure;

  int get port => _server.port;

  Future<void> close() async {
    await _server.close();
    plain._close();
    secure._close();
  }

  void _accept(Socket s) {
    var decided = false;
    late final StreamSubscription<Uint8List> sub;
    // Nothing sent within a while: drop it (stops idle connections piling up).
    final timer = Timer(const Duration(seconds: 15), () {
      if (decided) return;
      decided = true;
      sub.cancel();
      s.destroy();
    });
    sub = s.listen(
      (data) {
        if (decided) return;
        decided = true;
        timer.cancel();
        sub.pause();
        final ctx = _context;
        if (ctx != null && data.isNotEmpty && data[0] == 0x16) {
          SecureSocket.secureServer(s, ctx, bufferedData: data).then(
            secure._add,
            onError: (Object _) => s.destroy(), // failed handshake (wrong pin on the other side…)
          );
        } else {
          plain._add(_ReplaySocket(s, sub, data));
        }
      },
      onError: (Object _) {
        if (!decided) {
          decided = true;
          timer.cancel();
          s.destroy();
        }
      },
      onDone: () {
        if (!decided) {
          decided = true;
          timer.cancel();
          s.destroy();
        }
      },
    );
  }
}

/// Connections from outside, handed over by the network helper on this
/// PC only (127.0.0.1): each starts with one line "KN <address>\n" (who
/// it really is, for limits and the log), then TLS in which the device
/// must show its own registered certificate (beta.207) — no certificate, or
/// one not registered: cut off before a single request is read.
///
/// While an invitation code is open (beta.211, [joinOpen]), a connection
/// without any certificate gets through too, marked with the device id ''
/// — the server lets such a connection only ask to pair.
class OutsideMux {
  OutsideMux._(this._server, this._context, this._deviceOf, this._failed, this._joinOpen, this._known) {
    secure = SocketSource._(_server);
    _server.listen(_accept, onError: (Object _) {}, onDone: secure._close);
  }

  /// [context]: asked for each connection (registered certificates change).
  /// [deviceOf]: the device id a certificate fingerprint belongs to (and
  /// may come from outside), else null. [failed]: an address that did not
  /// get through (for bans and the brake). [known]: a paired device not
  /// allowed (now): turned away, but no wrong try.
  static Future<OutsideMux> bind(
    SecurityContext Function() context,
    String? Function(String fingerprint) deviceOf,
    void Function(String address, String why) failed, {
    bool Function()? joinOpen,
    bool Function(String fingerprint)? known,
  }) async =>
      OutsideMux._(await ServerSocket.bind(InternetAddress.loopbackIPv4, 0), context, deviceOf, failed, joinOpen ?? () => false, known ?? (_) => false);

  final ServerSocket _server;
  final SecurityContext Function() _context;
  final String? Function(String fingerprint) _deviceOf;
  final void Function(String address, String why) _failed;
  final bool Function() _joinOpen;
  final bool Function(String fingerprint) _known;
  late final SocketSource secure;

  /// By the helper's side port: the real address, the device the
  /// certificate proved.
  final Map<int, String> _who = {};
  final Map<int, String> _device = {};
  final Map<int, SecureSocket> _open = {};

  /// Cuts the open connections of devices no longer allowed (beta.209).
  void cut(bool Function(String deviceId) keep) {
    for (final e in _device.entries.toList()) {
      if (!keep(e.value)) _open[e.key]?.destroy();
    }
  }

  int get port => _server.port;

  String? addressOf(int remotePort) => _who[remotePort];
  String? deviceOf(int remotePort) => _device[remotePort];

  Future<void> close() async {
    await _server.close();
    secure._close();
  }

  void _accept(Socket s) {
    var decided = false;
    final head = <int>[];
    late final StreamSubscription<Uint8List> sub;
    final timer = Timer(const Duration(seconds: 15), () {
      if (decided) return;
      decided = true;
      sub.cancel();
      s.destroy();
    });
    void drop() {
      if (decided) return;
      decided = true;
      timer.cancel();
      s.destroy();
    }

    void secureIt(String who, Uint8List first) {
      final port = s.remotePort;
      final join = _joinOpen();
      SecureSocket.secureServer(s, _context(), bufferedData: first, requestClientCertificate: true, requireClientCertificate: !join)
          .timeout(const Duration(seconds: 15))
          .then((t) {
        final cert = t.peerCertificate;
        final fp = cert == null ? null : certFingerprint(cert.der);
        // No certificate while an invitation is open: may only ask to pair.
        final id = fp == null ? (join ? '' : null) : _deviceOf(fp);
        if (id == null) {
          if (fp == null || !_known(fp)) _failed(who, fp == null ? 'no certificate shown' : 'certificate ${fp.substring(0, 12)} not on the list');
          t.destroy();
          return;
        }
        _who[port] = who;
        _device[port] = id;
        _open[port] = t;
        unawaited(t.done.whenComplete(() {
          _who.remove(port);
          _device.remove(port);
          _open.remove(port);
        }).catchError((Object _) => null));
        secure._add(t);
      }, onError: (Object e) {
        // The TLS library's own words (beta.209): which check failed.
        final m = e.toString().replaceAll('\n', ' ');
        _failed(who, 'handshake: ${m.length > 200 ? m.substring(0, 200) : m}');
        s.destroy();
      });
    }

    // The first line, then the whole first TLS record (the hello) before
    // TLS takes the socket over: bytes still on their way at that moment
    // would be lost (beta.213; a hello coming with the line, in two pieces,
    // hung the connection).
    String? who;
    sub = s.listen(
      (data) {
        if (decided) return;
        head.addAll(data);
        if (who == null) {
          final nl = head.indexOf(10);
          if (nl < 0) {
            if (head.length > 80) drop();
            return;
          }
          final line = ascii.decode(head.sublist(0, nl), allowInvalid: true).trim();
          final w = line.startsWith('KN ') ? line.substring(3).trim() : '';
          if (w.isEmpty) return drop();
          who = w;
          head.removeRange(0, nl + 1);
        }
        if (head.isEmpty) return;
        if (head[0] != 0x16) return drop();
        if (head.length < 5) return;
        final need = 5 + (head[3] << 8 | head[4]);
        if (head.length < need) {
          if (need > 20000) drop();
          return;
        }
        decided = true;
        timer.cancel();
        sub.pause();
        secureIt(who!, Uint8List.fromList(head));
      },
      onError: (Object _) => drop(),
      onDone: drop,
    );
  }
}

/// A stream of accepted connections that HttpServer can listen on.
class SocketSource extends Stream<Socket> implements ServerSocket {
  SocketSource._(this._server);

  final ServerSocket _server;
  final StreamController<Socket> _c = StreamController<Socket>();

  void _add(Socket s) {
    if (_c.isClosed) {
      s.destroy();
    } else {
      _c.add(s);
    }
  }

  void _close() {
    if (!_c.isClosed) _c.close();
  }

  @override
  InternetAddress get address => _server.address;

  @override
  int get port => _server.port;

  @override
  Future<ServerSocket> close() async {
    _close();
    return this;
  }

  @override
  StreamSubscription<Socket> listen(
    void Function(Socket event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) =>
      _c.stream.listen(onData, onError: onError, onDone: onDone, cancelOnError: cancelOnError);
}

/// A plain connection whose first bytes were already read to sort it:
/// gives them back first, then the rest of the socket.
class _ReplaySocket extends Stream<Uint8List> implements Socket {
  _ReplaySocket(this._s, this._sub, this._first);

  final Socket _s;
  final StreamSubscription<Uint8List> _sub;
  final Uint8List _first;
  bool _listened = false;

  @override
  StreamSubscription<Uint8List> listen(
    void Function(Uint8List event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) {
    if (_listened) throw StateError('Stream has already been listened to.');
    _listened = true;
    late final StreamController<Uint8List> c;
    c = StreamController<Uint8List>(
      sync: true,
      onListen: () {
        c.add(_first);
        _sub
          ..onData(c.add)
          ..onError(c.addError)
          ..onDone(c.close)
          ..resume();
      },
      onPause: _sub.pause,
      onResume: _sub.resume,
      onCancel: _sub.cancel,
    );
    return c.stream.listen(onData, onError: onError, onDone: onDone, cancelOnError: cancelOnError);
  }

  // Everything else goes straight to the real socket.
  @override
  Encoding get encoding => _s.encoding;
  @override
  set encoding(Encoding value) => _s.encoding = value;
  @override
  void add(List<int> data) => _s.add(data);
  @override
  void addError(Object error, [StackTrace? stackTrace]) => _s.addError(error, stackTrace);
  @override
  Future<void> addStream(Stream<List<int>> stream) => _s.addStream(stream);
  @override
  Future<void> close() => _s.close();
  @override
  Future<void> get done => _s.done;
  @override
  Future<void> flush() => _s.flush();
  @override
  void write(Object? object) => _s.write(object);
  @override
  void writeAll(Iterable<dynamic> objects, [String separator = '']) => _s.writeAll(objects, separator);
  @override
  void writeCharCode(int charCode) => _s.writeCharCode(charCode);
  @override
  void writeln([Object? object = '']) => _s.writeln(object);
  @override
  InternetAddress get address => _s.address;
  @override
  int get port => _s.port;
  @override
  InternetAddress get remoteAddress => _s.remoteAddress;
  @override
  int get remotePort => _s.remotePort;
  @override
  bool setOption(SocketOption option, bool enabled) => _s.setOption(option, enabled);
  @override
  Uint8List getRawOption(RawSocketOption option) => _s.getRawOption(option);
  @override
  void setRawOption(RawSocketOption option) => _s.setRawOption(option);
  @override
  void destroy() => _s.destroy();
}
