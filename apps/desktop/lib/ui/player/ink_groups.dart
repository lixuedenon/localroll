// apps/desktop/lib/ui/player/ink_groups.dart
import 'dart:async';

import 'package:flutter/material.dart';

import '../../l10n/l10n.dart';
import '../../services/annotations.dart' show Bubbles;
import '../../services/pen_slots.dart';
import '../../services/stamp_library.dart';
import '../stamps/candle_panel.dart';
import '../stamps/stamp_picker.dart';
import 'ink_editor.dart';
import 'ink_quick.dart';

/// What the grouped toolbar works: the file editor ([InkEditor]) or the
/// screen pen as the recording bar sees it. Ids as in [PenSlots]: tool
/// names, bubble0…bubble4, stamp:<id>, candle.
abstract class InkGroupHost implements Listenable {
  /// The tool in use ('' none: the screen pen operating the computer).
  String get current;

  /// Use [id] (a stamp: its picture; candle: the candle panel).
  Future<void> use(String id);

  Color get color;
  void setColor(Color c);

  /// A bubble is chosen, or bubbles are drawn next: their words' colour
  /// can be chosen too (beta.196).
  bool get bubbleWords;

  /// The words' own colour (null: as the edge).
  int? get wordColor;
  void setWordColor(Color? c);
  int get level;
  void setLevel(int l);
  int get fill;
  void setFill(int f);

  /// A mark is chosen (colour, size, fill then go onto it).
  bool get selected;

  /// The chosen mark deleted (the delete group's button with one chosen).
  void deleteSelected();
  void clearAll();

  /// The whole stamp library; the one chosen is used and put among the
  /// common slots.
  Future<void> moreStamps();

  /// "Numbers' words always shown" changed: the marks drawn again.
  void notesChanged();

  /// A short message (a slot pushed off: undo).
  void say(String text, {VoidCallback? undo});
}

/// The nine groups (as the screen pen helper has them): select, pen, line,
/// shape, bubble, text, mark, stamp (the library's stamps), eraser.
class InkGroups {
  static const List<List<String>> tools = [
    ['select'],
    ['pen', 'marker'],
    ['line', 'arrow', 'arrow2'],
    ['rect', 'ellipse', 'square', 'circle', 'triangle', 'diamond', 'star'],
    ['bubble0', 'bubble1', 'bubble2', 'bubble3', 'bubble4'],
    ['text'],
    ['check', 'cross', 'number'],
    [],
    ['eraser'],
  ];
  static const int mark = 6, stamp = 7, eraser = 8;

  static int of(String id) {
    if (id.startsWith('stamp:') || id == 'candle') return stamp;
    for (var g = 0; g < tools.length; g++) {
      if (tools[g].contains(id)) return g;
    }
    return -1;
  }

  /// The stamps the stamp group lists: favourites, recent, the user's own
  /// (eight at most), then candles.
  static List<String> stamps() {
    final lib = StampLibrary.instance;
    final ids = <String>{...lib.favorites, ...lib.recent, for (final m in lib.mine) m.id}
        .where((id) => id != StampLibrary.candleDraw && quickStamp(id) != null)
        .take(8)
        .map((id) => 'stamp:$id');
    return [...ids, 'candle'];
  }

  /// What group [g] shows.
  static String face(int g) {
    final f = PenSlots.instance.faces;
    if (g < f.length && f[g].isNotEmpty && of(f[g]) == g) return f[g];
    if (g == stamp) return stamps().first;
    return tools[g].first;
  }

  static String name(int g) => switch (g) {
        0 => tr('ink.tool_select'),
        1 => tr('ink.tool_pen'),
        2 => tr('ink.group_line'),
        3 => tr('pen.shapes'),
        4 => tr('ink.tool_bubble'),
        5 => tr('ink.tool_text'),
        6 => tr('pen.marks'),
        7 => tr('ink.tool_stamp'),
        _ => tr('ink.tool_delete'),
      };
}

