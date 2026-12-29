// booksync fork (todo 1pbf): chapter seek bar, skip sizes, chapter list.
import 'package:abs_wear/player/darts/audio_player.dart';
import 'package:abs_wear/player/darts/player_prefs.dart';
import 'package:abs_wear/player/view/chapter_seek_bar.dart';
import 'package:abs_wear/player/view/chapters_page.dart';
import 'package:abs_wear/player/view/player_view.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/helpers.dart';

/// Records user seeks instead of scheduling a server post.
class _Recorder extends AudioPlayerController {
  final jumps = <double>[];
  final skips = <double>[];

  @override
  Future<void> jumpTo(double time) {
    jumps.add(time);
    return seekToBookTime(time);
  }

  @override
  Future<void> seekRelative(double seconds) {
    skips.add(seconds);
    return seekToBookTime(bookPosition + seconds);
  }
}

void main() {
  const chapters = [
    BookChapter(start: 0, end: 100, title: 'One'),
    BookChapter(start: 100, end: 400, title: 'Two'),
    BookChapter(start: 400, end: 1000, title: 'Three'),
  ];

  late _Recorder c;

  setUp(() async {
    PlayerPrefs.instance.reset();
    c = _Recorder()
      ..isLoaded = true
      ..bookTitle = 'Book'
      ..duration = 1000
      ..chapters = chapters;
    await c.seekToBookTime(160); // 60 s into Two (300 s long)
  });

  tearDown(PlayerPrefs.instance.reset);

  test('chapterSpan is the current chapter, or the book without any', () {
    expect(c.chapterSpan, (100.0, 400.0));
    final none = AudioPlayerController()..duration = 50;
    expect(none.chapterSpan, (0.0, 50.0));
  });

  test('labels', () {
    expect(skipLabel(30), '30s');
    expect(skipLabel(300), '5m');
    expect(skipSpoken(60), '1 minute');
    expect(shortTime(65), '1:05');
    expect(shortTime(3723), '1:02:03');
  });

  Future<void> pumpBar(WidgetTester tester) => tester.pumpApp(
    Scaffold(
      body: Center(
        child: SizedBox(width: 200, child: ChapterSeekBar(controller: c)),
      ),
    ),
  );

  testWidgets('shows chapter elapsed and remaining', (tester) async {
    await pumpBar(tester);
    expect(find.text('1:00'), findsOneWidget);
    expect(find.text('-4:00'), findsOneWidget);
  });

  testWidgets('a drag previews, then seeks on release', (tester) async {
    await pumpBar(tester);
    final bar = find.byKey(const Key('chapter-seek-bar'));
    final rect = tester.getRect(bar);
    final gesture = await tester.startGesture(
      rect.centerLeft + const Offset(20, 0),
    );
    await gesture.moveTo(rect.center + const Offset(-10, 0));
    await gesture.moveTo(rect.center);
    await tester.pump();
    // Half way through Two: 150 s in, 150 s left; nothing sought yet.
    expect(find.text('2:30'), findsOneWidget);
    expect(find.text('-2:30'), findsOneWidget);
    expect(c.jumps, isEmpty);

    await gesture.up();
    await tester.pump();
    expect(c.jumps.single, closeTo(250, 0.5));
    expect(c.bookPosition, closeTo(250, 0.5));
  });

  testWidgets('a tap on the bar does not seek', (tester) async {
    await pumpBar(tester);
    await tester.tap(find.byKey(const Key('chapter-seek-bar')));
    await tester.pump();
    expect(c.jumps, isEmpty);
    expect(c.bookPosition, 160);
  });

  testWidgets('the bar keeps swipe-back off itself, only while shown', (
    tester,
  ) async {
    final sent = <Object?>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('booksync'),
      (call) async {
        if (call.method == 'noSwipeBack') sent.add(call.arguments);
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('booksync'),
        null,
      ),
    );
    await pumpBar(tester);
    await tester.pump();
    final bar = tester.getRect(find.byKey(const Key('chapter-seek-bar')));
    final dpr = tester.view.devicePixelRatio;
    final r = (sent.last! as List).cast<double>();
    expect(r[0], closeTo((bar.left - 8) * dpr, 0.01));
    expect(r[3], closeTo((bar.bottom + 8) * dpr, 0.01));

    await tester.pumpWidget(const SizedBox());
    await tester.pump();
    expect(sent.last, isEmpty);
  });

  testWidgets('a long press on a skip picks the next size', (tester) async {
    useWatchScreen(tester);
    await tester.pumpApp(Scaffold(body: PlayerViewPage(playerController: c)));
    await tester.pump();

    await tester.tap(find.byKey(const Key('skip-forward')));
    expect(c.skips, [30]);
    await tester.longPress(find.byKey(const Key('skip-back')));
    await tester.pump();
    expect(PlayerPrefs.instance.skipSeconds.value, 60);
    expect(find.text('1m'), findsNWidgets(2));
    await tester.tap(find.byKey(const Key('skip-back')));
    await tester.longPress(find.byKey(const Key('skip-forward')));
    await tester.pump();
    await tester.tap(find.byKey(const Key('skip-forward')));
    await tester.longPress(find.byKey(const Key('skip-forward')));
    await tester.pump();
    await tester.tap(find.byKey(const Key('skip-back')));
    expect(c.skips, [30, -60, 300, -10]);
  });

  testWidgets('the chapter name opens the list; a tap jumps', (tester) async {
    useWatchScreen(tester);
    await tester.pumpApp(Scaffold(body: PlayerViewPage(playerController: c)));
    await tester.pump();

    await tester.tap(find.byKey(const Key('open-chapters')));
    await tester.pumpAndSettle();
    expect(find.byType(ChaptersPage), findsOneWidget);
    expect(find.text('Three'), findsOneWidget);
    // Two is playing: marked, and opened in view.
    final mark = find.byKey(const Key('current-chapter'));
    expect(
      find.descendant(of: mark, matching: find.text('Two')),
      findsOneWidget,
    );
    expect(tester.getRect(mark).top, greaterThan(0));

    await tester.tap(find.byKey(const Key('chapter-2')));
    await tester.pumpAndSettle();
    expect(find.byType(ChaptersPage), findsNothing);
    expect(c.jumps, [400]);
    expect(c.chapterName, 'Three');
  });
}
