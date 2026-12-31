// booksync (browser remote, docs/remote-plan.md): the watch as a device of
// the desktop's remote hub. The hub is the booksync-cast service, reached
// like the cast client does (127.0.0.1:13379 through the tailnet forwarder,
// the ABS token as Bearer). The watch POSTs its state to /remote/poll and
// the reply carries commands (play, pause, seek, skip, speed, sleep) that
// run here as if tapped on the watch. Nothing travels through ABS.
//
// With no book open (BSYNC-n91xfm) the link still polls, as an idle device
// (no itemId) that can only run download / delete-download of any book
// (headless_download.dart): while the app is on screen and not ambient, or
// within 10 min of a book closing. The watch is not woken for it.
//
// Battery bounds. The link polls only while it is "active": a book is open
// and playing, or within 10 min of a pause, or the app is on screen and not
// ambient. Inactive: no request at all. Active on Wi-Fi or the phone's
// Bluetooth proxy: one held request at a time (wait=50, so about one small
// request per 50 s). Active on cellular: no held request; one wait=0 poll
// right after each 60 s sync tick. A state change (play, pause, seek, speed,
// sleep, casting) aborts the held request and polls again at once with the
// new state (Wi-Fi/BT only; on cellular it waits for the tick). Failures
// back off 5, 15, 60 s, then one try per sync tick. A 404 (an older
// service) switches the link off until the app restarts.
import 'dart:async';
import 'dart:convert';

import 'package:abs_wear/ambient_mode/view/ambient_mode_listener.dart';
import 'package:abs_wear/app/app_visibility.dart';
import 'package:abs_wear/login/data/auth_session.dart';
import 'package:abs_wear/player/darts/audio_player.dart';
import 'package:abs_wear/player/darts/booksync.dart';
import 'package:abs_wear/player/darts/cast_client.dart';
import 'package:abs_wear/player/darts/cast_session.dart';
import 'package:abs_wear/player/darts/headless_download.dart';
import 'package:abs_wear/player/darts/player_prefs.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

/// One command from the hub.
@immutable
class RemoteCommand {
  const RemoteCommand({
    required this.id,
    required this.action,
    this.position,
    this.delta,
    this.speed,
    this.seconds,
    this.itemId,
    this.ts,
  });

  factory RemoteCommand.fromJson(Map<String, dynamic> json) {
    double? n(Object? v) => (v as num?)?.toDouble();
    return RemoteCommand(
      id: (json['id'] as num).toInt(),
      action: json['action'] as String? ?? '',
      position: n(json['position']),
      delta: n(json['delta']),
      speed: n(json['speed']),
      seconds: n(json['seconds']),
      itemId: json['itemId'] as String?,
      ts: (json['ts'] as num?)?.toInt(),
    );
  }

  final int id;
  final String action;
  final double? position;
  final double? delta;
  final double? speed;
  final double? seconds;

  /// The book of a download or delete-download command.
  final String? itemId;

  /// Issue time in server ms.
  final int? ts;

  /// A late play must never start sound unexpectedly: 20 s; others 90 s.
  static const playTtl = Duration(seconds: 20);
  static const otherTtl = Duration(seconds: 90);

  /// A download request is not sound: valid for 6 h (the hub's expiry too).
  static const downloadTtl = Duration(hours: 6);

  /// Older than its time to live by the server's own clock (the watch's
  /// clock is not used), so a late command is dropped.
  bool expiredAt(int serverTimeMs) {
    final t = ts;
    if (t == null) return false;
    final limit = action == 'play'
        ? playTtl
        : action == 'download' || action == 'delete-download'
        ? downloadTtl
        : otherTtl;
    return serverTimeMs - t > limit.inMilliseconds;
  }
}

/// What the link needs of the player: state out, commands in.
abstract class RemoteTarget implements Listenable {
  String get token;
  String get itemId;
  String get title;
  bool get loaded;
  double get position;
  double get duration;

