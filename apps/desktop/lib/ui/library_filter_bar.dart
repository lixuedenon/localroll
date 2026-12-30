// apps/desktop/lib/ui/library_filter_bar.dart
import 'package:flutter/material.dart';

import '../l10n/l10n.dart';
import '../services/library_filter.dart';
import 'format.dart';
import 'light_look.dart';

/// What is open under the library's search box.
enum LibPanel { none, filter, view, more }

/// How a sender is shown: items copied in on this PC have none ("?").
String senderLabel(String m) => m == '?' ? tr('lib.from_this_pc') : m;

String libTypeLabel(LibType t) => switch (t) {
      LibType.photo => tr('library.filter_photos'),
      LibType.video => tr('library.filter_videos'),
      LibType.pdf => 'PDF',
      LibType.word => 'Word',
      LibType.excel => 'Excel',
      LibType.slides => 'PowerPoint',
      LibType.text => tr('pcfiles.k_text'),
      LibType.audio => tr('libf.audio'),
      LibType.zip => tr('libf.zip'),
      LibType.other => tr('libf.other'),
    };

String libSizeLabel(LibSize s) => switch (s) {
      LibSize.under1m => '< 1 MB',
      LibSize.to10m => '1 – 10 MB',
      LibSize.to100m => '10 – 100 MB',
      LibSize.to1g => '100 MB – 1 GB',
      LibSize.over1g => '> 1 GB',
    };

String libWhenLabel(LibraryFilter f, LibWhen w) => switch (w) {
      LibWhen.any => tr('slide.any'),
      LibWhen.today => tr('slide.today'),
      LibWhen.week => tr('pcfiles.week'),
      LibWhen.month => tr('pcfiles.month'),
      LibWhen.year => tr('pcfiles.year'),
      LibWhen.lastYear => tr('pcfiles.last_year'),
      LibWhen.range => f.when == LibWhen.range && f.first != null && f.last != null
          ? '${formatDayShort(f.first!, withYear: true)} – ${formatDayShort(f.last!, withYear: true)}'
          : tr('pcfiles.range'),
    };

/// A button with its name (Filter, View, More).
class LibBarButton extends StatelessWidget {
  const LibBarButton({super.key, required this.icon, required this.label, required this.on, required this.onTap, this.count = 0});

  final IconData icon;
  final String label;
  final bool on;
  final int count;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final lit = on || count > 0;
    return Padding(
      padding: const EdgeInsets.only(left: 8),
      child: OutlinedButton.icon(
        style: OutlinedButton.styleFrom(
          foregroundColor: lit ? LightLook.blue : LightLook.text,
          backgroundColor: lit ? const Color(0xFFEAF1FF) : Colors.white,
          side: BorderSide(color: lit ? LightLook.blue : const Color(0xFFD3DCEC)),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
          padding: const EdgeInsets.symmetric(horizontal: 14),
          minimumSize: const Size(0, 38),
        ),
        onPressed: onTap,
        icon: Icon(icon, size: 18),
        label: Text(count > 0 ? '$label $count' : label, style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600)),
      ),
    );
  }
}

/// One choice in a row.
class LibChoice extends StatelessWidget {
  const LibChoice(this.label, {super.key, required this.on, required this.onTap, this.icon});

  final String label;
  final bool on;
  final IconData? icon;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Semantics(
        button: true,
        selected: on,
        child: Material(
          color: on ? const Color(0xFFEAF1FF) : Colors.white,
          shape: StadiumBorder(side: BorderSide(color: on ? LightLook.blue : const Color(0xFFD9E1EF))),
          child: InkWell(
            customBorder: const StadiumBorder(),
            onTap: onTap,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                if (icon != null) ...[Icon(icon, size: 16, color: on ? LightLook.blue : LightLook.muted), const SizedBox(width: 5)],
                Text(label, style: TextStyle(fontSize: 13, fontWeight: on ? FontWeight.w600 : FontWeight.w400, color: on ? LightLook.blue : LightLook.text)),
              ]),
            ),
          ),
        ),
      );
}

/// A named row of choices.
class LibRow extends StatelessWidget {
  const LibRow(this.name, this.children, {super.key, this.last = false});

  final String name;
  final List<Widget> children;
  final bool last;

  @override
  Widget build(BuildContext context) => Container(
        decoration: last ? null : const BoxDecoration(border: Border(bottom: BorderSide(color: Color(0xFFEDF1F8)))),
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          SizedBox(
            width: 104,
            child: Padding(
              padding: const EdgeInsets.only(top: 5, right: 10),
              child: Text(name, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: LightLook.muted)),
            ),
          ),
          Expanded(child: Wrap(spacing: 6, runSpacing: 6, crossAxisAlignment: WrapCrossAlignment.center, children: children)),
        ]),
      );
}

