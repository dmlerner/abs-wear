// booksync fork (todo vyae): the connected Bluetooth headphones' battery,
// from the `booksync/headset` event channel (android Headset.kt).
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Bluetooth headphones connected now.
@immutable
class HeadsetBattery {
  const HeadsetBattery({
    required this.name,
    this.level,
    this.permission = true,
  });

  /// From a channel event: null, or a map with name / level / permission.
  static HeadsetBattery? parse(Object? event) {
    if (event is! Map) return null;
    final level = event['level'];
    return HeadsetBattery(
      name: (event['name'] as String?) ?? '',
      level: level is int && level >= 0 && level <= 100 ? level : null,
      permission: event['permission'] != false,
    );
  }

  final String name;

  /// 0..100, or null when the headphones don't report it (or no permission).
  final int? level;

  /// False until the app may read Bluetooth devices (BLUETOOTH_CONNECT).
  final bool permission;

  /// At or below this the badge turns red.
  static const low = 20;

  @override
  bool operator ==(Object other) =>
      other is HeadsetBattery &&
      other.name == name &&
      other.level == level &&
      other.permission == permission;

  @override
  int get hashCode => Object.hash(name, level, permission);

  @override
  String toString() => 'HeadsetBattery($name, $level, $permission)';
}

abstract final class Headset {
  static const _channel = EventChannel('booksync/headset');

  /// Test override for [battery].
  @visibleForTesting
  static Stream<HeadsetBattery?>? debugBattery;

  static Stream<HeadsetBattery?>? _shared;

  /// The last event seen, for a listener that joins after it (a second
  /// player page during a route change shares the one native watcher).
  static HeadsetBattery? last;

  /// The current headphones (null for none), once when the native side
  /// starts watching and then on every change. One broadcast stream: the
  /// native watcher runs only while someone listens (the player page).
  static Stream<HeadsetBattery?> get battery =>
      debugBattery ??
      (_shared ??= Platform.isAndroid
          ? _channel
                .receiveBroadcastStream()
                .map((e) => last = HeadsetBattery.parse(e))
                .handleError((Object e) => debugPrint('No headset events: $e'))
          : const Stream<HeadsetBattery?>.empty());
}