  /// Playing (the cast's state while casting).
  bool get playing;
  double get speed;
  double? get sleepLeft;
  bool get casting;

  /// Whether a toggle would start playback (else it pauses).
  bool get wouldPlay;
  Future<void> togglePlayPause();
  Future<void> jumpTo(double time);
  Future<void> seekRelative(double seconds);
  Future<void> setSpeed(double speed);
  void setSleep(double seconds);

  /// booksync (BSYNC-cos5vp): the open book's download state, sent as
  /// `downloads: {itemId: {s, pct}}`; null when there is no real player.
  Future<Map<String, Object?>?> downloadState() async => null;

  /// Starts (or deletes) [itemId]'s download: `done`, `noop`, `busy`,
  /// `no_space`, `unreachable`, `error` or `unsupported`. Any book, open or
  /// not. Never plays.
  Future<String> download(String itemId) async => 'unsupported';
  Future<String> deleteDownload(String itemId) async => 'unsupported';
}

/// [RemoteTarget] over the real player.
class ControllerTarget implements RemoteTarget {
  ControllerTarget(this.controller);

  final AudioPlayerController controller;

  @override
  void addListener(VoidCallback listener) =>
      controller.remoteChanged.addListener(listener);

  @override
  void removeListener(VoidCallback listener) =>
      controller.remoteChanged.removeListener(listener);

  @override
  String get token => controller.token;
  @override
  String get itemId => controller.libraryItemId;
  @override
  String get title => controller.bookTitle;
  @override
  bool get loaded => controller.isOpen && controller.isLoaded;
  @override
  double get position => controller.bookPosition;
  @override
  double get duration => controller.duration;
  @override
  bool get casting => controller.casting;
  @override
  bool get playing =>
      casting ? CastSession.instance.status.playing : controller.playingLocally;
  @override
  double get speed =>
      casting ? CastSession.instance.status.speed : controller.speed;
  @override
  double? get sleepLeft => controller.sleepLeftSeconds;
  @override
  bool get wouldPlay => controller.toggleWouldPlay;
  @override
  Future<void> togglePlayPause() => controller.togglePlayPause();
  @override
  Future<void> jumpTo(double time) => controller.jumpTo(time);
  @override
  Future<void> seekRelative(double seconds) => controller.seekRelative(seconds);
  @override
  Future<void> setSpeed(double speed) =>
      controller.setSpeedTo(speed.clamp(0.5, 3.0));

  @override
  Future<Map<String, Object?>?> downloadState() async => {
    ...await HeadlessDownloads.instance.state(except: controller.libraryItemId),
    controller.libraryItemId: await controller.remoteDownloadState(),
  };

  @override
  Future<String> download(String itemId) async {
    if (itemId != controller.libraryItemId) {
      return await HeadlessDownloads.instance.download(itemId);
    }
    if (controller.isDownloading) return 'noop';
    if (await controller.isDownloaded()) return 'noop';
    // The download runs on in the background (it waits for Wi-Fi itself);
    // progress reaches the hub in the state of the next polls.
    unawaited(controller.downloadBook());
    return 'done';
  }

  @override
  Future<String> deleteDownload(String itemId) async {
    if (itemId != controller.libraryItemId) {
      return await HeadlessDownloads.instance.delete(itemId);
    }
    // Deleting reloads the player: never under a playing book.
    if (playing || controller.isOffline) return 'busy';
    await controller.deleteDownload();
    return 'done';
  }

  /// The timer has fixed lengths ([AudioPlayerController.sleepOptions]): the
  /// nearest one to [seconds]; 0 or less clears it.
  @override
  void setSleep(double seconds) {
    if (seconds <= 0) {
      controller.setSleepTimer(null);
      return;
    }
    var best = 0;
    for (var i = 1; i < AudioPlayerController.sleepOptions.length; i++) {
      double d(int k) =>
          (AudioPlayerController.sleepOptions[k].inSeconds - seconds).abs();
      if (d(i) < d(best)) best = i;
    }
    controller.setSleepTimer(best);
  }
}

