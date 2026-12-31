// apps/desktop/test/crash_notes_test.dart
import 'package:flutter_test/flutter_test.dart';
import 'package:localroll_desktop/services/crash_notes.dart';

String _event(String app, {String provider = 'Application Error'}) =>
    "<Event xmlns='http://schemas.microsoft.com/win/2004/08/events/event'><System><Provider Name='$provider' Guid='{a}'/>"
    "<EventID>1000</EventID><TimeCreated SystemTime='2026-12-31T00:11:06.1234567Z'/></System><EventData>"
    "<Data Name='AppName'>$app</Data><Data Name='AppVersion'>0.1.0.1</Data><Data Name='AppTimeStamp'>6b356c7e</Data>"
    "<Data Name='ModuleName'>flutter_windows.dll</Data><Data Name='ModuleVersion'>0.0.0.0</Data><Data Name='ModuleTimeStamp'>68c82324</Data>"
    "<Data Name='ExceptionCode'>c0000409</Data><Data Name='FaultingOffset'>0000000000dce219</Data><Data Name='PackageFullName'/></EventData></Event>";

void main() {
  test('the faults of Keepnear only, with part, code and place (beta.249)', () {
    final n = CrashNotes.notesIn('${_event('Other.exe')}\r\n${_event('localroll.EXE')}\r\n${_event('LocalRoll.exe', provider: 'Application Hang')}', 'LocalRoll.exe');
    expect(n.length, 2);
    expect(n.first, contains('fault in flutter_windows.dll (68c82324), code c0000409, at 0000000000dce219'));
    expect(n.last, contains('not responding'));
    expect(CrashNotes.notesIn('', 'LocalRoll.exe'), isEmpty);
  });
}
