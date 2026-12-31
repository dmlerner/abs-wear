import 'package:abs_wear/player/darts/remote_link.dart';
import 'package:flutter/foundation.dart';

/// Turns the shared remote link off. A restored session starts it, and its
/// loop would first ask the shared player settings to load inside one
/// test's fake clock: that load never ends, and later tests wait for it.
void noRemoteLink() => RemoteLink.instance = RemoteLink(
  enabled: ValueNotifier(false),
  watchSystem: false,
);