/// [RemoteTarget] with no book open: an idle device that only downloads.
class IdleTarget extends ChangeNotifier implements RemoteTarget {
  @override
  String get token => AuthSession.instance.accessToken;
  @override
  String get itemId => '';
  @override
  String get title => '';
  @override
  bool get loaded => token.isNotEmpty;
  @override
  double get position => 0;
  @override
  double get duration => 0;
  @override
  bool get playing => false;
  @override
  double get speed => 1;
  @override
  double? get sleepLeft => null;
  @override
  bool get casting => false;
  @override
  bool get wouldPlay => false;
  @override
  Future<void> togglePlayPause() async {}
  @override
  Future<void> jumpTo(double time) async {}
  @override
  Future<void> seekRelative(double seconds) async {}
  @override
  Future<void> setSpeed(double speed) async {}
  @override
  void setSleep(double seconds) {}

  @override
  Future<Map<String, Object?>?> downloadState() =>
      HeadlessDownloads.instance.state();
  @override
  Future<String> download(String itemId) =>
      HeadlessDownloads.instance.download(itemId);
  @override
  Future<String> deleteDownload(String itemId) =>
      HeadlessDownloads.instance.delete(itemId);
}

/// The state the hub is sent.
@immutable
class RemoteState {
  const RemoteState({
    required this.itemId,
    required this.title,
    required this.position,
    required this.duration,
    required this.playing,
    required this.speed,
    required this.sleepLeft,
    required this.casting,
    required this.at,
  });

  final String itemId;
  final String title;
  final double position;
  final double duration;
  final bool playing;
  final double speed;
  final double? sleepLeft;
  final bool casting;
  final int at;

  Map<String, Object?> toJson() => {
    'itemId': itemId,
    'title': title,
    'position': double.parse(position.toStringAsFixed(1)),
    'duration': double.parse(duration.toStringAsFixed(1)),
    'playing': playing,
    'speed': speed,
    'sleepLeft': sleepLeft == null
        ? null
        : double.parse(sleepLeft!.toStringAsFixed(0)),
    'casting': casting,
    'at': at,
  };

  /// Whether [now] differs from this (sent earlier) enough to push at once:
  /// a different book, play state, speed, sleep timer on/off, casting, or a
  /// position that isn't where this one would have got to by now.
  bool changedBy(RemoteState now) {
    if (itemId != now.itemId ||
        playing != now.playing ||
        speed != now.speed ||
        casting != now.casting ||
        (sleepLeft == null) != (now.sleepLeft == null)) {
      return true;
    }
    final expected = position + (playing ? (now.at - at) / 1000 * speed : 0);
    return (now.position - expected).abs() > 3;
  }
}

enum _Poll { ok, aborted, disabled, failed }

class RemoteLink {
  @visibleForTesting
  RemoteLink({
    http.Client? client,
    DateTime Function()? now,
    Future<Transport> Function()? transport,
    bool Function()? screenOn,
    Future<void> Function(Duration)? delay,
    Future<String> Function()? installId,
    ValueListenable<bool>? enabled,
    this.baseUrl = CastClient.defaultUrl,
    this.holdSeconds = 50,
    this.pushDelay = const Duration(milliseconds: 300),
    this.minGap = const Duration(seconds: 1),
    this.backoff = const [
      Duration(seconds: 5),
      Duration(seconds: 15),
      Duration(seconds: 60),
    ],
    bool watchSystem = true,
  }) : _http = client ?? http.Client(),
       _now = now ?? DateTime.now,
       _transport = transport ?? BookSyncPlatform.transport,
       _screenOn =
           screenOn ??
           (() =>
               AppVisibility.instance.value &&
               !AmbientModeListener.instance.isAmbientModeActive),
       _delay = delay ?? Future<void>.delayed,
       _installId = installId ?? PlayerPrefs.instance.installId,
       _enabled = enabled ?? PlayerPrefs.instance.remote {
    _enabled.addListener(_onTargetChanged);
    if (watchSystem) {
      AppVisibility.instance.addListener(_onTargetChanged);
      AmbientModeListener.instance.addListener(_onTargetChanged);
    }
  }

