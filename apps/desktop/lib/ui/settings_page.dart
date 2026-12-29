// apps/desktop/lib/ui/settings_page.dart
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:localroll_core/localroll_core.dart';

import '../app_services.dart';
import '../l10n/l10n.dart';
import '../services/start_notes.dart';
import '../services/admin_start.dart';
import '../services/autostart.dart';
import '../services/elevation.dart';
import '../services/network.dart';
import 'app_nav.dart';
import 'feature_list.dart';
import 'identity_card.dart';
import 'media_thumb.dart';
import 'search_settings.dart';
import 'theme.dart';
import '../services/global_keys.dart';
import 'tools/tools.dart' show ToolSaveChip;
import 'lr_dialog.dart';
import 'send_update.dart';
import '../services/firewall_guard.dart';
import 'firewall_prompt.dart';
import 'net_ui.dart' show NetHelperCard;
import 'update_card.dart';

class SettingsPage extends StatefulWidget {
  const SettingsPage({super.key, required this.services});

  final AppServices services;

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  late final TextEditingController _library =
      TextEditingController(text: widget.services.settings.libraryPath);
  late final TextEditingController _ffmpeg =
      TextEditingController(text: widget.services.settings.ffmpegPath ?? '');

  @override
  void dispose() {
    _library.dispose();
    _ffmpeg.dispose();
    super.dispose();
  }

