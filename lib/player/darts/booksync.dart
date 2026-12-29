// booksync fork additions: network transport, free space, metrics file.
// See README.md "booksync fork".
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

/// How the default network reaches the server while streaming.
enum Transport {
  wifi('Wi-Fi'),
  cellular('LTE'),
  bluetooth('BT'),
  other('Net'),
  none('Offline');

  const Transport(this.label);

  /// Short label for the player's streaming badge.
  final String label;

  static Transport parse(String? s) => switch (s) {
    'wifi' => Transport.wifi,
    'cellular' => Transport.cellular,
    'bluetooth' => Transport.bluetooth,
    'none' => Transport.none,
    _ => Transport.other,
  };
}

/// The server URL: the tailnet bridge on the watch (android/tsnet), which
/// reaches ABS directly at home and over embedded Tailscale elsewhere.
const bridgeServerUrl = 'http://127.0.0.1:13378';

/// Earlier URLs of the same ABS; saved logins on them move to the bridge.
const legacyServerUrls = {
  'https://desktop.example.ts.net:13443',
  'http://desktop.example.ts.net:13378',
  'http://192.168.0.10:13378',
  'http://100.64.0.10:13378',
};

/// The tailnet bridge's state (see Tailnet.kt / tsbridge.go).
class TailnetStatus {
  const TailnetStatus(this.json);

  final Map<String, dynamic> json;

  /// down | starting | needs_login | up | error
  String get state => json['state'] as String? ?? 'down';

  /// direct | tailnet (the last connection's route) or empty.
  String get route => json['route'] as String? ?? '';

  bool get tunnelUp => state == 'up';

  /// Short line for the login page.
  String get label => switch (state) {
    'up' => 'tailnet: up',
    'starting' => 'tailnet: starting',
    'needs_login' => 'tailnet: login needed',
    'error' => 'tailnet: error',
    _ => route == 'direct' ? 'tailnet: off (home)' : 'tailnet: off',
  };
}

abstract final class BookSyncPlatform {
  static const _channel = MethodChannel('booksync');

  /// The bridge status, or null off Android / when unavailable.
  static Future<TailnetStatus?> tailnetStatus() async {
    try {
      final s = await _channel.invokeMethod<String>('tailnetStatus');
      if (s == null) return null;
      return TailnetStatus(jsonDecode(s) as Map<String, dynamic>);
    } on Object {
      return null;
    }
  }

  static List<double>? _noSwipeBack;

  /// Touches that start inside [windowRect] (physical pixels; null for
  /// nowhere) don't start Wear's swipe-to-dismiss, so a sideways drag
  /// there reaches Flutter (the chapter seek bar).
  static Future<void> setNoSwipeBack(Rect? windowRect) async {
    final r = windowRect == null
        ? const <double>[]
        : [
            windowRect.left,
            windowRect.top,
            windowRect.right,
            windowRect.bottom,
          ];
    if (listEquals(r, _noSwipeBack)) return;
    _noSwipeBack = r;
    try {
      await _channel.invokeMethod<void>('noSwipeBack', r);
    } on Object {
      // No platform side (tests): nothing to exclude.
    }
  }

  /// Test override.
  @visibleForTesting
  static Transport? debugTransport;

  static Future<Transport> transport() async {
    final t = debugTransport;
    if (t != null) return t;
    try {
      return Transport.parse(await _channel.invokeMethod<String>('transport'));
    } on Object {
      return Transport.other;
    }
  }

  static const _network = EventChannel('booksync/network');
  static Stream<void>? _networkUps;

  /// Test override for [networkUps].
  @visibleForTesting
  static Stream<void>? debugNetworkUps;

  /// One event each time the app has a usable default network again (also
  /// once right after listening, if online). Empty off Android.
  static Stream<void> get networkUps =>
      debugNetworkUps ??
      (_networkUps ??= Platform.isAndroid
          ? _network
                .receiveBroadcastStream()
                .map<void>((_) {})
                .handleError((Object e) => debugPrint('No network events: $e'))
          : const Stream<void>.empty());

