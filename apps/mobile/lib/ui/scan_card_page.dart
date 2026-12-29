// apps/mobile/lib/ui/scan_card_page.dart
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:localroll_core/localroll_core.dart';
import 'package:path_provider/path_provider.dart';

import '../l10n/l10n.dart';
import '../services/card_sheet.dart';
import '../services/discovery.dart';
import '../services/mobile_settings.dart';
import '../services/scan_pdf.dart';
import '../services/scanner.dart';
import 'send_flow.dart';
import 'theme.dart';
import 'tools_page.dart' show keepInMyFiles;

/// An ID or bank card, front and back, on one page (beta.240); words across
/// it if wanted, so the copy is of no use for anything else.
class ScanCardPage extends StatefulWidget {
  const ScanCardPage({super.key, required this.settings, required this.discovery, this.scan});

  final MobileSettings settings;
  final DesktopDiscovery discovery;

  /// One side as a straight picture (tests); null: the phone's scanner.
  final Future<String?> Function(BuildContext context)? scan;

  @override
  State<ScanCardPage> createState() => _ScanCardPageState();
}

class _ScanCardPageState extends State<ScanCardPage> {
  final TextEditingController _note = TextEditingController();
  String? _front, _back;
  Uint8List? _page;
  int _turn = 0;
  bool _busy = false;
  Timer? _soon;

  @override
  void initState() {
    super.initState();
    _note.addListener(() {
      _soon?.cancel();
      _soon = Timer(const Duration(milliseconds: 500), () => unawaited(_draw()));
    });
  }

  @override
  void dispose() {
    _soon?.cancel();
    _note.dispose();
    super.dispose();
  }

  void _toast(String t) => ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(t)));

  Future<void> _side(bool front) async {
    String? p;
    if (widget.scan case final scan?) {
      p = await scan(context);
    } else {
      final got = await Scanner.pages(context, most: 1);
      if (got == null && mounted) _toast(tr('scan.failed'));
      p = got?.firstOrNull;
    }
    if (p == null || !mounted) return;
    setState(() => front ? _front = p : _back = p);
    await _draw();
  }

  Future<void> _draw() async {
    final sides = [?_front, ?_back];
    final turn = ++_turn;
    if (sides.isEmpty) return;
    try {
      final png = await CardSheet.draw(sides, note: _note.text);
      if (mounted && turn == _turn) setState(() => _page = png);
    } catch (e) {
      DiagLog.error('scan', e);
    }
  }

  Future<File> _pdf() async {
    final dir = await Directory('${(await getTemporaryDirectory()).path}/lr_card_${DateTime.now().millisecondsSinceEpoch}').create(recursive: true);
    // As it is written now, also when "Send" comes right after typing.
    final png = await CardSheet.draw([?_front, ?_back], note: _note.text);
    final f = await File('${dir.path}/page.png').writeAsBytes(png);
    return ScanPdf.build([f.path], File('${dir.path}/${ScanPdf.fileName('', DateTime.now())}'));
  }

  Future<void> _with(Future<void> Function(File pdf) go) async {
    FocusScope.of(context).unfocus();
    setState(() => _busy = true);
    try {
      final f = await _pdf();
      if (mounted) await go(f);
    } catch (e) {
      DiagLog.error('scan', e);
      if (mounted) _toast(tr('scan.failed'));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Widget _tile(bool front) {
    final p = front ? _front : _back;
    return Expanded(
      child: AspectRatio(
        aspectRatio: 1.45,
        child: Material(
          color: LrColors.surface,
          clipBehavior: Clip.antiAlias,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12), side: const BorderSide(color: LrColors.line)),
          child: InkWell(
            onTap: _busy ? null : () => unawaited(_side(front)),
            child: Stack(fit: StackFit.expand, children: [
              if (p != null) Image.file(File(p), fit: BoxFit.cover, cacheWidth: 500),
              if (p == null) const Center(child: Icon(Icons.add_a_photo_outlined, color: LrColors.safelight, size: 30)),
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                child: Container(
                  color: p == null ? null : Colors.black54,
                  padding: const EdgeInsets.symmetric(vertical: 4),
                  child: Text(
                    p == null ? tr(front ? 'card.front' : 'card.back') : tr('card.again'),
                    textAlign: TextAlign.center,
                    style: TextStyle(fontWeight: FontWeight.w600, color: p == null ? null : Colors.white),
                  ),
                ),
              ),
            ]),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final has = _front != null || _back != null;
    return Scaffold(
      appBar: AppBar(title: Text(tr('scank.card'))),
      body: ListView(padding: const EdgeInsets.all(16), children: [
        Row(children: [_tile(true), const SizedBox(width: 12), _tile(false)]),
        const SizedBox(height: 16),
        TextField(
          controller: _note,
          maxLength: 40,
          decoration: InputDecoration(labelText: tr('card.note'), hintText: tr('card.note_hint'), border: const OutlineInputBorder(), counterText: ''),
        ),
        const SizedBox(height: 6),
        Text(tr('card.note_why'), style: const TextStyle(color: LrColors.muted, fontSize: 12.5)),
        if (_page != null && has) ...[
          const SizedBox(height: 16),
          Center(
            child: Container(
              constraints: const BoxConstraints(maxWidth: 260),
              decoration: BoxDecoration(border: Border.all(color: LrColors.line)),
              child: Image.memory(_page!, gaplessPlayback: true, cacheWidth: 780),
            ),
          ),
        ],
        const SizedBox(height: 12),
        Text(tr('scan.private_hint'), style: const TextStyle(color: LrColors.muted, fontSize: 12.5)),
      ]),
      bottomNavigationBar: !has
          ? null
          : SafeArea(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 10),
                child: Row(children: [
                  Expanded(
                    child: OutlinedButton(
                      onPressed: _busy
                          ? null
                          : () => _with((f) async {
                                await keepInMyFiles(widget.settings, f);
                                if (mounted) _toast(tr('ptool.in_myfiles'));
                              }),
                      child: Text(tr('scan.keep'), maxLines: 1, overflow: TextOverflow.ellipsis),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: FilledButton.icon(
                      onPressed: _busy ? null : () => _with((f) => sendFilesChoosing(context, widget.settings, widget.discovery, [f])),
                      icon: _busy ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2)) : const Icon(Icons.send_rounded),
                      label: Text(tr('send.go')),
                    ),
                  ),
                ]),
              ),
            ),
    );
  }
}
