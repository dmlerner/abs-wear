// Cascades would make the call sequences below harder to read.
// ignore_for_file: cascade_invocations
// booksync (browser remote): RemoteLink against a fake hub (a MockClient)
// and a fake player.
import 'dart:async';
import 'dart:convert';

import 'package:abs_wear/login/data/auth_session.dart';
import 'package:abs_wear/player/darts/booksync.dart';
import 'package:abs_wear/player/darts/remote_link.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

class FakeTarget extends ChangeNotifier implements RemoteTarget {
  @override
  String token = 'tok';
  @override
  String itemId = 'item1';
  @override
  String title = 'HPMOR';
  @override
  bool loaded = true;
  @override
  double position = 100;
  @override
  double duration = 1000;
  @override
  bool playing = false;
  @override
  double speed = 1;
  @override
  double? sleepLeft;
  @override
  bool casting = false;
  final calls = <String>[];

  @override
  bool get wouldPlay => !playing;

  @override
  Future<void> togglePlayPause() async {
    calls.add('toggle');
    playing = !playing;
    notifyListeners();
  }

  @override
  Future<void> jumpTo(double time) async => calls.add('jump $time');
  @override
  Future<void> seekRelative(double seconds) async => calls.add('skip $seconds');
  @override
  Future<void> setSpeed(double speed) async => calls.add('speed $speed');
  @override
  void setSleep(double seconds) => calls.add('sleep $seconds');
  @override
  Future<Map<String, Object?>?> downloadState() async => {
    itemId: {'s': 'none'},
  };
  @override
  Future<String> download(String id) async {
    calls.add('download $id');
    return id == itemId ? 'done' : 'not_open';
  }

  @override
  Future<String> deleteDownload(String id) async {
    calls.add('delete-download $id');
    return 'done';
  }
}

RemoteCommand cmd(
  int id,
  String action, {
  double? position,
  double? delta,
  double? speed,
  double? seconds,
  String? itemId,
  int? ts,
}) => RemoteCommand(
  id: id,
  action: action,
  position: position,
  delta: delta,
  speed: speed,
  seconds: seconds,
  itemId: itemId,
  ts: ts,
);

