// apps/desktop/lib/ui/player/ink_quick.dart
import 'dart:async';

import 'package:flutter/material.dart';

import '../../l10n/l10n.dart';
import '../../services/annotations.dart';
import '../stamps/candle_panel.dart';
import '../stamps/stamp_picker.dart';
import 'ink_editor.dart';

/// 全部清除 asked first (beta.198): it can be undone, but it is a lot at once.
Future<bool> askClearInk(BuildContext context) async {
  if (!context.mounted) return false;
  final ok = await showDialog<bool>(
    context: context,
    builder: (c) => AlertDialog(
      icon: const Icon(Icons.delete_sweep_rounded, size: 28),
      content: Text(tr('ink.clear_ask')),
      actions: [
        TextButton(onPressed: () => Navigator.pop(c, false), child: Text(tr('common.cancel'))),
        FilledButton(
          style: FilledButton.styleFrom(backgroundColor: const Color(0xFFD14343)),
          onPressed: () => Navigator.pop(c, true),
          child: Text(tr('ink.clear')),
        ),
      ],
    ),
  );
  return ok == true;
}

/// A bubble's name (square, round, cloud, oval, thought).
String bubbleName(int k) => tr('ink.bubble_${const ['square', 'round', 'cloud', 'oval', 'thought'][k.clamp(0, 4)]}');

/// Hollow / see-through / solid.
String fillName(int f) => tr('ink.fill_${const ['none', 'half', 'solid'][f.clamp(0, 2)]}');

/// A small drawing of a bubble (for buttons and lists).
/// A bubble's words' colours to choose from (cyan left out so a row fits),
/// then null: as its edge.
final List<Color?> wordColors = [for (final c in inkColors) if (c != inkColors[4]) c, null];

/// One words' colour: a square with an "A" ([color] null: as the edge).
class WordSwatch extends StatelessWidget {
  const WordSwatch({super.key, required this.color, this.size = 20});

  final Color? color;
  final double size;

  @override
  Widget build(BuildContext context) {
    final c = color;
    final dark = c != null && c.computeLuminance() < 0.6;
    return Container(
      width: size,
      height: size,
      alignment: Alignment.center,
      decoration: BoxDecoration(color: c ?? Colors.white, borderRadius: BorderRadius.circular(size * 0.25), border: Border.all(color: const Color(0xFFD7DDEA), width: 1.5)),
      child: Text('A', style: TextStyle(fontSize: size * 0.62, height: 1, fontWeight: FontWeight.w700, color: dark ? Colors.white : const Color(0xFF33415C))),
    );
  }
}

class BubbleIcon extends StatelessWidget {
  const BubbleIcon({super.key, required this.kind, required this.color, this.size = 22});

  final int kind;
  final Color color;
  final double size;

  @override
  Widget build(BuildContext context) => CustomPaint(size: Size.square(size), painter: _BubblePainter(kind, color));
}

class _BubblePainter extends CustomPainter {
  _BubblePainter(this.kind, this.color);

  final int kind;
  final Color color;

  @override
  void paint(Canvas c, Size s) {
    final r = Rect.fromLTWH(s.width * 0.08, s.height * 0.1, s.width * 0.84, s.height * 0.55);
    final tip = Offset(s.width * 0.22, s.height * 0.95);
    final dots = <Rect>[];
    final o = Bubbles.outline(r, kind, tip, dots: dots);
    final p = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.6
      ..strokeJoin = StrokeJoin.round;
    c.drawPath(o, p);
    for (final d in dots) {
      c.drawOval(d, p);
    }
  }

  @override
  bool shouldRepaint(_BubblePainter old) => old.kind != kind || old.color != color;
}

/// A small square: hollow, see-through or solid.
class FillIcon extends StatelessWidget {
  const FillIcon({super.key, required this.fill, required this.color, this.size = 20});

  final int fill;
  final Color color;
  final double size;

  @override
  Widget build(BuildContext context) => Container(
        width: size,
        height: size * 0.8,
        decoration: BoxDecoration(
          color: fill == Bubbles.fillNone ? null : color.withValues(alpha: fill == Bubbles.fillHalf ? 0.35 : 1),
          border: Border.all(color: color, width: 2),
          borderRadius: BorderRadius.circular(3),
        ),
      );
}

const Color _ink = Color(0xFF33415C);
const Color _blue = Color(0xFF2F6BFF);

