// booksync fork: a losing watch position becomes a bookmark and a journal
// line, never silently dropped; a re-cut book's old download posts nothing
// (BSYNC-qazmzm).
import 'dart:convert';
import 'dart:io';

import 'package:abs_wear/player/darts/audio_player.dart';
import 'package:abs_wear/player/darts/booksync.dart';
import 'package:abs_wear/player/darts/superseded.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

import '../helpers/helpers.dart';

const _server = 'http://abs.test';
const _deviceInfo = MethodChannel('dev.fluttercommunity.plus/device_info');
const _androidBuild = <String, Object?>{
  'version': {
    'baseOS': '',
    'codename': 'REL',
    'incremental': '1',
    'previewSdkInt': 0,
    'release': '16',
    'sdkInt': 36,
    'securityPatch': '2026-10-01',
  },
  'board': 'test',
  'bootloader': 'test',
  'brand': 'test',
  'device': 'test',
  'display': 'test',
  'fingerprint': 'test',
  'hardware': 'test',
  'host': 'test',
  'id': 'test',
  'manufacturer': 'test',
  'model': 'test',
  'product': 'test',
  'name': 'test',
  'supported32BitAbis': <String>[],
  'supported64BitAbis': <String>[],
  'supportedAbis': <String>[],
  'tags': 'release-keys',
  'time': 0,
  'type': 'user',
  'isPhysicalDevice': false,
  'freeDiskSize': 0,
  'totalDiskSize': 0,
  'systemFeatures': <String>[],
  'isLowRamDevice': false,
  'physicalRamSize': 0,
  'availableRamSize': 0,
};

Map<String, dynamic> _track(int index, double start, double duration) => {
  'index': index,
  'startOffset': start,
  'duration': duration,
  'contentUrl': '/api/items/li_1/file/${110 + index}',
  'metadata': {'filename': '$index.mp3'},
  'mimeType': 'audio/mpeg',
};

/// The book as downloaded: two 300 s files.
final List<Map<String, dynamic>> _oldTracks = [
  _track(1, 0, 300),
  _track(2, 300, 300),
];

