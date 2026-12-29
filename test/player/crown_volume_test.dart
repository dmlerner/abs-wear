import 'dart:async';

import 'package:abs_wear/app/crown.dart';
import 'package:abs_wear/player/darts/audio_player.dart';
import 'package:abs_wear/player/view/controls_view.dart';
import 'package:abs_wear/player/view/crown_volume.dart';
import 'package:abs_wear/player/volume.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../helpers/helpers.dart';

void main() {
  MockStreamHandlerEventSink? crown;
  // The media stream: index out of max (the watch speaker has 15).
  late int index;
  late int max;
  late List<int> asked;
  late int haptics;
  Completer<void>? gate;

  setUp(() {
    index = 8;
    max = 15;
    gate = null;
    asked = [];
    haptics = 0;
    resetCrownEventsPerStep();
    // Most tests here are about the crown changing the volume.
    crownVolumeMode.value = CrownVolumeMode.on;
    SharedPreferences.setMockInitialValues({});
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
          await gate?.future;
          final steps = (call.arguments as Map<Object?, Object?>)['steps']!;
          asked.add(steps as int);
          index = (index + steps).clamp(0, max);
        }
        return {'index': index, 'max': max};
      })
      ..setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'HapticFeedback.vibrate' &&
            call.arguments == 'HapticFeedbackType.selectionClick') {
          haptics++;
        }
        return null;
      });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      ..setMockStreamHandler(crownChannel, null)
      ..setMockMethodCallHandler(mediaVolumeChannel, null)
      ..setMockMethodCallHandler(SystemChannels.platform, null);
  });

  Future<PageController> pumpPlayer(WidgetTester tester) async {
    final pages = PageController();
    addTearDown(pages.dispose);
    await tester.pumpApp(
      CrownVolume(
        controller: pages,
        child: PageView(
          scrollDirection: Axis.vertical,
          controller: pages,
          children: const [Text('player'), Text('controls')],
        ),
      ),
    );
    // Let the saved sensitivity load.
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 20)),
    );
    return pages;
  }

  // Platform events and calls are async; let them through, then build.
  Future<void> turn(
    WidgetTester tester, {
    required bool clockwise,
    int times = 1,
  }) async {
    for (var i = 0; i < times; i++) {
      await tester.runAsync(() async {
        crown!.success(clockwise);
        await Future<void>.delayed(const Duration(milliseconds: 5));
      });
    }
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 20)),
    );
    // One pump runs the volume call's continuation, the next shows it.
    await tester.pump();
    await tester.pump();
  }

  double opacity(WidgetTester tester) => tester
      .widget<AnimatedOpacity>(
        find.ancestor(
          of: find.byType(VolumeIndicator),
          matching: find.byType(AnimatedOpacity),
        ),
      )
      .opacity;

  testWidgets('the first event shows the level without changing it', (
    tester,
  ) async {
    final pages = await pumpPlayer(tester);
    expect(opacity(tester), 0);

    await turn(tester, clockwise: true);

    expect(asked, isEmpty);
    expect(haptics, 0);
    expect(opacity(tester), 1);
    expect(find.text('53%'), findsOneWidget);
    expect(pages.page, 0);
  });

  testWidgets('one system step per 6 events, with a haptic tick', (
    tester,
  ) async {
    final pages = await pumpPlayer(tester);

    await turn(tester, clockwise: true, times: 5);
    expect(asked, isEmpty);
    await turn(tester, clockwise: true);
    expect(asked, [1]);
    expect(index, 9);
    expect(haptics, 1);
    expect(find.text('60%'), findsOneWidget);

    await turn(tester, clockwise: true, times: 6);
    expect(asked, [1, 1]);
    expect(haptics, 2);
    expect(pages.page, 0);
  });

  testWidgets('turning back starts the count over', (tester) async {
    await pumpPlayer(tester);

    await turn(tester, clockwise: true, times: 5);
    await turn(tester, clockwise: false, times: 5);
    expect(asked, isEmpty);
    await turn(tester, clockwise: false);

    expect(asked, [-1]);
    expect(index, 7);
  });

  testWidgets('a pause ends the run and hides the level', (tester) async {
    await pumpPlayer(tester);
    await turn(tester, clockwise: true, times: 5);

    await tester.pump(CrownVolume.shownFor);
    await tester.pumpAndSettle();
    expect(opacity(tester), 0);

    await turn(tester, clockwise: true, times: 5);
    expect(asked, isEmpty);
    expect(opacity(tester), 1);
  });

  testWidgets('no tick at the top: the volume stays at max', (tester) async {
    index = 15;
    await pumpPlayer(tester);

    await turn(tester, clockwise: true, times: 6);

    expect(asked, [1]);
    expect(index, 15);
    expect(haptics, 0);
    expect(find.text('100%'), findsOneWidget);
  });

  testWidgets('a faster sensitivity steps sooner', (tester) async {
    await pumpPlayer(tester);
    await changeCrownEventsPerStep(faster: true);
    await changeCrownEventsPerStep(faster: true);
    expect(crownEventsPerStep.value, 2);

    await turn(tester, clockwise: false, times: 4);

    expect(asked, [-1, -1]);
    expect(
      (await SharedPreferences.getInstance()).getInt('crownEventsPerStep'),
      2,
    );
  });

  testWidgets('the saved sensitivity is used', (tester) async {
    SharedPreferences.setMockInitialValues({'crownEventsPerStep': 12});
    await pumpPlayer(tester);
    expect(crownEventsPerStep.value, 12);

    await turn(tester, clockwise: true, times: 11);
    expect(asked, isEmpty);
    await turn(tester, clockwise: true);
    expect(asked, [1]);
  });

  testWidgets('queued steps stop when the player closes', (tester) async {
    gate = Completer<void>();
    crownEventsPerStep.value = 2;
    await pumpPlayer(tester);
    await turn(tester, clockwise: true, times: 6);

    await tester.pumpWidget(const SizedBox());
    await tester.runAsync(() async {
      gate!.complete();
      await Future<void>.delayed(const Duration(milliseconds: 20));
    });
    await tester.pump();
    await tester.pump();

    expect(asked, hasLength(1));
  });

  group('crown mode (wy32)', () {
    testWidgets('off by default: the crown does nothing', (tester) async {
      resetCrownEventsPerStep();
      expect(crownVolumeMode.value, CrownVolumeMode.off);
      await pumpPlayer(tester);

      await turn(tester, clockwise: true, times: 40);

      expect(asked, isEmpty);
      expect(haptics, 0);
      expect(opacity(tester), 0);
    });

    testWidgets('big turn: nothing until past the dead zone', (tester) async {
      crownVolumeMode.value = CrownVolumeMode.bigTurn;
      await pumpPlayer(tester);

      await turn(tester, clockwise: true, times: crownBigTurnDeadZone ~/ 2);
      expect(opacity(tester), 0);
      await turn(tester, clockwise: true, times: crownBigTurnDeadZone ~/ 2);
      expect(asked, isEmpty);
      expect(opacity(tester), 1);

      // Then the usual one step per 6 events.
      await turn(tester, clockwise: true, times: 5);
      expect(asked, isEmpty);
      await turn(tester, clockwise: true);
      expect(asked, [1]);
      await turn(tester, clockwise: true, times: 6);
      expect(asked, [1, 1]);
    });

    testWidgets('big turn: a pause or reversal re-arms the dead zone', (
      tester,
    ) async {
      crownVolumeMode.value = CrownVolumeMode.bigTurn;
      await pumpPlayer(tester);

      await turn(tester, clockwise: true, times: crownBigTurnDeadZone - 1);
      await turn(tester, clockwise: false, times: crownBigTurnDeadZone);
      expect(asked, isEmpty);
      await tester.pump(CrownVolume.shownFor);
      await turn(tester, clockwise: false, times: crownBigTurnDeadZone + 5);
      expect(asked, isEmpty);
      await turn(tester, clockwise: false);
      expect(asked, [-1]);
    });

    testWidgets('the saved mode is used', (tester) async {
      resetCrownEventsPerStep();
      SharedPreferences.setMockInitialValues({'crownVolumeMode': 'bigTurn'});
      await pumpPlayer(tester);
      expect(crownVolumeMode.value, CrownVolumeMode.bigTurn);
    });
  });

  testWidgets('swiping still reaches the next page', (tester) async {
    final pages = await pumpPlayer(tester);

    await tester.fling(find.text('player'), const Offset(0, -300), 1000);
    await tester.pumpAndSettle();

    expect(pages.page, 1);
    expect(asked, isEmpty);
  });

  group('Controls page', () {
    const volumeEvents = EventChannel(
      'com.kurenai7968.volume_controller.volume_listener_event',
    );

    setUp(() {
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            ..setMockStreamHandler(
              volumeEvents,
              MockStreamHandler.inline(
                onListen: (_, sink) => sink.success(index / max),
              ),
            );
      addTearDown(() => messenger.setMockStreamHandler(volumeEvents, null));
    });

    Future<void> pumpControls(WidgetTester tester) async {
      final controller = AudioPlayerController()
        ..isLoaded = true
        ..duration = 36000
        ..chapters = const [BookChapter(start: 0, end: 4000, title: 'One')];
      await tester.runAsync(
        () => tester.pumpWidget(
          watchApp(ControlViewPage(playerController: controller)),
        ),
      );
      await tester.pump();
    }

    Future<void> tap(WidgetTester tester, String tooltip) async {
      final button = find.byTooltip(tooltip);
      await tester.ensureVisible(button);
      await tester.tap(button);
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump();
    }

    testWidgets('volume buttons move one system step', (tester) async {
      final guard = ControlViewPage.volumeTapGuard;
      ControlViewPage.volumeTapGuard = Duration.zero;
      addTearDown(() => ControlViewPage.volumeTapGuard = guard);
      await pumpControls(tester);

      await tap(tester, 'Volume up');
      expect(asked, [1]);
      expect(find.text('60%'), findsOneWidget);
      await tap(tester, 'Volume down');
      await tap(tester, 'Volume down');
      expect(asked, [1, -1, -1]);
      expect(index, 7);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('a tap right as the page appears is dropped', (tester) async {
      ControlViewPage.volumeTapGuard = const Duration(minutes: 1);
      addTearDown(
        () =>
            ControlViewPage.volumeTapGuard = const Duration(milliseconds: 700),
      );
      await pumpControls(tester);

      await tap(tester, 'Volume up');

      expect(asked, isEmpty);
      expect(index, 8);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('crown mode cycles off, on, big turn and is saved', (
      tester,
    ) async {
      crownVolumeMode.value = CrownVolumeMode.off;
      Finder mode(String name) =>
          find.bySemanticsLabel('Crown volume $name, tap to change');
      await pumpControls(tester);
      expect(mode('Off'), findsOneWidget);
      // No speed while off.
      expect(find.text('3/5'), findsNothing);

      Future<void> tapMode(String name) async {
        await tester.ensureVisible(mode(name));
        await tester.tap(mode(name));
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
      }

      await tapMode('Off');
      expect(crownVolumeMode.value, CrownVolumeMode.on);
      expect(find.text('3/5'), findsOneWidget);
      await tapMode('On');
      expect(crownVolumeMode.value, CrownVolumeMode.bigTurn);
      expect(mode('Big turn'), findsOneWidget);
      expect(
        (await SharedPreferences.getInstance()).getString('crownVolumeMode'),
        'bigTurn',
      );
      await tapMode('Big turn');
      expect(crownVolumeMode.value, CrownVolumeMode.off);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('crown sensitivity is set and shown on the page', (
      tester,
    ) async {
      await pumpControls(tester);
      expect(find.text('Crown volume'), findsOneWidget);
      expect(find.text('3/5'), findsOneWidget);
      expect(find.bySemanticsLabel('Crown volume speed 3 of 5'), findsOne);

      await tap(tester, 'Faster crown volume');
      await tap(tester, 'Faster crown volume');
      expect(find.text('5/5'), findsOneWidget);
      expect(crownEventsPerStep.value, 2);
      final faster = tester.widget<IconButton>(
        find.widgetWithIcon(IconButton, Icons.add_rounded).last,
      );
      expect(faster.onPressed, isNull);

      await tap(tester, 'Slower crown volume');
      expect(find.text('4/5'), findsOneWidget);
      expect(crownEventsPerStep.value, 4);
      await tester.pumpWidget(const SizedBox());
    });
  });
}
