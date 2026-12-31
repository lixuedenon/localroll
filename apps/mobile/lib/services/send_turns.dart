// apps/mobile/lib/services/send_turns.dart
import 'dart:async';

import 'package:flutter/foundation.dart';

/// Whose turn it is to send (beta.251). What the person at the phone sends
/// goes first; what Keepnear sends by itself (new photos, photos that waited
/// for a PC) steps aside meanwhile, even in the middle of a video, and goes
/// on from there. Of the latter only one runs at a time.
class SendTurns extends ChangeNotifier {
  SendTurns._();

  static final SendTurns instance = SendTurns._();

  int _byHand = 0;
  Completer<void>? _free;
  Future<void> _line = Future.value();

  /// Something is being sent by hand now.
  bool get taken => _byHand > 0;

  void begin() {
    if (_byHand++ == 0) {
      _free = Completer<void>();
      notifyListeners();
    }
  }

  void end() {
    if (_byHand == 0 || --_byHand > 0) return;
    _free?.complete();
    _free = null;
    notifyListeners();
  }

  /// Until nothing is sent by hand any more (at once when nothing is).
  Future<void> free() async {
    while (_free != null) {
      await _free!.future;
    }
  }

  /// [f] after the others that go by themselves.
  Future<T> oneByOne<T>(Future<T> Function() f) {
    final r = _line.then((_) => f());
    _line = r.then((_) {}, onError: (Object _) {});
    return r;
  }
}