/// Right click on a picture being marked: the tools, bubbles, colours,
/// sizes and fill all laid out (one click: chosen, closed); on a mark:
/// what to do with it.
Future<void> showInkQuick(BuildContext context, Offset global, InkEditor ed, {required bool onMark, VoidCallback? onEdit}) async {
  final size = MediaQuery.sizeOf(context);
  await showMenu<int>(
    context: context,
    color: Colors.white,
    surfaceTintColor: Colors.white,
    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
    position: RelativeRect.fromLTRB(global.dx + 4, global.dy + 4, size.width - global.dx - 4, size.height - global.dy - 4),
    items: [_QuickEntry(host: context, ed: ed, onMark: onMark, onEdit: onEdit)],
  );
}

class _QuickEntry extends PopupMenuEntry<int> {
  const _QuickEntry({required this.host, required this.ed, required this.onMark, this.onEdit});

  /// The page it opened on (pickers open there after it closes).
  final BuildContext host;
  final InkEditor ed;
  final bool onMark;
  final VoidCallback? onEdit;

  @override
  double get height => 300;

  @override
  bool represents(int? value) => false;

  @override
  State<_QuickEntry> createState() => _QuickEntryState();
}

class _QuickEntryState extends State<_QuickEntry> {
  InkEditor get ed => widget.ed;
  String _hint = '';

  void _close() => Navigator.of(context).pop();

  Widget _cell(Widget child, String tip, VoidCallback on, {bool lit = false}) => MouseRegion(
        onEnter: (_) => setState(() => _hint = tip),
        onExit: (_) => setState(() => _hint = ''),
        child: Padding(
          padding: const EdgeInsets.all(2),
          child: Material(
            color: lit ? _blue : const Color(0xFFF5F7FC),
            borderRadius: BorderRadius.circular(8),
            child: InkWell(
              borderRadius: BorderRadius.circular(8),
              onTap: () {
                _close();
                on();
              },
              child: SizedBox(width: 34, height: 34, child: Center(child: child)),
            ),
          ),
        ),
      );

  Widget _tool(EditTool t) => _cell(Icon(InkToolbar.icon(t), size: 19, color: ed.tool == t ? Colors.white : _ink), InkToolbar.label(t), () {
        if (t == EditTool.stamp) {
          if (widget.host.mounted) unawaited(pickStampInto(widget.host, ed));
        } else if (t == EditTool.candle) {
          if (widget.host.mounted) unawaited(pickCandleInto(widget.host, ed));
        } else {
          ed.setTool(t);
        }
      }, lit: ed.tool == t);

  Widget _label(String t) => Padding(
        padding: const EdgeInsets.fromLTRB(4, 8, 4, 3),
        child: Text(t, style: const TextStyle(fontSize: 11, color: Color(0xFF6B7A99))),
      );

  Widget _colors() => Wrap(children: [
        for (final c in inkColors)
          _cell(
            Container(
              width: 20,
              height: 20,
              decoration: BoxDecoration(color: c, shape: BoxShape.circle, border: Border.all(color: const Color(0xFFD7DDEA), width: 2)),
            ),
            tr('ink.color'),
            () => ed.setColor(c),
            lit: (widget.onMark ? Color(ed.selected?.color ?? 0) : ed.color) == c,
          ),
      ]);

  /// A bubble's words: their own colour, or as the edge.
  Widget _words() {
    final now = ed.wordColorNow;
    return Wrap(children: [
      for (final c in wordColors)
        _cell(
          WordSwatch(color: c),
          c == null ? tr('ink.words_auto') : tr('ink.words'),
          () => ed.setWordColor(c),
          lit: c == null ? now == null : now == c.toARGB32(),
        ),
    ]);
  }

  /// Thickness and fill on two rows of their own (fill: boxes, ovals and
  /// bubbles only).
  List<Widget> _sizesAndFill(bool fill) {
    final sel = ed.selected;
    final lvl = widget.onMark && sel != null ? _levelOf(sel) : ed.level;
    final f = widget.onMark && sel != null ? sel.fill : ed.fill;
    return [
      _label(tr('ink.quick_size')),
      Wrap(crossAxisAlignment: WrapCrossAlignment.center, children: [
        for (var l = 0; l < 3; l++)
          _cell(
            Container(width: 6.0 + l * 5, height: 6.0 + l * 5, decoration: BoxDecoration(color: lvl == l ? Colors.white : _ink, shape: BoxShape.circle)),
            tr('ink.size_${['small', 'medium', 'large'][l]}'),
            () => ed.setLevel(l),
            lit: lvl == l,
          ),
      ]),
      if (fill) ...[
        _label(tr('ink.fill')),
        Wrap(crossAxisAlignment: WrapCrossAlignment.center, children: [
          for (var k = 0; k < 3; k++) _cell(FillIcon(fill: k, color: f == k ? Colors.white : _ink, size: 18), fillName(k), () => ed.setFill(k), lit: f == k),
        ]),
      ],
    ];
  }

