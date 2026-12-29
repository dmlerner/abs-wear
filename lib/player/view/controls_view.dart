import 'dart:async';

import 'package:abs_wear/app/toast.dart';
import 'package:abs_wear/app/view/round_title.dart';
import 'package:abs_wear/l10n/l10n.dart';
import 'package:abs_wear/player/darts/audio_player.dart';
import 'package:abs_wear/player/darts/cast_session.dart';
import 'package:abs_wear/player/darts/player_prefs.dart';
import 'package:abs_wear/player/view/chapters_page.dart';
import 'package:abs_wear/player/view/player_view.dart';
import 'package:abs_wear/player/volume.dart';
import 'package:flutter/material.dart';
import 'package:volume_controller/volume_controller.dart';

enum _LocalState { none, partial, complete }

class ControlViewPage extends StatefulWidget {
  const ControlViewPage({required this.playerController, super.key});
  final AudioPlayerController playerController;

  /// Volume taps this soon after the page appears (swiped in, or rebuilt
  /// as the watch leaves ambient) are dropped: the volume row sits where a
  /// swipe ends or a wake tap lands, and stray taps moved the volume.
  @visibleForTesting
  static Duration volumeTapGuard = const Duration(milliseconds: 700);

  @override
  State<ControlViewPage> createState() => _ControlViewPageState();
}

class _ControlViewPageState extends State<ControlViewPage> {
  final VolumeController _volume = VolumeController.instance;
  double _currentVolume = 0;
  _LocalState _local = _LocalState.none;
  StreamSubscription<double>? _volumeSubscription;
  final _sinceShown = Stopwatch()..start();

  AudioPlayerController get _controller => widget.playerController;

  @override
  void initState() {
    super.initState();
    _volume.showSystemUI = false;
    _volumeSubscription = _volume.addListener((v) {
      if (mounted) setState(() => _currentVolume = v);
    });
    _controller.addListener(_refreshLocal);
    unawaited(_refreshLocal());
    unawaited(loadCrownEventsPerStep());
  }

  @override
  void dispose() {
    unawaited(_volumeSubscription?.cancel());
    _controller.removeListener(_refreshLocal);
    super.dispose();
  }

  Future<void> _refreshLocal() async {
    final local = await _controller.isDownloaded()
        ? _LocalState.complete
        : await _controller.hasLocalFiles()
        ? _LocalState.partial
        : _LocalState.none;
    if (mounted && local != _local) setState(() => _local = local);
  }

  /// One system step per tap (1/15 on the watch speaker).
  Future<void> _changeVolume(int steps) async {
    if (_sinceShown.elapsed < ControlViewPage.volumeTapGuard) return;
    final MediaVolume next;
    try {
      next = await stepMediaVolume(steps);
    } on Exception {
      return;
    }
    if (mounted) setState(() => _currentVolume = next.level);
  }

  Future<void> _toast(String msg) => showToast(msg);

  Future<void> _download() async {
    final l10n = context.l10n;
    final result = await _controller.downloadBook(
      cancelLabel: l10n.cancel,
      channelName: l10n.downloads,
    );
    // The download outlives this page; the system toast shows anywhere.
    unawaited(
      _toast(switch (result) {
        DownloadResult.done => l10n.downloadDone,
        DownloadResult.noSpace => l10n.downloadNoSpace,
        DownloadResult.failed => l10n.downloadFailed,
        DownloadResult.canceled => l10n.downloadCanceled,
      }),
    );
  }

