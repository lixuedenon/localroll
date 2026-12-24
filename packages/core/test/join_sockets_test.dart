// packages/core/test/join_sockets_test.dart
import 'dart:async';
import 'dart:io';

import 'package:localroll_core/localroll_core.dart';
import 'package:test/test.dart';

/// Two connected sockets.
Future<(Socket, Socket)> pair() async {
  final srv = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final inner = srv.first;
  final a = await Socket.connect(InternetAddress.loopbackIPv4, srv.port);
  final b = await inner;
  await srv.close();
  return (a, b);
}

void main() {
  test('everything arrives both ways, also after one side has finished', () async {
    final (left, l) = await pair();
    final (r, right) = await pair();
    final joined = joinSockets(l, r);
    final question = List.filled(3 * 1024 * 1024, 7);
    final answer = List.filled(2 * 1024 * 1024, 9);
    final got = right.fold<int>(0, (n, d) => n + d.length).then((n) async {
      right.add(answer);
      await right.close();
      return n;
    });
    left.add(question);
    final back = left.fold<int>(0, (n, d) => n + d.length);
    await left.close();
    expect(await got, question.length);
    expect(await back, answer.length);
    await joined.timeout(const Duration(seconds: 5));
  });

  test('a broken line ends the waiting side at once', () async {
    final (left, l) = await pair();
    final (r, right) = await pair();
    unawaited(joinSockets(l, r));
    unawaited(left.done.then((_) {}, onError: (Object _) {}));
    unawaited(right.done.then((_) {}, onError: (Object _) {}));
    left.add(List.filled(8 * 1024 * 1024, 1)); // More than fits: waits.
    final ended = Completer<void>();
    void end() {
      if (!ended.isCompleted) ended.complete();
    }

    left.listen((_) {}, onError: (Object _) => end(), onDone: end);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    final t = Stopwatch()..start();
    right.destroy(); // Unread bytes: the other end sees a reset.
    await ended.future.timeout(const Duration(seconds: 3));
    expect(t.elapsedMilliseconds, lessThan(3000));
  });
}
