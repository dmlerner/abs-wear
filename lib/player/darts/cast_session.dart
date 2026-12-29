// booksync (todo te5y): the watch as a remote for booksync-cast (booksync
// `docs/cast.md`). One cast at a time, kept here (not in a widget) so it
// survives leaving and reopening the player.
//
// While a cast of the open book runs, [AudioPlayerController] routes play,
// pause, seeks, skips and speed here (see its `casting` hooks), reports
// [position] as its own, and neither plays nor posts progress: the service
// posts the cast's. When the cast stops, the player moves to the cast's
// final position, paused, without posting it (the server already has it).

import 'dart:async';
import 'dart:math';

import 'package:abs_wear/ambient_mode/view/ambient_mode_listener.dart';
import 'package:abs_wear/app/app_visibility.dart';
import 'package:abs_wear/player/darts/audio_player.dart';
import 'package:abs_wear/player/darts/cast_client.dart';
import 'package:abs_wear/player/view/crown_volume.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

/// What [CastSession.onNotice] reports, for a short message.
enum CastNotice {
  /// The service didn't answer a command.
  unreachable,

  /// The service refused a command (detail: its error text).
  failed,

  /// The cast stopped by itself (detail: the service's error, if any).
  ended,
}

class CastSession extends ChangeNotifier {
  @visibleForTesting
  CastSession({
    http.Client? client,
    this.pollEvery = const Duration(seconds: 1),
  }) : _http = client ?? http.Client() {
    AppVisibility.instance.addListener(_onVisibility);
    AmbientModeListener.instance.addListener(_onVisibility);
  }

  static CastSession instance = CastSession();

  /// Status polls while the player shows a cast.
  final Duration pollEvery;

  /// Volume step per crown step or -/+ tap (the device's 0..1 scale).
  static const volumeStep = 0.05;

  final http.Client _http;

  CastStatus _status = CastStatus.idle;
  final Stopwatch _since = Stopwatch();

  /// The player the running cast belongs to; null when none (or the cast
  /// is of a book that isn't open).
  AudioPlayerController? _controller;
  CastClient? _client;

  /// Bumped by every command: a poll or reply sent before a newer command
  /// is dropped, so it can't move the position back.
  int _seq = 0;
  Future<void> _commands = Future.value();

  int _watchers = 0;
  Timer? _pollTimer;
  bool _polling = false;
  bool _starting = false;
  bool _stopFailed = false; // booksync: the last stop request failed

  /// Short messages for the user; set by the player page.
  void Function(CastNotice notice, String? detail)? onNotice;

  /// Builds the client for [controller]'s login.
  CastClient clientFor(AudioPlayerController controller) =>
      CastClient(client: _http, token: controller.token);

  CastStatus get status => _status;

  /// A cast is running (possibly of another book).
  bool get active => _status.active;

  /// A start is in flight.
  bool get starting => _starting;

  String get deviceName => _status.deviceName;

  bool isCastingFor(AudioPlayerController controller) =>
      _status.active && identical(_controller, controller);

  /// The cast's position, moved on by the time since the last status while
  /// it plays.
  double get position {
    final at = _status.position ?? 0;
    if (!_status.playing || _status.busy) return at;
    final moved = at + _since.elapsedMilliseconds / 1000 * _status.speed;
    final end = _status.duration;
    return end != null && end > 0 ? min(moved, end) : moved;
  }

  /// The cast device's volume, for the crown and the -/+ buttons.
  RemoteVolume volumeFor(AudioPlayerController controller) =>
      _CastVolume(this, controller);

  void _apply(CastStatus status) {
    _status = status;
    _since
      ..reset()
      ..start();
    notifyListeners();
  }

  /// The devices the service knows now.
  Future<List<CastDevice>> devices(AudioPlayerController controller) =>
      clientFor(controller).devices();