  Future<void> _confirmDelete() async {
    final l10n = context.l10n;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        scrollable: true,
        insetPadding: const EdgeInsets.symmetric(horizontal: 12),
        contentPadding: const EdgeInsets.fromLTRB(20, 24, 20, 0),
        actionsPadding: const EdgeInsets.only(bottom: 12),
        content: Text(
          l10n.deleteDownloadConfirm,
          textAlign: TextAlign.center,
          style: Theme.of(context).textTheme.bodySmall,
        ),
        actionsAlignment: MainAxisAlignment.center,
        actions: [
          IconButton(
            tooltip: l10n.cancel,
            icon: const Icon(Icons.close_rounded),
            onPressed: () => Navigator.pop(context, false),
          ),
          IconButton(
            tooltip: l10n.deleteDownload,
            icon: const Icon(Icons.check_rounded),
            onPressed: () => Navigator.pop(context, true),
          ),
        ],
      ),
    );
    if (confirmed ?? false) await _controller.deleteDownload();
  }

  /// 1.0 -> "1", 1.25 -> "1.25", 1.5 -> "1.5".
  static String _formatSpeed(double speed) {
    final text = speed.toStringAsFixed(2);
    return text.replaceFirst(RegExp(r'\.?0+$'), '');
  }

  static String _formatLeft(Duration left) {
    String two(int n) => n.toString().padLeft(2, '0');
    return '${two(left.inMinutes)}:${two(left.inSeconds % 60)}';
  }

  /// booksync (te5y): the width of the value between a - and a + button.
  static const double _valueWidth = 56;

  /// booksync (te5y): the download and delete buttons' hit area.
  static const _bigButton = BoxConstraints.tightFor(width: 56, height: 52);

  /// booksync (te5y): a - or + button, bigger than the default 48 dp so
  /// it is easy to hit (56 x 52, the - / + rows fit the round screen).
  static Widget _step({
    required String tooltip,
    required bool plus,
    required VoidCallback? onPressed,
    Key? key,
  }) => IconButton(
    key: key,
    tooltip: tooltip,
    iconSize: 30,
    constraints: _bigButton,
    icon: Icon(plus ? Icons.add_rounded : Icons.remove_rounded),
    onPressed: onPressed,
  );

  /// booksync (te5y): text buttons get the same 52 dp height.
  static final ButtonStyle _textButton = TextButton.styleFrom(
    minimumSize: const Size(112, 52),
  );

  /// The media volume; while this book casts, the cast device's (one
  /// 5 % step per tap).
  Widget _volumeRow(ThemeData theme) {
    final l10n = context.l10n;
    final cast = CastSession.instance;
    final casting = cast.isCastingFor(_controller);
    final level = casting ? (cast.status.volume ?? 0) : _currentVolume;
    void change(int steps) {
      if (!casting) {
        unawaited(_changeVolume(steps));
      } else if (_sinceShown.elapsed >= ControlViewPage.volumeTapGuard) {
        unawaited(cast.stepVolume(steps));
      }
    }

    return Row(
      key: const Key('controls-volume'),
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        _step(
          tooltip: l10n.volumeDown,
          plus: false,
          onPressed: () => change(-1),
        ),
        SizedBox(
          width: _valueWidth,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                casting ? Icons.cast_connected : volumeIcon(level),
                size: 20,
                color: casting ? CastingBadge.color : null,
              ),
              Text(
                '${(level * 100).round()}%',
                style: theme.textTheme.labelSmall,
                // Not a lone "50%": the page has no volume heading.
                semanticsLabel: l10n.volumeLevel((level * 100).round()),
              ),
            ],
          ),
        ),
        _step(tooltip: l10n.volumeUp, plus: true, onPressed: () => change(1)),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(
        toolbarHeight: 40,
        centerTitle: true,
        automaticallyImplyLeading: false,
        title: RoundTitle(l10n.controls),
      ),
      // Scrolls rather than overflowing on small screens or large text.
      // Not primary: the page's round scrollbar makes the player's
      // PageController the primary one, which this must not attach to.
      body: SingleChildScrollView(
        primary: false,
        child: Padding(
          padding: const EdgeInsets.all(8),
          child: Column(
            children: [
              // booksync (te5y): casting, the cast device's volume.
              ListenableBuilder(
                listenable: CastSession.instance,
                builder: (context, _) => _volumeRow(theme),
              ),
              // booksync: the player's skip size (also: long-press a skip).
              Text('Skip', style: theme.textTheme.labelMedium),
              ValueListenableBuilder<int>(
                valueListenable: PlayerPrefs.instance.skipSeconds,
                builder: (context, skip, _) {
                  const sizes = PlayerPrefs.skipSizes;
                  final i = sizes.indexOf(skip);
                  return Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      _step(
                        key: const Key('skip-smaller'),
                        tooltip: 'Shorter skips',
                        plus: false,
                        onPressed: i > 0
                            ? () => PlayerPrefs.instance.setSkip(sizes[i - 1])
                            : null,
                      ),
                      SizedBox(
                        width: _valueWidth,
                        child: Text(
                          skipLabel(skip),
                          textAlign: TextAlign.center,
                          style: theme.textTheme.labelLarge,
                          semanticsLabel: 'Skips of ${skipSpoken(skip)}',
                        ),
                      ),
                      _step(
                        key: const Key('skip-larger'),
                        tooltip: 'Longer skips',
                        plus: true,
                        onPressed: i < sizes.length - 1
                            ? () => PlayerPrefs.instance.setSkip(sizes[i + 1])
                            : null,
                      ),
                    ],
                  );
                },
              ),
              Text(l10n.speed, style: theme.textTheme.labelMedium),
              ListenableBuilder(
                listenable: _controller,
                builder: (context, _) => Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    _step(
                      tooltip: l10n.slower,
                      plus: false,
                      onPressed: _controller.isLoaded
                          ? () => unawaited(_controller.changeSpeed(-1))
                          : null,
                    ),
                    SizedBox(
                      width: _valueWidth,
                      // Shrinks rather than wrapping at large text sizes.
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text(
                          '${_formatSpeed(_controller.speed)}x',
                          maxLines: 1,
                          style: theme.textTheme.labelLarge,
                        ),
                      ),
                    ),
                    _step(
                      tooltip: l10n.faster,
                      plus: true,
                      onPressed: _controller.isLoaded
                          ? () => unawaited(_controller.changeSpeed(1))
                          : null,
                    ),
                  ],
                ),
              ),
              ValueListenableBuilder<Duration?>(
                valueListenable: _controller.sleepRemaining,
                builder: (context, left, _) => TextButton.icon(
                  style: _textButton,
                  onPressed: _controller.cycleSleepTimer,
                  icon: Icon(
                    left == null
                        ? Icons.bedtime_off_rounded
                        : Icons.bedtime_rounded,
                    semanticLabel: l10n.sleepTimer,
                  ),
                  label: Text(
                    left == null ? l10n.sleepTimerOff : _formatLeft(left),
                    style: theme.textTheme.labelLarge,
                    // "14 minutes 59 seconds", not a time of day.
                    semanticsLabel: left == null
                        ? null
                        : l10n.spokenDuration(left),
                  ),
                ),
              ),
              Text(l10n.crownVolume, style: theme.textTheme.labelMedium),
              _buildCrownMode(theme),
              ValueListenableBuilder<CrownVolumeMode>(
                valueListenable: crownVolumeMode,
                builder: (context, mode, _) => mode == CrownVolumeMode.off
                    ? const SizedBox.shrink()
                    : _buildCrownSensitivity(theme),
              ),
              // booksync (todo 41zn): opening the app plays the last book.
              ValueListenableBuilder<bool>(
                valueListenable: PlayerPrefs.instance.playOnOpen,
                builder: (context, on, _) => TextButton.icon(
                  key: const Key('controls-play-on-open'),
                  style: _textButton,
                  onPressed: () => PlayerPrefs.instance.setPlayOnOpen(on: !on),
                  icon: Icon(
                    on
                        ? Icons.play_circle_outline_rounded
                        : Icons.pause_circle_outline_rounded,
                  ),
                  label: Text(
                    on ? 'Play on open: on' : 'Play on open: off',
                    style: theme.textTheme.labelLarge,
                  ),
                ),
              ),
              // booksync (remote link): the browser remote may control this.
              ValueListenableBuilder<bool>(
                valueListenable: PlayerPrefs.instance.remote,
                builder: (context, on, _) => TextButton.icon(
                  key: const Key('controls-remote'),
                  style: _textButton,
                  onPressed: () => PlayerPrefs.instance.setRemote(on: !on),
                  icon: Icon(
                    on
                        ? Icons.settings_remote_rounded
                        : Icons.cloud_off_rounded,
                  ),
                  label: Text(
                    on ? 'Remote: on' : 'Remote: off',
                    style: theme.textTheme.labelLarge,
                  ),
                ),
              ),
              // booksync: the chapter list (also a tap on the chapter name).
              ListenableBuilder(
                listenable: _controller,
                builder: (context, _) => TextButton.icon(
                  key: const Key('controls-chapters'),
                  style: _textButton,
                  onPressed:
                      _controller.isLoaded && _controller.chapters.isNotEmpty
                      ? () => unawaited(openChapters(context, _controller))
                      : null,
                  icon: const Icon(Icons.list_rounded),
                  label: Text('Chapters', style: theme.textTheme.labelLarge),
                ),
              ),
              Text(l10n.localListening, style: theme.textTheme.labelMedium),
              ListenableBuilder(
                listenable: _controller,
                builder: (context, _) => _buildOfflineMediaAction(theme),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// booksync (wy32): tap to cycle the crown volume mode (off, on, big
  /// turn), saved on the watch.
  Widget _buildCrownMode(ThemeData theme) {
    final l10n = context.l10n;
    return ValueListenableBuilder<CrownVolumeMode>(
      valueListenable: crownVolumeMode,
      builder: (context, mode, _) {
        final name = switch (mode) {
          CrownVolumeMode.off => l10n.crownVolumeOff,
          CrownVolumeMode.on => l10n.crownVolumeOn,
          CrownVolumeMode.bigTurn => l10n.crownVolumeBigTurn,
        };
        return TextButton.icon(
          style: _textButton,
          onPressed: () => unawaited(cycleCrownVolumeMode()),
          icon: Icon(
            mode == CrownVolumeMode.off
                ? Icons.do_not_touch_rounded
                : Icons.settings_input_component_rounded,
          ),
          label: Text(
            name,
            style: theme.textTheme.labelLarge,
            semanticsLabel: l10n.crownVolumeMode(name),
          ),
        );
      },
    );
  }

  /// Crown volume speed as 1 (slowest) to 5, saved on the watch.
  Widget _buildCrownSensitivity(ThemeData theme) {
    final l10n = context.l10n;
    const choices = crownEventsPerStepChoices;
    return ValueListenableBuilder<int>(
      valueListenable: crownEventsPerStep,
      builder: (context, perStep, _) {
        final i = choices.indexOf(perStep);
        final level =
            (i < 0 ? choices.indexOf(defaultCrownEventsPerStep) : i) + 1;
        return Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            _step(
              tooltip: l10n.crownVolumeSlower,
              plus: false,
              onPressed: level > 1
                  ? () => unawaited(changeCrownEventsPerStep(faster: false))
                  : null,
            ),
            SizedBox(
              width: _valueWidth,
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(
                  '$level/${choices.length}',
                  maxLines: 1,
                  style: theme.textTheme.labelLarge,
                  semanticsLabel: l10n.crownVolumeSpeed(level, choices.length),
                ),
              ),
            ),
            _step(
              tooltip: l10n.crownVolumeFaster,
              plus: true,
              onPressed: level < choices.length
                  ? () => unawaited(changeCrownEventsPerStep(faster: true))
                  : null,
            ),
          ],
        );
      },
    );
  }

  Widget _buildOfflineMediaAction(ThemeData theme) {
    final l10n = context.l10n;
    if (_controller.isDownloading) {
      return ValueListenableBuilder<double?>(
        valueListenable: _controller.downloadProgress,
        builder: (context, progress, _) => Column(
          children: [
            // Tap the progress ring to stop the download.
            IconButton(
              tooltip: l10n.cancelDownload,
              constraints: _bigButton,
              onPressed: _controller.cancelDownload,
              icon: SizedBox.square(
                dimension: 24,
                child: Stack(
                  alignment: Alignment.center,
                  children: [
                    SizedBox.square(
                      dimension: 24,
                      child: CircularProgressIndicator(
                        value: progress,
                        strokeWidth: 2.5,
                        color: theme.colorScheme.secondary,
                      ),
                    ),
                    Icon(
                      Icons.close_rounded,
                      size: 14,
                      color: theme.colorScheme.secondary,
                    ),
                  ],
                ),
              ),
            ),
            // Queued behind another book: a spinning ring, no percentage.
            if (progress != null)
              Text(
                '${(progress * 100).floor()}%',
                style: theme.textTheme.labelSmall,
              ),
          ],
        ),
      );
    }
    final download = IconButton(
      iconSize: 28,
      constraints: _bigButton,
      tooltip: l10n.download,
      icon: Icon(Icons.download_rounded, color: theme.colorScheme.secondary),
      onPressed: _controller.isLoaded ? () => unawaited(_download()) : null,
    );
    // Until the session is loaded the track list is unknown, so the local
    // state can't be judged (and nothing should be deleted mid-setup).
    if (!_controller.isLoaded) return download;
    final delete = IconButton(
      iconSize: 28,
      constraints: _bigButton,
      tooltip: l10n.deleteDownload,
      icon: Icon(Icons.delete_forever_rounded, color: theme.colorScheme.error),
      // Offline the player needs its files; enabled once back online.
      onPressed: _controller.isOffline
          ? null
          : () => unawaited(_confirmDelete()),
    );
    if (_local == _LocalState.complete) {
      return Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Padding(
            padding: const EdgeInsets.all(12),
            child: Icon(
              Icons.download_done_rounded,
              size: 28,
              semanticLabel: l10n.downloadDone,
              color: theme.colorScheme.primary,
            ),
          ),
          delete,
        ],
      );
    }
    // Leftovers of a failed download: resume, or free the space.
    if (_local == _LocalState.partial) {
      return Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [download, delete],
      );
    }
    return download;
  }
}
