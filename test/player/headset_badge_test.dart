// booksync fork (todo vyae): headphone battery badge on the player.
import 'dart:async';

import 'package:abs_wear/player/darts/audio_player.dart';
import 'package:abs_wear/player/darts/headset.dart';
import 'package:abs_wear/player/view/player_view.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/helpers.dart';

void main() {
  late StreamController<HeadsetBattery?> events;

  setUp(() {
    events = StreamController<HeadsetBattery?>.broadcast(sync: true);
    Headset.debugBattery = events.stream;
    Headset.last = null;
  });

  tearDown(() async {
    Headset.debugBattery = null;
    await events.close();
  });

  test('parse', () {
    expect(HeadsetBattery.parse(null), isNull);
    expect(
      HeadsetBattery.parse({'name': 'Buds', 'level': 72, 'permission': true}),
      const HeadsetBattery(name: 'Buds', level: 72),
    );
    expect(HeadsetBattery.parse({'name': 'Buds', 'level': -1})?.level, isNull);
    expect(
      HeadsetBattery.parse({'name': 'X', 'level': null, 'permission': false}),
      const HeadsetBattery(name: 'X', permission: false),
    );
  });

  Future<void> pumpPlayer(WidgetTester tester) async {
    useWatchScreen(tester);
    final c = AudioPlayerController()
      ..isLoaded = true
      ..bookTitle = 'Book'
      ..duration = 1000;
    await tester.pumpApp(Scaffold(body: PlayerViewPage(playerController: c)));
    await tester.pump();
  }

  final badge = find.byKey(const Key('headset-badge'));

  testWidgets('shows the level while headphones report one', (tester) async {
    await pumpPlayer(tester);
    expect(badge, findsNothing);

    events.add(const HeadsetBattery(name: 'OpenFit', level: 72));
    await tester.pump();
    expect(badge, findsOneWidget);
    expect(find.text('72%'), findsOneWidget);
    expect(
      find.bySemanticsLabel('OpenFit battery 72 percent'),
      findsOneWidget,
    );
    final icon = tester.widget<Icon>(
      find.descendant(of: badge, matching: find.byType(Icon)),
    );
    expect(icon.color, HeadsetBadge.color);

    events.add(const HeadsetBattery(name: 'OpenFit', level: 15));
    await tester.pump();
    expect(find.text('15%'), findsOneWidget);
    expect(
      tester
          .widget<Icon>(find.descendant(of: badge, matching: find.byType(Icon)))
          .color,
      HeadsetBadge.lowColor,
    );

    // No level reported (or no permission yet): nothing.
    events.add(const HeadsetBattery(name: 'OpenFit'));
    await tester.pump();
    expect(badge, findsNothing);

    events.add(const HeadsetBattery(name: 'OpenFit', level: 90));
    await tester.pump();
    expect(find.text('90%'), findsOneWidget);
    events.add(null); // disconnected
    await tester.pump();
    expect(badge, findsNothing);
  });

  testWidgets('starts from the last value seen', (tester) async {
    Headset.last = const HeadsetBattery(name: 'Bose', level: 40);
    await pumpPlayer(tester);
    expect(find.text('40%'), findsOneWidget);
  });
}