  /// Casts [controller]'s book to [device] from where it is: pauses the
  /// watch (which posts its position) first. Throws [CastException].
  Future<void> start(
    AudioPlayerController controller,
    CastDevice device,
  ) async {
    if (_starting) return;
    _starting = true;
    notifyListeners();
    try {
      final switching = isCastingFor(controller);
      if (!switching) await controller.prepareForCast();
      final client = clientFor(controller);
      final status = await client.start(
        device: device.id,
        itemId: controller.libraryItemId,
        episodeId: controller.episodeId,
        position: switching ? position : controller.bookPosition,
        speed: controller.speed,
      );
      _seq++;
      if (!status.active) {
        throw CastException(status.error ?? 'Not started', statusCode: 200);
      }
      _controller = controller;
      _client = client;
      _apply(status);
      controller.castChanged();
      _updatePolling();
    } finally {
      _starting = false;
      notifyListeners();
    }
  }

  /// Picks up a cast of [controller]'s book that runs already (the app was
  /// restarted, or the player reopened): one status request. Not while the
  /// watch plays the book itself.
  Future<void> attach(AudioPlayerController controller) async {
    if (isCastingFor(controller) || _starting) return;
    if (controller.isOffline || controller.libraryItemId.isEmpty) return;
    final client = clientFor(controller);
    final CastStatus status;
    try {
      status = await client.status(timeout: const Duration(seconds: 4));
    } on CastException {
      return;
    }
    if (isCastingFor(controller) || _starting || !controller.isOpen) return;
    if (!status.active) {
      if (!_status.active) _apply(status);
      return;
    }
    final mine =
        status.itemId == controller.libraryItemId &&
        status.episodeId == controller.episodeId &&
        !controller.playingLocally;
    _client = client;
    _controller = mine ? controller : null;
    _apply(status);
    if (mine) controller.castChanged();
    _updatePolling();
  }

  /// Stops the cast (the "This watch" choice); the player moves to where
  /// it stopped. Without an answer the player takes the last known position.
  Future<void> stop() async {
    final client = _client;
    if (!_status.active || client == null) return;
    _seq++;
    var at = position;
    CastStatus? last;
    try {
      last = await client.control('stop');
      at = last.position ?? at;
    } on CastException catch (e) {
      onNotice?.call(
        e.unreachable ? CastNotice.unreachable : CastNotice.failed,
        e.message,
      );
      // The device may still be playing: stay a remote, so a retry can
      // stop it. A second failed stop in a row leaves cast mode anyway
      // (the service is gone; the watch must not be stuck).
      if (!_stopFailed) {
        _stopFailed = true;
        return;
      }
    }
    _stopFailed = false;
    await _end(last ?? _status, at);
  }

  /// Leaves cast mode and moves the player to [at].
  Future<void> _end(CastStatus last, double at) async {
    final controller = _controller;
    final ours =
        controller != null &&
        _status.itemId == controller.libraryItemId &&
        _status.episodeId == controller.episodeId;
    _controller = null;
    _apply(last.active ? last.copyWith(active: false) : last);
    _updatePolling();
    if (controller == null) return;
    if (ours && controller.isOpen) await controller.adoptCastPosition(at);
    controller.castChanged();
  }

  // Commands -----------------------------------------------------------

  Future<void> togglePlay() {
    final play = !_status.playing;
    return _command(
      play ? 'play' : 'pause',
      optimistic: _status.copyWith(position: position, playing: play),
    );
  }

  Future<void> seek(double time) {
    final to = _clamp(time);
    return _command(
      'seek',
      position: to,
      optimistic: _status.copyWith(position: to),
    );
  }

  Future<void> skip(double seconds) => _command(
    'skip',
    delta: seconds,
    optimistic: _status.copyWith(position: _clamp(position + seconds)),
  );

  Future<void> setSpeed(double speed) => _command(
    'speed',
    speed: speed,
    optimistic: _status.copyWith(position: position, speed: speed),
  );

  /// The sleep timer while casting: the service pauses the cast after
  /// [seconds] of playing (null clears it). The service counts, so it
  /// works with the watch screen off or the app gone.
  Future<void> setSleep(double? seconds) =>
      _command('sleep', seconds: seconds ?? 0);

