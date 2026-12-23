// apps/desktop/lib/ui/file_drop_zone.dart
import 'package:desktop_drop/desktop_drop.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

/// A place that takes files dropped from Explorer for itself.
///
/// desktop_drop tells every [DropTarget] whose rectangle holds the pointer —
/// also one around it, and one on a page hidden behind. Here only the one
/// really under the pointer (innermost, not covered by another page or a
/// dialog) takes the files; the player ([PlayerDropTarget]) takes only what
/// is dropped where no zone is. Always use this, never a bare DropTarget.
class FileDropZone extends StatefulWidget {
  const FileDropZone({super.key, required this.onDrop, required this.builder, this.enable = true});

  final void Function(List<String> paths) onDrop;

  /// [over]: files are held over it.
  final Widget Function(BuildContext context, bool over) builder;
  final bool enable;

  /// The zone under [global] now, if any.
  static Object? at(BuildContext context, Offset global) {
    final hit = HitTestResult();
    WidgetsBinding.instance.hitTestInView(hit, global, View.of(context).viewId);
    for (final e in hit.path) {
      final t = e.target;
      if (t is RenderMetaData && t.metaData is _FileDropZoneState) return t.metaData;
    }
    return null;
  }

  @override
  State<FileDropZone> createState() => _FileDropZoneState();
}

class _FileDropZoneState extends State<FileDropZone> {
  bool _over = false;

  void _set(bool over) {
    if (mounted && over != _over) setState(() => _over = over);
  }

  bool _mine(Offset global) => mounted && identical(FileDropZone.at(context, global), this);

  @override
  Widget build(BuildContext context) => DropTarget(
        enable: widget.enable,
        onDragEntered: (d) => _set(_mine(d.globalPosition)),
        onDragUpdated: (d) => _set(_mine(d.globalPosition)),
        onDragExited: (_) => _set(false),
        onDragDone: (d) {
          final mine = _mine(d.globalPosition);
          _set(false);
          final paths = [for (final f in d.files) f.path];
          if (mine && paths.isNotEmpty) widget.onDrop(paths);
        },
        child: widget.enable
            ? MetaData(metaData: this, behavior: HitTestBehavior.opaque, child: widget.builder(context, _over))
            : widget.builder(context, false),
      );
}