void main() {
  downloadCommandTests();
  TestWidgetsFlutterBinding.ensureInitialized();
  BookSyncMetrics.disabled = true;

  setUp(() => SharedPreferences.setMockInitialValues({}));

  group('expiry', () {
    test('play lives 20 s, the rest 90 s, by the server clock', () {
      expect(cmd(1, 'play', ts: 1000).expiredAt(21000), isFalse);
      expect(cmd(1, 'play', ts: 1000).expiredAt(21001), isTrue);
      expect(cmd(1, 'pause', ts: 1000).expiredAt(91000), isFalse);
      expect(cmd(1, 'seek', ts: 1000).expiredAt(91001), isTrue);
      expect(cmd(1, 'seek').expiredAt(999999), isFalse);
    });
  });

  group('execute', () {
    late FakeTarget t;
    late RemoteLink link;
    setUp(() {
      t = FakeTarget();
      link = RemoteLink(
        client: MockClient((_) async => http.Response('', 500)),
        watchSystem: false,
      );
    });

    test('play and pause toggle only when the state differs', () async {
      expect(await link.execute(cmd(1, 'pause'), t), 'noop');
      expect(await link.execute(cmd(2, 'play'), t), 'done');
      expect(await link.execute(cmd(3, 'play'), t), 'noop');
      expect(await link.execute(cmd(4, 'pause'), t), 'done');
      expect(t.calls, ['toggle', 'toggle']);
    });

    test('seek, skip, speed, sleep', () async {
      await link.execute(cmd(1, 'seek', position: 55), t);
      await link.execute(cmd(2, 'skip', delta: -30), t);
      await link.execute(cmd(3, 'speed', speed: 1.5), t);
      await link.execute(cmd(4, 'sleep', seconds: 900), t);
      await link.execute(cmd(5, 'sleep', seconds: 0), t);
      expect(t.calls, [
        'jump 55.0',
        'skip -30.0',
        'speed 1.5',
        'sleep 900.0',
        'sleep 0.0',
      ]);
      expect(await link.execute(cmd(6, 'seek'), t), 'unsupported');
      expect(await link.execute(cmd(7, 'dance'), t), 'unsupported');
    });
  });

  group('polling', () {
    late FakeTarget t;
    late List<Map<String, dynamic>> bodies;
    late List<Map<String, String>> headers;
    late List<Duration> delays;
    late bool screenOn;
    late Transport transport;
    late ValueNotifier<bool> enabled;
    late int nowMs;

    RemoteLink make(http.Client client, {Duration? minGap}) {
      return RemoteLink(
        client: client,
        now: () => DateTime.fromMillisecondsSinceEpoch(nowMs),
        transport: () async => transport,
        screenOn: () => screenOn,
        delay: (d) async => delays.add(d),
        installId: () async => 'abswear-test',
        enabled: enabled,
        pushDelay: Duration.zero,
        minGap: minGap ?? Duration.zero,
        watchSystem: false,
      );
    }

    http.Response ok(
      List<Map<String, Object?>> commands, [
      int serverTime = 5000,
    ]) => http.Response(
      jsonEncode({'commands': commands, 'serverTime': serverTime}),
      200,
    );

    setUp(() {
      t = FakeTarget();
      bodies = [];
      headers = [];
      delays = [];
      screenOn = true;
      transport = Transport.wifi;
      enabled = ValueNotifier(true);
      nowMs = 1000000;
    });

    MockClient scripted(http.Response Function(int n) reply) {
      var n = 0;
      return MockClient((request) async {
        expect(request.url.toString(), 'http://127.0.0.1:13379/remote/poll');
        headers.add(request.headers);
        bodies.add(jsonDecode(request.body) as Map<String, dynamic>);
        return reply(n++);
      });
    }

    test('ensureStarted polls as the idle device with no book (ABSW-t54bwj)',
        () async {
      AuthSession.instance.start('http://s', 'tok', null);
      addTearDown(AuthSession.instance.clear);
      final link = make(
        scripted((n) {
          AuthSession.instance.clear(); // ends the loop
          return ok([]);
        }),
      );
      link.ensureStarted();
      await link.loop;
      expect(bodies, hasLength(1));
      expect((bodies.first['device'] as Map)['id'], 'abswear-test');
    });

    test('sends the device and state, runs commands, acks them', () async {
      t
        ..playing = true
        ..sleepLeft = 600;
      final link = make(
        scripted((n) {
          if (n == 0) {
            return ok([
              {'id': 7, 'action': 'seek', 'position': 42, 'ts': 4000},
              {'id': 8, 'action': 'speed', 'speed': 1.25, 'ts': 4000},
            ]);
          }
          t.loaded = false; // ends the loop
          return ok([]);
        }),
      );
      link.bindController_(t);
      await link.loop;
      expect(headers.first['Authorization'], 'Bearer tok');
      final first = bodies.first;
      expect(first['wait'], 50);
      expect(first['ack'], 0);
      final device = first['device'] as Map<String, dynamic>;
      expect(device['id'], 'abswear-test');
      expect(device['absDeviceId'], 'abswear-test');
      expect(device['name'], 'Pixel Watch');
      expect(device['kind'], 'watch');
      expect(device['client'], 'abs_wear-fork');
      expect(device['caps'], containsAll(['play', 'seek', 'sleep']));
      final state = first['state'] as Map<String, dynamic>;
      expect(state['itemId'], 'item1');
      expect(state['title'], 'HPMOR');
      expect(state['playing'], true);
      expect(state['sleepLeft'], 600);
      expect(state['casting'], false);
      expect(state['at'], nowMs);
      expect(t.calls, ['jump 42.0', 'speed 1.25']);
      expect(bodies[1]['ack'], 8);
    });

    test('drops expired commands but still acks them', () async {
      final link = make(
        scripted((n) {
          if (n == 0) {
            return ok([
              {'id': 1, 'action': 'play', 'ts': 5000 - 21000},
              {'id': 2, 'action': 'skip', 'delta': 30, 'ts': 5000 - 80000},
              {'id': 3, 'action': 'skip', 'delta': 10, 'ts': 5000 - 91000},
            ]);
          }
          t.loaded = false;
          return ok([]);
        }),
      );
      link.bindController_(t);
      await link.loop;
      expect(t.calls, ['skip 30.0']);
      expect(bodies[1]['ack'], 3);
    });

    test('casting: reports it and ignores commands', () async {
      t.casting = true;
      final link = make(
        scripted((n) {
          if (n == 0) {
            return ok([
              {'id': 1, 'action': 'pause', 'ts': 5000},
            ]);
          }
          t.loaded = false;
          return ok([]);
        }),
      );
      link.bindController_(t);
      await link.loop;
      expect((bodies.first['state'] as Map)['casting'], true);
      expect(t.calls, isEmpty);
      expect(bodies[1]['ack'], 1);
    });

    test('a 404 turns the link off for the run', () async {
      final link = make(scripted((n) => http.Response('{}', 404)));
      link.bindController_(t);
      await link.loop;
      expect(link.disabled, isTrue);
      expect(link.active, isFalse);
      link.syncTick();
      expect(bodies, hasLength(1));
    });

    test('unreachable backs off 5, 15, 60 s, then once per tick', () async {
      final link = make(
        MockClient((request) async {
          bodies.add(jsonDecode(request.body) as Map<String, dynamic>);
          throw http.ClientException('refused');
        }),
      );
      link.bindController_(t);
      await link.loop;
      expect(delays, [
        const Duration(seconds: 5),
        const Duration(seconds: 15),
        const Duration(seconds: 60),
      ]);
      expect(bodies, hasLength(4));
      link.syncTick();
      await link.loop;
      expect(bodies, hasLength(5));
      expect(delays, hasLength(3));
    });

    test('cellular: wait=0, one poll per sync tick', () async {
      transport = Transport.cellular;
      final link = make(scripted((n) => ok([])));
      link.bindController_(t);
      await link.loop;
      expect(bodies.map((b) => b['wait']), [0]);
      link.syncTick();
      await link.loop;
      expect(bodies.map((b) => b['wait']), [0, 0]);
    });

    test('cellular: commands are acked by one more poll at once', () async {
      transport = Transport.cellular;
      final link = make(
        scripted(
          (n) => ok(
            n == 0
                ? [
                    {'id': 3, 'action': 'skip', 'delta': 5, 'ts': 5000},
                  ]
                : [],
          ),
        ),
      );
      link.bind(t);
      await link.loop;
      expect(bodies.map((b) => b['wait']), [0, 0]);
      expect(bodies.map((b) => b['ack']), [0, 3]);
      expect(t.calls, ['skip 5.0']);
    });

    test('offline: no request', () async {
      transport = Transport.none;
      final link = make(scripted((n) => ok([])));
      link.bindController_(t);
      await link.loop;
      expect(bodies, isEmpty);
    });

    test('inactive: paused for good, screen off, or switched off', () async {
      final link = make(scripted((n) => ok([])));
      screenOn = false;
      link.bindController_(t);
      expect(link.active, isFalse);
      // Playing, then paused: 10 minutes of grace.
      t.playing = true;
      t.notifyListeners();
      expect(link.active, isTrue);
      t.loaded = false;
      await link.loop;
      t.loaded = true;
      t.playing = false;
      t.notifyListeners();
      expect(link.active, isTrue);
      nowMs += 9 * 60 * 1000;
      expect(link.active, isTrue);
      nowMs += 2 * 60 * 1000;
      expect(link.active, isFalse);
      // On screen again.
      screenOn = true;
      expect(link.active, isTrue);
      enabled.value = false;
      expect(link.active, isFalse);
      await link.loop;
    });

    test('a state change aborts the held poll and polls again', () async {
      var n = 0;
      final client = MockClient.streaming((request, body) async {
        final map =
            jsonDecode(await body.bytesToString()) as Map<String, dynamic>;
        bodies.add(map);
        n++;
        if (n == 1) {
          // Held until aborted.
          await (request as http.Abortable).abortTrigger;
          throw http.RequestAbortedException(request.url);
        }
        t.loaded = false;
        return http.StreamedResponse(
          Stream.value(
            utf8.encode(jsonEncode({'commands': <Object>[], 'serverTime': 1})),
          ),
          200,
        );
      });
      final link = make(client);
      link.bindController_(t);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(bodies, hasLength(1));
      expect((bodies.first['state'] as Map)['playing'], false);
      t.playing = true;
      t.notifyListeners();
      await link.loop;
      expect(bodies, hasLength(2));
      expect((bodies[1]['state'] as Map)['playing'], true);
    });
  });
}

