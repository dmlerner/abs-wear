// booksync fork: a seek bar over the current chapter.
import 'dart:async';

import 'package:abs_wear/l10n/l10n.dart';
import 'package:abs_wear/player/darts/audio_player.dart';
import 'package:abs_wear/player/darts/booksync.dart';
import 'package:abs_wear/player/darts/player_prefs.dart';
import 'package:abs_wear/player/view/crown_volume.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// The current chapter as a bar, with elapsed and remaining time at its ends.
///
/// Drag sideways to pick a spot; the player seeks when the finger lifts.
/// There is no tap-to-seek, so a tap or an upward swipe (to the Controls
/// page) that starts on the bar never moves the position. While dragging,
/// the chapter's range is frozen and the labels show the target.
///
/// Crown-scrub mode (optional; the crown stays on volume otherwise): a long
/// press on the bar points the crown at the chapter. Each crown event moves
/// the target by [scrubStep] of the chapter, the player seeks [scrubSettle]
/// after the last turn, and [scrubIdle] without a turn, another long press,
/// a tap on the bar, a drag or paging away hands the crown back to the
/// volume. A ring round the thumb shows the mode.
class ChapterSeekBar extends StatefulWidget {
  const ChapterSeekBar({required this.controller, super.key});

  final AudioPlayerController controller;

  /// Height of the touch area (the drawn bar is thinner).
  static const double height = 20;

  /// Width of each time at the ends of the bar ("-1:02:03" fits at 11 px).
  static const double labelWidth = 40;

  /// Seconds one crown event moves while scrubbing: 1/200 of the chapter
  /// (a flick, ~15-20 events, is ~8%), at least 1 s and at most 15 s.
  static double scrubStep(double chapterLength) =>
      (chapterLength / 200).clamp(1.0, 15.0);

  /// Pause after the last crown turn before the player seeks.
  static const scrubSettle = Duration(milliseconds: 800);

  /// Pause after which the crown goes back to volume.
  static const scrubIdle = Duration(seconds: 6);

  /// Crown events per haptic tick while scrubbing.
  static const scrubEventsPerTick = 5;

  @override
  State<ChapterSeekBar> createState() => _ChapterSeekBarState();
}

class _ChapterSeekBarState extends State<ChapterSeekBar> {
  /// Book time under the finger while dragging.
  double? _drag;

  /// The chapter's range when the drag started.
  (double, double)? _dragSpan;

  /// Sideways travel of this drag; a touch that barely moves (a tap, or the
  /// start of an upward swipe) seeks nowhere.
  double _travel = 0;
  static const _minTravel = 6;

  AudioPlayerController get _c => widget.controller;

  /// Crown-scrub mode is on.
  bool _scrubbing = false;

  /// Book time the crown has moved to, not sought yet.
  double? _scrub;

  /// The chapter's range while [_scrub] is pending.
  (double, double)? _scrubSpan;
  int _scrubEvents = 0;
  Timer? _settle;
  Timer? _idle;