/// The conditions. [senders]: key → how it is shown; [looks]: label key →
/// icon; [people]: id → name.
class LibraryFilterPanel extends StatelessWidget {
  const LibraryFilterPanel({
    super.key,
    required this.filter,
    required this.onChanged,
    required this.senders,
    required this.looks,
    required this.people,
    required this.person,
    required this.onPerson,
    required this.onAllPeople,
    this.onEnableLooks,
  });

  final LibraryFilter filter;

  /// [change] made to [filter].
  final void Function(VoidCallback change) onChanged;
  final Map<String, String> senders;
  final Map<String, IconData> looks;
  final Map<int, String> people;
  final int? person;
  final ValueChanged<int?> onPerson;

  /// Null: people are not looked for on this PC.
  final VoidCallback? onAllPeople;

  /// Not null: pictures are not recognised yet; turns it on.
  final VoidCallback? onEnableLooks;

  void _flip<T>(Set<T> s, T v) => onChanged(() => s.contains(v) ? s.remove(v) : s.add(v));

  Future<void> _range(BuildContext context) async {
    final now = DateTime.now();
    final r = await showDateRangePicker(
      context: context,
      firstDate: DateTime(1970),
      lastDate: DateTime(now.year, now.month, now.day),
      initialDateRange: filter.first == null || filter.last == null ? null : DateTimeRange(start: filter.first!, end: filter.last!),
    );
    if (r == null) return;
    onChanged(() {
      filter
        ..when = LibWhen.range
        ..first = r.start
        ..last = r.end;
    });
  }

  @override
  Widget build(BuildContext context) {
    final f = filter;
    return Column(mainAxisSize: MainAxisSize.min, children: [
      LibRow(tr('pick.kinds'), [
        for (final t in LibType.values) LibChoice(libTypeLabel(t), on: f.types.contains(t), onTap: () => _flip(f.types, t)),
      ]),
      LibRow(tr('pcfiles.when'), [
        LibChoice(tr(f.byReceived ? 'library.sort_received' : 'library.sort_taken'),
            icon: Icons.swap_horiz_rounded, on: false, onTap: () => onChanged(() => f.byReceived = !f.byReceived)),
        Container(width: 1, height: 20, color: const Color(0xFFD9E1EF)),
        for (final w in LibWhen.values)
          if (w != LibWhen.any)
            LibChoice(
              libWhenLabel(f, w),
              on: f.when == w,
              onTap: () => w == LibWhen.range ? _range(context) : onChanged(() => f.when = f.when == w ? LibWhen.any : w),
            ),
      ]),
      LibRow(tr('pcfiles.size'), [
        for (final s in LibSize.values) LibChoice(libSizeLabel(s), on: f.sizes.contains(s), onTap: () => _flip(f.sizes, s)),
      ]),
      if (senders.length > 1 || f.senders.isNotEmpty)
        LibRow(tr('slide.from'), [
          for (final e in senders.entries) LibChoice(e.value, on: f.senders.contains(e.key), onTap: () => _flip(f.senders, e.key)),
        ]),
      LibRow(
        tr('libf.looks'),
        [
          for (final e in looks.entries) LibChoice(tr(e.key), icon: e.value, on: f.looks.contains(e.key), onTap: () => _flip(f.looks, e.key)),
          if (onEnableLooks != null) ...[
            Text(tr('libf.looks_off'), style: const TextStyle(fontSize: 12.5, color: LightLook.amberText)),
            TextButton(onPressed: onEnableLooks, child: Text(tr('search.picture_enable'))),
          ],
        ],
        last: onAllPeople == null,
      ),
      if (onAllPeople != null)
        LibRow(
          tr('people.title'),
          [
            for (final e in people.entries) LibChoice(e.value, on: person == e.key, onTap: () => onPerson(person == e.key ? null : e.key)),
            LibChoice('${tr('people.everyone')}…', on: false, onTap: onAllPeople!),
          ],
          last: true,
        ),
    ]);
  }
}

/// What is chosen now, how much that is, and "select these".
class LibraryChosen extends StatelessWidget {
  const LibraryChosen({
    super.key,
    required this.filter,
    required this.onChanged,
    required this.senders,
    required this.count,
    required this.size,
    required this.onSelect,
    this.person,
    this.onNoPerson,
    this.showTypes = true,
  });

  final LibraryFilter filter;
  final void Function(VoidCallback change) onChanged;
  final Map<String, String> senders;
  final int count, size;

  /// False: the kinds are said by the quick choice that is lit.
  final bool showTypes;
  final VoidCallback onSelect;

  /// The person shown (their name).
  final String? person;
  final VoidCallback? onNoPerson;

