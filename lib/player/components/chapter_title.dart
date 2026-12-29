// booksync fork (todo egg4): chapter titles split into a short label
// ("Chapter 86d") and the name, so the name is what shows, wrapped onto
// a few lines instead of a one-line strip that scrolls.
import 'dart:math';

import 'package:flutter/material.dart';

/// A chapter title split into [label] (the number part, or null) and
/// [name] (the rest, never empty unless the title is).
///
/// `001 - Chapter 1 - A Day of Very Low Probabilty` (HPMOR's titles: a
/// track number, the chapter number, the name) gives label `Chapter 1`
/// and name `A Day of Very Low Probabilty`.
@immutable
class ChapterTitle {
  const ChapterTitle(this.label, this.name);

  factory ChapterTitle.parse(String title) {
    var rest = title.trim();
    // A leading track number ("001 - ", "12. "), when more follows.
    String? track;
    final t = _track.firstMatch(rest);
    if (t != null) {
      track = t.group(1);
      rest = rest.substring(t.end);
    }
    final m = _label.firstMatch(rest);
    if (m != null) return ChapterTitle(m.group(1)!.trim(), m.group(2)!.trim());
    // Nothing after the number ("Chapter 5"): the whole thing is the name.
    if (track == null) return ChapterTitle(null, rest);
    return ChapterTitle(_number(track), rest);
  }

  final String? label;
  final String name;

  static final _track = RegExp(r'^(\d+)\s*[-–—.:)]\s+(?=\S)');

  /// "Chapter 1", "Chapters 2 & 3", "Ch. 86d", "Part IV", then a
  /// separator and the name.
  static final _label = RegExp(
    r'^((?:chapters?|ch\.?|chap\.?|part|book|episode|ep\.?|section)\s+'
    r'(?:\d+[a-z]{0,2}|[ivxlcdm]+)'
    r'(?:\s*(?:&|and|,|to)\s*(?:\d+[a-z]{0,2}|[ivxlcdm]+))*)'
    r'\s*[-–—:.]\s*(\S.*)$',
    caseSensitive: false,
  );

  static String _number(String digits) =>
      digits.replaceFirst(RegExp('^0+(?=.)'), '');

  @override
  bool operator ==(Object other) =>
      other is ChapterTitle && other.label == label && other.name == name;

  @override
  int get hashCode => Object.hash(label, name);

  @override
  String toString() => 'ChapterTitle($label, $name)';
}

/// [text] on up to [maxLines] centered lines in [style], shrunk a step at a
/// time (down to [minScale] of its size) when it would need more lines,
/// and only then cut with an ellipsis. Never scrolls.
class FitText extends StatelessWidget {
  const FitText(
    this.text, {
    required this.style,
    required this.maxLines,
    this.minScale = 0.8,
    super.key,
  });

  final String text;
  final TextStyle style;
  final int maxLines;
  final double minScale;

  @override
  Widget build(BuildContext context) {
    final scaler = MediaQuery.textScalerOf(context);
    final direction = Directionality.of(context);
    return LayoutBuilder(
      builder: (context, box) {
        final base = style.fontSize ?? 14;
        var size = base;
        if (box.maxWidth.isFinite) {
          while (size > base * minScale) {
            final painter = TextPainter(
              text: TextSpan(
                text: text,
                style: style.copyWith(fontSize: size),
              ),
              textDirection: direction,
              textScaler: scaler,
              maxLines: maxLines,
            )..layout(maxWidth: box.maxWidth);
            final fits = !painter.didExceedMaxLines;
            painter.dispose();
            if (fits) break;
            size = max(base * minScale, size - 1);
          }
        }
        return Text(
          text,
          maxLines: maxLines,
          overflow: TextOverflow.ellipsis,
          textAlign: TextAlign.center,
          style: style.copyWith(fontSize: size),
        );
      },
    );
  }
}

/// The current chapter for the player: its [ChapterTitle.label] on a small
/// dim line, then the name on up to [maxLines] centered lines ([FitText]).
/// Nothing scrolls or moves.
class ChapterTitleView extends StatelessWidget {
  const ChapterTitleView({
    required this.title,
    this.maxLines = 3,
    this.nameStyle,
    this.labelStyle,
    super.key,
  });

  final String title;
  final int maxLines;
  final TextStyle? nameStyle;
  final TextStyle? labelStyle;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final parsed = ChapterTitle.parse(title);
    final label = parsed.label;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (label != null)
          Text(
            label,
            key: const Key('chapter-label'),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            textAlign: TextAlign.center,
            style: (labelStyle ?? theme.textTheme.labelSmall!).copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        FitText(
          parsed.name,
          key: const Key('chapter-name'),
          maxLines: maxLines,
          style: nameStyle ?? theme.textTheme.labelLarge!,
        ),
      ],
    );
  }
}
