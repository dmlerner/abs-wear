// booksync (todo te5y): casting through the desktop's booksync-cast
// service. A fake service in the mock HTTP client; the ABS endpoints answer
// as in booksync_test.dart.
import 'dart:convert';
import 'dart:io';

import 'package:abs_wear/ambient_mode/view/ambient_mode_listener.dart';
import 'package:abs_wear/app/app_visibility.dart';
import 'package:abs_wear/player/darts/audio_player.dart';
import 'package:abs_wear/player/darts/booksync.dart';
import 'package:abs_wear/player/darts/cast_client.dart';
import 'package:abs_wear/player/darts/cast_session.dart';
import 'package:abs_wear/player/view/cast_page.dart';
import 'package:abs_wear/player/view/crown_volume.dart';
import 'package:abs_wear/player/view/player_view.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

import '../helpers/helpers.dart';

const _server = 'http://abs.test';
const _sync = 'POST /api/session/s1/sync';

const _devices = [
  {'id': 'fake-speaker', 'name': 'Fake speaker', 'model': '', 'kind': 'audio'},
  {'id': 'fake-tv', 'name': 'Fake TV', 'model': 'Chromecast', 'kind': 'cast'},
];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  late List<String> requests;
  late List<Map<String, dynamic>> castBodies;
  late Map<String, dynamic> cast;
  late bool castDown;
  late List<CastNotice> notices;
  late List<Map<String, dynamic>> devices;

  Map<String, dynamic> idle() => {
    'active': false,
    'device': null,
    'deviceName': '',
    'itemId': null,
    'episodeId': null,
    'position': null,
    'duration': null,
    'playing': false,
    'state': 'idle',
    'speed': 1.0,
    'volume': null,
    'muted': false,
    'error': null,
  };

  http.Response json(Object body, [int status = 200]) =>
      http.Response(jsonEncode(body), status);

  // A small booksync-cast: start, control and status as in docs/cast.md.
  final client = MockClient((request) async {
    final key = '${request.method} ${request.url.path}';
    requests.add(key);
    if (request.url.port != 13379) return json(const {});
    if (castDown) throw http.ClientException('refused');
    expect(request.headers['Authorization'], 'Bearer tok');
    final body = request.body.isEmpty
        ? <String, dynamic>{}
        : jsonDecode(request.body) as Map<String, dynamic>;
    castBodies.add({'path': request.url.path, ...body});
    switch (key) {
      case 'GET /cast/devices':
        return json({'devices': devices});
      case 'GET /cast/status':
        return json(cast);
      case 'POST /cast/start':
        final device = _devices.firstWhere((d) => d['id'] == body['device']);
        cast = {
          ...idle(),
          'active': true,
          'device': device['id'],
          'deviceName': device['name'],
          'itemId': body['itemId'],
          'episodeId': body['episodeId'],
          'position': body['position'],
          'duration': 600.0,
          'playing': true,
          'state': 'playing',
          'speed': body['speed'],
          'volume': 0.5,
        };
        return json(cast);
      case 'POST /cast/control':
        final p = (cast['position'] as num?)?.toDouble() ?? 0;
        switch (body['action']) {
          case 'play':
            cast['playing'] = true;
          case 'pause':
            cast['playing'] = false;
          case 'seek':
            cast['position'] = body['position'];
          case 'skip':
            cast['position'] = p + (body['delta'] as num);
          case 'speed':
            cast['speed'] = body['speed'];
          case 'volume':
            final v = (cast['volume'] as num).toDouble();
            cast['volume'] = (v + (body['volumeDelta'] as num)).clamp(0, 1);
          case 'stop':
            final last = {...cast, 'active': false, 'playing': false};
            cast = idle();
            return json(last);
        }
        return json(cast);
    }
    return json({'error': 'not found'}, 404);
  });

  setUp(() {
    root = Directory.systemTemp.createTempSync('abs_cast_test');
    PathProviderPlatform.instance = FakePathProvider(root.path);
    requests = [];
    castBodies = [];
    cast = idle();
    castDown = false;
    notices = [];
    devices = [..._devices];
    BookSyncMetrics.disabled = true;
    // Polls only when a test asks (debugPoll).
    CastSession.instance = CastSession(
      client: client,
      pollEvery: const Duration(hours: 1),
    )..onNotice = (n, _) => notices.add(n);
  });

  tearDown(() async {
    CastSession.instance.dispose();
    await AudioPlayerController.lastClose;
    AmbientModeListener.instance.value = false;
    AppVisibility.instance.value = true;
    root.deleteSync(recursive: true);
  });

  AudioPlayerController controller() => AudioPlayerController(client: client)
    ..serverUrl = _server
    ..token = 'tok'
    ..user = 'u'
    ..libraryItemId = 'li_1'
    ..sessionId = 's1'
    ..duration = 600
    ..isLoaded = true
    ..chapters = const [
      BookChapter(start: 0, end: 200, title: 'One'),
      BookChapter(start: 200, end: 400, title: 'Two'),
      BookChapter(start: 400, end: 600, title: 'Three'),
    ];

  const tv = CastDevice(id: 'fake-tv', name: 'Fake TV');

  Future<AudioPlayerController> casting({double at = 100}) async {
    final c = controller()..debugPlaying = true;
    await c.seekToBookTime(at);
    await CastSession.instance.start(c, tv);
    return c;
  }

  Map<String, dynamic> lastControl() =>
      castBodies.lastWhere((b) => b['path'] == '/cast/control');

  int posts() => requests.where((r) => r == _sync).length;

  test('starting pauses and posts the watch position, then casts from '
      'there', () async {
    final c = await casting();
    expect(c.debugPlaying, isFalse);
    final post = requests.indexOf(_sync);
    final start = requests.indexOf('POST /cast/start');
    expect(post, isNonNegative);
    expect(start, greaterThan(post));
    expect(castBodies.last, {
      'path': '/cast/start',
      'device': 'fake-tv',
      'itemId': 'li_1',
      'episodeId': null,
      'position': 100,
      'speed': 1,
    });
    expect(c.casting, isTrue);
    expect(CastSession.instance.deviceName, 'Fake TV');
    expect(c.bookPosition, closeTo(100, 1));
    c.debugPlaying = null;
    await CastSession.instance.stop();
    await c.close();
  });

  test('casting, the player controls go to the cast and nothing is '
      'posted', () async {
    final c = await casting();
    final postsBefore = posts();

    await c.togglePlayPause();
    expect(lastControl()['action'], 'pause');
    expect(c.debugPlaying, isFalse);

    await c.seekRelative(30);
    expect(lastControl(), containsPair('action', 'skip'));
    expect(lastControl(), containsPair('delta', 30));
    expect(c.bookPosition, 130);

    await c.seekToBookTime(250);
    expect(lastControl(), containsPair('action', 'seek'));
    expect(lastControl(), containsPair('position', 250));

    await c.seekToNextChapter();
    expect(lastControl(), containsPair('position', 400));

    await c.seekToPreviousChapter();
    expect(lastControl(), containsPair('action', 'seek'));

    await c.jumpTo(50);
    expect(lastControl(), containsPair('position', 50));

    await c.changeSpeed(1);
    expect(lastControl(), containsPair('action', 'speed'));

    await c.periodicSync();
    await c.syncOpenSession();
    expect(posts(), postsBefore);
    await CastSession.instance.stop();
    await c.close();
  });

  test('stopping moves the player to where the cast stopped, without '
      'posting', () async {
    final c = await casting();
    await c.seekToBookTime(321);
    final postsBefore = posts();
    await CastSession.instance.stop();
    expect(lastControl()['action'], 'stop');
    expect(c.casting, isFalse);
    expect(CastSession.instance.active, isFalse);
    expect(c.bookPosition, 321);
    // The adopted position counts as posted: a sync now sends nothing.
    await c.periodicSync();
    expect(posts(), postsBefore);
    await c.close();
  });

  test('a failed stop stays a remote once; a second failed stop leaves '
      'cast mode', () async {
    final c = await casting();
    castDown = true;
    await CastSession.instance.stop();
    expect(c.casting, isTrue);
    expect(notices, isNotEmpty);
    await CastSession.instance.stop();
    expect(c.casting, isFalse);
    castDown = false;
    await c.close();
  });

  test('the sleep timer while casting goes to the service', () async {
    final c = await casting();
    c.setSleepTimer(0);
    await Future<void>.delayed(Duration.zero);
    final sleep = castBodies.lastWhere((b) => b['action'] == 'sleep');
    expect(
      (sleep['seconds'] as num).toDouble(),
      AudioPlayerController.sleepOptions[0].inMilliseconds / 1000,
    );
    c.setSleepTimer(null);
    await Future<void>.delayed(Duration.zero);
    expect(castBodies.last, containsPair('seconds', 0));
    await CastSession.instance.stop();
    await c.close();
  });

  test('a cast that ends by itself: notice, and the player takes its last '
      'position', () async {
    final c = await casting();
    cast = {
      ...cast,
      'active': false,
      'playing': false,
      'position': 222.0,
      'error': 'Device went away',
    };
    await CastSession.instance.debugPoll();
    expect(notices, [CastNotice.ended]);
    expect(c.casting, isFalse);
    expect(c.bookPosition, 222);
    await c.close();
  });

  test('a poll takes the cast position', () async {
    final c = await casting();
    cast['position'] = 150.0;
    cast['playing'] = false;
    await CastSession.instance.debugPoll();
    expect(c.bookPosition, 150);
    await CastSession.instance.stop();
    await c.close();
  });

  test('a command the service refuses is a notice; the cast goes on', () async {
    final c = await casting();
    castDown = true;
    await c.seekRelative(30);
    expect(notices, [CastNotice.unreachable]);
    expect(c.casting, isTrue);
    castDown = false;
    await CastSession.instance.stop();
    await c.close();
  });

  test('opening the player picks up a running cast of its book', () async {
    cast = {
      ...idle(),
      'active': true,
      'device': 'fake-tv',
      'deviceName': 'Fake TV',
      'itemId': 'li_1',
      'position': 77.0,
      'duration': 600.0,
      'state': 'paused',
      'volume': 0.3,
    };
    final c = controller();
    await CastSession.instance.attach(c);
    expect(c.casting, isTrue);
    expect(c.bookPosition, 77);
    await CastSession.instance.stop();
    await c.close();
  });

  test('a running cast of another book is not attached', () async {
    cast = {
      ...idle(),
      'active': true,
      'device': 'fake-tv',
      'deviceName': 'Fake TV',
      'itemId': 'other',
      'position': 77.0,
      'state': 'playing',
      'playing': true,
    };
    final c = controller();
    await CastSession.instance.attach(c);
    expect(c.casting, isFalse);
    expect(CastSession.instance.active, isTrue);
    await c.close();
  });

  test('the cast volume steps 0.05 per crown step', () async {
    final c = await casting();
    final volume = CastSession.instance.volumeFor(c);
    expect(volume.active, isTrue);
    expect(await volume.step(1), closeTo(0.55, 1e-9));
    expect(lastControl(), containsPair('volumeDelta', 0.05));
    expect(await volume.step(-2), closeTo(0.45, 1e-9));
    await CastSession.instance.stop();
    expect(volume.active, isFalse);
    await c.close();
  });

  test('polls only while watched, on screen and not ambient', () async {
    final session = CastSession.instance;
    final c = await casting();
    expect(session.polling, isFalse);
    session.watch();
    expect(session.polling, isTrue);
    AmbientModeListener.instance.value = true;
    expect(session.polling, isFalse);
    AmbientModeListener.instance.value = false;
    expect(session.polling, isTrue);
    AppVisibility.instance.value = false;
    expect(session.polling, isFalse);
    AppVisibility.instance.value = true;
    session.unwatch();
    expect(session.polling, isFalse);
    await session.stop();
    await c.close();
  });

  group('cast page', () {
    setUp(() => CastPage.emptyRetry = const Duration(milliseconds: 10));

    // Lets the real-async work (HTTP mock, files) run until [done].
    Future<void> settle(WidgetTester tester, bool Function() done) async {
      for (var i = 0; i < 100 && !done(); i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)),
        );
        await tester.pump();
      }
      await tester.pump(const Duration(milliseconds: 400));
      expect(done(), isTrue);
    }

    Future<void> open(WidgetTester tester, AudioPlayerController c) async {
      useWatchScreen(tester);
      fakeCrown();
      await tester.pumpWidget(
        watchApp(
          Builder(
            builder: (context) => Scaffold(
              body: Center(
                child: TextButton(
                  onPressed: () => openCast(context, c),
                  child: const Text('open'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await settle(
        tester,
        () =>
            find.byKey(const Key('cast-message')).evaluate().isNotEmpty ||
            find.text('Fake speaker').evaluate().isNotEmpty,
      );
    }

    testWidgets('lists the devices; a tap casts there', (tester) async {
      // No session to post first (covered above): only the cast request.
      final c = controller()
        ..sessionId = ''
        ..debugPlaying = false;
      await open(tester, c);
      expect(find.text('Fake speaker'), findsOneWidget);
      expect(find.text('Fake TV'), findsOneWidget);
      expect(find.byKey(const Key('cast-this-watch')), findsNothing);
      await expectAccessible(tester);
      await tester.tap(find.byKey(const Key('cast-device-fake-tv')));
      await settle(tester, () => find.text('open').evaluate().isNotEmpty);
      expect(c.casting, isTrue);
      expect(find.text('open'), findsOneWidget);
    });

    testWidgets('casting: "This watch" stops it', (tester) async {
      late AudioPlayerController c;
      await tester.runAsync(() async => c = await casting());
      await open(tester, c);
      expect(find.byKey(const Key('cast-volume-up')), findsOneWidget);
      await tester.tap(find.byKey(const Key('cast-this-watch')));
      await settle(tester, () => find.text('open').evaluate().isNotEmpty);
      expect(c.casting, isFalse);
      expect(lastControl()['action'], 'stop');
      await tester.runAsync(c.close);
    });

    testWidgets('unreachable service: a message and Retry', (tester) async {
      castDown = true;
      final c = controller();
      await open(tester, c);
      expect(find.text('Cast service unreachable'), findsOneWidget);
      castDown = false;
      await tester.tap(find.byKey(const Key('cast-retry')));
      await settle(tester, () => find.text('Fake TV').evaluate().isNotEmpty);
      expect(find.text('Fake TV'), findsOneWidget);
    });

    testWidgets('no devices: asks again a few times', (tester) async {
      CastPage.emptyRetry = const Duration(seconds: 2);
      devices = [];
      final c = controller();
      await open(tester, c);
      expect(find.text('No cast devices found'), findsOneWidget);
      devices = [..._devices];
      await tester.pump(const Duration(seconds: 2));
      await settle(tester, () => find.text('Fake TV').evaluate().isNotEmpty);
      expect(find.text('Fake TV'), findsOneWidget);
    });
  });

  group('player', () {
    Future<void> show(
      WidgetTester tester,
      AudioPlayerController c, {
      double size = 192,
    }) async {
      useWatchScreen(tester, size: size);
      await tester.pumpWidget(
        watchApp(Scaffold(body: PlayerViewPage(playerController: c))),
      );
      await tester.pump();
    }

    Size sizeOf(WidgetTester tester, String tooltip) => tester.getSize(
      find
          .ancestor(
            of: find.byTooltip(tooltip),
            matching: find.byType(IconButton),
          )
          .first,
    );

    for (final side in [192.0, 227.0]) {
      testWidgets('big buttons at $side dp', (tester) async {
        await show(tester, controller(), size: side);
        final k = side / 192;
        // Play: a filled circle of 56-64 dp (x k); skips 56 (x k).
        expect(sizeOf(tester, 'Play').width, greaterThanOrEqualTo(56 * k));
        expect(
          sizeOf(tester, 'Back 30 seconds').width,
          greaterThanOrEqualTo(56 * k - 0.5),
        );
        for (final t in ['Previous chapter', 'Next chapter', 'Cast']) {
          expect(sizeOf(tester, t).width, greaterThanOrEqualTo(48));
        }
        expect(find.byIcon(Icons.cast), findsOneWidget);
        expect(find.byKey(const Key('casting-badge')), findsNothing);
      });
    }

    testWidgets('casting: the badge, the cast icon and the cast state', (
      tester,
    ) async {
      late AudioPlayerController c;
      await tester.runAsync(() async => c = await casting());
      await show(tester, c);
      expect(find.text('Fake TV'), findsOneWidget);
      expect(find.bySemanticsLabel('Casting to Fake TV'), findsOneWidget);
      // In the badge and on the Cast button.
      expect(find.byIcon(Icons.cast_connected), findsNWidgets(2));
      // The cast plays; the watch doesn't.
      expect(find.byTooltip('Pause'), findsOneWidget);
      expect(CastSession.instance.polling, isTrue);
      await tester.pumpWidget(const SizedBox());
      expect(CastSession.instance.polling, isFalse);
      await tester.runAsync(CastSession.instance.stop);
      await tester.runAsync(c.close);
    });
  });

  test('RemoteVolume is the crown hook', () {
    final c = controller();
    expect(CastSession.instance.volumeFor(c), isA<RemoteVolume>());
  });
}