  void _toast(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.services;
    final theme = Theme.of(context);
    return ListenableBuilder(
      listenable: Listenable.merge([s.settings, s.ffmpeg]),
      builder: (context, _) => Scaffold(
        body: ListView(
          padding: const EdgeInsets.fromLTRB(28, 22, 28, 28),
          children: [
            Text(tr('nav.settings'), style: theme.textTheme.headlineSmall?.copyWith(fontWeight: FontWeight.w700)),
            const SizedBox(height: 18),
            Align(
              alignment: AlignmentDirectional.topStart,
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 860),
                child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                  // How phones see this PC.
                  _group(theme, tr('identity.title'), [IdentityCard(services: s)], bare: true),
                  _group(theme, tr('settings.g_general'), [
                    _row(
                      Icons.translate_rounded,
                      tr('settings.language'),
                      trailing: DropdownButton<String?>(
                        value: s.settings.language,
                        underline: const SizedBox.shrink(),
                        borderRadius: BorderRadius.circular(10),
                        onChanged: (v) => s.settings.update((x) => x.language = v),
                        items: [
                          DropdownMenuItem<String?>(value: null, child: Text(tr('settings.language_system'))),
                          for (final l in supportedLanguages)
                            DropdownMenuItem<String?>(value: l.code, child: Text(l.nativeName)),
                        ],
                      ),
                    ),
                    const Divider(height: 1),
                    const _AutoStartSwitch(),
                    const Divider(height: 1),
                    const _AdminStartSwitch(),
                    const Divider(height: 1),
                    _row(
                      Icons.lightbulb_outline_rounded,
                      tr('features.settings'),
                      sub: tr('features.settings_tip'),
                      trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                        OutlinedButton(onPressed: () => showFeatures(context, s), child: Text(tr('features.view'))),
                        const SizedBox(width: 8),
                        Tooltip(
                          message: tr('features.on_home'),
                          child: Switch(
                            value: s.settings.showFeatures,
                            onChanged: (v) => s.settings.update((x) => x.showFeatures = v),
                          ),
                        ),
                      ]),
                    ),
                    _row(
                      Icons.brush_rounded,
                      tr('settings.old_pen_bar'),
                      sub: tr('settings.old_pen_bar_sub'),
                      trailing: Switch(
                        value: s.settings.oldPenBar,
                        onChanged: (v) => s.settings.update((x) => x.oldPenBar = v),
                      ),
                    ),
                  ]),
                  _group(theme, tr('settings.receiving'), [
                    // Who needs "Accept" is decided per device (family / guest).
                    _row(
                      Icons.verified_user_outlined,
                      tr('settings.accept_rule'),
                      sub: tr('settings.accept_rule_hint'),
                      trailing: OutlinedButton(
                        onPressed: () => AppNav.instance.selectTab(AppNav.devices),
                        child: Text(tr('nav.transfer')),
                      ),
                    ),
                  ]),
                  // Text in photos and files, for the search box.
                  _group(theme, tr('search.title'), [SearchSettings(services: s)]),
                  // The tools: the snip key anywhere in Windows, where results go.
                  _group(theme, tr('nav.convert'), [
                    ListTile(
                      contentPadding: const EdgeInsets.symmetric(horizontal: 16),
                      leading: const Icon(Icons.keyboard_rounded),
                      title: Text(tr('settings.snip_key')),
                      subtitle: ValueListenableBuilder<bool?>(
                        valueListenable: GlobalKeys.snipOk,
                        builder: (_, ok, _) => Text(
                          ok == false ? tr('settings.snip_key_taken') : tr('settings.snip_key_hint'),
                          style: TextStyle(color: ok == false ? LrColors.danger : null),
                        ),
                      ),
                      trailing: DropdownButton<SnipKey>(
                        value: SnipKey.of(s.settings.snipKey),
                        underline: const SizedBox.shrink(),
                        onChanged: (v) async {
                          if (v == null) return;
                          await s.settings.update((x) => x.snipKey = v.name);
                          final ok = await s.applySnipKey();
                          if (mounted) setState(() {});
                          if (!ok) _toast(tr('settings.snip_key_taken'));
                        },
                        items: [
                          for (final k in SnipKey.values)
                            DropdownMenuItem(value: k, child: Text(k == SnipKey.off ? tr('settings.snip_key_off') : k.label)),
                        ],
                      ),
                    ),
                    const Divider(height: 1),
                    // "Take it with the phone", in any program.
                    ListTile(
                      contentPadding: const EdgeInsets.symmetric(horizontal: 16),
                      leading: const Icon(Icons.photo_camera_outlined),
                      title: Text(tr('settings.snap_key')),
                      subtitle: ValueListenableBuilder<bool?>(
                        valueListenable: GlobalKeys.snapOk,
                        builder: (_, ok, _) => Text(
                          ok == false ? tr('settings.snip_key_taken') : tr('settings.snap_key_hint'),
                          style: TextStyle(color: ok == false ? LrColors.danger : null),
                        ),
                      ),
                      trailing: DropdownButton<SnapKey>(
                        value: SnapKey.of(s.settings.snapKey),
                        underline: const SizedBox.shrink(),
                        onChanged: (v) async {
                          if (v == null) return;
                          await s.settings.update((x) => x.snapKey = v.name);
                          final ok = await s.applySnapKey();
                          if (mounted) setState(() {});
                          if (!ok) _toast(tr('settings.snip_key_taken'));
                        },
                        items: [
                          for (final k in SnapKey.values)
                            DropdownMenuItem(value: k, child: Text(k == SnapKey.off ? tr('settings.snip_key_off') : k.label)),
                        ],
                      ),
                    ),
                    const Divider(height: 1),
                    ListTile(
                      contentPadding: const EdgeInsets.symmetric(horizontal: 16),
                      leading: const Icon(Icons.save_alt_rounded),
                      title: Text(tr('settings.tool_save')),
                      subtitle: Text(tr('tool.save_to_tip')),
                      trailing: ToolSaveChip(services: s, dark: true),
                    ),
                  ]),
                  _group(theme, tr('settings.g_storage'), [
                    _row(Icons.photo_library_outlined, tr('settings.library_folder'), sub: tr('settings.library_hint')),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
                      child: Row(children: [
                        Expanded(child: TextField(controller: _library)),
                        const SizedBox(width: 12),
                        FilledButton(
                          onPressed: () async {
                            final v = _library.text.trim();
                            if (v.isEmpty) return;
                            try {
                              await Directory(v).create(recursive: true);
                              await s.changeLibrary(v);
                              _toast(tr('settings.library_switched'));
                            } catch (e) {
                              _toast(tr('settings.folder_error', {'error': e}));
                            }
                          },
                          child: Text(tr('settings.switch')),
                        ),
                        const SizedBox(width: 8),
                        OutlinedButton(
                          onPressed: () => revealInExplorer(s.library.rootPath),
                          child: Text(tr('common.open')),
                        ),
                      ]),
                    ),
                    // Protection against deleting by mistake (hidden second
                    // names): on, or why not.
                    ListenableBuilder(
                      listenable: s.library,
                      builder: (_, _) {
                        final off = s.library.vaultOff;
                        if (s.library.vault == null && off == null) return const SizedBox.shrink();
                        final on = s.library.vault != null;
                        final text = on
                            ? '${tr('settings.vault_on')}\n${tr('settings.vault_where', {'dir': s.library.vault!.dir})}'
                            : off!.startsWith('fs:')
                                ? tr('settings.vault_fs', {'fs': off.substring(3)})
                                : tr('settings.vault_err');
                        return Padding(
                          padding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
                          child: Row(children: [
                            Icon(on ? Icons.shield_outlined : Icons.gpp_maybe_outlined, size: 18, color: on ? Colors.green : Colors.amber),
                            const SizedBox(width: 8),
                            Expanded(child: Text(text, style: Theme.of(context).textTheme.bodySmall)),
                          ]),
                        );
                      },
                    ),
                    const Divider(height: 1),
                    SwitchListTile(
                      contentPadding: const EdgeInsets.symmetric(horizontal: 16),
                      secondary: const Icon(Icons.slow_motion_video_rounded),
                      value: s.settings.hoverPreview,
                      onChanged: (v) {
                        MediaThumb.hoverPreview = v;
                        s.settings.update((x) => x.hoverPreview = v);
                      },
                      title: Text(tr('settings.hover_preview')),
                      subtitle: Text(tr('settings.hover_preview_hint')),
                    ),
                    const Divider(height: 1),
                    SwitchListTile(
                      contentPadding: const EdgeInsets.symmetric(horizontal: 16),
                      secondary: const Icon(Icons.folder_shared_outlined),
                      value: s.settings.folderPerMember,
                      onChanged: (v) => s.settings.update((x) => x.folderPerMember = v),
                      title: Text(tr('family.folder_per_member')),
                      subtitle: Text(tr('family.folder_per_member_hint')),
                    ),
                    const Divider(height: 1),
                    _row(
                      s.ffmpeg.available ? Icons.check_circle_rounded : Icons.error_outline_rounded,
                      tr('settings.ffmpeg_title'),
                      iconColor: s.ffmpeg.available ? LrColors.verified : LrColors.danger,
                      sub: s.ffmpeg.available ? (s.ffmpeg.version ?? s.ffmpeg.ffmpeg) : tr('settings.ffmpeg_missing'),
                    ),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 0, 16, 6),
                      child: Row(children: [
                        Expanded(
                          child: TextField(
                            controller: _ffmpeg,
                            decoration: InputDecoration(hintText: tr('settings.ffmpeg_field_hint')),
                          ),
                        ),
                        const SizedBox(width: 12),
                        FilledButton(
                          onPressed: () async {
                            final v = _ffmpeg.text.trim();
                            await s.settings.update((x) => x.ffmpegPath = v.isEmpty ? null : v);
                            await s.ffmpeg.locate();
                            _toast(s.ffmpeg.available ? tr('settings.ffmpeg_found') : tr('settings.ffmpeg_not_here'));
                          },
                          child: Text(tr('settings.detect')),
                        ),
                      ]),
                    ),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
                      child: Text(tr('settings.ffmpeg_order'), style: theme.textTheme.bodySmall),
                    ),
                  ]),
                  _group(theme, tr('settings.network'), [
                    // The firewall: its state; "修复" only when Keepnear is
                    // not let in (the same fix as on the home page).
                    ListenableBuilder(
                      listenable: FirewallGuard.instance,
                      builder: (_, _) {
                        final blocked = FirewallGuard.instance.blocked;
                        return _row(
                          blocked ? Icons.gpp_maybe_outlined : Icons.verified_user_outlined,
                          tr('settings.port', {'port': s.server.port}),
                          sub: tr(blocked ? 'settings.fw_blocked' : 'settings.fw_ok'),
                          trailing: blocked
                              ? FilledButton.tonalIcon(
                                  onPressed: () => unawaited(fixFirewall()),
                                  icon: const Icon(Icons.shield_outlined, size: 18),
                                  label: Text(tr('settings.fw_fix')),
                                )
                              : null,
                        );
                      },
                    ),
                  ]),
                  _group(theme, tr('nh.group'), [NetHelperCard(services: s)]),
                  _group(theme, tr('settings.g_about'), [
                    UpdateCard(services: s),
                    _row(Icons.description_outlined, tr('settings.log_title'), sub: tr('settings.log_hint')),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
                      child: Wrap(spacing: 12, runSpacing: 8, children: [
                        FilledButton.tonalIcon(
                          onPressed: _exportLog,
                          icon: const Icon(Icons.download_rounded),
                          label: Text(tr('settings.log_export')),
                        ),
                        OutlinedButton.icon(
                          onPressed: () => showPrivacy(context),
                          icon: const Icon(Icons.privacy_tip_outlined),
                          label: Text(tr('privacy.title')),
                        ),
                        OutlinedButton.icon(
                          onPressed: () => sendUpdateToPcs(context, widget.services),
                          icon: const Icon(Icons.system_update_alt_rounded),
                          label: Text(tr('update.send_button')),
                        ),
                        OutlinedButton.icon(
                          onPressed: () => showOpenLicenses(context),
                          icon: const Icon(Icons.gavel_rounded),
                          label: Text(tr('licenses.title')),
                        ),
                      ]),
                    ),
                    const Divider(height: 1),
                    _row(Icons.info_outline_rounded, '$appName · ${tr('settings.version', {'version': lrVersion})}'),
                  ]),
                ]),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// Diagnostics log → a text file in Downloads, shown in Explorer (no
  /// file dialog: on some PCs it hangs).
  Future<void> _exportLog() async {
    final d = DateTime.now();
    final stamp = '${d.year}${d.month.toString().padLeft(2, '0')}${d.day.toString().padLeft(2, '0')}-'
        '${d.hour.toString().padLeft(2, '0')}${d.minute.toString().padLeft(2, '0')}';
    try {
      final home = Platform.environment['USERPROFILE'] ?? Directory.systemTemp.path;
      final dir = Directory('$home${Platform.pathSeparator}Downloads');
      await dir.create(recursive: true);
      await StartNotes.take();
      final path = '${dir.path}${Platform.pathSeparator}LocalRoll-log-$stamp.txt';
      await File(path).writeAsString(await DiagLog.read());
      _toast(tr('settings.log_saved', {'path': path}));
      unawaited(revealInExplorer(path));
    } catch (e) {
      DiagLog.error('settings', e);
      _toast(tr('settings.log_failed'));
    }
  }

  /// One settings group: a small heading, then its rows in one box.
  Widget _group(ThemeData theme, String title, List<Widget> rows, {bool bare = false}) => Padding(
        padding: const EdgeInsets.only(bottom: 22),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Padding(
            padding: const EdgeInsets.only(left: 4, bottom: 8),
            child: Text(title, style: const TextStyle(color: LrColors.muted, fontSize: 13, fontWeight: FontWeight.w600)),
          ),
          if (bare)
            ...rows
          else
            Container(
              clipBehavior: Clip.antiAlias,
              decoration: BoxDecoration(
                color: LrColors.surface,
                borderRadius: BorderRadius.circular(16),
                border: Border.all(color: LrColors.line),
              ),
              child: Material(
                type: MaterialType.transparency,
                child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: rows),
              ),
            ),
        ]),
      );

  Widget _row(IconData icon, String title, {String? sub, Widget? trailing, Color? iconColor}) => ListTile(
        contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
        leading: Icon(icon, color: iconColor),
        title: Text(title),
        subtitle: sub == null ? null : Text(sub),
        trailing: trailing,
      );
}

