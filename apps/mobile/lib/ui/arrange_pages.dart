// apps/mobile/lib/ui/arrange_pages.dart
import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../l10n/l10n.dart';
import 'home_look.dart';
import 'theme.dart';

/// A page to be put in order: a photo, or a page of a PDF.
class ArrangeItem {
  ArrangeItem({required this.data, required this.look, this.turns = 0});

  final Object data;

  /// Its small picture (before [turns]).
  final Future<Uint8List?> Function() look;

  /// Quarter turns clockwise.
  int turns;

  late final Future<Uint8List?> picture = look();
}

/// Pages side by side (beta.242): hold and drag to change the order, turn,
/// take out, add more. Pops with the list, or null (left without).
class ArrangePagesPage extends StatefulWidget {
  const ArrangePagesPage({super.key, required this.items, required this.onAdd, required this.addLabel, required this.doneLabel, this.ask = false});

  final List<ArrangeItem> items;
  final Future<List<ArrangeItem>> Function() onAdd;
  final String addLabel, doneLabel;

  /// Leaving is asked about from the beginning (else only after a change).
  final bool ask;

  @override
  State<ArrangePagesPage> createState() => _ArrangePagesPageState();
}

class _ArrangePagesPageState extends State<ArrangePagesPage> {
  late final List<ArrangeItem> _items = List.of(widget.items);
  final ScrollController _scroll = ScrollController();
  final GlobalKey _box = GlobalKey();
  bool _changed = false;
  Timer? _roll;

  @override
  void dispose() {
    _roll?.cancel();
    _scroll.dispose();
    super.dispose();
  }

  /// Held near the top or bottom while dragging: the pages roll on.
  void _near(DragUpdateDetails d) {
    final b = _box.currentContext?.findRenderObject() as RenderBox?;
    if (b == null) return;
    final y = b.globalToLocal(d.globalPosition).dy;
    final step = y < 70 ? -9.0 : (y > b.size.height - 70 ? 9.0 : 0.0);
    _roll?.cancel();
    if (step == 0) return;
    _roll = Timer.periodic(const Duration(milliseconds: 16), (_) {
      if (!_scroll.hasClients) return;
      final p = _scroll.position;
      _scroll.jumpTo((p.pixels + step).clamp(p.minScrollExtent, p.maxScrollExtent));
    });
  }

  void _put(ArrangeItem from, ArrangeItem to) {
    final a = _items.indexOf(from), b = _items.indexOf(to);
    if (a < 0 || b < 0 || a == b) return;
    setState(() {
      _items
        ..removeAt(a)
        ..insert(b, from);
      _changed = true;
    });
  }

  Future<void> _add() async {
    final more = await widget.onAdd();
    if (more.isEmpty || !mounted) return;
    setState(() {
      _items.addAll(more);
      _changed = true;
    });
  }

  Future<void> _leave() async {
    if (_changed || widget.ask) {
      final drop = await showDialog<bool>(
        context: context,
        builder: (c) => AlertDialog(
          content: Text(tr('pdfw.leave')),
          actions: [
            TextButton(onPressed: () => Navigator.pop(c, true), child: Text(tr('pdfw.leave_drop'))),
            FilledButton(onPressed: () => Navigator.pop(c, false), child: Text(tr('pdfw.leave_stay'))),
          ],
        ),
      );
      if (drop != true || !mounted) return;
    }
    Navigator.pop(context);
  }