  static RemoteLink instance = RemoteLink();

  static const watchName = 'Pixel Watch';
  static const caps = [
    'play',
    'pause',
    'seek',
    'skip',
    'speed',
    'sleep',
    'download',
    'delete-download',
  ];

  /// The link stays on this long after a pause.
  static const afterPause = Duration(minutes: 10);

  final String baseUrl;

  /// The `wait` of a held poll.
  final int holdSeconds;
  final Duration pushDelay;

  /// Shortest time between two held polls that brought nothing.
  final Duration minGap;
  final List<Duration> backoff;

  final http.Client _http;
  final DateTime Function() _now;
  final Future<Transport> Function() _transport;
  final bool Function() _screenOn;
  final Future<void> Function(Duration) _delay;
  final Future<String> Function() _installId;
  final ValueListenable<bool> _enabled;

  RemoteTarget? _target;

  /// The target when no book is open.
  final RemoteTarget _idle = IdleTarget();
  int? _releasedAt;
  bool _disabled = false;
  int _ack = 0;
  int _failures = 0;
  bool _running = false;
  Future<void>? _loopFuture;
  Completer<void>? _abort;
  bool _aborting = false;
  Timer? _pushTimer;
  RemoteState? _lastSent;
  bool _wasPlaying = false;
  int? _pausedAt;

  /// Polls made and commands run, for tests and the metrics.
  int polls = 0;

  /// The loop running now, if any (tests await it).
  @visibleForTesting
  Future<void>? get loop => _loopFuture;

  /// 404 from the service: off for this app run.
  bool get disabled => _disabled;

  /// Whether the link should poll now (see the file comment).
  bool get active {
    final t = _effective;
    if (_disabled || !_enabled.value || !t.loaded) return false;
    if (_target == null) {
      final r = _releasedAt;
      if (r != null &&
          _now().millisecondsSinceEpoch - r <= afterPause.inMilliseconds) {
        return true;
      }
      return _screenOn();
    }
    if (t.playing) return true;
    final p = _pausedAt;
    if (p != null &&
        _now().millisecondsSinceEpoch - p <= afterPause.inMilliseconds) {
      return true;
    }
    return _screenOn();
  }

  /// The open book's target, else the idle one.
  RemoteTarget get _effective => _target ?? _idle;

  /// A book opened.
  void bind(RemoteTarget target) {
    final old = _target;
    if (identical(old, target)) return;
    old?.removeListener(_onTargetChanged);
    _target = target;
    _releasedAt = null;
    _wasPlaying = target.playing;
    _pausedAt = null;
    _lastSent = null;
    target.addListener(_onTargetChanged);
    _onTargetChanged();
  }

  /// A book closed ([controller] may be a stale one; compared by target).
  void unbind(AudioPlayerController controller) {
    final t = _target;
    if (t is ControllerTarget && identical(t.controller, controller)) {
      release();
    }
  }

  void release() {
    if (_target == null) return;
    _target?.removeListener(_onTargetChanged);
    _target = null;
    _releasedAt = _now().millisecondsSinceEpoch;
    _lastSent = null;
    _pausedAt = null;
    _abortHeld();
    _onTargetChanged(); // keep polling as the idle device
  }

  /// bind for the real player.
  void bindController(AudioPlayerController controller) =>
      bind(ControllerTarget(controller));

  /// App launch / login (ABSW-t54bwj): starts the idle device without a
  /// book ever being opened. Also creates the link, which is lazy, so its
  /// visibility and ambient listeners exist.
  void ensureStarted() {
    AppVisibility.instance.ensureInitialized();
    _onTargetChanged();
  }