/// "Always open as administrator" (a scheduled task; Windows asks once).
class _AdminStartSwitch extends StatefulWidget {
  const _AdminStartSwitch();

  @override
  State<_AdminStartSwitch> createState() => _AdminStartSwitchState();
}

class _AdminStartSwitchState extends State<_AdminStartSwitch> {
  bool? _on;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    AdminStart.isOn().then((v) {
      if (mounted) setState(() => _on = v);
    });
  }

  @override
  Widget build(BuildContext context) => SwitchListTile(
        contentPadding: const EdgeInsets.symmetric(horizontal: 16),
        secondary: _busy
            ? const SizedBox(width: 22, height: 22, child: CircularProgressIndicator(strokeWidth: 2))
            : const Icon(Icons.admin_panel_settings_rounded),
        value: _on ?? false,
        onChanged: _on == null || _busy
            ? null
            : (v) async {
                setState(() => _busy = true);
                final ok = await AdminStart.set(v);
                if (!mounted) return;
                setState(() {
                  _busy = false;
                  if (ok) _on = v;
                });
                if (!ok) {
                  ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(tr('settings.admin_failed'))));
                } else if (v != Elevation.isAdmin) {
                  ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(tr('settings.admin_next'))));
                }
              },
        title: Text(tr('settings.admin_start')),
        subtitle: Text(tr('settings.admin_start_hint')),
      );
}

