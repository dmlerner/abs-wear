import 'dart:async';
import 'dart:math';

import 'package:abs_wear/ambient_mode/ambient_mode.dart';
import 'package:abs_wear/app/app_visibility.dart';
import 'package:abs_wear/l10n/l10n.dart';
import 'package:abs_wear/player/components/chapter_title.dart';
import 'package:abs_wear/player/components/scrolling_text.dart';
import 'package:abs_wear/player/components/time_left_widget.dart';
import 'package:abs_wear/player/darts/audio_player.dart';
import 'package:abs_wear/player/darts/booksync.dart';
import 'package:abs_wear/player/darts/cast_session.dart';
import 'package:abs_wear/player/darts/headset.dart';
import 'package:abs_wear/player/darts/player_prefs.dart';
import 'package:abs_wear/player/view/cast_page.dart';
import 'package:abs_wear/player/view/chapter_seek_bar.dart';
import 'package:abs_wear/player/view/chapters_page.dart';
import 'package:abs_wear/player/view/play_toggle.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:just_audio/just_audio.dart';

class PlayerViewPage extends StatelessWidget {
  const PlayerViewPage({required this.playerController, super.key});

  final AudioPlayerController playerController;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final controller = playerController;
    return AmbientPlayerGate(
      playerController: controller,
      // Rebuild when the session loads/reloads and as playback moves, so
      // the title and chapter show before playback starts.
      // booksync (te5y): also on cast status changes (polled each second
      // while this page shows a cast, see [CastWatcher]).
      child: CastWatcher(
        child: ListenableBuilder(
          listenable: Listenable.merge([controller, CastSession.instance]),
          builder: (context, _) => !controller.isLoaded
              ? const _Loading()
              : PlaybackTicker(
                  playing: controller.player.playerStateStream.map(
                    (state) => state.playing,
                  ),
                  changes: controller.player.playbackEventStream,
                  // booksync: the streaming badge (an amber "Stream Wi-Fi /
                  // LTE / BT" while the current track streams) or, casting,
                  // "Casting to `device`" sits in the layout's top slot.
                  builder: (context) => _content(context, theme),
                ),
        ),
      ),
    );
  }

  // booksync (todo te5y): laid out for the round screen with bigger,
  // closer buttons and no empty bottom: skip back | play | skip forward
  // under the seek bar, then previous chapter | Cast | next chapter along
  // the bottom edge. Sizes scale with the screen ([PlayerLayout]).
  Widget _content(BuildContext context, ThemeData theme) {
    final controller = playerController;
    final casting = controller.casting;
    return ValueListenableBuilder<int>(
      valueListenable: PlayerPrefs.instance.skipSeconds,
      builder: (context, skip, _) => CustomMultiChildLayout(
        delegate: PlayerLayout(),
        children: [
          LayoutId(
            id: PlayerSlot.badge,
            child: IgnorePointer(
              // booksync (vyae): headphone battery beside the streaming
              // badge; not while casting (the book plays elsewhere).
              child: casting
                  ? CastingBadge(name: CastSession.instance.deviceName)
                  : Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Flexible(child: StreamingBadge(controller: controller)),
                        const HeadsetBadge(),
                      ],
                    ),
            ),
          ),
          LayoutId(id: PlayerSlot.top, child: _top(context, theme)),
          for (final forward in [false, true])
            LayoutId(
              id: forward ? PlayerSlot.forward : PlayerSlot.back,
              child: _SizedButton(
                builder: (size) => IconButton(
                  key: Key(forward ? 'skip-forward' : 'skip-back'),
                  tooltip: forward
                      ? 'Forward ${skipSpoken(skip)}'
                      : 'Back ${skipSpoken(skip)}',
                  icon: SkipIcon(
                    seconds: skip,
                    forward: forward,
                    size: size * 0.62,
                  ),
                  onPressed: () => unawaited(
                    controller.seekRelative(forward ? skip * 1.0 : -skip * 1.0),
                  ),
                  onLongPress: () {
                    PlayerPrefs.instance.cycleSkip();
                    unawaited(HapticFeedback.selectionClick());
                  },
                ),
              ),
            ),
          LayoutId(
            id: PlayerSlot.play,
            child: _SizedButton(
              builder: (size) =>
                  _PlayPauseButton(controller: controller, size: size),
            ),
          ),
          LayoutId(
            id: PlayerSlot.previous,
            child: _SizedButton(
              builder: (size) => IconButton(
                tooltip: context.l10n.previousChapter,
                iconSize: size * 0.56,
                icon: const Icon(Icons.skip_previous),
                onPressed: () => unawaited(controller.seekToPreviousChapter()),
              ),
            ),
          ),
          LayoutId(
            id: PlayerSlot.cast,
            child: _SizedButton(
              builder: (size) => IconButton(
                key: const Key('open-cast'),
                tooltip: context.l10n.cast,
                iconSize: size * 0.5,
                icon: Icon(
                  casting ? Icons.cast_connected : Icons.cast,
                  color: casting ? CastingBadge.color : null,
                ),
                onPressed: () => unawaited(openCast(context, controller)),
              ),
            ),
          ),
          LayoutId(
            id: PlayerSlot.next,
            child: _SizedButton(
              builder: (size) => IconButton(
                tooltip: context.l10n.nextChapter,
                iconSize: size * 0.56,
                icon: const Icon(Icons.skip_next),
                onPressed: () => unawaited(controller.seekToNextChapter()),
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// The chapter number and book title on one line, the tappable chapter
  /// name (wrapped, up to three lines) and the seek bar.
  ///
  /// booksync (egg4): titles like `001 - Chapter 1 - A Day of Very Low
  /// Probabilty` used to show as one scrolling line, cut to the numbers.
  /// Now the number shares the small top line with the book title and
  /// the name gets the room; nothing scrolls.
  Widget _top(BuildContext context, ThemeData theme) {
    final controller = playerController;
    final chapter = ChapterTitle.parse(controller.chapterName);
    final dim = theme.colorScheme.onSurfaceVariant;
    return LayoutBuilder(
      builder: (context, box) {
        final k = box.maxWidth / PlayerLayout.base;
        final scale = MediaQuery.textScalerOf(context).scale(10) / 10;
        // Three lines leave the buttons their full size on larger screens
        // at normal text; small screens or large text get two.
        final nameLines = k >= 1.1 && scale <= 1.1 ? 3 : 2;
        return Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: EdgeInsets.symmetric(horizontal: 36 * k),
              child: MediaQuery.withClampedTextScaling(
                maxScaleFactor: 1.2,
                child: Text.rich(
                  key: const Key('book-line'),
                  TextSpan(
                    children: [
                      if (chapter.label != null) ...[
                        TextSpan(
                          text: chapter.label,
                          style: const TextStyle(fontWeight: FontWeight.w600),
                        ),
                        TextSpan(
                          text: '  ·  ',
                          style: TextStyle(color: dim),
                        ),
                      ],
                      TextSpan(
                        text: controller.bookTitle,
                        style: TextStyle(color: dim),
                      ),
                    ],
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.center,
                  style: theme.textTheme.labelSmall,
                ),
              ),
            ),
            // booksync: tap the chapter name for the chapter list.
            InkWell(
              key: const Key('open-chapters'),
              borderRadius: BorderRadius.circular(12),
              onTap: controller.chapters.isEmpty
                  ? null
                  : () => unawaited(openChapters(context, controller)),
              child: Padding(
                padding: EdgeInsets.symmetric(horizontal: 24 * k, vertical: 1),
                child: MediaQuery.withClampedTextScaling(
                  maxScaleFactor: 1.2,
                  child: FitText(
                    chapter.name,
                    key: const Key('chapter-name'),
                    maxLines: nameLines,
                    style: theme.textTheme.labelLarge!.copyWith(height: 1.15),
                  ),
                ),
              ),
            ),
            // booksync: drag within the chapter; times at the ends.
            Padding(
              padding: EdgeInsets.symmetric(horizontal: 12 * k),
              child: ChapterSeekBar(controller: controller),
            ),
          ],
        );
      },
    );
  }
}

/// booksync (te5y): the player's parts, for [PlayerLayout].
enum PlayerSlot { badge, top, back, play, forward, previous, cast, next }

/// booksync (te5y): places the player on the round screen. Sizes are dp on
/// the small round screen (192 dp across) and scale with the screen; the
/// text block takes what its text needs and the main row shrinks (to no
/// less than 48 dp) when large text leaves less room.
@visibleForTesting
class PlayerLayout extends MultiChildLayoutDelegate {
  static const double base = 192;

  /// Play button (a filled circle) and skip buttons, at most.
  static const double play = 64;
  static const double skip = 56;

  /// Chapter and Cast buttons along the bottom edge.
  static const double chapter = 50;
  static const double cast = 52;

  static const double minTarget = 48;

  @override
  void performLayout(Size size) {
    final side = min(size.width, size.height);
    final k = side / base;
    final origin = Offset((size.width - side) / 2, (size.height - side) / 2);
    final cx = size.width / 2;
    double y(double v) => origin.dy + v * k;

    // The badge: a line at the top edge, as wide as the circle is there.
    final badgeTop = y(9);
    final half = side / 2;
    final dy = half - 9 * k;
    final chord = 2 * sqrt(max(0, half * half - dy * dy)) - 8 * k;
    final badge = layoutChild(
      PlayerSlot.badge,
      BoxConstraints(maxWidth: max(0, chord)),
    );
    positionChild(PlayerSlot.badge, Offset(cx - badge.width / 2, badgeTop));

    final top = layoutChild(
      PlayerSlot.top,
      BoxConstraints.tightFor(width: side).copyWith(minHeight: 0),
    );
    final topY = y(22);
    positionChild(PlayerSlot.top, Offset(origin.dx, topY));
    final topEnd = topY + top.height + 2 * k;

    // Bottom edge: chapters at about 5 and 7 o'clock, Cast at 6.
    final chapterSize = max(minTarget, chapter * k);
    final castSize = max(minTarget, cast * k);
    final chapterCenterY = y(156);
    void place(PlayerSlot slot, double s, Offset center) {
      layoutChild(slot, BoxConstraints.tight(Size.square(s)));
      positionChild(slot, center - Offset(s / 2, s / 2));
    }

    place(
      PlayerSlot.previous,
      chapterSize,
      Offset(cx - 44 * k, chapterCenterY),
    );
    place(PlayerSlot.next, chapterSize, Offset(cx + 44 * k, chapterCenterY));
    place(PlayerSlot.cast, castSize, Offset(cx, y(176)));

    // The main row fills what is left between the two.
    final rowEnd = chapterCenterY - chapterSize / 2 + 4 * k;
    final room = rowEnd - topEnd;
    final playSize = room.clamp(minTarget, play * k);
    final mainY = topEnd + max(room, playSize) / 2;
    // Skips next to play, their whole square inside the circle (a smaller
    // one, down to 48 dp, when large text pushes the row down).
    final dyMain = (mainY - (origin.dy + half)).abs();
    bool fits(double s) {
      final reach = half * half - pow(dyMain + s / 2, 2);
      return reach > 0 && playSize / 2 + s <= sqrt(reach);
    }

    var skipSize = max(minTarget, min(skip * k, playSize));
    while (skipSize > minTarget && !fits(skipSize)) {
      skipSize = max(minTarget, skipSize - 1);
    }
    place(PlayerSlot.play, playSize, Offset(cx, mainY));
    final skipDx = playSize / 2 + skipSize / 2;
    place(PlayerSlot.back, skipSize, Offset(cx - skipDx, mainY));
    place(PlayerSlot.forward, skipSize, Offset(cx + skipDx, mainY));
  }

  @override
  bool shouldRelayout(PlayerLayout oldDelegate) => false;
}

/// A button that sizes its icon to the square [PlayerLayout] gives it.
class _SizedButton extends StatelessWidget {
  const _SizedButton({required this.builder});

  final Widget Function(double size) builder;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, box) => builder(box.biggest.shortestSide),
  );
}

