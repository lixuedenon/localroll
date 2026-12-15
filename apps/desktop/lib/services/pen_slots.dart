// apps/desktop/lib/services/pen_slots.dart
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:localroll_core/localroll_core.dart' show DiagLog;
import 'package:localroll_ink/localroll_ink.dart' show InkGeometry;

/// The screen pen toolbar (beta.192: tool groups as in Photoshop, then up
/// to [max] common slots). Slots: tool names (pen, marker, line, arrow,
/// arrow2, text, number, check, cross, rect, ellipse, select, eraser,
/// candle), bubble0…bubble4, stamp:<id>. Pinned from the icon library or
/// chosen in the stamp library; full: the one used least that is not
/// [kept] goes. How often each is used, which tool each group shows, where
/// the toolbar was, and whether numbers' words are always shown are kept
/// with them (dataDir/pen_slots.json; never sent anywhere).
class PenSlots {
  PenSlots._();

  static final PenSlots instance = PenSlots._();
  static const int max = 8;

  /// The groups (as the pen helper has them): select, pen, line, shape,
  /// bubble, text, mark, stamp, eraser — the tool each shows.
  static const List<String> defaultFaces = ['select', 'pen', 'arrow', 'rect', 'bubble1', 'text', 'number', '', 'eraser'];
  List<String> faces = [...defaultFaces];

  /// Slots never pushed off by a new one.
  final Set<String> kept = {};

  /// Numbers' words always shown (else: while the pointer is on them, or
  /// kept showing by a click on the number).
  bool noteAll = false;

  void setNoteAll(bool on) {
    noteAll = on;
    InkGeometry.showAllNotes = on;
    _changed();
  }

  void setFace(int group, String id) {
    if (group < 0 || group >= faces.length || faces[group] == id) return;
    faces[group] = id;
    _changed();
  }

  void keep(String id, bool on) {
    if (on ? kept.add(id) : kept.remove(id)) _changed();
  }

  /// Ids the groups already hold (not wanted as common slots any more).
  static bool _inGroups(String id) =>
      const {'select', 'pen', 'marker', 'line', 'arrow', 'arrow2', 'rect', 'ellipse', 'text', 'check', 'cross', 'number', 'eraser'}.contains(id) ||
      (id.startsWith('bubble') && id.length == 7);

  File? _file;
  List<String> slots = [];
  final Map<String, int> use = {};

  /// Where the toolbar was: its corner, upright, folded.
  ({int x, int y, bool upright, bool small})? place;

  /// How many times the paint-bucket hint was shown (screen pen and file
  /// editor together; after 3, no more).
  int fillHints = 0;

  /// The paint-bucket hint should be shown now (counted).
  bool takeFillHint() {
    if (fillHints >= 3) return false;
    fillHints++;
    _changed();
    return true;
  }

  /// The last pin that pushed one off: (where, the one pushed off).
  (int, String)? _undo;

  static List<String> defaults(List<String> recentStamps) => [for (final id in recentStamps.take(max - 1)) 'stamp:$id', 'candle'].take(max).toList();

  Future<void> load(Directory dataDir, List<String> recentStamps) async {
    final f = _file = File('${dataDir.path}${Platform.pathSeparator}pen_slots.json');
    slots = defaults(recentStamps);
    faces = [...defaultFaces];
    kept.clear();
    noteAll = false;
    InkGeometry.showAllNotes = false;
    try {
      if (!await f.exists()) return;
      final j = jsonDecode(await f.readAsString()) as Map<String, dynamic>;
      var s = [for (final x in (j['slots'] as List?) ?? const []) '$x'];
      // Before the groups (beta.192): the tools they hold leave the slots.
      if (j['v'] != 2) s = s.where((id) => !_inGroups(id)).toList();
      if (s.isNotEmpty) slots = s.take(max).toList();
      kept
        ..clear()
        ..addAll([for (final x in (j['kept'] as List?) ?? const []) '$x']);
      final fs = [for (final x in (j['faces'] as List?) ?? const []) '$x'];
      if (fs.length == defaultFaces.length) faces = fs;
      noteAll = j['na'] == true;
      use
        ..clear()
        ..addAll({for (final e in ((j['use'] as Map?) ?? const {}).entries) '${e.key}': (e.value as num).toInt()});
      fillHints = (j['fh'] as num?)?.toInt() ?? 0;
      final p = j['place'];
      if (p is Map) {
        place = (x: (p['x'] as num).toInt(), y: (p['y'] as num).toInt(), upright: p['v'] != false, small: p['s'] == true);
      }
    } catch (e) {
      DiagLog.log('pen', 'toolbar slots not read: $e');
    }
    InkGeometry.showAllNotes = noteAll;
  }

  Timer? _save;
  void _changed() {
    _save?.cancel();
    _save = Timer(const Duration(milliseconds: 500), () async {
      final f = _file;
      if (f == null) return;
      try {
        final tmp = File('${f.path}.tmp');
        await tmp.writeAsString(jsonEncode({
          'slots': slots,
          'use': use,
          'fh': fillHints,
          'v': 2,
          'kept': kept.toList(),
          'faces': faces,
          'na': noteAll,
          if (place case final p?) 'place': {'x': p.x, 'y': p.y, 'v': p.upright, 's': p.small},
        }));
        await tmp.rename(f.path);
      } catch (e) {
        DiagLog.log('pen', 'toolbar slots not saved: $e');
      }
    });
  }

  /// [id] used once more.
  void used(String id) {
    use[id] = (use[id] ?? 0) + 1;
    _changed();
  }

  void setPlace(int x, int y, bool upright, bool small) {
    place = (x: x, y: y, upright: upright, small: small);
    _changed();
  }

  /// On the toolbar; full: the one used least goes (that one returned,
  /// so it can be said and undone).
  String? pin(String id) {
    if (slots.contains(id)) return null;
    _undo = null;
    if (slots.length < max) {
      slots.add(id);
      _changed();
      return null;
    }
    // The least used that is not kept; of equals, the one furthest down.
    var at = -1;
    for (var i = slots.length - 1; i >= 0; i--) {
      if (kept.contains(slots[i])) continue;
      if (at < 0 || (use[slots[i]] ?? 0) < (use[slots[at]] ?? 0)) at = i;
    }
    if (at < 0) return null;
    final gone = slots[at];
    slots[at] = id;
    _undo = (at, gone);
    _changed();
    return gone;
  }

  /// The last pin taken back (the one pushed off returns).
  bool undoPin() {
    final u = _undo;
    if (u == null || u.$1 >= slots.length) return false;
    slots[u.$1] = u.$2;
    _undo = null;
    _changed();
    return true;
  }

  void unpin(String id) {
    if (slots.remove(id)) _changed();
  }

  /// Slot [from] and slot [to] change places.
  void move(int from, int to) {
    if (from < 0 || to < 0 || from >= slots.length || to >= slots.length || from == to) return;
    final a = slots[from];
    slots[from] = slots[to];
    slots[to] = a;
    _changed();
  }

  /// [id] in slot [at] (already elsewhere on the toolbar: the two change
  /// places).
  void put(int at, String id) {
    if (at < 0) return;
    final was = slots.indexOf(id);
    if (at >= slots.length) {
      if (was < 0) slots.add(id);
    } else if (was >= 0) {
      move(was, at);
      return;
    } else {
      slots[at] = id;
    }
    _changed();
  }
}
