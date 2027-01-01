// packages/core/test/phone_pack_test.dart
import 'dart:io';

import 'package:localroll_core/localroll_core.dart';
import 'package:test/test.dart';

void main() {
  const from = DeviceInfo(id: 'a', name: 'A', platform: 'ios');
  test('packed and unpacked: the same; rubbish is refused', () {
    final p = PhonePack(from: from, atMs: 5, contacts: [
      {'g': '小明', 'f': '李', 'ph': [['mobile', '139 0000 1111']]}
    ], albums: ['旅行', 'Cats'], photos: {'X': [1, 0, 1], 'Y': [0, 7]});
    final q = PhonePack.unpack(p.pack());
    expect(q.contacts, p.contacts);
    expect(q.sorted('X').favorite, isTrue);
    expect(q.sorted('X').albums, ['旅行', 'Cats']);
    expect(q.sorted('Y').albums, isEmpty);
    expect(q.sorted('Z').favorite, isFalse);
    expect(() => PhonePack.unpack([1, 2, 3]), throwsFormatException);
    expect(() => PhonePack.unpack(gzip.encode('[]'.codeUnits)), throwsFormatException);
  });

  test('people already there are not added twice', () {
    final there = [
      {'g': 'Anna', 'f': 'Lee', 'ph': [['mobile', '+86 139-0000-1111']]},
      {'o': 'Bank'},
    ];
    final wanted = [
      {'g': 'anna', 'f': 'lee', 'ph': [['work', '13900001111'], ['home', '5550000']]}, // the same
      {'g': 'Anna', 'f': 'Lee', 'ph': [['mobile', '5551234']]}, // another Anna
      {'o': 'bank'}, // the same
      {'g': 'Ben', 'em': [['home', 'B@x.com']]},
      {'g': 'Ben', 'em': [['work', 'b@x.com']]}, // twice in the list
      <String, dynamic>{}, // nothing
    ];
    expect(PhonePack.newContacts(wanted, there).map((c) => '${c['g']}${(c['ph'] as List?)?.length ?? ''}'), ['Anna1', 'Ben']);
  });

  test('calendar and reminders: the same title and time once', () {
    expect(
        PhonePack.newEvents([
          {'t': 'Dentist', 's': 60000 * 5 + 3}, {'t': 'dentist ', 's': 60000 * 5}, {'t': 'Birthday', 'sd': '2026-05-01'}, {'t': 'Birthday', 'sd': '2027-05-01'} //
        ], [
          {'t': 'Birthday', 'sd': '2026-05-01'}
        ]).length,
        2);
  });

  test('reminders on Android: in the calendar', () {
    final e = PhonePack.asEvents([
      {'t': 'Milk'}, {'t': 'Tax', 'dd': '2026-12-31'}, {'t': 'Call', 'd': 1000000}, {'t': 'Old', 'x': true}, {'t': 'Eggs', 'n': '12'} //
    ], today: DateTime(2026, 12, 31), title: 'Reminders');
    expect(e.map((x) => x['t']), ['Tax', 'Call', 'Reminders']);
    expect((e[0]['sd'], e[0]['ed']), ('2026-12-31', '2027-01-01'));
    expect(e[2]['n'], '• Milk\n• Eggs — 12');
    expect(e[2]['ed'], '2027-01-01');
  });
}