/// The book after a re-cut on the server: the first file 20 s shorter.
final List<Map<String, dynamic>> _newTracks = [
  _track(1, 0, 280),
  _track(2, 280, 300),
];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  late List<String> requests;
  late List<String> bodies;
  late Map<String, Future<http.Response> Function()> routes;
  late http.Client client;
  final updatedAt = DateTime.now().millisecondsSinceEpoch - 600000;

  setUp(() {
    root = Directory.systemTemp.createTempSync('abs_superseded_test');
    Directory('${root.path}/external').createSync();
    PathProviderPlatform.instance = FakePathProvider(root.path);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_deviceInfo, (call) async => _androidBuild);
    BookSyncMetrics.disabled = true;
    Superseded.journal.clear();
    requests = [];
    bodies = [];
    routes = {};
    client = MockClient((request) async {
      final key = '${request.method} ${request.url.path}';
      requests.add(key);
      bodies.add(request.body);
      return await routes[key]?.call() ?? http.Response('', 404);
    });
  });

  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_deviceInfo, null);
    await AudioPlayerController.lastClose;
    BookSyncPlatform.debugTransport = null;
    BookSyncMetrics.disabled = true;
    root.deleteSync(recursive: true);
  });

  http.Response ok([Object body = const {}]) =>
      http.Response(jsonEncode(body), 200);

  File progressFile() {
    final key = '$_server|u|li_1'.hashCode.toUnsigned(32);
    return File('${root.path}/support/offline_progress/$key.json');
  }

  Map<String, dynamic> progress() =>
      jsonDecode(progressFile().readAsStringSync()) as Map<String, dynamic>;

  /// Offline progress: [time], 2 h listened, saved 10 min ago.
  void writePending(double time, {List<double>? trackDurations}) {
    progressFile()
      ..parent.createSync(recursive: true)
      ..writeAsStringSync(
        jsonEncode({
          'server': _server,
          'user': 'u',
          'itemId': 'li_1',
          'duration': 600,
          'currentTime': time,
          'listenedMs': 7200000,
          'updatedAt': updatedAt,
          'pending': true,
          'trackDurations': ?trackDurations,
        }),
      );
  }

  /// A downloaded book: session.json with [tracks] and their files.
  Directory download(List<Map<String, dynamic>> tracks) {
    final dir = Directory('${root.path}/docs/li_1')
      ..createSync(recursive: true);
    for (final t in tracks) {
      final ino = (t['contentUrl'] as String).split('/').last;
      File(
        '${dir.path}/${(t['index'] as int).toString().padLeft(3, '0')}_$ino.mp3',
      ).writeAsStringSync('');
    }
    File('${dir.path}/session.json').writeAsStringSync(
      jsonEncode({
        'server': _server,
        'itemId': 'li_1',
        'duration': 600,
        'currentTime': 0,
        'audioTracks': tracks,
      }),
    );
    return dir;
  }

  void serverProgress(double time, int lastUpdate) =>
      routes['GET /api/me/progress/li_1'] = () async =>
          ok({'currentTime': time, 'lastUpdate': lastUpdate});

  void session(double time, List<Map<String, dynamic>> tracks) {
    routes['POST /api/items/li_1/play'] = () async => ok({
      'id': 's1',
      'currentTime': time,
      'duration': 600,
      'audioTracks': tracks,
    });
    routes['POST /api/session/s1/sync'] = () async => ok();
    routes['POST /api/session/s1/close'] = () async => ok();
  }

  List<Map<String, dynamic>> bookmarkPosts() => [
    for (var i = 0; i < requests.length; i++)
      if (requests[i] == 'POST /api/me/item/li_1/bookmark')
        jsonDecode(bodies[i]) as Map<String, dynamic>,
  ];

  List<Map<String, dynamic>> journalFile() {
    final f = File('${root.path}/external/superseded.jsonl');
    if (!f.existsSync()) return const [];
    return [
      for (final l in f.readAsLinesSync())
        jsonDecode(l) as Map<String, dynamic>,
    ];
  }

  Future<void> settle() =>
      Future<void>.delayed(const Duration(milliseconds: 50));

  Future<void> push() => http.runWithClient(
    () => AudioPlayerController.pushLocalProgress(_server, 't', 'u'),
    () => client,
  );

  group('Superseded', () {
    Future<bool> rec(double pos, double? serverPos, {int lastUpdate = 5}) =>
        Superseded.record(
          server: _server,
          user: 'u',
          itemId: 'li_1',
          pos: pos,
          listenedMs: 1000,
          serverPos: serverPos,
          serverLastUpdate: lastUpdate,
          localUpdatedAt: DateTime(2026, 11, 26, 21, 5).millisecondsSinceEpoch,
          reason: 'test',
        );

    test('titles name when the position was saved', () {
      expect(
        Superseded.titleFor(
          DateTime(2026, 11, 26, 21, 5).millisecondsSinceEpoch,
        ),
        'Watch offline 11-26 21:05',
      );
    });

    test('a position under 30 s from the server is not kept', () async {
      expect(await rec(100, 120), isFalse);
      expect(await Superseded.queued(_server, 'u'), isEmpty);
      expect(journalFile(), isEmpty);
    });

    test('a kept position is journaled and queued once', () async {
      expect(await rec(9000, 100), isTrue);
      expect(await rec(9000.2, 100), isFalse, reason: 'same loss again');
      expect(await Superseded.queued(_server, 'u'), [
        {
          'server': _server,
          'user': 'u',
          'itemId': 'li_1',
          'time': 9000.0,
          'title': 'Watch offline 11-26 21:05',
        },
      ]);
      final line = journalFile().single;
      expect(line['ts'], isA<int>());
      expect(line['localUpdatedAt'], isA<int>());
      expect(
        line
          ..remove('ts')
          ..remove('localUpdatedAt'),
        {
          'item': 'li_1',
          'pos': 9000.0,
          'listenedMs': 1000,
          'serverPos': 100.0,
          'serverLastUpdate': 5,
          'reason': 'test',
          'oldFiles': false,
          'title': 'Watch offline 11-26 21:05',
          'user': 'u',
        },
      );
    });

    test('flush keeps bookmarks the server did not take', () async {
      await rec(9000, 100);
      var code = 503;
      Future<http.Response> post(Uri url, String body) async {
        requests.add('POST ${url.path}');
        bodies.add(body);
        return http.Response('', code);
      }

      await Superseded.flush(_server, 'u', post);
      expect(await Superseded.queued(_server, 'u'), hasLength(1));
      code = 200;
      await Superseded.flush(_server, 'u', post);
      expect(await Superseded.queued(_server, 'u'), isEmpty);
      expect(bookmarkPosts().last, {
        'time': 9000.0,
        'title': 'Watch offline 11-26 21:05',
      });
    });

    test('flush stops at a network error and keeps the rest', () async {
      await rec(9000, 100);
      await rec(5000, 100, lastUpdate: 6);
      await Superseded.flush(
        _server,
        'u',
        (url, body) async => throw const SocketException('down'),
      );
      expect(await Superseded.queued(_server, 'u'), hasLength(2));
    });

    test('re-cut: track count or a duration over 0.5 s differs', () {
      expect(Superseded.recut([300, 300], [300.2, 299.9]), isFalse);
      expect(Superseded.recut([300, 300], [280, 300]), isTrue);
      expect(Superseded.recut([300, 300], [600]), isTrue);
      expect(Superseded.recut(null, [600]), isFalse);
      expect(Superseded.recut(const [], [600]), isFalse);
      // HLS sessions: the item's file tracks count.
      expect(
        Superseded.trackDurationsOf({
          'audioTracks': [
            {'contentUrl': '/hls/s1/output.m3u8', 'duration': 600},
          ],
          'libraryItem': {
            'media': {
              'tracks': [
                {'duration': 280},
                {'duration': 300},
              ],
            },
          },
        }),
        [280.0, 300.0],
      );
    });
  });

  group('opening a book online', () {
    test(
      'offline progress older than a server write becomes a bookmark',
      () async {
        writePending(9000);
        session(100, _oldTracks);
        serverProgress(100, updatedAt + 60000);
        routes['POST /api/me/item/li_1/bookmark'] = () async => ok();
        final c = AudioPlayerController(client: client);
        expect(
          await c.setupPlayer('li_1', _server, 't', userName: 'u'),
          isTrue,
        );
        await settle();
        expect(c.bookPosition, 100, reason: 'the newer server write wins');
        expect(bookmarkPosts(), [
          {'time': 9000.0, 'title': Superseded.titleFor(updatedAt)},
        ]);
        expect(journalFile().single, containsPair('reason', 'open'));
        expect(journalFile().single, containsPair('serverPos', 100.0));
        expect(await Superseded.queued(_server, 'u'), isEmpty);
        // Nothing posts the watch's old position.
        for (var i = 0; i < requests.length; i++) {
          if (requests[i].startsWith('POST /api/session')) {
            expect(bodies[i], isNot(contains('9000')));
          }
        }
        await http.runWithClient(c.close, () => client);
      },
    );

    test('within 30 s of the server: no bookmark', () async {
      writePending(110);
      session(100, _oldTracks);
      serverProgress(100, updatedAt + 60000);
      final c = AudioPlayerController(client: client);
      await c.setupPlayer('li_1', _server, 't', userName: 'u');
      await settle();
      expect(bookmarkPosts(), isEmpty);
      expect(journalFile(), isEmpty);
      await http.runWithClient(c.close, () => client);
    });

    test('offline: the bookmark waits in the queue', () async {
      writePending(9000);
      session(100, _oldTracks);
      serverProgress(100, updatedAt + 60000);
      routes['POST /api/me/item/li_1/bookmark'] = () async =>
          http.Response('', 503);
      final c = AudioPlayerController(client: client);
      await c.setupPlayer('li_1', _server, 't', userName: 'u');
      await settle();
      expect(await Superseded.queued(_server, 'u'), hasLength(1));
      await http.runWithClient(c.close, () => client);

      // The next push (library page, online) sends it.
      routes['POST /api/me/item/li_1/bookmark'] = () async => ok();
      await push();
      expect(await Superseded.queued(_server, 'u'), isEmpty);
      expect(bookmarkPosts().last, containsPair('time', 9000.0));
    });

    test(
      'a re-cut book: the old download is stale and its position a bookmark',
      () async {
        final dir = download(_oldTracks);
        writePending(450, trackDurations: [300, 300]);
        // The server's position is older, but on the new timeline.
        session(100, _newTracks);
        serverProgress(100, updatedAt - 60000);
        routes['POST /api/me/item/li_1/bookmark'] = () async => ok();
        final c = AudioPlayerController(client: client);
        expect(
          await c.setupPlayer('li_1', _server, 't', userName: 'u'),
          isTrue,
        );
        await settle();
        expect(c.bookPosition, 100, reason: 'never the old-timeline 450');
        expect(bookmarkPosts(), [
          {'time': 450.0, 'title': Superseded.oldFilesTitle},
        ]);
        expect(File('${dir.path}/stale.json').existsSync(), isTrue);
        expect(await c.isDownloaded(), isFalse);
        // Not pending any more (a sync of the listening time then clears
        // it: the book no longer counts as downloaded).
        expect(
          !progressFile().existsSync() || progress()['pending'] == false,
          isTrue,
        );
        await http.runWithClient(c.close, () => client);
        for (var i = 0; i < requests.length; i++) {
          if (requests[i].startsWith('POST /api/session')) {
            expect(bodies[i], isNot(contains('450')));
          }
        }
      },
    );

    test('an unchanged download is not stale', () async {
      final dir = download(_oldTracks);
      writePending(450, trackDurations: [300, 300]);
      session(100, _oldTracks);
      serverProgress(100, updatedAt - 60000);
      final c = AudioPlayerController(client: client);
      await c.setupPlayer('li_1', _server, 't', userName: 'u');
      await settle();
      expect(File('${dir.path}/stale.json').existsSync(), isFalse);
      expect(c.bookPosition, 450, reason: 'the newer offline progress');
      expect(bookmarkPosts(), isEmpty);
      await http.runWithClient(c.close, () => client);
    });
  });

  group('pushLocalProgress', () {
    test('played elsewhere since: a bookmark, nothing patched', () async {
      writePending(9000, trackDurations: [300, 300]);
      serverProgress(100, updatedAt + 60000);
      routes['GET /api/items/li_1'] = () async => ok({
        'media': {'tracks': _oldTracks},
      });
      routes['POST /api/me/item/li_1/bookmark'] = () async => ok();
      await push();
      expect(requests, isNot(contains('PATCH /api/me/progress/li_1')));
      expect(bookmarkPosts().single, containsPair('time', 9000.0));
      expect(journalFile().single, containsPair('reason', 'push'));
      expect(progress(), containsPair('pending', false));
    });

    test('a re-cut book: a bookmark, not a PATCH, and stale', () async {
      final dir = download(_oldTracks);
      writePending(450, trackDurations: [300, 300]);
      serverProgress(100, updatedAt - 60000);
      routes['GET /api/items/li_1'] = () async => ok({
        'media': {'tracks': _newTracks},
      });
      routes['POST /api/me/item/li_1/bookmark'] = () async => ok();
      await push();
      expect(requests, isNot(contains('PATCH /api/me/progress/li_1')));
      expect(bookmarkPosts().single, {
        'time': 450.0,
        'title': Superseded.oldFilesTitle,
      });
      expect(File('${dir.path}/stale.json').existsSync(), isTrue);
      expect(progress(), containsPair('pending', false));
    });

    test('same files and newer: patched as before', () async {
      writePending(450, trackDurations: [300, 300]);
      serverProgress(100, updatedAt - 60000);
      routes['GET /api/items/li_1'] = () async => ok({
        'media': {'tracks': _oldTracks},
      });
      routes['PATCH /api/me/progress/li_1'] = () async => ok();
      await push();
      expect(requests, contains('PATCH /api/me/progress/li_1'));
      expect(bookmarkPosts(), isEmpty);
    });
  });

  group('a player that started offline', () {
    test('each one-minute offline save is journaled', () async {
      BookSyncMetrics.disabled = false;
      final c = AudioPlayerController(client: client)
        ..serverUrl = _server
        ..user = 'u'
        ..libraryItemId = 'li_1'
        ..sessionId = ''
        ..isOffline = true
        ..duration = 600;
      BookSyncPlatform.debugTransport = Transport.none;
      await c.seekToBookTime(50);
      await c.periodicSync();
      await c.seekToBookTime(120);
      await c.periodicSync();
      await settle();
      final lines = File(
        '${root.path}/external/booksync-metrics.jsonl',
      ).readAsLinesSync().map((l) => jsonDecode(l) as Map<String, dynamic>);
      expect(
        [
          for (final l in lines)
            if (l['event'] == 'save') l['pos'],
        ],
        [50.0, 120.0],
      );
      BookSyncMetrics.disabled = true;
      await c.close();
    });

    test(
      'reconnecting to a re-cut book: stays offline, posts nothing, stale',
      () async {
        final dir = download(_oldTracks);
        routes['POST /api/items/li_1/play'] = () async =>
            http.Response('', 500);
        final c = AudioPlayerController(client: client);
        expect(
          await c.setupPlayer('li_1', _server, 't', userName: 'u'),
          isTrue,
        );
        expect(c.isOffline, isTrue);
        await c.seekToBookTime(450);

        session(100, _newTracks);
        // The close goes out on its own client.
        await http.runWithClient(() async {
          await c.periodicSync();
          await settle();
        }, () => client);
        expect(c.isOffline, isTrue);
        expect(File('${dir.path}/stale.json').existsSync(), isTrue);
        expect(
          jsonDecode(
            bodies[requests.lastIndexOf('POST /api/session/s1/close')],
          ),
          isEmpty,
          reason: 'the new session closes leaving the server as it is',
        );
        expect(requests, isNot(contains('POST /api/session/s1/sync')));
        expect(progress(), containsPair('pending', true));
        expect(progress(), containsPair('currentTime', 450));
        expect(progress(), containsPair('trackDurations', [300, 300]));

        // No more reconnect attempts.
        final plays = requests.where((r) => r.endsWith('/play')).length;
        await c.periodicSync();
        expect(requests.where((r) => r.endsWith('/play')), hasLength(plays));
        await c.close();
      },
    );
  });

  test(
    'an adopted server position keeps the watch one as a bookmark',
    () async {
      final c = AudioPlayerController(client: client)
        ..serverUrl = _server
        ..user = 'u'
        ..libraryItemId = 'li_1'
        ..sessionId = 's1'
        ..duration = 600;
      routes['POST /api/session/s1/sync'] = () async => ok();
      routes['POST /api/me/item/li_1/bookmark'] = () async => ok();
      serverProgress(0, 1);
      await c.seekToBookTime(100);
      await Future<void>.delayed(const Duration(milliseconds: 5));
      // Another device wrote after the watch's seek.
      serverProgress(400, DateTime.now().millisecondsSinceEpoch);
      await c.syncOpenSession();
      await settle();
      expect(c.bookPosition, 400);
      expect(bookmarkPosts().single, containsPair('time', 100.0));
      expect(journalFile().single, containsPair('reason', 'adopt'));
      await c.close();
    },
  );
}