  /// The bar, for the area where Wear's swipe-back must not start.
  final GlobalKey _barKey = GlobalKey();
  ScrollPosition? _scroll;
  bool _reported = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // The player pages scroll vertically: keep the area under the bar.
    final scroll = Scrollable.maybeOf(context)?.position;
    if (scroll != _scroll) {
      _scroll?.removeListener(_onScroll);
      _scroll = scroll?..addListener(_onScroll);
    }
  }

  @override
  void dispose() {
    _scroll?.removeListener(_onScroll);
    if (_reported) unawaited(BookSyncPlatform.setNoSwipeBack(null));
    _settle?.cancel();
    _idle?.cancel();
    if (crownScrub == _onCrown) crownScrub = null;
    super.dispose();
  }

  void _onScroll() {
    // Paging to Controls (or back) hands the crown back to the volume.
    // After the frame: a scroll can notify during layout.
    if (_scrubbing) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _stopScrub();
      });
    }
    _report();
  }

  void _toggleScrub() => _scrubbing ? _stopScrub() : _startScrub();

  void _startScrub() {
    crownScrub = _onCrown;
    _idle?.cancel();
    _idle = Timer(ChapterSeekBar.scrubIdle, _stopScrub);
    unawaited(HapticFeedback.mediumImpact());
    setState(() => _scrubbing = true);
  }

  /// Seeks to any pending target and gives the crown back to the volume.
  void _stopScrub({bool seek = true}) {
    _settle?.cancel();
    _idle?.cancel();
    if (crownScrub == _onCrown) crownScrub = null;
    if (!_scrubbing) return;
    if (seek) _commitScrub();
    _scrubbing = false;
    _scrub = null;
    _scrubSpan = null;
    if (!mounted) return;
    unawaited(HapticFeedback.mediumImpact());
    setState(() {});
  }

  void _onCrown(bool clockwise) {
    if (!mounted || !_scrubbing) return;
    final span = _scrubSpan ??= _c.chapterSpan;
    final (start, end) = span;
    final step = ChapterSeekBar.scrubStep(end - start);
    final from = _scrub ?? _c.bookPosition;
    final to = (from + (clockwise ? step : -step)).clamp(start, end);
    if (++_scrubEvents % ChapterSeekBar.scrubEventsPerTick == 0) {
      unawaited(HapticFeedback.selectionClick());
    }
    _settle?.cancel();
    _settle = Timer(ChapterSeekBar.scrubSettle, _commitScrub);
    _idle?.cancel();
    _idle = Timer(ChapterSeekBar.scrubIdle, _stopScrub);
    setState(() => _scrub = to);
  }

  void _commitScrub() {
    _settle?.cancel();
    final target = _scrub;
    _scrub = null;
    // The next turn starts from the chapter playing then.
    _scrubSpan = null;
    _scrubEvents = 0;
    if (mounted) setState(() {});
    if (target != null) unawaited(_c.jumpTo(target));
  }

  /// Tells the platform where the bar is while its page is on top, so a
  /// rightward drag seeks instead of starting the system swipe-back.
  void _report() {
    if (!mounted) return;
    final box = _barKey.currentContext?.findRenderObject() as RenderBox?;
    Rect? rect;
    if (ModalRoute.isCurrentOf(context) ?? true) {
      if (box != null && box.attached && box.hasSize) {
        // A finger's slack around the 20 px bar.
        final r = (box.localToGlobal(Offset.zero) & box.size).inflate(8);
        final dpr = MediaQuery.devicePixelRatioOf(context);
        rect = Rect.fromLTRB(
          r.left * dpr,
          r.top * dpr,
          r.right * dpr,
          r.bottom * dpr,
        );
      }
    }
    _reported = rect != null;
    unawaited(BookSyncPlatform.setNoSwipeBack(rect));
  }

  double _timeAt(double x, double width, (double, double) span) {
    final (start, end) = span;
    final f = width <= 0 ? 0.0 : (x / width).clamp(0.0, 1.0);
    return start + (end - start) * f;
  }

  void _start(DragStartDetails d, double width) {
    // A drag replaces any crown target.
    _stopScrub(seek: false);
    final span = _c.chapterSpan;
    _travel = 0;
    setState(() {
      _dragSpan = span;
      _drag = _timeAt(d.localPosition.dx, width, span);
    });
  }

  void _update(DragUpdateDetails d, double width) {
    final span = _dragSpan;
    if (span == null) return;
    _travel += d.delta.dx.abs();
    setState(() => _drag = _timeAt(d.localPosition.dx, width, span));
  }

  void _end() {
    final target = _drag;
    setState(() {
      _drag = null;
      _dragSpan = null;
    });
    if (target != null && _travel >= _minTravel) unawaited(_c.jumpTo(target));
  }

  void _cancel() => setState(() {
    _drag = null;
    _dragSpan = null;
  });

  @override
  Widget build(BuildContext context) {
    // Depend on the route, so a page pushed on top (or popped) reports again.
    ModalRoute.isCurrentOf(context);
    WidgetsBinding.instance.addPostFrameCallback((_) => _report());
    final theme = Theme.of(context);
    final span = _dragSpan ?? _scrubSpan ?? _c.chapterSpan;
    final (start, end) = span;
    final length = end - start;
    final pos = _drag ?? _scrub ?? _c.bookPosition;
    final fraction = length <= 0
        ? 0.0
        : ((pos - start) / length).clamp(0.0, 1.0);
    final elapsed = (pos - start).clamp(0.0, length <= 0 ? 0.0 : length);
    final speed = _c.speed <= 0 ? 1.0 : _c.speed;
    final remaining = (end - pos).clamp(0.0, double.infinity) / speed;
    final dragging = _drag != null;
    final labelStyle = theme.textTheme.labelSmall!.copyWith(
      fontSize: 11,
      color: dragging || _scrubbing ? theme.colorScheme.primary : null,
      fontFeatures: const [FontFeature.tabularFigures()],
    );
    final skip = PlayerPrefs.instance.skipSeconds.value.toDouble();
    final l10n = context.l10n;
    final left = Duration(seconds: remaining.floor());
    final spokenElapsed = l10n.spokenDuration(
      Duration(seconds: elapsed.floor()),
    );
    // Times at the bar's ends, on its line: a second row of labels pushed the
    // skip buttons off small round screens at large text sizes. Fixed widths
    // keep the bar steady; large text shrinks the times instead.
    Widget time(String text, Key key, String spoken, Alignment align) =>
        SizedBox(
          width: ChapterSeekBar.labelWidth,
          height: ChapterSeekBar.height,
          child: FittedBox(
            fit: BoxFit.scaleDown,
            alignment: align,
            child: Text(
              text,
              key: key,
              style: labelStyle,
              semanticsLabel: spoken,
            ),
          ),
        );
    return Row(
      children: [
        time(
          shortTime(elapsed),
          const Key('chapter-elapsed'),
          '$spokenElapsed into chapter',
          Alignment.centerRight,
        ),
        const SizedBox(width: 4),
        Expanded(
          child: Semantics(
            slider: true,
            label: 'Chapter position',
            value: '${shortTime(elapsed)} of ${shortTime(length)}',
            increasedValue: shortTime((elapsed + skip).clamp(0, length)),
            decreasedValue: shortTime((elapsed - skip).clamp(0, length)),
            hint: _scrubbing ? 'Crown seeks in chapter' : null,
            onIncrease: () => unawaited(_c.seekRelative(skip)),
            onDecrease: () => unawaited(_c.seekRelative(-skip)),
            child: LayoutBuilder(
              builder: (context, box) {
                final width = box.maxWidth;
                return GestureDetector(
                  key: const Key('chapter-seek-bar'),
                  behavior: HitTestBehavior.opaque,
                  // The Semantics slider above is the accessible control
                  // (increase/decrease); a screen reader keeps the crown,
                  // and a long-press action would make this 20 px bar a
                  // too-small tap target.
                  excludeFromSemantics: true,
                  onHorizontalDragStart: (d) => _start(d, width),
                  onHorizontalDragUpdate: (d) => _update(d, width),
                  onHorizontalDragEnd: (_) => _end(),
                  onHorizontalDragCancel: _cancel,
                  onLongPress: _toggleScrub,
                  // Only while scrubbing: a tap otherwise does nothing.
                  onTap: _scrubbing ? _stopScrub : null,
                  child: SizedBox(
                    key: _barKey,
                    height: ChapterSeekBar.height,
                    width: width,
                    child: CustomPaint(
                      painter: _BarPainter(
                        fraction: fraction,
                        dragging: dragging || _scrubbing,
                        scrubbing: _scrubbing,
                        // The theme's surface containers are its background
                        // colour.
                        track: Colors.white24,
                        fill: theme.colorScheme.primary,
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
        ),
        const SizedBox(width: 4),
        time(
          '-${shortTime(remaining)}',
          const Key('chapter-remaining'),
          l10n.timeLeftLabel(l10n.spokenDuration(left)),
          Alignment.centerLeft,
        ),
      ],
    );
  }
}

class _BarPainter extends CustomPainter {
  _BarPainter({
    required this.fraction,
    required this.dragging,
    required this.scrubbing,
    required this.track,
    required this.fill,
  });

  final double fraction;
  final bool dragging;
  final bool scrubbing;
  final Color track;
  final Color fill;

  @override
  void paint(Canvas canvas, Size size) {
    final thumb = dragging ? 9.0 : 6.0;
    final y = size.height / 2;
    final left = thumb;
    final right = size.width - thumb;
    final x = left + (right - left) * fraction;
    final line = Paint()
      ..strokeWidth = dragging ? 6 : 4
      ..strokeCap = StrokeCap.round;
    canvas
      ..drawLine(Offset(left, y), Offset(right, y), line..color = track)
      ..drawLine(Offset(left, y), Offset(x, y), line..color = fill)
      ..drawCircle(Offset(x, y), thumb, Paint()..color = fill);
    if (scrubbing) {
      // Crown-scrub mode: a ring round the thumb.
      canvas.drawCircle(
        Offset(x, y),
        thumb + 3,
        Paint()
          ..color = fill
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.5,
      );
    }
  }

  @override
  bool shouldRepaint(_BarPainter old) =>
      old.fraction != fraction ||
      old.dragging != dragging ||
      old.scrubbing != scrubbing ||
      old.track != track ||
      old.fill != fill;
}
