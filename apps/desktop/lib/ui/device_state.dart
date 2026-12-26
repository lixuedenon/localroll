// apps/desktop/lib/ui/device_state.dart
import 'package:flutter/material.dart';

import '../app_services.dart';
import '../l10n/l10n.dart';
import 'theme.dart';

/// Where a paired device is now. The one answer for every place that shows
/// devices (beta.226: Home, Send and receive, Away, the library's "Send",
/// the choosers): online is online, in this network or from outside.
enum DeviceAt { off, here, away }

DeviceAt deviceAt(AppServices s, String id) => !s.isOnline(id)
    ? DeviceAt.off
    : isAway(s, id)
        ? DeviceAt.away
        : DeviceAt.here;

/// Device [id] is on, but in another network.
bool isAway(AppServices s, String id) => s.server.isFromOutside(id) || s.peers.linkedFar(id);

/// A PC in another home (paired with an invitation code): never here.
bool isFriend(AppServices s, String id) =>
    (s.settings.trusted[id]?.remote ?? false) || (s.settings.peers[id]?.afar ?? false);

String deviceAtText(DeviceAt at) => tr(switch (at) {
      DeviceAt.off => 'dev.offline',
      DeviceAt.here => 'dev.here',
      DeviceAt.away => 'dev.away',
    });

/// On dark: green here, amber away.
Color deviceAtColor(DeviceAt at) => switch (at) {
      DeviceAt.off => LrColors.muted,
      DeviceAt.here => LrColors.verified,
      DeviceAt.away => LrColors.safelight,
    };