/// What [id] is called.
String inkItemName(String id) {
  if (id.startsWith('stamp:')) return stampName(id.substring(6));
  if (id.startsWith('bubble') && id.length == 7) return bubbleName(int.tryParse(id.substring(6)) ?? 1);
  if (id == 'candle') return tr('ink.tool_candle');
  final t = EditTool.values.where((e) => e.name == id).firstOrNull;
  return t == null ? id : InkToolbar.label(t);
}

/// [id]'s picture.
Widget inkItemIcon(String id, Color color, {double size = 20}) {
  if (id.startsWith('stamp:')) return StampThumb(id: id.substring(6), size: size + 2);
  if (id.startsWith('bubble') && id.length == 7) return BubbleIcon(kind: int.tryParse(id.substring(6)) ?? 1, color: color);
  final t = EditTool.values.where((e) => e.name == id).firstOrNull;
  return Icon(t == null ? Icons.help_outline_rounded : InkToolbar.icon(t), size: size, color: color);
}

/// The two looks: dark (the file editor, over pictures) and light (the
/// screen pen's bar).
class InkBarLook {
  const InkBarLook({required this.ink, required this.onBack, required this.onInk, required this.muted, required this.menu, required this.tile});

  final Color ink, onBack, onInk, muted, menu, tile;

  static const dark = InkBarLook(
    ink: Colors.white,
    onBack: Color(0x40FFB020),
    onInk: Color(0xFFFFB020),
    muted: Colors.white54,
    menu: Color(0xFF2A2A2A),
    tile: Color(0xFF3A3A3A),
  );
  static const light = InkBarLook(
    ink: Color(0xFF33415C),
    onBack: Color(0xFF2F6BFF),
    onInk: Colors.white,
    muted: Color(0xFF8A97B0),
    menu: Colors.white,
    tile: Color(0xFFF5F7FC),
  );
}

/// Opens a list (the screen pen's own window grows for it a moment).
typedef InkGrow = Future<void> Function(Future<void> Function() show);

/// The grouped toolbar (beta.194, as the screen pen's own since beta.192):
/// nine groups (a click: the tool shown; held 0.35 s or right-click: the
/// others, the one chosen is then shown), colour, size · fill, then the
/// common slots ([PenSlots], shared with the screen pen). [lead]: buttons
/// at the start of the common slots (the PDF editor's signature).
class InkGroupBar extends StatelessWidget {
  const InkGroupBar({super.key, required this.host, this.look = InkBarLook.dark, this.vertical = false, this.lead = const [], this.grow});