/// Shows [child], or [PlayerAmbientView] while ambient (unbuilding [child]).
class AmbientPlayerGate extends StatelessWidget {
  const AmbientPlayerGate({
    required this.playerController,
    required this.child,
    super.key,
  });

  final AudioPlayerController playerController;
  final Widget child;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<bool>(
    valueListenable: AmbientModeListener.instance,
    builder: (context, ambient, child) => ambient
        ? PlayerAmbientView(playerController: playerController)
        : child!,
    child: child,
  );
}

/// The always-on player layout, shown in ambient mode on every player page.
class PlayerAmbientView extends StatelessWidget {
  const PlayerAmbientView({required this.playerController, super.key});

  final AudioPlayerController playerController;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final ambient = AmbientModeListener.instance;
    return ListenableBuilder(
      listenable: playerController,
      builder: (context, _) => !playerController.isLoaded
          ? const _Loading()
          // Redraw only on the system's (minutely) updates.
          : ValueListenableBuilder<int>(
              valueListenable: ambient.updates,
              builder: (context, tick, _) =>
                  _content(theme, tick, ambient.burnInProtection),
            ),
    );
  }

  // No buttons, minutes only, shifted per update when burn-in matters.
  Widget _content(ThemeData theme, int tick, bool burnIn) {
    final controller = playerController;
    final shift = burnIn ? Offset((tick % 3 - 1) * 4, (tick % 2) * 4) : null;
    final content = Column(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 35),
          // booksync: the titles scroll, so cap their growth; the room
          // goes to the buttons at the bottom of small round screens.
          child: MediaQuery.withClampedTextScaling(
            maxScaleFactor: 1.3,
            child: ScrollingText(
              text: controller.bookTitle,
              style: theme.textTheme.labelMedium!,
            ),
          ),
        ),
        // booksync (egg4): number and wrapped name, as on the player.
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 26),
          child: MediaQuery.withClampedTextScaling(
            maxScaleFactor: 1.3,
            child: ChapterTitleView(
              title: controller.chapterName,
              labelStyle: theme.textTheme.labelSmall,
              nameStyle: theme.textTheme.labelLarge,
            ),
          ),
        ),
        const SizedBox(height: 12),
        TimeLeftWidget(
          timeLeft: controller.timeLeft,
          seconds: false,
          style: theme.textTheme.labelSmall!,
        ),
      ],
    );
    return shift == null
        ? content
        : Transform.translate(offset: shift, child: content);
  }
}