extension on RemoteLink {
  void bindController_(RemoteTarget t) => bind(t);
}

void downloadCommandTests() {
  group('download commands (BSYNC-cos5vp)', () {
    test('download runs for the open book, never plays', () async {
      final link = RemoteLink(watchSystem: false);
      final t = FakeTarget();
      expect(
        await link.execute(cmd(1, 'download', itemId: 'item1'), t),
        'done',
      );
      expect(t.calls, ['download item1']);
      expect(t.playing, isFalse);
      expect(
        await link.execute(cmd(2, 'download', itemId: 'other'), t),
        'not_open',
      );
      expect(await link.execute(cmd(3, 'download'), t), 'unsupported');
      expect(
        await link.execute(cmd(4, 'delete-download', itemId: 'item1'), t),
        'done',
      );
    });

    test('a download request lives 6 h, a seek 90 s', () {
      final d = cmd(1, 'download', itemId: 'x', ts: 1000);
      expect(d.expiredAt(1000 + 5 * 3600 * 1000), isFalse);
      expect(d.expiredAt(1000 + 7 * 3600 * 1000), isTrue);
      expect(cmd(2, 'seek', ts: 1000).expiredAt(1000 + 100 * 1000), isTrue);
    });

    test('the watch advertises the download caps', () {
      expect(RemoteLink.caps, containsAll(['download', 'delete-download']));
    });
  });
}