  /// Test override.
  @visibleForTesting
  static int? debugFreeBytes;

  /// Free bytes on the filesystem holding [path]; null when unknown.
  static Future<int?> freeBytes(String path) async {
    final f = debugFreeBytes;
    if (f != null) return f;
    try {
      final v = await _channel.invokeMethod<int>('freeBytes', {'path': path});
      return v == null || v < 0 ? null : v;
    } on Object {
      return null;
    }
  }

  /// This app's received bytes since boot; null when unknown.
  static Future<int?> uidRxBytes() async {
    try {
      final v = await _channel.invokeMethod<int>('uidRxBytes');
      return v == null || v < 0 ? null : v;
    } on Object {
      return null;
    }
  }
}

/// Playback metrics for the booksync collector, which reads them over adb:
/// `/sdcard/Android/data/<package>/files/booksync-metrics.jsonl`, one JSON
/// object per line (cumulative counters per process run, plus the event).
/// Rotates to `.1` at 1 MB.
class BookSyncMetrics {
  BookSyncMetrics._();
  static final instance = BookSyncMetrics._();

  /// Seconds of audio heard from local files / from the server, this run.
  double localSeconds = 0;
  double streamSeconds = 0;

  /// App rx bytes received while a streamed track was current, this run.
  int streamRxBytes = 0;

  int _lastRx = -1;
  bool _streamingNow = false;
  final Stopwatch _clock = Stopwatch();
  Future<void> _writing = Future.value();

  @visibleForTesting
  static bool disabled = false;

  /// Counts the time and bytes since the last call to the previous state,
  /// then switches to [streaming] / [audible].
  Future<void> account({required bool streaming, required bool audible}) async {
    final secs = _clock.elapsedMicroseconds / 1e6;
    if (_clock.isRunning) {
      if (_streamingNow) {
        streamSeconds += secs;
      } else {
        localSeconds += secs;
      }
    }
    _clock
      ..reset()
      ..stop();
    if (audible) _clock.start();
    final rx = await BookSyncPlatform.uidRxBytes();
    if (rx != null) {
      if (_lastRx >= 0 && _streamingNow && rx > _lastRx) {
        streamRxBytes += rx - _lastRx;
      }
      _lastRx = rx;
    }
    _streamingNow = streaming;
  }

  /// Appends one line: [event] plus the counters and [fields].
  Future<void> record(String event, Map<String, Object?> fields) {
    if (disabled) return Future.value();
    return _writing = _writing.then((_) => _append(event, fields));
  }

  Future<void> _append(String event, Map<String, Object?> fields) async {
    try {
      final dir = await getExternalStorageDirectory();
      if (dir == null) return;
      final file = File('${dir.path}/booksync-metrics.jsonl');
      if (file.existsSync() && file.lengthSync() > 1 << 20) {
        file.renameSync('${file.path}.1');
      }
      final ts = (await BookSyncPlatform.tailnetStatus())?.json;
      final line = jsonEncode({
        'ts': DateTime.now().millisecondsSinceEpoch,
        'event': event,
        ...fields,
        'localSec': double.parse(localSeconds.toStringAsFixed(1)),
        'streamSec': double.parse(streamSeconds.toStringAsFixed(1)),
        'streamRxBytes': streamRxBytes,
        'appRxBytes': _lastRx,
        // Tailnet bridge: node state, route, wakes, total up time, bytes.
        if (ts != null) ...{
          'tsState': ts['state'],
          'tsRoute': ts['route'],
          'tsWakes': ts['wakes'],
          'tsUpSec': ts['upSeconds'],
          'tsBytesTailnet': ts['bytesTailnet'],
          'tsBytesDirect': ts['bytesDirect'],
        },
      });
      await file.writeAsString('$line\n', mode: FileMode.append, flush: true);
    } on Object catch (e) {
      debugPrint('booksync metrics: $e');
    }
  }
}
