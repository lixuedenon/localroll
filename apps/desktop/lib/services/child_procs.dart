// apps/desktop/lib/services/child_procs.dart
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:localroll_core/localroll_core.dart' show DiagLog;

/// The helper programs Keepnear started (ffmpeg, ffprobe, lr_pdf): ended
/// when Keepnear quits, so none stays behind holding the app folder.
class ChildProcs {
  ChildProcs._();

  static final Set<Process> _live = {};

  static void track(Process p) {
    _live.add(p);
    unawaited(p.exitCode.then((_) => _live.remove(p), onError: (_) => _live.remove(p)));
  }

  static void killAll() {
    for (final p in _live.toList()) {
      try {
        p.kill(ProcessSignal.sigkill);
      } catch (_) {}
    }
    _live.clear();
  }

  /// [Process.start], remembered (ended when Keepnear quits).
  static Future<Process> start(String exe, List<String> args, {Map<String, String>? environment, String? workingDirectory}) async {
    final p = await Process.start(exe, args, environment: environment, workingDirectory: workingDirectory);
    track(p);
    return p;
  }

  /// Runs [exe] like [Process.run], ended after [limit] (then null, logged
  /// with [what]). stdout as text, or as bytes when [bytes].
  static Future<ProcessResult?> run(String exe, List<String> args,
      {Duration? limit, bool bytes = false, String what = ''}) async {
    final p = await Process.start(exe, args);
    track(p);
    final out = bytes
        ? p.stdout.fold<List<int>>(<int>[], (a, b) => a..addAll(b))
        : p.stdout.transform(const Utf8Decoder(allowMalformed: true)).join();
    final err = p.stderr.transform(const Utf8Decoder(allowMalformed: true)).join();
    int code;
    try {
      code = limit == null ? await p.exitCode : await p.exitCode.timeout(limit);
    } on TimeoutException {
      p.kill(ProcessSignal.sigkill);
      DiagLog.log('tools', '${exe.split(Platform.pathSeparator).last} took over ${limit!.inSeconds} s, stopped${what.isEmpty ? '' : ': $what'}');
      unawaited(out.then((_) {}, onError: (_) {}));
      unawaited(err.then((_) {}, onError: (_) {}));
      return null;
    }
    return ProcessResult(p.pid, code, await out, await err);
  }
}