class _Loading extends StatelessWidget {
  const _Loading();

  @override
  Widget build(BuildContext context) => Center(
    child: CircularProgressIndicator(semanticsLabel: context.l10n.loading),
  );
}

/// Rebuilds [builder] once a second while [playing] is true and the app is
/// on screen, and on every [changes] event (play, pause, seek, track
/// change). Paused or hidden, it draws nothing new. The streams are read
/// once, when the widget is first built.
@visibleForTesting
class PlaybackTicker extends StatefulWidget {
  const PlaybackTicker({
    required this.playing,
    required this.changes,
    required this.builder,
    this.period = const Duration(seconds: 1),
    super.key,
  });

  final Stream<bool> playing;
  final Stream<Object?> changes;
  final WidgetBuilder builder;
  final Duration period;

  @override
  State<PlaybackTicker> createState() => _PlaybackTickerState();
}

class _PlaybackTickerState extends State<PlaybackTicker> {
  final AppVisibility _visibility = AppVisibility.instance;
  late final StreamSubscription<bool> _playingSub;
  late final StreamSubscription<Object?> _changesSub;
  Timer? _timer;
  bool _playing = false;

  @override
  void initState() {
    super.initState();
    _visibility
      ..ensureInitialized()
      ..addListener(_update);
    _playingSub = widget.playing.listen((playing) {
      _playing = playing;
      _update();
    });
    _changesSub = widget.changes.listen(
      (_) => _refresh(),
      onError: (Object _) {},
    );
  }

