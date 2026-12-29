// booksync (BSYNC-n91xfm): downloading a book that is not open.
import 'dart:convert';
import 'dart:io';

import 'package:abs_wear/login/data/auth_session.dart';
import 'package:abs_wear/player/darts/booksync.dart';
import 'package:abs_wear/player/darts/download_manager.dart';
import 'package:abs_wear/player/darts/headless_download.dart';
import 'package:abs_wear/player/darts/remote_link.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _channel = MethodChannel('download_keep_alive');

Map<String, Object?> item() => {
  'media': {
    'duration': 120,
    'coverPath': '/x/cover.jpg',
    'metadata': {
      'title': 'Book B',
      'authors': [
        {'name': 'A. Uthor'},
      ],
    },
    'chapters': [
      {'id': 0, 'start': 0, 'end': 60, 'title': 'One'},
    ],
    'tracks': [
      for (var i = 1; i <= 2; i++)
        {
          'index': i,
          'ino': '10$i',
          'startOffset': (i - 1) * 60.0,
          'duration': 60.0,
          'contentUrl': '/api/items/bk/file/10$i',
          'mimeType': 'audio/mpeg',
          'metadata': {'filename': '$i.mp3'},
        },
    ],
  },
  'libraryFiles': [
    for (var i = 1; i <= 2; i++)
      {
        'ino': '10$i',
        'metadata': {'size': 1000},
      },
  ],
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  BookSyncMetrics.disabled = true;
  late Directory docs;
  late List<String> urls;
  late HeadlessDownloads hd;
  var free = 1 << 40;

  HeadlessDownloads make() => HeadlessDownloads(
    client: MockClient((r) async {
      urls.add(r.url.path);
      if (r.url.path == '/api/items/bk') {
        return http.Response(jsonEncode(item()), 200);
      }
      if (r.url.path == '/api/me/progress/bk') {
        return http.Response(jsonEncode({'currentTime': 33.5}), 200);
      }
      return http.Response('', 404); // the audio itself
    }),
    docs: () async => docs,
    freeBytes: (_) async => free,
  );

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    docs = Directory.systemTemp.createTempSync('abs_headless_test');
    urls = [];
    free = 1 << 40;
    AuthSession.instance.start('http://abs.test', 'tok', null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, (call) async => false);
    hd = make();
  });

  tearDown(() async {
    await DownloadManager.instance.cancelAll();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, null);
    AuthSession.instance.clear();
    docs.deleteSync(recursive: true);
  });

  test('queues the job from the item, without a play session', () async {
    expect(await hd.download('bk'), 'done');
    final job = DownloadManager.instance.jobFor('bk')!;
    expect(job.tracks.map((t) => t.ino), ['101', '102']);
    expect(job.tracks.first.size, 1000);
    expect(job.title, 'Book B');
    expect(job.sessionMeta!['currentTime'], 33.5);
    expect(job.sessionMeta!['displayAuthor'], 'A. Uthor');
    expect(job.hasCover, isTrue);
    expect(urls.where((u) => u.contains('/session')), isEmpty);
    expect(await hd.download('bk'), 'noop'); // already queued
    expect((await hd.state())['bk'], isNotNull);
  });

  test('a full disk, a missing login', () async {
    free = 1000;
    expect(await hd.download('bk'), 'no_space');
    expect(DownloadManager.instance.jobFor('bk'), isNull);
    AuthSession.instance.clear();
    expect(await hd.download('bk'), 'unreachable');
  });

  test('state reports a complete folder, delete removes it', () async {
    final dir = Directory('${docs.path}/bk')..createSync();
    final tracks = (item()['media']! as Map)['tracks'] as List;
    final meta = {
      'audioTracks': tracks,
      'libraryItem': {'libraryFiles': item()['libraryFiles']},
    };
    File('${dir.path}/session.json').writeAsStringSync(jsonEncode(meta));
    File('${dir.path}/001_101.mp3').writeAsStringSync('a');
    expect(await hd.state(), isEmpty); // one track missing
    File('${dir.path}/002_102.mp3').writeAsStringSync('b');
    expect((await hd.state())['bk'], {'s': 'done'});
    expect(await hd.state(except: 'bk'), isEmpty);
    expect(await hd.download('bk'), 'noop');
    expect(await hd.delete('bk'), 'done');
    expect(dir.existsSync(), isFalse);
    expect(await hd.delete('bk'), 'noop');
  });

  test('the link polls with no book open, as an idle device', () async {
    final bodies = <Map<String, dynamic>>[];
    final link = RemoteLink(
      client: MockClient((r) async {
        bodies.add(jsonDecode(r.body) as Map<String, dynamic>);
        AuthSession.instance.clear(); // ends the loop
        return http.Response(
          jsonEncode({'commands': <Object?>[], 'serverTime': 1}),
          200,
        );
      }),
      screenOn: () => true,
      transport: () async => Transport.wifi,
      delay: (_) async {},
      installId: () async => 'w1',
      enabled: ValueNotifier(true),
      minGap: Duration.zero,
      watchSystem: false,
    );
    expect(link.active, isTrue);
    link.syncTick();
    await link.loop;
    expect(bodies, hasLength(1));
    final state = bodies.single['state'] as Map<String, dynamic>;
    expect(state['itemId'], '');
    expect(state['playing'], false);
    expect(link.active, isFalse); // logged out: no polling
  });
}