  /// Steps the device volume by [steps] x [volumeStep]; the new level.
  Future<double?> stepVolume(int steps) async {
    final from = _status.volume;
    final guess = from == null
        ? null
        : (from + steps * volumeStep).clamp(0.0, 1.0);
    final reply = Completer<double?>();
    await _command(
      'volume',
      volumeDelta: steps * volumeStep,
      optimistic: guess == null
          ? null
          : _status.copyWith(position: position, volume: guess),
      onReply: (s) => reply.isCompleted ? null : reply.complete(s.volume),
    );
    if (!reply.isCompleted) reply.complete(_status.volume);
    return await reply.future;
  }

  double _clamp(double time) {
    final end = _status.duration;
    return max(0, end != null && end > 0 ? min(time, end) : time);
  }

  Future<void> _command(
    String action, {
    double? position,
    double? delta,
    double? volumeDelta,
    double? speed,
    double? seconds,
    CastStatus? optimistic,
    void Function(CastStatus)? onReply,
  }) {
    final client = _client;
    if (!_status.active || client == null) return Future.value();
    final seq = ++_seq;
    if (optimistic != null) _apply(optimistic);
    // One at a time, in order (a run of skips adds up on the device).
    return _commands = _commands.then((_) async {
      if (!_status.active) return;
      try {
        final reply = await client.control(
          action,
          position: position,
          delta: delta,
          volumeDelta: volumeDelta,
          speed: speed,
          seconds: seconds,
        );
        onReply?.call(reply);
        if (!_status.active) return;
        if (!reply.active) {
          onNotice?.call(CastNotice.ended, reply.error);
          await _end(reply, reply.position ?? this.position);
        } else if (seq == _seq) {
          _apply(reply);
        }
      } on CastException catch (e) {
        onNotice?.call(
          e.unreachable ? CastNotice.unreachable : CastNotice.failed,
          e.message,
        );
      }
    });
  }

  // Polling ------------------------------------------------------------

  /// The player shows the cast: poll its status while on screen.
  void watch() {
    _watchers++;
    _updatePolling();
  }

  void unwatch() {
    _watchers--;
    _updatePolling();
  }

  void _onVisibility() {
    final wasPolling = _pollTimer != null;
    _updatePolling();
    if (!wasPolling && _pollTimer != null) unawaited(_poll());
  }

  void _updatePolling() {
    final want =
        _watchers > 0 &&
        _status.active &&
        _controller != null &&
        AppVisibility.instance.value &&
        !AmbientModeListener.instance.value;
    if (want) {
      _pollTimer ??= Timer.periodic(pollEvery, (_) => unawaited(_poll()));
    } else {
      _pollTimer?.cancel();
      _pollTimer = null;
    }
  }

  /// Whether status polls run now (tests).
  @visibleForTesting
  bool get polling => _pollTimer != null;

  Future<void> _poll() async {
    final client = _client;
    if (_polling || client == null || !_status.active) return;
    _polling = true;
    final seq = _seq;
    try {
      final s = await client.status(timeout: const Duration(seconds: 3));
      if (seq != _seq || !_status.active || _controller == null) return;
      final same =
          s.active &&
          s.device == _status.device &&
          s.itemId == _status.itemId &&
          s.episodeId == _status.episodeId;
      if (same) {
        _apply(s);
        return;
      }
      // Ended by itself, or replaced by another cast (then this one's last
      // position isn't in the reply).
      onNotice?.call(CastNotice.ended, s.active ? null : s.error);
      _seq++;
      await _end(
        s.active ? _status : s,
        (s.active ? null : s.position) ?? position,
      );
    } on CastException {
      // Missed polls keep the last status; the next one tries again.
    } finally {
      _polling = false;
    }
  }

  /// Polls once now (tests).
  @visibleForTesting
  Future<void> debugPoll() => _poll();

  @override
  void dispose() {
    _pollTimer?.cancel();
    AppVisibility.instance.removeListener(_onVisibility);
    AmbientModeListener.instance.removeListener(_onVisibility);
    super.dispose();
  }
}

class _CastVolume implements RemoteVolume {
  _CastVolume(this._session, this._controller);

  final CastSession _session;
  final AudioPlayerController _controller;

  @override
  bool get active => _session.isCastingFor(_controller);

  @override
  double? get level => _session.status.volume;

  @override
  Future<double?> step(int steps) => _session.stepVolume(steps);
}
