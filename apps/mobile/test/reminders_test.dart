// apps/mobile/test/reminders_test.dart
import 'package:flutter_test/flutter_test.dart';
import 'package:localroll_mobile/services/reminders.dart';
import 'package:localroll_mobile/ui/incoming.dart';

void main() {
  test('7 days after the last backup, in the evening; kept until it changes (beta.239)', () {
    final from = DateTime(2026, 12, 20, 2, 30);
    final due = DateTime(2026, 12, 27, 19);
    final first = Reminders.next(from: from, now: DateTime(2026, 12, 21), setAt: 0, setFrom: 0);
    expect(first, due);
    // Opened every day: the same one stays.
    expect(
        Reminders.next(from: from, now: DateTime(2026, 12, 26), setAt: due.millisecondsSinceEpoch, setFrom: from.millisecondsSinceEpoch), isNull);
    // It came, still not backed up: 7 days from now.
    expect(Reminders.next(from: from, now: DateTime(2026, 12, 28, 9), setAt: due.millisecondsSinceEpoch, setFrom: from.millisecondsSinceEpoch),
        DateTime(2027, 1, 4, 19));
    // Backed up: counted anew.
    expect(
        Reminders.next(
            from: DateTime(2026, 12, 25, 8), now: DateTime(2026, 12, 25, 9), setAt: due.millisecondsSinceEpoch, setFrom: from.millisecondsSinceEpoch),
        DateTime(2027, 1, 1, 19));
  });

  test('web addresses in a text: https only, without what follows them', () {
    expect(linksIn('地图https://example.com/map，明天见 http://a.example (https://b.example/x?y=1).'), ['https://example.com/map', 'https://b.example/x?y=1']);
    expect(linksIn('看https://example.com/abc明天'), ['https://example.com/abc']);
    expect(linksIn('nothing'), isEmpty);
  });
}
