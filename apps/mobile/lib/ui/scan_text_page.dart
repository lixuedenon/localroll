// apps/mobile/lib/ui/scan_text_page.dart
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:localroll_core/localroll_core.dart';

import '../l10n/l10n.dart';
import '../services/discovery.dart';
import '../services/mobile_settings.dart';
import '../services/read_text.dart';
import '../services/scanner.dart';
import 'send_flow.dart';
import 'theme.dart';

/// Words photographed (a page, a notice, a card) → text, put right if
/// needed, sent into a PC's clipboard or copied here (beta.240).
class ScanTextPage extends StatefulWidget {
  const ScanTextPage({super.key, required this.settings, required this.discovery, this.photo = Scanner.photo, this.read = ReadText.from});

  final MobileSettings settings;
  final DesktopDiscovery discovery;
  final Future<String?> Function() photo;
  final Future<String> Function(String path, MobileSettings s, DesktopDiscovery d) read;

  @override
  State<ScanTextPage> createState() => _ScanTextPageState();
}

class _ScanTextPageState extends State<ScanTextPage> {
  final TextEditingController _text = TextEditingController();
  String? _photo;
  String? _why;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => unawaited(_take(first: true)));
  }

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  Future<void> _take({bool first = false}) async {
    final p = await widget.photo();
    if (!mounted) return;
    if (p == null) {
      if (first) Navigator.pop(context);
      return;
    }
    setState(() {
      _photo = p;
      _busy = true;
      _why = null;
    });
    String? got, why;
    try {
      got = await widget.read(p, widget.settings, widget.discovery);
      if (got.isEmpty) why = tr('stext.nothing');
    } on ReadTextFailed catch (e) {
      why = tr(e.key, {'pc': e.pc ?? ''});
    } catch (e) {
      DiagLog.error('scan', e);
      why = tr('stext.failed');
    }
    if (!mounted) return;
    setState(() {
      _busy = false;
      _why = why;
      // Another photo: added below what is there.
      if (got != null && got.isNotEmpty) _text.text = _text.text.trim().isEmpty ? got : '${_text.text.trimRight()}\n\n$got';
    });
  }

  /// The PC it goes to without asking: the only one that is there.
  PairedDesktop? get _only {
    final on = [for (final d in widget.settings.desktops) if (widget.discovery.isOnline(d.id)) d];
    return on.length == 1 && widget.discovery.phones.isEmpty ? on.first : null;
  }

  Future<void> _send() async {
    final t = _text.text.trim();
    final only = _only;
    final ts = only != null
        ? <Object>[only]
        : await chooseTargets(context, widget.settings, widget.discovery, what: tr('shared.text'), files: true);
    if (ts == null || ts.isEmpty || !mounted) return;
    await sendText(context, widget.settings, widget.discovery, ts, t);
  }

  @override
  Widget build(BuildContext context) {
    final photo = _photo;
    return ListenableBuilder(
      listenable: Listenable.merge([widget.discovery, _text]),
      builder: (context, _) {
        final has = _text.text.trim().isNotEmpty;
        final only = _only;
        return Scaffold(
          appBar: AppBar(title: Text(tr('scank.text'))),
          body: photo == null
              ? const Center(child: CircularProgressIndicator())
              : ListView(padding: const EdgeInsets.all(16), children: [
                  ClipRRect(
                    borderRadius: BorderRadius.circular(12),
                    child: Image.file(File(photo), height: 130, width: double.infinity, fit: BoxFit.cover, cacheWidth: 900),
                  ),
                  const SizedBox(height: 14),
                  if (_busy) ...[
                    const LinearProgressIndicator(),
                    const SizedBox(height: 8),
                    Text(tr('stext.reading'), style: const TextStyle(color: LrColors.muted)),
                  ],
                  if (_why != null) Text(_why!, style: const TextStyle(color: LrColors.danger)),
                  if (has || (!_busy && _why == null)) ...[
                    const SizedBox(height: 8),
                    Text(tr('stext.check'), style: const TextStyle(color: LrColors.muted)),
                    const SizedBox(height: 6),
                    TextField(controller: _text, minLines: 6, maxLines: 16, decoration: const InputDecoration(border: OutlineInputBorder())),
                  ],
                ]),
          bottomNavigationBar: photo == null
              ? null
              : SafeArea(
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(16, 8, 16, 10),
                    child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                      SizedBox(
                        height: 50,
                        child: FilledButton.icon(
                          onPressed: has && !_busy ? _send : null,
                          icon: const Icon(Icons.send_rounded),
                          label: Text(only != null ? tr('sel.send_to', {'name': only.name}) : tr('send.to_dots'), overflow: TextOverflow.ellipsis),
                        ),
                      ),
                      const SizedBox(height: 8),
                      Row(children: [
                        Expanded(
                          child: OutlinedButton(
                            onPressed: has
                                ? () async {
                                    await Clipboard.setData(ClipboardData(text: _text.text));
                                    if (!context.mounted) return;
                                    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(tr('open.copied'))));
                                  }
                                : null,
                            child: Text(tr('stext.copy'), maxLines: 1, overflow: TextOverflow.ellipsis),
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: OutlinedButton(onPressed: _busy ? null : _take, child: Text(tr('stext.more'), maxLines: 1, overflow: TextOverflow.ellipsis)),
                        ),
                      ]),
                    ]),
                  ),
                ),
        );
      },
    );
  }
}