  @override
  Widget build(BuildContext context) {
    final f = filter;
    Widget chip(String label, VoidCallback off) => Material(
          color: const Color(0xFFEAF1FF),
          shape: const StadiumBorder(side: BorderSide(color: Color(0xFFB9CFFF))),
          child: InkWell(
            customBorder: const StadiumBorder(),
            onTap: off,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(11, 4, 7, 4),
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                Text(label, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: LightLook.blue)),
                const SizedBox(width: 4),
                const Icon(Icons.close_rounded, size: 15, color: LightLook.blue),
              ]),
            ),
          ),
        );
    final none = f.isEmpty && person == null;
    // From the left on: the filter's list hangs down at the right.
    return Align(
      alignment: AlignmentDirectional.centerStart,
      child: Wrap(spacing: 6, runSpacing: 6, crossAxisAlignment: WrapCrossAlignment.center, children: [
          for (final t in LibType.values)
            if (showTypes && f.types.contains(t)) chip(libTypeLabel(t), () => onChanged(() => f.types.remove(t))),
          if (f.when != LibWhen.any) chip(libWhenLabel(f, f.when), () => onChanged(() => f.when = LibWhen.any)),
          for (final s in LibSize.values)
            if (f.sizes.contains(s)) chip(libSizeLabel(s), () => onChanged(() => f.sizes.remove(s))),
          for (final s in f.senders.toList()) chip(senders[s] ?? s, () => onChanged(() => f.senders.remove(s))),
          for (final l in f.looks.toList()) chip(tr(l), () => onChanged(() => f.looks.remove(l))),
          if (person != null) chip(person!, onNoPerson ?? () {}),
          if (!none)
            TextButton(
              onPressed: () => onChanged(() {
                f.clear();
                onNoPerson?.call();
              }),
              child: Text(tr('libf.clear')),
            ),
      Text(tr('pick.result', {'count': count, 'size': formatBytes(size)}), style: const TextStyle(fontSize: 13, color: LightLook.muted)),
      if (!none && count > 0)
        Padding(
          padding: const EdgeInsets.only(left: 6),
          child: FilledButton.icon(
            style: FilledButton.styleFrom(minimumSize: const Size(0, 34), padding: const EdgeInsets.symmetric(horizontal: 14)),
            onPressed: onSelect,
            icon: const Icon(Icons.checklist_rounded, size: 18),
            label: Text(tr('pick.select')),
          ),
        ),
      ]),
    );
  }
}

/// Order, layout and size of the pictures.
class LibraryViewPanel extends StatelessWidget {
  const LibraryViewPanel({
    super.key,
    required this.sort,
    required this.onSort,
    required this.compact,
    required this.zoom,
    required this.onLayout,
    required this.thumb,
    required this.onThumb,
  });

  final LibSort sort;
  final ValueChanged<LibSort> onSort;
  final bool compact;
  final int zoom;
  final void Function(bool compact, int zoom) onLayout;
  final int thumb;
  final ValueChanged<int> onThumb;

  @override
  Widget build(BuildContext context) {
    final byDay = sort == LibSort.taken || sort == LibSort.received;
    return Column(mainAxisSize: MainAxisSize.min, children: [
      LibRow(tr('library.sort'), [
        for (final (v, k) in [
          (LibSort.taken, 'library.sort_taken'),
          (LibSort.received, 'library.sort_received'),
          (LibSort.size, 'pcfiles.biggest'),
          (LibSort.name, 'pcfiles.by_name'),
        ])
          LibChoice(tr(k), on: sort == v, onTap: () => onSort(v)),
      ]),
      // By size or name there are no days to group by.
      if (byDay)
        LibRow(tr('libf.layout'), [
          for (final (v, k) in [(0, 'library.layout_compact'), (1, 'library.zoom_month'), (2, 'library.zoom_year')])
            LibChoice(tr(k), on: compact && zoom == v, onTap: () => onLayout(true, v)),
          LibChoice(tr('library.layout_rows'), on: !compact, onTap: () => onLayout(false, zoom)),
        ]),
      LibRow(
        tr('library.size'),
        [
          for (final (v, k) in [(0, 'library.size_s'), (1, 'library.size_m'), (2, 'library.size_l')]) LibChoice(tr(k), on: thumb == v, onTap: () => onThumb(v)),
        ],
        last: true,
      ),
    ]);
  }
}

/// Everything else: a list, the name says what it is.
class LibraryMorePanel extends StatelessWidget {
  const LibraryMorePanel({super.key, required this.items});

  /// Icon, name, what it does (shown on hover), action; null: a line.
  final List<(IconData, String, String, VoidCallback)?> items;

  @override
  Widget build(BuildContext context) => Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        for (final i in items)
          if (i == null)
            const Divider(height: 9, indent: 10, endIndent: 10, color: Color(0xFFE6ECF7))
          else
            Tooltip(
              message: i.$3,
              constraints: const BoxConstraints(maxWidth: 340),
              waitDuration: const Duration(milliseconds: 600),
              child: InkWell(
                borderRadius: BorderRadius.circular(9),
                onTap: i.$4,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
                  child: Row(children: [
                    Icon(i.$1, size: 20, color: LightLook.blue),
                    const SizedBox(width: 12),
                    Expanded(child: Text(i.$2, style: const TextStyle(fontSize: 14, color: LightLook.text))),
                  ]),
                ),
              ),
            ),
      ]);
}
