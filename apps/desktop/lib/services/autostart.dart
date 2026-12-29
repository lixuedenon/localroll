// apps/desktop/lib/services/autostart.dart
import 'dart:io';

import 'package:localroll_core/localroll_core.dart' show DiagLog;

/// "Start with Windows" via the per-user Run key (no admin rights needed).
/// Started that way, LocalRoll opens minimised and simply waits for phones.
class AutoStart {
  AutoStart._();

  static const String _key = r'HKCU\Software\Microsoft\Windows\CurrentVersion\Run';
  static const String _name = 'LocalRoll';

  /// Command-line flag used for the autostart entry.
  static const String minimizedFlag = '--minimized';

  static Future<bool> isEnabled() async {
    if (!Platform.isWindows) return false;
    try {
      final r = await Process.run('reg', ['query', _key, '/v', _name]);
      return r.exitCode == 0;
    } catch (_) {
      return false;
    }
  }

  static const String _onceKey = r'HKCU\Software\Microsoft\Windows\CurrentVersion\RunOnce';
  static const String _onceName = 'KeepnearContinue';
  static bool? _once;
  static Future<void> _setting = Future.value();

  /// Once, after the next sign-in to Windows: something was still being
  /// sent (beta.235). Windows itself takes the entry away when it uses it.
  static Future<void> once(bool on) => _setting = _setting.then((_) async {
        if (!Platform.isWindows || _once == on) return;
        try {
          // It opens anyway: not twice (the second would come to the front).
          if (on && await isEnabled()) return;
          final r = on
              ? await Process.run('reg', ['add', _onceKey, '/v', _onceName, '/t', 'REG_SZ', '/d', await _command(), '/f'])
              : await Process.run('reg', ['delete', _onceKey, '/v', _onceName, '/f']);
          _once = on;
          if (on && r.exitCode != 0) DiagLog.log('start', 'not set to open once: ${r.stderr}');
        } catch (_) {}
      });

  static Future<String> _command() async {
    // Always as administrator: through its scheduled task (no prompt).
    final viaTask = (await Process.run('schtasks', ['/query', '/tn', 'Keepnear (startup)'])).exitCode == 0;
    return viaTask
        ? '"${Platform.environment['SystemRoot'] ?? r'C:\Windows'}\\System32\\schtasks.exe" /run /tn "Keepnear (startup)"'
        : '"${Platform.resolvedExecutable}" $minimizedFlag';
  }

  static Future<bool> setEnabled(bool on) async {
    if (!Platform.isWindows) return false;
    try {
      if (on) await once(false);
      final run = await _command();
      final r = on
          ? await Process.run('reg', [
              'add', _key, '/v', _name, '/t', 'REG_SZ',
              '/d', run, '/f',
            ])
          : await Process.run('reg', ['delete', _key, '/v', _name, '/f']);
      return r.exitCode == 0;
    } catch (_) {
      return false;
    }
  }
}
