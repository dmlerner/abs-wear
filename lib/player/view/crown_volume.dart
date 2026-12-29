import 'dart:async';
import 'dart:math' as math;

import 'package:abs_wear/app/view/crown_scrollbar.dart';
import 'package:abs_wear/l10n/l10n.dart';
import 'package:abs_wear/player/volume.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// booksync: while set, crown turns on the player go here instead of the
/// volume (the chapter seek bar's crown-scrub mode, entered with a long
/// press on the bar). Null, the default, keeps the crown on volume.
ValueChanged<bool>? crownScrub;

/// booksync (todo te5y): a volume the crown steps in place of the watch's
/// while [active] (the cast device's, while casting).
abstract interface class RemoteVolume {
  bool get active;

  /// The last known level (0..1), or null.
  double? get level;

  /// Steps the level by [steps]; the new level, or null if unknown.
  Future<double?> step(int steps);
}

/// Crown turns step the volume and briefly show it; swipes still page.
///
/// One system volume step per [crownEventsPerStep] crown events in the same
/// direction (the Pixel Watch crown sends many small events per turn), with a
/// haptic tick on each step. Reversing, or pausing for [shownFor], starts
/// the count over.
class CrownVolume extends StatefulWidget {
  const CrownVolume({
    required this.controller,
    required this.child,
    this.remote,
    super.key,
  });

  /// How long the level stays on screen after the last crown event; also
  /// how long a pause ends a run.
  static const shownFor = Duration(milliseconds: 1500);

  /// Shown in the round scrollbar; the crown does not move it.
  final ScrollController controller;
  final Widget child;

  /// booksync (te5y): while active, the crown steps this instead (same
  /// runs, steps and ticks).
  final RemoteVolume? remote;

  @override
  State<CrownVolume> createState() => _CrownVolumeState();
}

class _CrownVolumeState extends State<CrownVolume> {
  final _level = ValueNotifier<double>(0);
  final _visible = ValueNotifier<bool>(false);
  Future<void> _pending = Future.value();
  Timer? _hide;

  /// Direction and length of the current run of crown events.
  bool? _clockwise;
  int _count = 0;

  /// booksync (wy32): all events in this run, dead zone included.
  int _runLength = 0;

  /// Whether this run already asked for the level to show.
  bool _shown = false;

  /// Level last shown, so a step that hit 0 or max doesn't tick.
  MediaVolume? _last;

  /// booksync (te5y): [_last] for [CrownVolume.remote].
  double? _lastRemote;

  @override
  void initState() {
    super.initState();
    unawaited(loadCrownEventsPerStep());
  }

  @override
  void dispose() {
    _hide?.cancel();
    _level.dispose();
    _visible.dispose();
    super.dispose();
  }

  void _onTurn(bool clockwise) {
    if (!_onTop) return;
    final scrub = crownScrub;
    if (scrub != null) {
      _hide?.cancel();
      _endRun();
      return scrub(clockwise);
    }
    // booksync (wy32): off by default; big turn ignores a run's first
    // crownBigTurnDeadZone events.
    final mode = crownVolumeMode.value;
    if (mode == CrownVolumeMode.off) return;
    if (_clockwise != clockwise) {
      _clockwise = clockwise;
      _count = 0;
      _runLength = 0;
    }
    _runLength++;
    _hide?.cancel();
    _hide = Timer(CrownVolume.shownFor, _endRun);
    if (mode == CrownVolumeMode.bigTurn && _runLength <= crownBigTurnDeadZone) {
      // Show the level from halfway in, so a deliberate turn sees it
      // coming and a brush of the crown shows nothing.
      if (!_shown && _runLength > crownBigTurnDeadZone ~/ 2) {
        _shown = true;
        _pending = _pending.then((_) => _apply(0));
      }
      return;
    }
    _count++;
    final step = _count >= crownEventsPerStep.value;
    if (step) _count = 0;
    if (!step && _shown) return;
    _shown = true;
    final steps = step ? (clockwise ? 1 : -1) : 0;
    // One at a time, in order.
    _pending = _pending.then((_) => _apply(steps));
  }