  final InkGroupHost host;
  final InkBarLook look;
  final bool vertical;
  final List<Widget> lead;
  final InkGrow? grow;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: Listenable.merge([host, PenSlots.instance, StampLibrary.instance]),
        builder: (context, _) {
          final cur = host.current;
          final slots = PenSlots.instance;
          final children = <Widget>[
            for (var g = 0; g < InkGroups.tools.length; g++) _GroupButton(bar: this, group: g, current: cur),
            _sep(),
            _HoldButton(
              look: look,
              tip: '${tr('ink.color')} · ${tr('pen.hold_more')}',
              more: true,
              onTap: (open) {
                if (!host.selected) return open();
                host.setColor(host.color);
              },
              onOpen: (at) => _colours(context, at),
              child: Container(
                width: 20,
                height: 20,
                decoration: BoxDecoration(color: host.color, shape: BoxShape.circle, border: Border.all(color: look.muted, width: 2)),
              ),
            ),
            _HoldButton(
              look: look,
              tip: '${tr('ink.size_fill')} · ${tr('pen.hold_more')}',
              more: true,
              onTap: (open) {
                if (!host.selected) return open();
                host
                  ..setLevel(host.level)
                  ..setFill(host.fill);
              },
              onOpen: (at) => _sizes(context, at),
              child: FillIcon(fill: host.fill, color: look.ink),
            ),
            _sep(),
            ...lead,
            for (final id in slots.slots) _slot(context, id, cur),
            // The whole stamp library (as the screen pen's own "+").
            _HoldButton(
              look: look,
              tip: tr('pen.more_stamps'),
              onTap: (_) => unawaited(host.moreStamps()),
              child: Container(
                width: 26,
                height: 26,
                decoration: BoxDecoration(borderRadius: BorderRadius.circular(8), border: Border.all(color: look.muted, width: 1.5)),
                child: Icon(Icons.add_rounded, size: 18, color: look.muted),
              ),
            ),
          ];
          return Wrap(
            direction: vertical ? Axis.vertical : Axis.horizontal,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: children,
          );
        },
      );

  Widget _sep() => vertical
      ? Container(width: 24, height: 1, margin: const EdgeInsets.symmetric(vertical: 4), color: look.muted.withValues(alpha: 0.4))
      : Container(width: 1, height: 24, margin: const EdgeInsets.symmetric(horizontal: 4), color: look.muted.withValues(alpha: 0.4));

  /// A common slot: a click uses it; right-click: keep / unkeep / off.
  Widget _slot(BuildContext context, String id, String cur) {
    final slots = PenSlots.instance;
    final on = cur == id;
    final kept = slots.kept.contains(id);
    return _HoldButton(
      look: look,
      tip: inkItemName(id),
      on: on,
      onTap: (_) => unawaited(pick(id)),
      onOpen: (at) => open(context, at, [
        _InkTiles.item<void>(kept ? Icons.push_pin_outlined : Icons.push_pin_rounded, tr(kept ? 'pen.slot_unkeep' : 'pen.slot_keep'), look, () => slots.keep(id, !kept)),
        if (!kept) _InkTiles.item<void>(Icons.remove_circle_outline_rounded, tr('pen.slot_off'), look, () => slots.unpin(id)),
      ]),
      child: Stack(clipBehavior: Clip.none, children: [
        inkItemIcon(id, on ? look.onInk : look.ink),
        if (kept) Positioned(right: -6, top: -6, child: Icon(Icons.star_rounded, size: 10, color: on ? look.onInk : const Color(0xFFF5B400))),
      ]),
    );
  }

  /// [id] used: counted, and shown on its group. The delete tool with a
  /// mark chosen: that mark goes at once (beta.198).
  Future<void> pick(String id) async {
    if (id == 'eraser' && host.selected) {
      host.deleteSelected();
      return;
    }
    final slots = PenSlots.instance;
    slots.used(id);
    final g = InkGroups.of(id);
    if (g >= 0) slots.setFace(g, id);
    await host.use(id);
  }

  /// 全部清除: asked first (it can be undone, but it is a lot at once).
  Future<void> askClear(BuildContext context) async {
    Future<void> ask() async {
      if (await askClearInk(context)) host.clearAll();
    }

    final g = grow;
    g == null ? await ask() : await g(ask);
  }

  /// A list under (or over) [at].
  Future<void> open(BuildContext context, Rect at, List<PopupMenuEntry<void>> items) async {
    Future<void> show() async {
      if (!context.mounted) return;
      final size = MediaQuery.sizeOf(context);
      final down = at.bottom + 220 < size.height || at.top < 220;
      await showMenu<void>(
        context: context,
        color: look.menu,
        surfaceTintColor: look.menu,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
        position: down
            ? RelativeRect.fromLTRB(at.left, at.bottom + 6, size.width - at.right, 0)
            : RelativeRect.fromLTRB(at.left, 0, size.width - at.right, size.height - at.top + 6),
        items: items,
      );
    }

    final g = grow;
    g == null ? await show() : await g(show);
  }

  Future<void> _colours(BuildContext context, Rect at) => open(context, at, [
        if (host.bubbleWords) _InkTiles.heading<void>(tr('ink.edge'), look),
        _InkTiles<void>(look: look, tiles: [
          for (final c in inkColors)
            (
              Container(width: 22, height: 22, decoration: BoxDecoration(color: c, shape: BoxShape.circle, border: Border.all(color: look.muted, width: 2))),
              '',
              () => host.setColor(c),
              c == host.color,
            ),
        ]),
        if (host.bubbleWords) ...[
          _InkTiles.heading<void>(tr('ink.words'), look),
          _InkTiles<void>(look: look, tiles: [
            for (final c in wordColors)
              (
                WordSwatch(color: c, size: 22),
                c == null ? tr('ink.words_auto') : tr('ink.words'),
                () => host.setWordColor(c),
                c == null ? host.wordColor == null : host.wordColor == c.toARGB32(),
              ),
          ]),
        ],
      ]);

  Future<void> _sizes(BuildContext context, Rect at) => open(context, at, [
        _InkTiles<void>(look: look, tiles: [
          for (var l = 0; l < 3; l++)
            (
              Container(width: 6.0 + l * 5, height: 6.0 + l * 5, decoration: BoxDecoration(color: host.level == l ? look.onInk : look.ink, shape: BoxShape.circle)),
              tr('ink.size_${['small', 'medium', 'large'][l]}'),
              () => host.setLevel(l),
              host.level == l,
            ),
        ]),
        _InkTiles<void>(look: look, tiles: [
          for (var f = 0; f < 3; f++) (FillIcon(fill: f, color: host.fill == f ? look.onInk : look.ink, size: 18), fillName(f), () => host.setFill(f), host.fill == f),
        ]),
      ]);
}

