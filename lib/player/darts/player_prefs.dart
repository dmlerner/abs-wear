// booksync fork: player settings kept on the watch (skip size, play on
// open), shared by every player page.
import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

class PlayerPrefs {
  PlayerPrefs._();

  static final PlayerPrefs instance = PlayerPrefs._();

  /// Skip sizes the skip-size button cycles through, in seconds.
  static const skipSizes = [10, 30, 60, 300];

  static const _skipKey = 'booksync_skip_seconds';

  static const _playOnOpenKey = 'booksync_play_on_open';
  static const _remoteKey = 'booksync_remote';
  static const _installIdKey = 'booksync_install_id';

  /// Seconds the skip buttons move.
  final ValueNotifier<int> skipSeconds = ValueNotifier(30);

  /// booksync (todo 41zn): opening the app plays the last book (on by
  /// default; Controls › "Play on open").
  final ValueNotifier<bool> playOnOpen = ValueNotifier(true);

  /// booksync (remote link): the browser remote may control this watch (on
  /// by default; Controls › "Remote").
  final ValueNotifier<bool> remote = ValueNotifier(true);

  String? _installId;

  /// A random id made once per install (ABS device id, remote device id).
  Future<String> installId() async {
    final cached = _installId;
    if (cached != null) return cached;
    try {
      final prefs = await SharedPreferences.getInstance();
      var id = prefs.getString(_installIdKey);
      if (id == null || id.isEmpty) {
        id = _newId();
        await prefs.setString(_installIdKey, id);
      }
      return _installId = id;
    } on Object {
      return _installId = _newId();
    }
  }

  static String _newId() {
    final r = Random.secure();
    final hex = List.generate(12, (_) => r.nextInt(16).toRadixString(16));
    return 'abswear-${hex.join()}';
  }

  Future<void>? _loading;

  /// Reads the saved values once; later calls wait for that read.
  Future<void> load() => _loading ??= _load();

  Future<void> _load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final skip = prefs.getInt(_skipKey);
      if (skip != null && skipSizes.contains(skip)) skipSeconds.value = skip;
      final play = prefs.getBool(_playOnOpenKey);
      if (play != null) playOnOpen.value = play;
      final rem = prefs.getBool(_remoteKey);
      if (rem != null) remote.value = rem;
    } on Object {
      // Defaults stay.
    }
  }

  void setPlayOnOpen({required bool on}) {
    if (on == playOnOpen.value) return;
    playOnOpen.value = on;
    unawaited(() async {
      try {
        await (await SharedPreferences.getInstance()).setBool(
          _playOnOpenKey,
          on,
        );
      } on Object {
        // Kept for this run only.
      }
    }());
  }

  void setRemote({required bool on}) {
    if (on == remote.value) return;
    remote.value = on;
    unawaited(() async {
      try {
        await (await SharedPreferences.getInstance()).setBool(_remoteKey, on);
      } on Object {
        // Kept for this run only.
      }
    }());
  }

  /// Next skip size, wrapping from 5 min back to 10 s.
  void cycleSkip() {
    final i = skipSizes.indexOf(skipSeconds.value);
    skipSeconds.value = skipSizes[(i + 1) % skipSizes.length];
    unawaited(_save(_skipKey, skipSeconds.value));
  }

  /// One of [skipSizes].
  void setSkip(int seconds) {
    if (!skipSizes.contains(seconds) || seconds == skipSeconds.value) return;
    skipSeconds.value = seconds;
    unawaited(_save(_skipKey, seconds));
  }

  Future<void> _save(String key, int value) async {
    try {
      await (await SharedPreferences.getInstance()).setInt(key, value);
    } on Object {
      // Kept for this run only.
    }
  }

  @visibleForTesting
  void reset() {
    _loading = null;
    skipSeconds.value = 30;
    playOnOpen.value = true;
    remote.value = true;
    _installId = null;
  }
}

/// 30 -> "30s", 60 -> "1m", 300 -> "5m", 90 -> "1:30".
String skipLabel(int seconds) {
  if (seconds < 60) return '${seconds}s';
  if (seconds % 60 == 0) return '${seconds ~/ 60}m';
  return '${seconds ~/ 60}:${(seconds % 60).toString().padLeft(2, '0')}';
}

/// 30 -> "30 seconds", 60 -> "1 minute", 300 -> "5 minutes" (tooltips).
String skipSpoken(int seconds) {
  if (seconds < 60 || seconds % 60 != 0) return '$seconds seconds';
  final m = seconds ~/ 60;
  return m == 1 ? '1 minute' : '$m minutes';
}

/// Seconds as "4:05" or "1:02:03" (the seek bar's labels).
String shortTime(double seconds) {
  final s = seconds.isFinite ? seconds.clamp(0, 359999).floor() : 0;
  final h = s ~/ 3600;
  final m = (s % 3600) ~/ 60;
  final sec = (s % 60).toString().padLeft(2, '0');
  return h > 0 ? '$h:${m.toString().padLeft(2, '0')}:$sec' : '$m:$sec';
}
