// packages/core/lib/src/office/office_macros.dart
import 'dart:convert';
import 'dart:typed_data';

import 'zip_reader.dart';

/// What an Office file can run when it is opened.
enum OfficeMacros {
  none,

  /// Ordinary macros (VBA, LibreOffice Basic): Office can be told not to
  /// run them.
  macros,

  /// Excel 4.0 macro sheets (1992): Office's switch does not cover them.
  oldSheets,
}

/// Looks into an Office file, whatever its name says. What cannot be read
/// but is an old Office file counts as [OfficeMacros.macros].
OfficeMacros officeMacros(Uint8List b) {
  if (b.length > 8 && b[0] == 0xD0 && b[1] == 0xCF && b[2] == 0x11 && b[3] == 0xE0) return _old(b);
  if (b.length > 4 && b[0] == 0x50 && b[1] == 0x4B) {
    final zip = ZipReader.open(b);
    if (zip == null) return OfficeMacros.macros;
    // The kinds of the parts, not their names (those are free).
    final types = StringBuffer(zip.text('[Content_Types].xml') ?? '');
    for (final n in zip.names) {
      if (n.toLowerCase().endsWith('.rels')) types.write(zip.text(n) ?? '');
    }
    final t = '$types'.toLowerCase();
    final names = [for (final n in zip.names) n.toLowerCase()];
    if (t.contains('macrosheet') || names.any((n) => n.contains('macrosheets/'))) return OfficeMacros.oldSheets;
    if (t.contains('vbaproject') || t.contains('macroenabled') || names.any((n) => n.endsWith('vbaproject.bin') || n.startsWith('basic/') || n.startsWith('scripts/'))) {
      return OfficeMacros.macros;
    }
    return OfficeMacros.none;
  }
  // RTF can carry other Office files inside.
  final head = latin1.decode(Uint8List.sublistView(b, 0, b.length < 64 ? b.length : 64)).trimLeft();
  if (head.startsWith(r'{\rt')) {
    return latin1.decode(b).contains(r'\obj') ? OfficeMacros.macros : OfficeMacros.none;
  }
  // Excel files older than 1997, without the container around them.
  if (b.length > 4 && b[0] == 0x09 && (b[1] == 0x00 || b[1] == 0x02 || b[1] == 0x04 || b[1] == 0x08)) {
    return b[1] == 0x08 && !_macroSheet(b) ? OfficeMacros.macros : OfficeMacros.oldSheets;
  }
  // Excel saved as XML can hold both.
  if (latin1.decode(Uint8List.sublistView(b, 0, b.length < 4096 ? b.length : 4096)).contains('schemas-microsoft-com:office')) {
    final t = latin1.decode(b).toLowerCase();
    if (t.contains('macrosheet')) return OfficeMacros.oldSheets;
    if (t.contains('editdata.mso') || t.contains('bindata') || t.contains('macrospresent')) return OfficeMacros.macros;
  }
  return OfficeMacros.none;
}

/// Word / Excel / PowerPoint 97–2003.
OfficeMacros _old(Uint8List b) {
  try {
    final f = _Compound(b);
    final book = f.stream('workbook') ?? f.stream('book');
    if (book != null && _macroSheet(book)) return OfficeMacros.oldSheets;
    const signs = {'_vba_project', '_vba_project_cur', 'vba', 'macros', '_vba_project_xl'};
    if (f.names.any(signs.contains)) return OfficeMacros.macros;
    // PowerPoint keeps its macros inside its document: cannot be told.
    if (f.names.contains('powerpoint document')) return OfficeMacros.macros;
    return OfficeMacros.none;
  } catch (_) {
    return OfficeMacros.macros;
  }
}

/// A sheet of the kind "macro" in the workbook's list of sheets.
bool _macroSheet(Uint8List book) {
  final d = ByteData.sublistView(book);
  var p = 0;
  while (p + 4 <= book.length) {
    final id = d.getUint16(p, Endian.little), len = d.getUint16(p + 2, Endian.little);
    if (id == 0x85 && len >= 6 && p + 10 <= book.length && book[p + 9] == 1) return true;
    // The book itself is one macro sheet.
    if (id == 0x0809 && p == 0 && len >= 4 && d.getUint16(p + 6, Endian.little) == 0x40) return true;
    if (id == 0x0A) break;
    p += 4 + len;
  }
  return false;
}