/// "Start with Windows" switch (reads the real state from the registry).
class _AutoStartSwitch extends StatefulWidget {
  const _AutoStartSwitch();

  @override
  State<_AutoStartSwitch> createState() => _AutoStartSwitchState();
}

class _AutoStartSwitchState extends State<_AutoStartSwitch> {
  bool? _on;

  @override
  void initState() {
    super.initState();
    AutoStart.isEnabled().then((v) {
      if (mounted) setState(() => _on = v);
    });
  }

  @override
  Widget build(BuildContext context) {
    return SwitchListTile(
        contentPadding: const EdgeInsets.symmetric(horizontal: 16),
        secondary: const Icon(Icons.power_settings_new_rounded),
        value: _on ?? false,
        onChanged: _on == null
            ? null
            : (v) async {
                final ok = await AutoStart.setEnabled(v);
                if (mounted) setState(() => _on = ok ? v : _on);
              },
        title: Text(tr('settings.autostart')),
        subtitle: Text(tr('settings.autostart_hint')),
    );
  }
}

/// What LocalRoll does and doesn't do with your data.
Future<void> showPrivacy(BuildContext context) => showLrDialog<void>(
      context: context,
      builder: (c) => AlertDialog(
        icon: const Icon(Icons.privacy_tip_outlined, size: 32),
        title: Text(tr('privacy.title')),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 520),
          child: SingleChildScrollView(
            child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
              for (final k in ['p1', 'p2', 'p3', 'p4', 'perms', 'p5', 'p6'])
                Padding(padding: const EdgeInsets.only(bottom: 10), child: Text('• ${tr('privacy.$k')}')),
            ]),
          ),
        ),
        actions: [FilledButton(onPressed: () => Navigator.pop(c), child: Text(tr('common.ok')))],
      ),
    );

