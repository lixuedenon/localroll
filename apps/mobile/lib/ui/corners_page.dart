// apps/mobile/lib/ui/corners_page.dart
import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:localroll_core/localroll_core.dart';
import 'package:path_provider/path_provider.dart';

import '../l10n/l10n.dart';
import '../services/page_finder.dart';
import 'theme.dart';

/// A photo of a sheet: its corners as found, moved by hand if they are off;
/// "Done" straightens the page. Gives back the page's file.
class CornersPage extends StatefulWidget {
  const CornersPage({super.key, required this.path, this.find = PageFinder.find});

  final String path;
  final Future<List<math.Point<double>>?> Function(String path) find;

  @override
  State<CornersPage> createState() => _CornersPageState();
}

class _CornersPageState extends State<CornersPage> {
  static const _whole = [math.Point(0.0, 0.0), math.Point(1.0, 0.0), math.Point(1.0, 1.0), math.Point(0.0, 1.0)];
  static const _guess = [math.Point(0.08, 0.08), math.Point(0.92, 0.08), math.Point(0.92, 0.92), math.Point(0.08, 0.92)];

  List<math.Point<double>>? _q;
  bool _found = false, _busy = false;
  Size? _size;
  int? _held;
  late final Image _picture = Image.file(File(widget.path), fit: BoxFit.fill);
  ImageStream? _stream;
  late final ImageStreamListener _listener = ImageStreamListener((i, _) {
    if (mounted) setState(() => _size = Size(i.image.width.toDouble(), i.image.height.toDouble()));
  });

  @override
  void initState() {
    super.initState();
    _stream = _picture.image.resolve(ImageConfiguration.empty)..addListener(_listener);
    unawaited(widget.find(widget.path).then((q) => q, onError: (Object e) {
      DiagLog.log('scan', 'looking for the sheet: $e');
      return null;
    }).then((q) {
      DiagLog.log('scan', q == null ? 'no sheet found' : 'sheet found');
      if (mounted && _q == null) {
        setState(() {
          _found = q != null;
          _q = q ?? _guess;
        });
      }
    }));
  }

  @override
  void dispose() {
    _stream?.removeListener(_listener);
    super.dispose();
  }

  Future<void> _done() async {
    final q = _q;
    if (q == null || _busy) return;
    setState(() => _busy = true);
    try {
      final out = '${(await getTemporaryDirectory()).path}/page_${DateTime.now().microsecondsSinceEpoch}.jpg';
      final ok = await PageFinder.straighten(widget.path, q, out);
      if (mounted) Navigator.pop(context, ok ? out : widget.path);
    } catch (e) {
      DiagLog.error('scan', e);
      if (mounted) Navigator.pop(context, widget.path);
    }
  }

  @override
  Widget build(BuildContext context) => Theme(data: buildLrTheme(), child: Builder(builder: _build));

  Widget _build(BuildContext context) {
    final q = _q, size = _size;
    return Scaffold(
      backgroundColor: DarkColors.ink,
      appBar: AppBar(title: Text(tr('corner.title'))),
      body: Column(children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
          child: Text(tr(q == null ? 'corner.looking' : _found ? 'corner.found' : 'corner.none'), textAlign: TextAlign.center),
        ),
        Expanded(
          child: size == null
              ? const Center(child: CircularProgressIndicator())
              : LayoutBuilder(builder: (context, c) {
                  const pad = 26.0; // room to take a corner at the very edge
                  final k = math.min((c.maxWidth - 2 * pad) / size.width, (c.maxHeight - 2 * pad) / size.height);
                  final w = size.width * k, h = size.height * k;
                  final at = Offset((c.maxWidth - w) / 2, (c.maxHeight - h) / 2);
                  Offset px(math.Point<double> p) => at + Offset(p.x * w, p.y * h);
                  return GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onPanStart: (d) {
                      if (q == null) return;
                      // The nearest corner, however far: easy to take.
                      final by = [0, 1, 2, 3]..sort((a, b) => (px(q[a]) - d.localPosition).distance.compareTo((px(q[b]) - d.localPosition).distance));
                      _held = (px(q[by.first]) - d.localPosition).distance < 90 ? by.first : null;
                    },
                    onPanUpdate: (d) {
                      final n = _held;
                      if (n == null || q == null) return;
                      final p = q[n];
                      setState(() => _q = [...q]..[n] = math.Point((p.x + d.delta.dx / w).clamp(0.0, 1.0), (p.y + d.delta.dy / h).clamp(0.0, 1.0)));
                    },
                    onPanEnd: (_) => _held = null,
                    child: Stack(children: [
                      Positioned(left: at.dx, top: at.dy, width: w, height: h, child: _picture),
                      if (q != null) Positioned.fill(child: CustomPaint(painter: _Sheet([for (final p in q) px(p)]))),
                    ]),
                  );
                }),
        ),
      ]),
      bottomNavigationBar: SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 10),
          child: Row(children: [
            Expanded(
              child: OutlinedButton(
                onPressed: _busy ? null : () => setState(() => _q = _whole),
                child: Text(tr('corner.whole'), maxLines: 2, textAlign: TextAlign.center, overflow: TextOverflow.ellipsis),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: FilledButton(
                onPressed: q == null || _busy ? null : _done,
                child: _busy ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2)) : Text(tr('ink.done')),
              ),
            ),
          ]),
        ),
      ),
    );
  }
}

class _Sheet extends CustomPainter {
  _Sheet(this.q);

  final List<Offset> q;

  @override
  void paint(Canvas canvas, Size size) {
    final path = Path()..addPolygon(q, true);
    canvas.drawPath(
        Path.combine(PathOperation.difference, Path()..addRect(Offset.zero & size), path), Paint()..color = const Color(0x66000000));
    canvas.drawPath(
        path,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2.5
          ..color = LrColors.safelight);
    for (final p in q) {
      canvas.drawCircle(p, 12, Paint()..color = const Color(0x552F7BFF));
      canvas.drawCircle(p, 7, Paint()..color = Colors.white);
    }
  }

  @override
  bool shouldRepaint(_Sheet old) => old.q != q;
}