/// A group's button: the tool it shows; held / right-click: the others.
class _GroupButton extends StatelessWidget {
  const _GroupButton({required this.bar, required this.group, required this.current});

  final InkGroupBar bar;
  final int group;
  final String current;

  @override
  Widget build(BuildContext context) {
    final look = bar.look;
    final id = InkGroups.face(group);
    final on = current.isNotEmpty && InkGroups.of(current) == group;
    final shown = on && group != InkGroups.stamp ? current : id;
    final ids = group == InkGroups.stamp ? InkGroups.stamps() : InkGroups.tools[group];
    final more = ids.length > 1 || group == InkGroups.stamp || group == InkGroups.eraser || group == InkGroups.mark;
    return _HoldButton(
      look: look,
      tip: '${InkGroups.name(group)}: ${inkItemName(shown)}${more ? ' · ${tr('pen.hold_more')}' : ''}',
      on: on,
      more: more,
      onTap: (_) => unawaited(bar.pick(shown)),
      onOpen: more ? (at) => _open(context, at, ids) : null,
      child: inkItemIcon(shown, on ? look.onInk : look.ink),
    );
  }

  Future<void> _open(BuildContext context, Rect at, List<String> ids) {
    final look = bar.look;
    final host = bar.host;
    final slots = PenSlots.instance;
    final rows = <List<String>>[];
    for (var i = 0; i < ids.length; i += 6) {
      rows.add(ids.sublist(i, i + 6 > ids.length ? ids.length : i + 6));
    }
    return bar.open(context, at, [
      for (final r in rows)
        _InkTiles<void>(look: look, tiles: [
          for (final id in r) (inkItemIcon(id, id == current ? look.onInk : look.ink), inkItemName(id), () => unawaited(bar.pick(id)), id == current),
        ]),
      if (group == InkGroups.stamp) _InkTiles.item<void>(Icons.apps_rounded, tr('pen.more_stamps'), look, () => unawaited(host.moreStamps())),
      if (group == InkGroups.eraser) _InkTiles.item<void>(Icons.delete_sweep_rounded, tr('ink.clear'), look, () => unawaited(bar.askClear(context))),
      if (group == InkGroups.mark)
        _InkTiles.item<void>(slots.noteAll ? Icons.toggle_on_rounded : Icons.toggle_off_rounded, tr('pen.note_all'), look, () {
          slots.setNoteAll(!slots.noteAll);
          host.notesChanged();
        }),
    ]);
  }
}

