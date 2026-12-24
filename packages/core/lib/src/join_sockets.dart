// packages/core/lib/src/join_sockets.dart
import 'dart:async';
import 'dart:io';

/// Passes everything between [a] and [b] both ways until it is over.
///
/// A broken connection on one side ends the other at once (beta.218): it
/// used to be left open, so a sender waited two minutes on a dead line
/// before it tried again. One side finished in order: what is still coming
/// the other way gets [grace] of silence, then both are closed.
Future<void> joinSockets(Socket a, Socket b, {Duration grace = const Duration(seconds: 10)}) async {
  final over = Completer<void>();
  Timer? quiet;
  var ended = 0;

  void end() {
    if (!over.isCompleted) over.complete();
  }

  void wait() {
    quiet?.cancel();
    quiet = Timer(grace, end);
  }

  Future<void> pass(Socket from, Socket to) async {
    try {
      await to.addStream(from.map((d) {
        if (ended > 0) wait();
        return d;
      }));
      await to.flush();
      ended++;
      // Told that nothing more comes; the answer may still be on its way.
      unawaited(to.close().then((_) {}, onError: (Object _) => end()));
      ended == 2 ? end() : wait();
    } catch (_) {
      end();
    }
  }

  // Errors reach us through [pass]; these futures must not go unhandled.
  unawaited(a.done.then((_) {}, onError: (Object _) => end()));
  unawaited(b.done.then((_) {}, onError: (Object _) => end()));
  unawaited(pass(a, b));
  unawaited(pass(b, a));
  await over.future;
  quiet?.cancel();
  a.destroy();
  b.destroy();
}
