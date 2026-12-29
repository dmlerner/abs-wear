// booksync (todo 41zn): a player opened with the app plays by itself.
import 'dart:async';

import 'package:abs_wear/player/darts/audio_player.dart';
import 'package:abs_wear/player/darts/now_playing.dart';
import 'package:abs_wear/player/darts/player_prefs.dart';
import 'package:abs_wear/player/view/play_toggle.dart';
import 'package:abs_wear/player/view/player_page.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import '../helpers/helpers.dart';

/// A loaded, offline controller that counts Play presses (no audio).
class _Loaded extends AudioPlayerController {
  _Loaded()
    : super(client: MockClient((_) async => http.Response('', 404))) {
    debugPlaying = false;
  }

  int toggles = 0;

  /// When set, a Play waits for it (a slow start).
  Completer<void>? hold;

  @override
  Future<bool> setupPlayer(
    String libItemId,
    String srvUrl,
    String authToken, {
    String userName = '',
    String? episodeId,
  }) async {
    libraryItemId = libItemId;
    serverUrl = srvUrl;
    user = userName;
    return true;
  }

  // Offline: no cast check, no pre-play server read.
  @override
  bool get isOffline => true;

  @override
  bool get toggleWouldPlay => !(debugPlaying ?? false);

  @override
  Future<void> togglePlayPause() async {
    toggles++;
    await hold?.future;
    debugPlaying = !(debugPlaying ?? false);
  }
}

void main() {
  late List<_Loaded> made;
  var playing = false;

  setUp(() {
    fakeCrown();
    made = [];
    playing = false;
    PlayerPrefs.instance.reset();
    NowPlaying.instance.create = () {
      final c = _Loaded()..debugPlaying = playing;
      made.add(c);
      return c;
    };
  });

  tearDown(() async {
    await NowPlaying.instance.stop();
    NowPlaying.instance.create = AudioPlayerController.new;
  });

  PlayerPage page({required bool autoplay}) => PlayerPage(
    libraryItemId: 'li_1',
    serverUrl: 'http://abs.test',
    token: 't',
    user: 'u',
    autoplay: autoplay,
  );

  testWidgets('autoplay presses Play once the book is loaded', (tester) async {
    await tester.pumpAppInRealZone(page(autoplay: true));
    await tester.settleRealZone(done: () => made.single.toggles > 0);

    expect(made.single.toggles, 1);
    expect(made.single.debugPlaying, isTrue);
    await tester.runAsync(() => tester.pumpWidget(const SizedBox()));
  });

  // booksync 2tb1: taps while a slow Play starts used to cancel or pause it.
  testWidgets('taps while Play starts are ignored', (tester) async {
    await tester.pumpAppInRealZone(page(autoplay: false));
    await tester.settleRealZone();
    final c = made.single..hold = Completer<void>();
    final context = tester.element(find.byType(PlayerPage));
    // In the real zone, where the page's timers run.
    await tester.runAsync(() async {
      unawaited(togglePlayChecked(context, c));
      expect(c.starting.value, isTrue);
      await togglePlayChecked(context, c);
      await togglePlayChecked(context, c);
      c.hold!.complete();
    });
    await tester.settleRealZone(done: () => !c.starting.value);
    expect(c.toggles, 1);
    expect(c.debugPlaying, isTrue);
    expect(c.starting.value, isFalse);
    // A tap right after it started is still the same Play ...
    await tester.runAsync(() => togglePlayChecked(context, c));
    expect(c.toggles, 1);
    // ... then a tap pauses as before.
    c.playStartedAt = DateTime.now().subtract(playTapGrace);
    await tester.runAsync(() async {
      unawaited(togglePlayChecked(context, c));
    });
    await tester.settleRealZone(done: () => c.toggles == 2);
    expect(c.toggles, 2);
    expect(c.debugPlaying, isFalse);
    await tester.runAsync(() => tester.pumpWidget(const SizedBox()));
  });

  testWidgets('autoplay ignores a tap while it starts', (tester) async {
    final hold = Completer<void>();
    final create = NowPlaying.instance.create;
    NowPlaying.instance.create = () => (create() as _Loaded)..hold = hold;
    await tester.pumpAppInRealZone(page(autoplay: true));
    await tester.settleRealZone(done: () => made.isNotEmpty);
    final c = made.single;
    // The autoplay is under way (held), the button spins.
    await tester.settleRealZone(done: () => c.toggles > 0);
    expect(c.starting.value, isTrue);
    final context = tester.element(find.byType(PlayerPage));
    await tester.runAsync(() async {
      unawaited(togglePlayChecked(context, c));
      hold.complete();
    });
    await tester.settleRealZone(done: () => !c.starting.value);
    expect(c.toggles, 1);
    expect(c.debugPlaying, isTrue);
    await tester.runAsync(() => tester.pumpWidget(const SizedBox()));
  });

  testWidgets('without autoplay the player waits for a tap', (tester) async {
    await tester.pumpAppInRealZone(page(autoplay: false));
    await tester.settleRealZone();

    expect(made.single.toggles, 0);
    await tester.runAsync(() => tester.pumpWidget(const SizedBox()));
  });

  testWidgets('a book that already plays is left alone', (tester) async {
    playing = true;
    await tester.pumpAppInRealZone(page(autoplay: true));
    await tester.settleRealZone();

    expect(made.single.toggles, 0);
    expect(made.single.debugPlaying, isTrue);
    await tester.runAsync(() => tester.pumpWidget(const SizedBox()));
  });
}