  /// The 60 s sync tick: starts a poll when the link is idle (cellular's
  /// one poll, or a retry after the backoff ran out).
  void syncTick() {
    if (active) _start();
  }

  void _onTargetChanged() {
    final t = _effective;
    final playing = t.playing;
    if (_wasPlaying && !playing) _pausedAt = _now().millisecondsSinceEpoch;
    if (playing) _pausedAt = null;
    _wasPlaying = playing;
    if (!active) {
      _abortHeld();
      return;
    }
    if (!_running) {
      _start();
      return;
    }
    final last = _lastSent;
    if (last != null && last.changedBy(_snapshot(t))) {
      _pushTimer ??= Timer(pushDelay, () {
        _pushTimer = null;
        _abortHeld();
      });
    }
  }

  /// Ends the held request (so the loop polls again with fresh state).
  void _abortHeld() {
    final a = _abort;
    if (a != null && !a.isCompleted) {
      _aborting = true;
      a.complete();
    }
  }

  void _start() {
    if (_running) return;
    _running = true;
    _loopFuture = _loop();
  }

  Future<void> _loop() async {
    try {
      await PlayerPrefs.instance.load();
      while (active) {
        final transport = await _transport();
        if (transport == Transport.none) return;
        final held = transport != Transport.cellular;
        final started = _now();
        final (result, got) = await _poll(held ? holdSeconds : 0);
        switch (result) {
          case _Poll.ok:
            _failures = 0;
            // Cellular: after commands, one more poll at once acks them
            // and shows their effect (one extra request, only then).
            if (!held && !got) return;
            final took = _now().difference(started);
            if (!got && took < minGap) await _delay(minGap - took);
          case _Poll.aborted:
            continue;
          case _Poll.disabled:
            return;
          case _Poll.failed:
            _failures++;
            if (_failures > backoff.length) return;
            await _delay(backoff[_failures - 1]);
        }
      }
    } finally {
      _running = false;
    }
  }

  RemoteState _snapshot(RemoteTarget t) => RemoteState(
    itemId: t.itemId,
    title: t.title,
    position: t.position,
    duration: t.duration,
    playing: t.playing,
    speed: t.speed,
    sleepLeft: t.sleepLeft,
    casting: t.casting,
    at: _now().millisecondsSinceEpoch,
  );