  void _endRun() {
    _clockwise = null;
    _count = 0;
    _runLength = 0;
    _shown = false;
    _last = null;
    _lastRemote = null;
    if (mounted) _visible.value = false;
  }

  /// Steps the volume by [steps] (0: only reads it) and shows the level.
  Future<void> _apply(int steps) async {
    if (!_onTop) return;
    final remote = widget.remote;
    if (remote != null && remote.active) {
      return await _applyRemote(remote, steps);
    }
    final MediaVolume volume;
    try {
      volume = steps == 0
          ? await getMediaVolume()
          : await stepMediaVolume(steps);
    } on Exception {
      return;
    }
    if (!mounted) return;
    if (steps != 0 && volume != _last) {
      unawaited(HapticFeedback.selectionClick());
    }
    _last = volume;
    _level.value = volume.level;
    // A run that ended while this was in flight stays hidden.
    if (_shown) _visible.value = true;
  }

  /// booksync (te5y): [_apply] for the cast device's volume.
  Future<void> _applyRemote(RemoteVolume remote, int steps) async {
    final level = steps == 0 ? remote.level : await remote.step(steps);
    if (level == null || !mounted) return;
    if (steps != 0 && level != _lastRemote) {
      unawaited(HapticFeedback.selectionClick());
    }
    _lastRemote = level;
    _level.value = level;
    if (_shown) _visible.value = true;
  }

  bool get _onTop => mounted && (ModalRoute.of(context)?.isCurrent ?? true);

  @override
  Widget build(BuildContext context) {
    return CrownScrollbar(
      controller: widget.controller,
      onTurn: _onTurn,
      child: Stack(
        children: [
          widget.child,
          Positioned.fill(
            child: IgnorePointer(
              child: ListenableBuilder(
                listenable: Listenable.merge([_level, _visible]),
                builder: (context, _) => AnimatedOpacity(
                  opacity: _visible.value ? 1 : 0,
                  duration: const Duration(milliseconds: 150),
                  child: VolumeIndicator(level: _level.value),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Volume [level] as a left-edge arc on the round screen plus a percentage.
class VolumeIndicator extends StatelessWidget {
  const VolumeIndicator({required this.level, super.key});

  final double level;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final percent = (level * 100).round();
    return CustomPaint(
      painter: _VolumeArcPainter(
        level: level,
        track: theme.highlightColor,
        fill: theme.colorScheme.primary,
      ),
      child: Align(
        alignment: const Alignment(0, -0.7),
        child: Semantics(
          liveRegion: true,
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: theme.colorScheme.surfaceContainerHigh,
              borderRadius: BorderRadius.circular(16),
            ),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(volumeIcon(level), size: 16),
                  const SizedBox(width: 4),
                  Text(
                    '$percent%',
                    style: theme.textTheme.labelSmall,
                    semanticsLabel: context.l10n.volumeLevel(percent),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _VolumeArcPainter extends CustomPainter {
  _VolumeArcPainter({
    required this.level,
    required this.track,
    required this.fill,
  });

  // 7 o'clock, sweeping up to 11 o'clock.
  static const double _start = math.pi * 2 / 3;
  static const double _sweep = math.pi * 2 / 3;
  static const double _width = 4;
  static const double _padding = 1;

  final double level;
  final Color track;
  final Color fill;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Rect.fromCenter(
      center: size.center(Offset.zero),
      width: size.width - _padding * 2 - _width,
      height: size.height - _padding * 2 - _width,
    );
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = _width
      ..strokeCap = StrokeCap.round;
    canvas.drawArc(rect, _start, _sweep, false, paint..color = track);
    if (level > 0) {
      canvas.drawArc(rect, _start, _sweep * level, false, paint..color = fill);
    }
  }

  @override
  bool shouldRepaint(_VolumeArcPainter old) =>
      old.level != level || old.track != track || old.fill != fill;
}
