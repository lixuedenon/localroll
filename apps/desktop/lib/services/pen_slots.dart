// apps/desktop/lib/services/pen_slots.dart
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:localroll_core/localroll_core.dart' show DiagLog;

/// The screen pen toolbar's common slots (up to [max]): tool names
/// (pen, marker, line, arrow, arrow2, text, number, check, cross, rect,
/// ellipse, select, eraser, candle), bubble0…bubble4, stamp:<id>. Pinned
/// from the icon library; full: the one used least goes. How often each
/// is used, and where the toolbar was, are kept with them
/// (dataDir/pen_slots.json; never sent anywhere).
class PenSlots {
  PenSlots._();

  static final PenSlots instance = PenSlots._();
  static const int max = 16;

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

  static List<String> defaults(List<String> recentStamps) => [
        'pen',
        'marker',
        'line',
        'arrow',
        'arrow2',
        'text',
        'rect',
        'ellipse',
        'bubble1',
        'number',
        'check',
        'cross',
        'select',
        'eraser',
        ...[for (final id in recentStamps.take(2)) 'stamp:$id', 'candle', 'bubble0'].take(2),
      ];

  Future<void> load(Directory dataDir, List<String> recentStamps) async {
    final f = _file = File('${dataDir.path}${Platform.pathSeparator}pen_slots.json');
    slots = defaults(recentStamps);
    try {
      if (!await f.exists()) return;
      final j = jsonDecode(await f.readAsString()) as Map<String, dynamic>;
      final s = [for (final x in (j['slots'] as List?) ?? const []) '$x'];
      if (s.isNotEmpty) slots = s.take(max).toList();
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
    // The least used; of equals, the one furthest down.
    var at = slots.length - 1;
    for (var i = slots.length - 1; i >= 0; i--) {
      if ((use[slots[i]] ?? 0) < (use[slots[at]] ?? 0)) at = i;
    }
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