  /// One poll; the bool says whether it brought commands.
  Future<(_Poll, bool)> _poll(int wait) async {
    final t = _effective;
    final state = _snapshot(t);
    _lastSent = state;
    final abort = Completer<void>();
    _abort = wait > 0 ? abort : null;
    _aborting = false;
    polls++;
    final String id;
    try {
      id = await _installId();
    } on Object {
      return (_Poll.failed, false);
    }
    Map<String, Object?>? downloads;
    try {
      downloads = await t.downloadState();
    } on Object {
      downloads = null; // the state is a bonus: never fail a poll for it
    }
    final body = jsonEncode({
      'device': {
        'id': id,
        'name': watchName,
        'kind': 'watch',
        'client': 'abs_wear-fork',
        'absDeviceId': id,
        'caps': caps,
      },
      'state': {...state.toJson(), 'downloads': ?downloads},
      'ack': _ack,
      'wait': wait,
    });
    final uri = Uri.parse('$baseUrl/remote/poll');
    http.Response response;
    try {
      response = await AuthSession.instance.send(t.token, (tok) async {
        final request =
            http.AbortableRequest('POST', uri, abortTrigger: abort.future)
              ..headers['Authorization'] = 'Bearer $tok'
              ..headers['Content-Type'] = 'application/json'
              ..body = body;
        final streamed = await _http
            .send(request)
            .timeout(Duration(seconds: wait + 10));
        return await http.Response.fromStream(streamed);
      });
    } on http.RequestAbortedException {
      _abort = null;
      return (_aborting ? _Poll.aborted : _Poll.failed, false);
    } on Object catch (e) {
      if (!abort.isCompleted) abort.complete(); // a timeout: drop the socket
      _abort = null;
      if (_aborting) return (_Poll.aborted, false);
      debugPrint('booksync remote: poll failed: $e');
      return (_Poll.failed, false);
    }
    _abort = null;
    if (_aborting) {
      // Aborted while the reply came in: take nothing; the hub resends
      // whatever this poll's ack doesn't cover.
      return (_Poll.aborted, false);
    }
    if (response.statusCode == 404) {
      _disabled = true;
      return (_Poll.disabled, false);
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      return (_Poll.failed, false);
    }
    Map<String, dynamic> json;
    try {
      json = jsonDecode(response.body) as Map<String, dynamic>;
    } on Object {
      return (_Poll.failed, false);
    }
    final serverTime =
        (json['serverTime'] as num?)?.toInt() ?? _now().millisecondsSinceEpoch;
    final commands = <RemoteCommand>[];
    for (final c in (json['commands'] as List?) ?? const []) {
      try {
        commands.add(RemoteCommand.fromJson(c as Map<String, dynamic>));
      } on Object {
        // A malformed command is skipped.
      }
    }
    commands.sort((a, b) => a.id.compareTo(b.id));
    var any = false;
    for (final c in commands) {
      if (c.id <= _ack) continue;
      any = true;
      await _handle(c, serverTime);
      _ack = c.id;
    }
    return (_Poll.ok, any);
  }

  Future<void> _handle(RemoteCommand c, int serverTime) async {
    final t = _effective;
    var result = 'done';
    if (_target == null &&
        c.action != 'download' &&
        c.action != 'delete-download') {
      result = 'no_book';
    } else if (c.expiredAt(serverTime)) {
      result = 'expired';
    } else if (t.casting) {
      result = 'casting'; // the hub routes to the cast
    } else {
      try {
        result = await execute(c, t);
      } on Object catch (e) {
        debugPrint('booksync remote: ${c.action} failed: $e');
        result = 'error';
      }
    }
    final age = c.ts == null ? null : serverTime - c.ts!;
    unawaited(
      BookSyncMetrics.instance.record('remote_cmd', {
        'item': c.itemId ?? t.itemId,
        'action': c.action,
        'cmd': c.id,
        'result': result,
        'ageMs': age,
        'pos': _target == null
            ? null
            : double.parse(t.position.toStringAsFixed(1)),
      }),
    );
  }

  /// Runs [c] on [t]; the result is `done`, `noop` (already in that state)
  /// or `unsupported`. Play and pause toggle only when the state differs.
  /// Remote play and seeks mark a user action in the player (they go through
  /// its play and seek paths), so the stale-clobber guard treats them as the
  /// watch's own.
  @visibleForTesting
  Future<String> execute(RemoteCommand c, RemoteTarget t) async {
    switch (c.action) {
      case 'play':
        if (!t.wouldPlay) return 'noop';
        await t.togglePlayPause();
      case 'pause':
        if (t.wouldPlay) return 'noop';
        await t.togglePlayPause();
      case 'seek':
        final p = c.position;
        if (p == null) return 'unsupported';
        await t.jumpTo(p);
      case 'skip':
        final d = c.delta;
        if (d == null) return 'unsupported';
        await t.seekRelative(d);
      case 'speed':
        final s = c.speed;
        if (s == null || s <= 0) return 'unsupported';
        await t.setSpeed(s);
      case 'sleep':
        t.setSleep(c.seconds ?? 0);
      case 'download':
        final id = c.itemId;
        if (id == null) return 'unsupported';
        return await t.download(id);
      case 'delete-download':
        final id = c.itemId;
        if (id == null) return 'unsupported';
        return await t.deleteDownload(id);
      default:
        return 'unsupported';
    }
    return 'done';
  }
}