/// A button: a click, or held 0.35 s / right-click for more ([onOpen]).
class _HoldButton extends StatefulWidget {
  const _HoldButton({required this.look, required this.tip, required this.child, required this.onTap, this.onOpen, this.on = false, this.more = false});

  final InkBarLook look;
  final String tip;
  final Widget child;
  final bool on, more;

  /// [open]: opens the list (for a click that opens it when nothing is chosen).
  final void Function(VoidCallback open) onTap;
  final Future<void> Function(Rect at)? onOpen;

  @override
  State<_HoldButton> createState() => _HoldButtonState();
}

class _HoldButtonState extends State<_HoldButton> {
  Timer? _hold;
  bool _opened = false;

  Rect _at() {
    final box = context.findRenderObject() as RenderBox?;
    return box == null ? Rect.zero : box.localToGlobal(Offset.zero) & box.size;
  }

  void _open() {
    final o = widget.onOpen;
    if (o != null) unawaited(o(_at()));
  }

  @override
  void dispose() {
    _hold?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final look = widget.look;
    return Tooltip(
      message: widget.tip,
      waitDuration: const Duration(milliseconds: 600),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTapDown: (_) {
          _opened = false;
          _hold?.cancel();
          if (widget.onOpen != null) {
            _hold = Timer(const Duration(milliseconds: 350), () {
              _opened = true;
              _open();
            });
          }
        },
        onTapUp: (_) {
          _hold?.cancel();
          if (!_opened) widget.onTap(_open);
        },
        onTapCancel: () => _hold?.cancel(),
        onSecondaryTapUp: (_) => _open(),
        child: Container(
          width: 36,
          height: 36,
          margin: const EdgeInsets.all(1),
          decoration: BoxDecoration(color: widget.on ? look.onBack : Colors.transparent, borderRadius: BorderRadius.circular(10)),
          child: Stack(children: [
            Center(child: widget.child),
            if (widget.more)
              Positioned(
                right: 3,
                bottom: 3,
                child: CustomPaint(size: const Size(5, 5), painter: _Corner(widget.on ? look.onInk : look.muted)),
              ),
          ]),
        ),
      ),
    );
  }
}

/// The small triangle in a corner: more inside.
class _Corner extends CustomPainter {
  _Corner(this.color);
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawPath(
        Path()
          ..moveTo(size.width, 0)
          ..lineTo(size.width, size.height)
          ..lineTo(0, size.height)
          ..close(),
        Paint()..color = color);
  }

  @override
  bool shouldRepaint(_Corner old) => old.color != color;
}

/// Tools side by side in one list entry; a tap chooses and closes the list.
class _InkTiles<T> extends PopupMenuEntry<T> {
  const _InkTiles({required this.look, required this.tiles});

  final InkBarLook look;
  final List<(Widget, String, VoidCallback, bool)> tiles;

  /// One line: an icon and words.
  static PopupMenuItem<V> item<V>(IconData icon, String label, InkBarLook look, VoidCallback onTap) => PopupMenuItem<V>(
        onTap: onTap,
        height: 40,
        child: Row(children: [
          Icon(icon, size: 18, color: look.ink),
          const SizedBox(width: 10),
          Text(label, style: TextStyle(color: look.ink)),
        ]),
      );

  /// A small heading over a row.
  static PopupMenuItem<V> heading<V>(String label, InkBarLook look) => PopupMenuItem<V>(
        enabled: false,
        height: 22,
        child: Text(label, style: TextStyle(fontSize: 11, color: look.muted)),
      );

  @override
  double get height => 52;

  @override
  bool represents(T? value) => false;

  @override
  State<_InkTiles<T>> createState() => _InkTilesState<T>();
}

class _InkTilesState<T> extends State<_InkTiles<T>> {
  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          for (final (icon, label, onTap, on) in widget.tiles)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 2),
              child: Tooltip(
                message: label,
                child: Material(
                  color: on ? widget.look.onBack : widget.look.tile,
                  borderRadius: BorderRadius.circular(10),
                  child: InkWell(
                    borderRadius: BorderRadius.circular(10),
                    onTap: () {
                      Navigator.of(context).pop();
                      onTap();
                    },
                    child: SizedBox(width: 40, height: 40, child: Center(child: icon)),
                  ),
                ),
              ),
            ),
        ]),
      );
}