  static int _levelOf(InkMark m) {
    const widths = [0.003, 0.006, 0.012];
    var best = 0;
    for (var k = 1; k < 3; k++) {
      if ((widths[k] - m.width).abs() < (widths[best] - m.width).abs()) best = k;
    }
    return best;
  }

  Widget _act(IconData i, String tip, VoidCallback? on, {Color color = _ink}) =>
      on == null ? const SizedBox.shrink() : _cell(Icon(i, size: 19, color: color), tip, on);

  @override
  Widget build(BuildContext context) {
    final sel = ed.selected;
    final List<Widget> rows;
    if (widget.onMark && sel != null) {
      final bubble = sel.tool == InkTool.bubble;
      rows = [
        if (bubble) _label(tr('ink.edge')),
        _colors(),
        if (bubble) ...[_label(tr('ink.words')), _words()],
        ..._sizesAndFill(InkEditor.fillable(sel)),
        if (sel.tool == InkTool.bubble) ...[
          _label(tr('ink.tool_bubble')),
          Wrap(children: [
            for (var k = 0; k < Bubbles.kinds; k++)
              _cell(BubbleIcon(kind: k, color: sel.bubble == k ? Colors.white : _ink), bubbleName(k), () => ed.setBubble(k), lit: sel.bubble == k),
          ]),
        ],
        const Divider(height: 14),
        Wrap(children: [
          if (widget.onEdit != null && (sel.tool == InkTool.text || sel.tool == InkTool.bubble))
            _act(Icons.edit_outlined, tr('ink.edit_words'), widget.onEdit),
          _act(Icons.copy_rounded, tr('ink.duplicate'), ed.duplicateSelected),
          _act(Icons.flip_to_front_rounded, tr('ink.to_front'), ed.toFront),
          _act(Icons.delete_outline_rounded, tr('ink.delete'), ed.deleteSelected, color: const Color(0xFFD14343)),
        ]),
      ];
    } else {
      rows = [
        _label(tr('ink.quick_tools')),
        Wrap(children: [
          for (final t in const [
            EditTool.pen,
            EditTool.marker,
            EditTool.line,
            EditTool.arrow,
            EditTool.arrow2,
            EditTool.text,
            EditTool.number,
            EditTool.check,
            EditTool.cross,
            EditTool.rect,
            EditTool.ellipse,
            EditTool.square,
            EditTool.circle,
            EditTool.triangle,
            EditTool.diamond,
            EditTool.star,
            EditTool.select,
            EditTool.eraser,
            EditTool.stamp,
            EditTool.candle,
          ])
            _tool(t),
        ]),
        _label(tr('ink.tool_bubble')),
        Wrap(children: [
          for (var k = 0; k < Bubbles.kinds; k++)
            _cell(
              BubbleIcon(kind: k, color: ed.tool == EditTool.bubble && ed.bubbleKind == k ? Colors.white : _ink),
              bubbleName(k),
              () => ed.setBubble(k),
              lit: ed.tool == EditTool.bubble && ed.bubbleKind == k,
            ),
        ]),
        _label(tr(ed.tool == EditTool.bubble ? 'ink.edge' : 'ink.color')),
        _colors(),
        if (ed.tool == EditTool.bubble) ...[_label(tr('ink.words')), _words()],
        ..._sizesAndFill(true),
        const Divider(height: 14),
        Wrap(children: [
          _act(Icons.undo_rounded, tr('ink.undo'), ed.canUndo ? ed.undo : null),
          _act(Icons.redo_rounded, tr('ink.redo'), ed.canRedo ? ed.redo : null),
          _act(Icons.delete_sweep_rounded, tr('ink.clear'), ed.isEmpty ? null : () => unawaited(askClearInk(widget.host).then((ok) {
                if (ok) ed.clear();
              }))),
        ]),
      ];
    }
    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 6, 8, 4),
      child: SizedBox(
        width: 9 * 38,
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
          ...rows,
          Padding(
            padding: const EdgeInsets.fromLTRB(4, 6, 4, 2),
            child: Text(_hint.isEmpty ? tr('ink.quick_hint') : _hint, style: const TextStyle(fontSize: 11.5, color: Color(0xFF6B7A99))),
          ),
        ]),
      ),
    );
  }
}
