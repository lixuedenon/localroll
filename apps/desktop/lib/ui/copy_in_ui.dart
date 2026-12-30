// apps/desktop/lib/ui/copy_in_ui.dart
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import '../app_services.dart';
import '../l10n/l10n.dart';
import '../services/bg_tasks.dart';
import '../services/copy_in.dart';
import '../services/network.dart';
import 'app_nav.dart';

/// Copies [paths] into the library (each where its kind belongs) as a
/// background task, then says what happened.
Future<CopyInResult?> copyIntoLibrary(AppServices s, List<String> paths) async {
  final list = [for (final p in paths) if (CopyIn.outside(s, p)) p];
  if (list.isEmpty) {
    // All of them are in the library already.
    final ctx = AppNav.instance.navigatorKey.currentContext;
    if (paths.isNotEmpty && ctx != null && ctx.mounted) {
      ScaffoldMessenger.maybeOf(ctx)?.showSnackBar(SnackBar(content: Text(tr('copyin.inside'))));
    }
    return null;
  }
  final r = await BgTasks.instance.run<CopyInResult>(
    title: tr('copyin.working', {'count': list.length}),
    open: () => AppNav.instance.selectTab(AppNav.library),
    job: (t) => CopyIn.copy(s, list, progress: (d, all) => t.setProgress(all == 0 ? 1 : d / all)),
  );
  if (r == null) return null;
  CopyInButton.copies.addAll(r.copies);
  final ctx = AppNav.instance.navigatorKey.currentContext;
  if (ctx == null || !ctx.mounted) return r;
  final parts = <String>[
    if (r.added.isNotEmpty) tr('copyin.added', {'count': r.added.length, 'photos': r.photos, 'docs': r.docs, 'others': r.others}),
    if (r.had.isNotEmpty) tr('copyin.had', {'count': r.had.length}),
    if (r.failed.isNotEmpty) tr('copyin.failed', {'names': r.failed.take(5).join('、')}),
  ];
  final show = r.added.isNotEmpty ? r.added.first : (r.had.isNotEmpty ? r.had.first : null);
  ScaffoldMessenger.maybeOf(ctx)?.showSnackBar(SnackBar(
    content: Text(parts.join('  ')),
    duration: const Duration(seconds: 8),
    action: show == null ? null : SnackBarAction(label: tr('copyin.show'), onPressed: () => unawaited(revealInExplorer(show))),
  ));
  return r;
}

/// On top of an open file that is not in the library (beta.241): puts a copy
/// there; then says so, and a click shows where. Nothing for library files.
class CopyInButton extends StatefulWidget {
  CopyInButton(AppServices s, String path, {Key? key})
      : this.of(
          key: key ?? ValueKey('copyin $path'),
          path: path,
          outside: CopyIn.outside(s, path),
          copy: () => copyIntoLibrary(s, [path]),
        );

  const CopyInButton.of({super.key, required this.path, required this.outside, required this.copy});

  final String path;
  final bool outside;
  final Future<CopyInResult?> Function() copy;

  /// Outside file → its copy in the library (since Keepnear was opened).
  static final Map<String, String> copies = {};

  @override
  State<CopyInButton> createState() => _CopyInButtonState();
}

class _CopyInButtonState extends State<CopyInButton> {
  bool _busy = false;

  Future<void> _put() async {
    setState(() => _busy = true);
    try {
      await widget.copy();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.outside) return const SizedBox.shrink();
    final there = CopyInButton.copies[widget.path.toLowerCase()];
    final done = there != null && File(there).existsSync();
    final label = tr(done ? 'copyin.in' : 'copyin.put');
    final icon = _busy
        ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white))
        : Icon(done ? Icons.check_rounded : Icons.library_add_rounded, size: 18);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8),
      child: Tooltip(
        message: tr(done ? 'copyin.show' : 'copyin.put_tip'),
        child: FilledButton.icon(
          style: FilledButton.styleFrom(
            backgroundColor: done ? const Color(0xFFE3F5EA) : const Color(0xFF2F6BFF),
            foregroundColor: done ? const Color(0xFF1B7A43) : Colors.white,
            disabledBackgroundColor: const Color(0xFF2F6BFF),
            disabledForegroundColor: Colors.white,
            padding: const EdgeInsets.symmetric(horizontal: 14),
            minimumSize: const Size(0, 36),
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(9)),
          ),
          onPressed: _busy ? null : (done ? () => unawaited(revealInExplorer(there)) : () => unawaited(_put())),
          icon: icon,
          label: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 200),
            child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
          ),
        ),
      ),
    );
  }
}