  void _refresh() {
    if (mounted) setState(() {});
  }

  void _update() {
    if (_playing && _visibility.value) {
      _timer ??= Timer.periodic(widget.period, (_) => _refresh());
    } else {
      _timer?.cancel();
      _timer = null;
    }
    _refresh();
  }

  @override
  void dispose() {
    _visibility.removeListener(_update);
    _timer?.cancel();
    unawaited(_playingSub.cancel());
    unawaited(_changesSub.cancel());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.builder(context);
}

class _PlayPauseButton extends StatelessWidget {
  const _PlayPauseButton({required this.controller, required this.size});

  final AudioPlayerController controller;

  /// booksync (te5y): a filled circle this wide.
  final double size;

  @override
  Widget build(BuildContext context) {
    // booksync (te5y): casting, it shows and toggles the cast's state.
    if (controller.casting) {
      final status = CastSession.instance.status;
      return _build(context, busy: status.busy, playing: status.playing);
    }
    return ValueListenableBuilder<bool>(
      valueListenable: controller.starting,
      builder: (context, starting, _) => StreamBuilder<PlayerState>(
        stream: controller.player.playerStateStream,
        builder: (context, snapshot) {
          final state = snapshot.data;
          // Only the player's own state: playback stays controllable while
          // a download runs in the background. booksync (todo 2tb1): also
          // while a Play is starting, so the tap shows at once.
          final busy =
              starting ||
              state?.processingState == ProcessingState.loading ||
              state?.processingState == ProcessingState.buffering;
          return _build(context, busy: busy, playing: state?.playing ?? false);
        },
      ),
    );
  }