  Widget _face(ArrangeItem p) => Container(
        decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(8), border: Border.all(color: const Color(0xFFCBD6EA))),
        padding: const EdgeInsets.all(5),
        child: FutureBuilder<Uint8List?>(
          future: p.picture,
          builder: (_, s) => s.data == null
              ? Center(child: s.connectionState == ConnectionState.done ? const Icon(Icons.broken_image_outlined, color: LrColors.muted) : const CircularProgressIndicator(strokeWidth: 2))
              : RotatedBox(quarterTurns: p.turns, child: Image.memory(s.data!, fit: BoxFit.contain, gaplessPlayback: true)),
        ),
      );

  Widget _round(IconData i, String tip, VoidCallback onTap) => Tooltip(
        message: tip,
        child: Material(
          color: const Color(0xCC0C1E45),
          shape: const CircleBorder(),
          child: InkWell(
            customBorder: const CircleBorder(),
            onTap: onTap,
            child: Padding(padding: const EdgeInsets.all(8), child: Icon(i, size: 18, color: Colors.white)),
          ),
        ),
      );

  Widget _tile(ArrangeItem p, int n) => DragTarget<ArrangeItem>(
        key: ObjectKey(p),
        onWillAcceptWithDetails: (d) => d.data != p,
        onAcceptWithDetails: (d) => _put(d.data, p),
        builder: (context, over, _) => LongPressDraggable<ArrangeItem>(
          data: p,
          delay: const Duration(milliseconds: 250),
          onDragUpdate: _near,
          onDragEnd: (_) => _roll?.cancel(),
          feedback: Opacity(opacity: 0.85, child: SizedBox(width: 120, height: 150, child: Material(color: Colors.transparent, child: _face(p)))),
          childWhenDragging: Opacity(opacity: 0.3, child: _face(p)),
          child: Stack(fit: StackFit.expand, children: [
            _face(p),
            if (over.isNotEmpty)
              DecoratedBox(decoration: BoxDecoration(borderRadius: BorderRadius.circular(8), border: Border.all(color: LrColors.safelight, width: 3))),
            Positioned(
              right: 6,
              bottom: 6,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                decoration: BoxDecoration(color: const Color(0xCC0C1E45), borderRadius: BorderRadius.circular(10)),
                child: Text('$n', style: const TextStyle(color: Colors.white, fontSize: 13, fontWeight: FontWeight.w700)),
              ),
            ),
            Positioned(
              left: 4,
              bottom: 4,
              child: _round(Icons.rotate_right_rounded, tr('pdfw.turn'), () => setState(() {
                    p.turns = (p.turns + 1) % 4;
                    _changed = true;
                  })),
            ),
            if (_items.length > 1)
              Positioned(
                right: 4,
                top: 4,
                child: _round(Icons.close_rounded, tr('ptool.delete_page'), () => setState(() {
                      _items.remove(p);
                      _changed = true;
                    })),
              ),
          ]),
        ),
      );

  @override
  Widget build(BuildContext context) => PopScope(
        canPop: false,
        onPopInvokedWithResult: (did, _) {
          if (!did) unawaited(_leave());
        },
        child: Scaffold(
          appBar: AppBar(
            leading: IconButton(icon: const Icon(Icons.close_rounded), onPressed: () => unawaited(_leave())),
            title: Text(tr('pdfw.n_pages', {'n': _items.length})),
            actions: [
              TextButton.icon(style: barButton, onPressed: () => unawaited(_add()), icon: const Icon(Icons.add_rounded), label: Text(widget.addLabel)),
              const SizedBox(width: 6),
            ],
          ),
          body: Column(children: [
            if (_items.length > 1)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 10, 16, 2),
                child: Text(tr('pdfw.drag_hint'), textAlign: TextAlign.center, style: const TextStyle(color: Color(0xFF6B7A99))),
              ),
            Expanded(
              child: GridView(
                key: _box,
                controller: _scroll,
                padding: const EdgeInsets.all(14),
                gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(maxCrossAxisExtent: 190, mainAxisSpacing: 12, crossAxisSpacing: 12, childAspectRatio: 0.8),
                children: [for (var i = 0; i < _items.length; i++) _tile(_items[i], i + 1)],
              ),
            ),
          ]),
          bottomNavigationBar: SafeArea(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 10),
              child: FilledButton(
                style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(50), textStyle: const TextStyle(fontSize: 17, fontWeight: FontWeight.w700)),
                onPressed: () => Navigator.pop(context, _items),
                child: Text(widget.doneLabel),
              ),
            ),
          ),
        ),
      );
}