/// The "files in a file" container of old Office documents; only as much as
/// is needed to read one stream.
class _Compound {
  _Compound(this._b) : _d = ByteData.sublistView(_b) {
    _sector = 1 << _d.getUint16(30, Endian.little);
    _mini = 1 << _d.getUint16(32, Endian.little);
    if (_sector != 512 && _sector != 4096 || _mini != 64) throw const FormatException();
    final cutoff = _d.getUint32(56, Endian.little);
    // Where the tables of the chains are.
    final tables = <int>[for (var i = 0; i < 109; i++) _d.getUint32(76 + 4 * i, Endian.little)];
    var more = _d.getUint32(68, Endian.little);
    for (var n = 0; more < _end && n < 10000; n++) {
      final at = _at(more), per = _sector ~/ 4 - 1;
      tables.addAll([for (var i = 0; i < per; i++) _d.getUint32(at + 4 * i, Endian.little)]);
      more = _d.getUint32(at + 4 * per, Endian.little);
    }
    for (final s in tables) {
      if (s >= _end) continue;
      final at = _at(s);
      for (var i = 0; i < _sector ~/ 4; i++) {
        _next.add(at + 4 * i + 4 <= _b.length ? _d.getUint32(at + 4 * i, Endian.little) : _free);
      }
    }
    final dir = _chain(_d.getUint32(48, Endian.little));
    final dd = ByteData.sublistView(dir);
    Uint8List? small;
    List<int>? smallNext;
    for (var p = 0; p + 128 <= dir.length; p += 128) {
      final n = dd.getUint16(p + 64, Endian.little), kind = dir[p + 66];
      if (kind == 0 || n < 2 || n > 64) continue;
      final name = String.fromCharCodes([for (var i = 0; i < n - 2; i += 2) dd.getUint16(p + i, Endian.little)]).toLowerCase();
      final start = dd.getUint32(p + 116, Endian.little), size = dd.getUint32(p + 120, Endian.little);
      names.add(name);
      if (kind == 5) {
        small = start < _end ? _chain(start) : Uint8List(0);
        final t = _chain(_d.getUint32(60, Endian.little));
        final td = ByteData.sublistView(t);
        smallNext = [for (var i = 0; i + 4 <= t.length; i += 4) td.getUint32(i, Endian.little)];
      } else if (kind == 2) {
        _streams.putIfAbsent(name, () => () {
              if (size >= cutoff) return _cut(_chain(start), size);
              final out = BytesBuilder();
              var s = start;
              for (var i = 0; s < _end && i <= smallNext!.length; i++) {
                out.add(Uint8List.sublistView(small!, s * _mini, (s + 1) * _mini > small.length ? small.length : (s + 1) * _mini));
                s = smallNext[s];
              }
              return _cut(out.takeBytes(), size);
            });
      }
    }
    if (names.isEmpty) throw const FormatException();
  }

  static const int _end = 0xFFFFFFFA, _free = 0xFFFFFFFF;

  final Uint8List _b;
  final ByteData _d;
  late final int _sector, _mini;
  final List<int> _next = [];
  final Set<String> names = {};
  final Map<String, Uint8List Function()> _streams = {};

  Uint8List? stream(String name) => _streams[name]?.call();

  int _at(int sector) => (sector + 1) * _sector;

  static Uint8List _cut(Uint8List b, int size) => size < b.length ? Uint8List.sublistView(b, 0, size) : b;

  Uint8List _chain(int first) {
    final out = BytesBuilder();
    var s = first;
    for (var n = 0; s < _end; n++) {
      if (n > _next.length) throw const FormatException();
      final at = _at(s);
      if (at >= _b.length) throw const FormatException();
      out.add(Uint8List.sublistView(_b, at, at + _sector > _b.length ? _b.length : at + _sector));
      s = _next[s];
    }
    return out.takeBytes();
  }
}
