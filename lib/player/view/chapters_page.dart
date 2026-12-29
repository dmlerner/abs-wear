// booksync fork: the book's chapters; a tap jumps to one.
import 'dart:async';

import 'package:abs_wear/app/view/crown_scrollbar.dart';
import 'package:abs_wear/app/view/round_title.dart';
import 'package:abs_wear/player/components/chapter_title.dart';
import 'package:abs_wear/player/darts/audio_player.dart';
import 'package:abs_wear/player/darts/player_prefs.dart';
import 'package:flutter/material.dart';

/// Opens [ChaptersPage] for [controller]'s book.
Future<void> openChapters(
  BuildContext context,
  AudioPlayerController controller,
) => Navigator.of(context).push(
  MaterialPageRoute<void>(builder: (_) => ChaptersPage(controller: controller)),
);

/// Crown-scrollable list of chapters, opened at the current one. A tap
/// seeks to the chapter's start and goes back to the player.
class ChaptersPage extends StatefulWidget {
  const ChaptersPage({required this.controller, super.key});

  final AudioPlayerController controller;

  /// Row height, so the list can open scrolled to the current chapter.
  static const double rowHeight = 64;

  @override
  State<ChaptersPage> createState() => _ChaptersPageState();
}

class _ChaptersPageState extends State<ChaptersPage> {
  late final int _current = widget.controller.chapterIndexAt(
    widget.controller.bookPosition,
  );
  ScrollController? _scrollOrNull;

  ScrollController get _scroll => _scrollOrNull!;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Opens with the current chapter in the middle of the screen (the list
    // clamps the offset at its ends).
    _scrollOrNull ??= ScrollController(
      initialScrollOffset: _current < 0
          ? 0
          : (_listPadding +
                    (_current + 1.5) * ChaptersPage.rowHeight -
                    MediaQuery.sizeOf(context).height / 2)
                .clamp(0, double.infinity),
    );
  }

  static const double _listPadding = 40;

  @override
  void dispose() {
    _scrollOrNull?.dispose();
    super.dispose();
  }

  Future<void> _jump(BookChapter chapter) async {
    Navigator.of(context).pop();
    await widget.controller.jumpTo(chapter.start);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final chapters = widget.controller.chapters;
    return CrownScrollbar(
      controller: _scroll,
      child: Scaffold(
        body: chapters.isEmpty
            ? const Center(child: Text('No chapters'))
            : ListView.builder(
                controller: _scroll,
                padding: const EdgeInsets.symmetric(vertical: _listPadding),
                itemCount: chapters.length + 1,
                itemBuilder: (context, i) {
                  if (i == 0) {
                    return const SizedBox(
                      height: ChaptersPage.rowHeight,
                      child: Center(child: RoundTitle('Chapters')),
                    );
                  }
                  final index = i - 1;
                  final c = chapters[index];
                  final current = index == _current;
                  final title = ChapterTitle.parse(c.title);
                  // The theme's primary is near white, like the text: mark
                  // the current chapter with a filled row and bold title.
                  final weight = current ? FontWeight.bold : null;
                  return Container(
                    height: ChaptersPage.rowHeight,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 2,
                    ),
                    child: Material(
                      key: current ? const Key('current-chapter') : null,
                      color: current ? Colors.white12 : Colors.transparent,
                      borderRadius: BorderRadius.circular(16),
                      child: InkWell(
                        key: Key('chapter-$index'),
                        borderRadius: BorderRadius.circular(16),
                        onTap: () => unawaited(_jump(c)),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 14),
                          // egg4: the name on up to two lines, then the
                          // number (without the track prefix) and times.
                          child: Column(
                            mainAxisAlignment: MainAxisAlignment.center,
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Flexible(
                                child: Text(
                                  title.name.isEmpty
                                      ? 'Chapter ${index + 1}'
                                      : title.name,
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: theme.textTheme.labelMedium!.copyWith(
                                    fontWeight: weight,
                                    height: 1.15,
                                  ),
                                ),
                              ),
                              Text(
                                [
                                  ?title.label,
                                  shortTime(c.start),
                                  shortTime(c.end - c.start),
                                ].join('  ·  '),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.labelSmall!.copyWith(
                                  fontSize: 10,
                                  color: theme.colorScheme.onSurfaceVariant,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  );
                },
              ),
      ),
    );
  }
}