  Widget _build(
    BuildContext context, {
    required bool busy,
    required bool playing,
  }) {
    final colors = Theme.of(context).colorScheme;
    if (busy) {
      // Labeled, so a screen reader focused on the button doesn't
      // land on nothing while the audio loads.
      return SizedBox.square(
        dimension: size,
        child: Padding(
          padding: EdgeInsets.all(size * 0.22),
          child: CircularProgressIndicator(
            strokeWidth: 3,
            semanticsLabel: context.l10n.loading,
          ),
        ),
      );
    }
    return IconButton.filled(
      tooltip: playing ? context.l10n.pause : context.l10n.play,
      iconSize: size * 0.58,
      style: IconButton.styleFrom(
        fixedSize: Size.square(size),
        backgroundColor: colors.primary,
        foregroundColor: colors.onPrimary,
      ),
      icon: Icon(playing ? Icons.pause : Icons.play_arrow),
      onPressed: () => unawaited(togglePlayChecked(context, controller)),
    );
  }
}

/// booksync (te5y): the cast icon and the device's name where the
/// streaming badge sits ("Casting to `device`" for screen readers).
class CastingBadge extends StatelessWidget {
  const CastingBadge({required this.name, super.key});

  final String name;

  static const Color color = Colors.lightBlueAccent;

  @override
  Widget build(BuildContext context) {
    final style = Theme.of(
      context,
    ).textTheme.labelSmall!.copyWith(color: color, fontSize: 10);
    return Row(
      key: const Key('casting-badge'),
      mainAxisSize: MainAxisSize.min,
      children: [
        const Icon(Icons.cast_connected, size: 12, color: color),
        const SizedBox(width: 3),
        Flexible(
          child: Text(
            // The top edge is narrow: the icon says "casting", the text
            // names the device; screen readers hear "Casting to <name>".
            name,
            semanticsLabel: context.l10n.castingTo(name),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: style,
          ),
        ),
      ],
    );
  }
}

/// booksync (te5y): while shown (not ambient: the gate unbuilds it), lets
/// [CastSession] poll the cast's status.
class CastWatcher extends StatefulWidget {
  const CastWatcher({required this.child, super.key});