/// The parts made by others that ship with the app, and their licenses.
Future<void> showOpenLicenses(BuildContext context) => showLrDialog<void>(
      context: context,
      builder: (c) => AlertDialog(
        icon: const Icon(Icons.gavel_rounded, size: 32),
        title: Text(tr('licenses.title')),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 560),
          child: SingleChildScrollView(
            child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
              Padding(padding: const EdgeInsets.only(bottom: 12), child: Text(tr('licenses.intro'))),
              for (final (name, license, use) in const [
                ('Material Symbols (Google)', 'Apache License 2.0', 'stamps'),
                ('FFmpeg', 'LGPL 2.1+', 'ffmpeg'),
                ('libmpv / media_kit', 'LGPL 2.1+ / MIT', 'player'),
                ('PDFium / pdfrx', 'BSD-3-Clause / MIT', 'pdf'),
                ('ONNX Runtime', 'MIT', 'onnx'),
                ('Flutter', 'BSD-3-Clause', 'flutter'),
              ])
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Text.rich(TextSpan(children: [
                    TextSpan(text: '$name  ', style: const TextStyle(fontWeight: FontWeight.w600)),
                    TextSpan(text: '$license\n'),
                    TextSpan(text: tr('licenses.use_$use'), style: Theme.of(c).textTheme.bodySmall),
                  ])),
                ),
            ]),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => showLicensePage(context: c, applicationName: appName, applicationVersion: lrVersion),
            child: Text(tr('licenses.all')),
          ),
          FilledButton(onPressed: () => Navigator.pop(c), child: Text(tr('common.ok'))),
        ],
      ),
    );
