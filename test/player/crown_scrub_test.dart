// booksync fork (BSYNC-92yigj): crown-scrub mode on the chapter seek bar.
import 'package:abs_wear/app/crown.dart';
import 'package:abs_wear/player/darts/audio_player.dart';
import 'package:abs_wear/player/darts/player_prefs.dart';
import 'package:abs_wear/player/view/chapter_seek_bar.dart';
import 'package:abs_wear/player/view/crown_volume.dart';
import 'package:abs_wear/player/volume.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../helpers/helpers.dart';

/// Records user seeks instead of scheduling a server post.
class _Recorder extends AudioPlayerController {
  final jumps = <double>[];

  @override
  Future<void> jumpTo(double time) {
    jumps.add(time);
    return seekToBookTime(time);
  }
}

void main() {
  const chapters = [
    BookChapter(start: 0, end: 100, title: 'One'),
    BookChapter(start: 100, end: 400, title: 'Two'),
    BookChapter(start: 400, end: 1000, title: 'Three'),
  ];

  MockStreamHandlerEventSink? crown;
  late List<int> volumeSteps;
  late int ticks;
  late _Recorder c;

  setUp(() async {
    PlayerPrefs.instance.reset();
    resetCrownEventsPerStep();
    crownVolumeMode.value = CrownVolumeMode.on;
    SharedPreferences.setMockInitialValues({});
    crownScrub = null;
    volumeSteps = [];
    ticks = 0;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      ..setMockStreamHandler(
        crownChannel,
        MockStreamHandler.inline(
          onListen: (_, sink) {
            crown = sink;
          },
        ),
      )
      ..setMockMethodCallHandler(mediaVolumeChannel, (call) async {
        if (call.method == 'step') {
          final args = call.arguments as Map<Object?, Object?>;
          volumeSteps.add(args['steps']! as int);
        }
        return {'index': 8, 'max': 15};
      })
      ..setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.arguments == 'HapticFeedbackType.selectionClick') ticks++;
        return null;
      });
    c = _Recorder()
      ..isLoaded = true
      ..bookTitle = 'Book'
      ..duration = 1000
      ..chapters = chapters;
    await c.seekToBookTime(160); // 60 s into Two (300 s: 1.5 s per event)
  });

  tearDown(() {
    PlayerPrefs.instance.reset();
    crownScrub = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      ..setMockStreamHandler(crownChannel, null)
      ..setMockMethodCallHandler(mediaVolumeChannel, null)
      ..setMockMethodCallHandler(SystemChannels.platform, null);
  });

  final bar = find.byKey(const Key('chapter-seek-bar'));

  Future<void> pumpBar(WidgetTester tester) async {
    final pages = PageController();
    addTearDown(pages.dispose);
    await tester.pumpApp(
      CrownVolume(
        controller: pages,
        child: Scaffold(
          body: Center(
            child: SizedBox(
              width: 200,
              child: ListenableBuilder(
                listenable: c,
                builder: (_, _) => ChapterSeekBar(controller: c),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 20)),
    );
  }

  Future<void> turn(
    WidgetTester tester, {
    int times = 1,
    bool cw = true,
  }) async {
    for (var i = 0; i < times; i++) {
      await tester.runAsync(() async {
        crown!.success(cw);
        await Future<void>.delayed(const Duration(milliseconds: 2));
      });
    }
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 20)),
    );
    await tester.pump();
    await tester.pump();
  }

  test('step is 1/200 of the chapter, 1 to 15 s', () {
    expect(ChapterSeekBar.scrubStep(300), 1.5);
    expect(ChapterSeekBar.scrubStep(60), 1);
    expect(ChapterSeekBar.scrubStep(3600), 15);
  });

  testWidgets('without a long press the crown stays on volume', (tester) async {
    await pumpBar(tester);
    await turn(tester, times: 6);
    expect(volumeSteps, [1]);
    expect(c.jumps, isEmpty);
    expect(crownScrub, isNull);
  });

  testWidgets('long press: the crown moves the bar, then seeks', (
    tester,
  ) async {
    await pumpBar(tester);
    await tester.longPress(bar);
    await tester.pump();
    expect(crownScrub, isNotNull);

    await turn(tester, times: 10); // +15 s
    expect(find.text('1:15'), findsOneWidget);
    expect(find.text('-3:45'), findsOneWidget);
    expect(c.jumps, isEmpty);
    expect(volumeSteps, isEmpty);
    expect(ticks, 2); // one per 5 events

    await tester.pump(ChapterSeekBar.scrubSettle);
    expect(c.jumps, [175]);
    expect(c.bookPosition, 175);

    // Back the other way, stopping at the chapter's start.
    await turn(tester, times: 60, cw: false);
    await tester.pump(ChapterSeekBar.scrubSettle);
    expect(c.jumps, [175, 100]);
    expect(volumeSteps, isEmpty);

    // Idle: the crown is volume again.
    await tester.pump(ChapterSeekBar.scrubIdle);
    expect(crownScrub, isNull);
    await turn(tester, times: 6);
    expect(volumeSteps, [1]);
    expect(c.jumps, [175, 100]);
  });

  testWidgets('a tap seeks at once and ends the mode', (tester) async {
    await pumpBar(tester);
    await tester.longPress(bar);
    await tester.pump();
    await turn(tester, times: 4); // +6 s
    await tester.tap(bar);
    await tester.pump();
    expect(c.jumps, [166]);
    expect(crownScrub, isNull);
    // Nothing more seeks later.
    await tester.pump(ChapterSeekBar.scrubIdle);
    expect(c.jumps, [166]);
  });

  testWidgets('a second long press ends the mode', (tester) async {
    await pumpBar(tester);
    await tester.longPress(bar);
    await tester.pump();
    await tester.longPress(bar);
    await tester.pump();
    expect(crownScrub, isNull);
    expect(c.jumps, isEmpty);
  });

  testWidgets('leaving the player gives the crown back', (tester) async {
    await pumpBar(tester);
    await tester.longPress(bar);
    await tester.pump();
    expect(crownScrub, isNotNull);
    await tester.pumpWidget(const SizedBox());
    expect(crownScrub, isNull);
  });
}