  final Widget child;

  @override
  State<CastWatcher> createState() => _CastWatcherState();
}

class _CastWatcherState extends State<CastWatcher> {
  @override
  void initState() {
    super.initState();
    AppVisibility.instance.ensureInitialized();
    CastSession.instance.watch();
  }

  @override
  void dispose() {
    CastSession.instance.unwatch();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

/// booksync: "Streaming" plus the transport, while the current track
/// streams from the server; nothing while it plays a local file.
class StreamingBadge extends StatelessWidget {
  const StreamingBadge({required this.controller, super.key});

  final AudioPlayerController controller;

  static IconData iconFor(Transport t) => switch (t) {
    Transport.wifi => Icons.wifi,
    Transport.cellular => Icons.signal_cellular_alt,
    Transport.bluetooth => Icons.bluetooth,
    Transport.other => Icons.cloud_outlined,
    Transport.none => Icons.cloud_off,
  };

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<Transport?>(
    valueListenable: controller.streamingVia,
    builder: (context, via, _) {
      if (via == null) return const SizedBox.shrink();
      const color = Colors.amber;
      final style = Theme.of(
        context,
      ).textTheme.labelSmall!.copyWith(color: color, fontSize: 10);
      return Semantics(
        label: 'Streaming over ${via.label}',
        excludeSemantics: true,
        child: Row(
          key: const Key('streaming-badge'),
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(iconFor(via), size: 12, color: color),
            const SizedBox(width: 3),
            Text('Stream ${via.label}', style: style),
          ],
        ),
      );
    },
  );
}

/// booksync (todo vyae): the connected Bluetooth headphones' battery, a
/// headphones icon and "72%" (red at 20% or less). Nothing without
/// headphones or when they don't report a level.
class HeadsetBadge extends StatefulWidget {
  const HeadsetBadge({super.key});

  static const Color color = Colors.white70;
  static const lowColor = Color(0xFFFF6E6E);

  @override
  State<HeadsetBadge> createState() => _HeadsetBadgeState();
}

class _HeadsetBadgeState extends State<HeadsetBadge> {
  StreamSubscription<HeadsetBattery?>? _sub;
  HeadsetBattery? _now = Headset.last;

  @override
  void initState() {
    super.initState();
    _sub = Headset.battery.listen((b) {
      if (mounted && b != _now) setState(() => _now = b);
    });
  }

  @override
  void dispose() {
    unawaited(_sub?.cancel());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final level = _now?.level;
    if (level == null) return const SizedBox.shrink();
    final color = level <= HeadsetBattery.low
        ? HeadsetBadge.lowColor
        : HeadsetBadge.color;
    final style = Theme.of(
      context,
    ).textTheme.labelSmall!.copyWith(color: color, fontSize: 10);
    return Semantics(
      label: '${_now!.name} battery $level percent',
      excludeSemantics: true,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 3),
        child: Row(
          key: const Key('headset-badge'),
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.headphones, size: 12, color: color),
            const SizedBox(width: 2),
            Text('$level%', style: style),
          ],
        ),
      ),
    );
  }
}

/// booksync: a replay / forward arrow with the skip size inside it.
class SkipIcon extends StatelessWidget {
  const SkipIcon({
    required this.seconds,
    required this.forward,
    this.size = 28,
    super.key,
  });

  final int seconds;
  final bool forward;

  /// booksync (te5y): the arrow's size; the label scales with it.
  final double size;

  @override
  Widget build(BuildContext context) {
    final label = seconds < 60 ? '$seconds' : skipLabel(seconds);
    return SizedBox.square(
      dimension: size,
      child: Stack(
        alignment: Alignment.center,
        children: [
          Transform.flip(
            flipX: forward,
            child: Icon(Icons.replay_rounded, size: size),
          ),
          Padding(
            padding: EdgeInsets.only(top: size * 3 / 28),
            child: Text(
              label,
              style: TextStyle(
                fontSize: size * 8 / 28,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
