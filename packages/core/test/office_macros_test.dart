// packages/core/test/office_macros_test.dart
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:localroll_core/localroll_core.dart';
import 'package:test/test.dart';

Uint8List fx(String n) => File('test/fixtures/macros/$n').readAsBytesSync();

int find(Uint8List b, List<int> what) {
  for (var i = 0; i + what.length < b.length; i++) {
    var k = 0;
    while (k < what.length && b[i + k] == what[k]) {
      k++;
    }
    if (k == what.length) return i;
  }
  return -1;
}

void main() {
  test('ordinary files: nothing to run', () {
    expect(officeMacros(fx('plain.xls')), OfficeMacros.none);
    expect(officeMacros(fx('plain.xlsx')), OfficeMacros.none);
    expect(officeMacros(utf8.encode('just text')), OfficeMacros.none);
    expect(officeMacros(Uint8List.fromList(utf8.encode(r'{\rtf1 hello}'))), OfficeMacros.none);
  });

  test('macros are seen, also LibreOffice ones', () {
    expect(officeMacros(fx('basic.odt')), OfficeMacros.macros);
  });

  test('an old Excel macro sheet is seen, whatever the file is called', () {
    final b = Uint8List.fromList(fx('plain.xls'));
    // The entry of the first sheet in the workbook (BOUNDSHEET): its kind.
    var at = -1;
    for (var i = 512; i + 12 < b.length; i++) {
      if (b[i] == 0x85 && b[i + 1] == 0 && b[i + 3] == 0 && b[i + 2] >= 8 && b[i + 2] < 60 && b[i + 8] < 3 && b[i + 9] == 0 && b[i + 10] == b[i + 2] - 8) {
        at = i;
        break;
      }
    }
    expect(at, greaterThan(0));
    b[at + 9] = 1;
    expect(officeMacros(b), OfficeMacros.oldSheets);
  });

  test('a damaged old Office file counts as one with macros', () {
    final b = Uint8List.fromList(fx('plain.xls').sublist(0, 700));
    expect(officeMacros(b), isNot(OfficeMacros.none));
  });
}