/// The file editor as the grouped toolbar's host.
class EditorGroupHost extends ChangeNotifier implements InkGroupHost {
  EditorGroupHost(this.editor, this.context) {
    editor.addListener(notifyListeners);
  }

  final InkEditor editor;
  final BuildContext Function() context;

  @override
  void dispose() {
    editor.removeListener(notifyListeners);
    super.dispose();
  }

  @override
  String get current => switch (editor.tool) {
        EditTool.bubble => 'bubble${editor.bubbleKind}',
        EditTool.stamp => 'stamp:${editor.stampId ?? ''}',
        final t => t.name,
      };

  @override
  Future<void> use(String id) async {
    final ctx = context();
    if (id.startsWith('bubble') && id.length == 7) {
      editor.setBubble(int.tryParse(id.substring(6)) ?? Bubbles.round);
      return;
    }
    if (id == 'candle') {
      if (ctx.mounted) await pickCandleInto(ctx, editor);
      return;
    }
    if (id.startsWith('stamp:')) {
      final sid = id.substring(6);
      final q = quickStamp(sid);
      if (q == null) {
        if (ctx.mounted) await pickCandleInto(ctx, editor);
        return;
      }
      final lib = StampLibrary.instance;
      editor
        ..upColor = lib.colors.$1
        ..downColor = lib.colors.$2
        ..stampId = sid;
      editor.setStamp(q.shape, q.name);
      lib.used(sid);
      return;
    }
    final t = EditTool.values.where((e) => e.name == id).firstOrNull;
    if (t != null) editor.setTool(t);
  }

  @override
  Color get color => editor.color;
  @override
  void setColor(Color c) => editor.setColor(c);
  @override
  bool get bubbleWords => editor.bubbleWords;
  @override
  int? get wordColor => editor.wordColorNow;
  @override
  void setWordColor(Color? c) => editor.setWordColor(c);
  @override
  int get level => editor.level;
  @override
  void setLevel(int l) => editor.setLevel(l);
  @override
  int get fill => editor.fill;
  @override
  void setFill(int f) => editor.setFill(f);
  @override
  bool get selected => editor.selected != null;
  @override
  void deleteSelected() => editor.deleteSelected();
  @override
  void clearAll() {
    if (!editor.isEmpty) editor.clear();
  }

  @override
  void notesChanged() => editor.touch();

  @override
  Future<void> moreStamps() async {
    final ctx = context();
    if (!ctx.mounted) return;
    final r = await showStampPicker(ctx, drawn: editor.inks, aspect: editor.aspect);
    if (r == null || !ctx.mounted) return;
    if (r.id == StampLibrary.candleDraw) return pickCandleInto(ctx, editor);
    final lib = StampLibrary.instance;
    editor
      ..upColor = lib.colors.$1
      ..downColor = lib.colors.$2
      ..stampId = r.id;
    editor.setStamp(r.shape, r.name);
    // Onto the common slots (full: the least used one that is not kept
    // goes; said, with undo).
    final slots = PenSlots.instance;
    final id = 'stamp:${r.id}';
    slots.used(id);
    slots.setFace(InkGroups.stamp, id);
    final gone = slots.pin(id);
    if (gone != null) say(tr('pen.slot_replaced', {'name': inkItemName(gone)}), undo: slots.undoPin);
  }

  @override
  void say(String text, {VoidCallback? undo}) {
    final ctx = context();
    if (!ctx.mounted) return;
    ScaffoldMessenger.maybeOf(ctx)?.showSnackBar(SnackBar(
      content: Text(text),
      action: undo == null ? null : SnackBarAction(label: tr('ink.undo'), onPressed: undo),
    ));
  }
}
