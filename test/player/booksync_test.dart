// booksync fork: post cadence, stale-clobber guard, free-space check.
import 'dart:convert';
import 'dart:io';

import 'package:abs_wear/player/darts/audio_player.dart';
import 'package:abs_wear/player/darts/booksync.dart';
import 'package:abs_wear/player/darts/download_manager.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

import '../helpers/helpers.dart';

const _server = 'http://abs.test';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  late List<String> requests;
  late List<String> bodies;
  late Map<String, http.Response> answers;
  late Duration delay;
  // Posts to answer 503 before the usual answers.
  var failPosts = 0;
  final savedRetryDelays = AudioPlayerController.networkRetryDelays;

  setUp(() {
    root = Directory.systemTemp.createTempSync('abs_booksync_test');
    PathProviderPlatform.instance = FakePathProvider(root.path);
    requests = [];
    bodies = [];
    answers = {};
    delay = Duration.zero;
    failPosts = 0;
    BookSyncMetrics.disabled = true;
  });

  tearDown(() async {
    await AudioPlayerController.lastClose;
    BookSyncPlatform.debugFreeBytes = null;
    BookSyncPlatform.debugTransport = null;
    AudioPlayerController.networkRetryDelays = savedRetryDelays;
    root.deleteSync(recursive: true);
  });

  final client = MockClient((request) async {
    final key = '${request.method} ${request.url.path}';
    requests.add(key);
    bodies.add(request.body);
    if (delay > Duration.zero) await Future<void>.delayed(delay);
    if (key == 'POST /api/session/s1/sync' && failPosts > 0) {
      failPosts--;
      return http.Response('', 503);
    }
    return answers[key] ?? http.Response(jsonEncode(const {}), 200);
  });

  AudioPlayerController controller() => AudioPlayerController(client: client)
    ..serverUrl = _server
    ..user = 'u'
    ..libraryItemId = 'li_1'
    ..sessionId = 's1'
    ..duration = 600;

  void serverProgress(double time, int lastUpdate) =>
      answers['GET /api/me/progress/li_1'] = http.Response(
        jsonEncode({'currentTime': time, 'lastUpdate': lastUpdate}),
        200,
      );

  Map<String, dynamic> lastPost() =>
      jsonDecode(bodies[requests.lastIndexOf('POST /api/session/s1/sync')])
          as Map<String, dynamic>;

  int now() => DateTime.now().millisecondsSinceEpoch;

  test('playing posts on every one-minute tick', () async {
    expect(AudioPlayerController.postEveryTicks, 1);
    final c = controller()..debugPlaying = true;
    serverProgress(0, 1);
    for (var i = 1; i <= 3; i++) {
      await c.seekToBookTime(i * 60);
      await c.periodicSync();
    }
    expect(
      requests.where((r) => r == 'POST /api/session/s1/sync'),
      hasLength(3),
    );
    expect(lastPost(), containsPair('currentTime', 180));
    c.debugPlaying = null;
    await c.close();
  });

  test('every post first reads the server progress', () async {
    final c = controller()..debugPlaying = true;
    await c.periodicSync();
    expect(requests, [
      'GET /api/me/progress/li_1',
      'POST /api/session/s1/sync',
    ]);
    c.debugPlaying = null;
    await c.close();
  });

  test(
    'newer progress from another device is adopted, not clobbered',
    () async {
      final c = controller()..debugPlaying = true;
      await c.seekToBookTime(100);
      // Seeked here at 100, then the desktop wrote 500 later.
      await Future<void>.delayed(const Duration(milliseconds: 5));
      serverProgress(500, now() + 1000);
      await c.periodicSync();
      // Adopted, and not posted back: the server already has it, and a
      // post would only move its lastUpdate on (BSYNC-e9ner3).
      expect(requests, isNot(contains('POST /api/session/s1/sync')));
      expect(c.bookPosition, 500);

      // Next tick: the server now holds what the watch posted; no adopt.
      requests.clear();
      bodies.clear();
      serverProgress(500, now() - 10);
      await c.seekToBookTime(520);
      await c.periodicSync();
      expect(lastPost(), containsPair('currentTime', 520));
      c.debugPlaying = null;
      await c.close();
    },
  );

  test('a seek on the watch after the other write wins', () async {
    final c = controller()..debugPlaying = true;
    serverProgress(500, now() - 1000);
    await c.seekToBookTime(100);
    await c.periodicSync();
    expect(lastPost(), containsPair('currentTime', 100));
    c.debugPlaying = null;
    await c.close();
  });

  test('server progress older than the last post is not adopted', () async {
    final c = controller()..debugPlaying = true;
    serverProgress(0, 1);
    await c.seekToBookTime(100);
    await c.periodicSync(); // posts 100; _lastPostAt = now
    serverProgress(30, now() - 60000);
    await c.periodicSync();
    expect(lastPost(), containsPair('currentTime', 100));
    c.debugPlaying = null;
    await c.close();
  });

  test('an unreachable progress check still posts', () async {
    final c = controller()..debugPlaying = true;
    answers['GET /api/me/progress/li_1'] = http.Response('', 500);
    await c.seekToBookTime(42);
    await c.periodicSync();
    expect(lastPost(), containsPair('currentTime', 42));
    c.debugPlaying = null;
    await c.close();
  });

  group('Play on an already-open book (warm reopen)', () {
    // The watch played to 100 and paused (posted), then another device
    // wrote 500; the controller stayed open, so no resume check ran.
    Future<AudioPlayerController> pausedAt100() async {
      final c = controller()..debugPlaying = true;
      serverProgress(0, 1);
      await c.seekToBookTime(100);
      await c.periodicSync();
      expect(lastPost(), containsPair('currentTime', 100));
      c.debugPlaying = false;
      await Future<void>.delayed(const Duration(milliseconds: 5));
      return c;
    }

    test('adopts newer server progress before playing', () async {
      final c = await pausedAt100();
      serverProgress(500, now() + 1000);
      await c.togglePlayPause();
      expect(c.debugPlaying, isTrue);
      expect(c.bookPosition, 500);
      // Its next post keeps the newer position, not the stale 100.
      await c.periodicSync();
      expect(lastPost(), containsPair('currentTime', 500));
      c.debugPlaying = null;
      await c.close();
    });

    test('keeps its own position when the server is older', () async {
      final c = await pausedAt100();
      serverProgress(30, now() - 60000);
      await c.togglePlayPause();
      expect(c.debugPlaying, isTrue);
      expect(c.bookPosition, 100);
      c.debugPlaying = null;
      await c.close();
    });

    test('offline: plays without asking the server', () async {
      final c = await pausedAt100();
      serverProgress(500, now() + 1000);
      c.isOffline = true;
      requests.clear();
      await c.togglePlayPause();
      expect(c.debugPlaying, isTrue);
      expect(c.bookPosition, 100);
      expect(requests, isEmpty);
      c
        ..isOffline = false
        ..debugPlaying = null;
      await c.close();
    });

    test('a slow server times out and the watch plays', () async {
      final c = await pausedAt100();
      serverProgress(500, now() + 1000);
      delay = const Duration(seconds: 3);
      final sw = Stopwatch()..start();
      await c.togglePlayPause();
      expect(sw.elapsed, lessThan(const Duration(milliseconds: 2500)));
      expect(c.debugPlaying, isTrue);
      expect(c.bookPosition, 100);
      delay = Duration.zero;
      c.debugPlaying = null;
      await c.close();
    });

    // booksync 2tb1: it used to cancel, so Alex had to tap Play a few times.
    test('a second tap during the check is the same play', () async {
      final c = await pausedAt100();
      serverProgress(500, now() + 1000);
      delay = const Duration(milliseconds: 200);
      final first = c.togglePlayPause();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await c.togglePlayPause();
      await first;
      expect(c.debugPlaying, isTrue);
      // The newer position is still adopted.
      expect(c.bookPosition, 500);
      delay = Duration.zero;
      c.debugPlaying = null;
      await c.close();
    });
  });

  group('offline stops and paused re-posts (BSYNC-e9ner3)', () {
    int posts() =>
        requests.where((r) => r == 'POST /api/session/s1/sync').length;

    /// Lets the network-back retries (shortened, see setUp) run.
    Future<void> retries(int ms) =>
        Future<void>.delayed(Duration(milliseconds: ms));

    /// Waits (up to 2 s) until [done].
    Future<void> until(bool Function() done) async {
      for (var i = 0; i < 400 && !done(); i++) {
        await retries(5);
      }
    }

    setUp(() {
      AudioPlayerController.networkRetryDelays = const [
        Duration(milliseconds: 20),
        Duration(milliseconds: 40),
        Duration(milliseconds: 80),
      ];
    });

    test('a stop without network fails at once, without requests', () async {
      final c = controller();
      serverProgress(0, 1);
      await c.seekToBookTime(100);
      BookSyncPlatform.debugTransport = Transport.none;
      await c.syncOpenSession(); // the pause's sync
      expect(requests, isEmpty);
      expect(c.retryAt, isNotNull);
      await c.close();
    });

    test('the network coming back sends the stop within a second', () async {
      final c = controller();
      serverProgress(0, 1);
      await c.seekToBookTime(100);
      BookSyncPlatform.debugTransport = Transport.none;
      await c.syncOpenSession();
      expect(posts(), 0);

      BookSyncPlatform.debugTransport = Transport.wifi;
      c.debugNetworkUp();
      await until(() => posts() == 1);
      expect(requests, [
        'GET /api/me/progress/li_1',
        'POST /api/session/s1/sync',
      ]);
      expect(lastPost(), containsPair('currentTime', 100));
      expect(c.retryAt, isNull);

      // Delivered: later network events and ticks send nothing more.
      c.debugNetworkUp();
      await retries(200);
      await c.periodicSync();
      expect(posts(), 1);
      await c.close();
    });

    test('a failed retry is tried again, not dropped', () async {
      final c = controller();
      serverProgress(0, 1);
      await c.seekToBookTime(100);
      BookSyncPlatform.debugTransport = Transport.none;
      await c.syncOpenSession();

      // Back, but the first attempt can't reach the server yet (e.g. the
      // tailnet route is still coming up).
      BookSyncPlatform.debugTransport = Transport.wifi;
      failPosts = 1;
      c.debugNetworkUp();
      await until(() => posts() == 2);
      expect(posts(), 2);
      expect(lastPost(), containsPair('currentTime', 100));
      expect(c.retryAt, isNull);
      await c.close();
    });

    test('an owed stop waits until the server progress can be read', () async {
      final c = controller();
      serverProgress(0, 1);
      await c.seekToBookTime(100);
      BookSyncPlatform.debugTransport = Transport.none;
      await c.syncOpenSession();

      BookSyncPlatform.debugTransport = Transport.wifi;
      answers['GET /api/me/progress/li_1'] = http.Response('', 502);
      c.debugNetworkUp();
      await until(() => requests.length >= 2);
      expect(requests, everyElement('GET /api/me/progress/li_1'));
      serverProgress(0, 1);
      await until(() => posts() == 1);
      expect(posts(), 1);
      expect(lastPost(), containsPair('currentTime', 100));
      await c.close();
    });

    test("a stop older than another device's write is not sent", () async {
      final c = controller();
      serverProgress(0, 1);
      await c.seekToBookTime(100);
      BookSyncPlatform.debugTransport = Transport.none;
      await c.syncOpenSession();

      // While the watch was offline, the desktop played on to 300.
      await Future<void>.delayed(const Duration(milliseconds: 5));
      serverProgress(300, now());
      BookSyncPlatform.debugTransport = Transport.wifi;
      c.debugNetworkUp();
      await until(() => c.bookPosition == 300);
      await retries(200);
      expect(posts(), 0);
      expect(c.bookPosition, 300);
      expect(c.retryAt, isNull);
      await c.close();
    });

    test('paused after adopting: the minute tick posts nothing', () async {
      final c = controller();
      serverProgress(0, 1);
      await c.seekToBookTime(100);
      await c.syncOpenSession();
      expect(posts(), 1);
      await Future<void>.delayed(const Duration(milliseconds: 5));
      serverProgress(300, now());
      await c.syncOpenSession(); // e.g. settled() before the library shows
      expect(c.bookPosition, 300);
      for (var i = 0; i < 3; i++) {
        await c.periodicSync();
      }
      expect(posts(), 1);
      await c.close();
    });

    test(
      'a paused position a few ms off the last sync is not re-posted',
      () async {
        final c = controller();
        serverProgress(0, 1);
        await c.seekToBookTime(100);
        await c.syncOpenSession();
        // The player reports a seek target slightly off.
        await c.seekToBookTime(100.03);
        await c.periodicSync();
        expect(posts(), 1);
        // A real move is.
        await c.seekToBookTime(130);
        await c.periodicSync();
        expect(posts(), 2);
        await c.close();
      },
    );
  });

  test(
    'the badge shows while the current track streams, not once local',
    () async {
      BookSyncPlatform.debugTransport = Transport.wifi;
      const part1 = BookTrack(
        index: 1,
        startOffset: 0,
        duration: 300,
        contentUrl: '/api/items/li_1/file/111',
        filename: 'a.mp3',
        ino: '111',
        size: 10,
      );
      const part2 = BookTrack(
        index: 2,
        startOffset: 300,
        duration: 300,
        contentUrl: '/api/items/li_1/file/222',
        filename: 'b.mp3',
        ino: '222',
        size: 10,
      );
      final c = controller()..tracks = const [part1, part2];
      final dir = Directory(await c.localDirPath())
        ..createSync(recursive: true);
      // Partial download: track 1 (current) streams, track 2 is on disk.
      localTrackFile(dir.path, part2).writeAsStringSync('x');
      await c.reloadSources();
      await pumpEventQueue();
      expect(c.streamingVia.value, Transport.wifi);

      // Paused and not loaded yet: the badge follows the pending position.
      await c.seekToBookTime(400);
      await pumpEventQueue();
      expect(c.streamingVia.value, isNull);
      await c.seekToBookTime(100);
      await pumpEventQueue();
      expect(c.streamingVia.value, Transport.wifi);

      // Download finished: the badge goes, without waiting for playback.
      localTrackFile(dir.path, part1).writeAsStringSync('x');
      await c.reloadSources();
      await pumpEventQueue();
      expect(c.streamingVia.value, isNull);
      await c.close();
    },
  );

  test('a download that would leave under 1 GB free is refused', () async {
    final c = controller()
      ..tracks = [
        BookTrack.fromJson(
          const {
            'index': 1,
            'startOffset': 0,
            'duration': 600,
            'contentUrl': '/api/items/li_1/file/111',
            'metadata': {'filename': 'a.mp3'},
            'mimeType': 'audio/mpeg',
          },
          const {'111': 500 << 20},
        ),
      ];
    BookSyncPlatform.debugFreeBytes = (1 << 30) + (400 << 20);
    expect(await c.downloadBook(), DownloadResult.noSpace);
    expect(await c.bytesStillToDownload(await c.localDirPath()), 500 << 20);
    await c.close();
  });
}
