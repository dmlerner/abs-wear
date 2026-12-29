// booksync fork: a watch position that loses to newer server progress is
// never dropped silently (BSYNC-qazmzm, docs/lost-listening-2026-11-26.md).
//
// It becomes an ABS bookmark on the book ("Watch offline <MM-DD HH:MM>", one
// tap back from any client; queued on the watch while offline) and a line in
// the superseded journal on external storage, readable over adb:
// `/sdcard/Android/data/<package>/files/superseded.jsonl`.
//
// A download whose track durations no longer match the server's (the book
// was re-cut, e.g. the HPMOR trim) is marked stale (`stale.json` in its
// folder): its positions are on the old timeline, so they are bookmarked
// ("Watch offline, old file version") instead of posted.
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

abstract final class Superseded {
  /// A losing position closer than this to the server's isn't kept.
  static const minGap = 30.0;

  /// Bookmark title for a position from a re-cut book's old files.
  static const oldFilesTitle = 'Watch offline, old file version';

  /// Bookmark title for a position last saved at [updatedAtMs] (local time).
  static String titleFor(int updatedAtMs) {
    final t = DateTime.fromMillisecondsSinceEpoch(
      updatedAtMs > 0 ? updatedAtMs : DateTime.now().millisecondsSinceEpoch,
    );
    String two(int n) => n.toString().padLeft(2, '0');
    return 'Watch offline ${two(t.month)}-${two(t.day)} '
        '${two(t.hour)}:${two(t.minute)}';
  }

  static Future<String> _supportPath() async =>
      (await getApplicationSupportDirectory()).path;

  static Future<File> _queueFile() async =>
      File('${await _supportPath()}/pending_bookmarks.json');

  static Future<File> _seenFile() async =>
      File('${await _supportPath()}/superseded_seen.json');

  /// Journal lines appended this process, for tests (and when there is no
  /// external storage).
  @visibleForTesting
  static final journal = <Map<String, Object?>>[];

  /// Records a losing position: a journal line and a queued bookmark.
  /// Returns false when nothing was recorded: closer than [minGap] to the
  /// server's (unless [oldFiles]), or already recorded (the same position
  /// losing to the same server write, seen from another path).
  static Future<bool> record({
    required String server,
    required String user,
    required String itemId,
    required double pos,
    required int listenedMs,
    required double? serverPos,
    required int serverLastUpdate,
    required int localUpdatedAt,
    required String reason,
    String? episodeId,
    bool oldFiles = false,
  }) async {
    if (!oldFiles && serverPos != null && (pos - serverPos).abs() < minGap) {
      return false;
    }
    try {
      final key =
          '$server|$user|$itemId|${episodeId ?? ''}|'
          '${pos.toStringAsFixed(0)}|$serverLastUpdate';
      final seenFile = await _seenFile();
      final seen = seenFile.existsSync()
          ? (jsonDecode(seenFile.readAsStringSync()) as List).cast<String>()
          : <String>[];
      if (seen.contains(key)) return false;
      seenFile
        ..parent.createSync(recursive: true)
        ..writeAsStringSync(
          jsonEncode([
            ...seen.skip(seen.length > 99 ? seen.length - 99 : 0),
            key,
          ]),
          flush: true,
        );
      final title = oldFiles ? oldFilesTitle : titleFor(localUpdatedAt);
      final line = <String, Object?>{
        'ts': DateTime.now().millisecondsSinceEpoch,
        'item': itemId,
        'episode': ?episodeId,
        'pos': double.parse(pos.toStringAsFixed(1)),
        'listenedMs': listenedMs,
        'serverPos': serverPos == null
            ? null
            : double.parse(serverPos.toStringAsFixed(1)),
        'serverLastUpdate': serverLastUpdate,
        'localUpdatedAt': localUpdatedAt,
        'reason': reason,
        'oldFiles': oldFiles,
        'title': title,
        'user': user,
      };
      journal.add(line);
      await _appendJournal(line);
      // ABS bookmarks belong to a library item; an episode's position is
      // only journaled.
      if (episodeId == null) {
        final queue = await _queueFile();
        final pending = _readQueue(queue)
          ..add({
            'server': server,
            'user': user,
            'itemId': itemId,
            'time': double.parse(pos.toStringAsFixed(1)),
            'title': title,
          });
        queue.writeAsStringSync(jsonEncode(pending), flush: true);
      }
      return true;
    } on Object catch (e) {
      debugPrint('booksync: could not record a superseded position: $e');
      return false;
    }
  }

  static List<Map<String, dynamic>> _readQueue(File queue) {
    try {
      if (!queue.existsSync()) return [];
      return (jsonDecode(queue.readAsStringSync()) as List)
          .cast<Map<String, dynamic>>()
          .toList();
    } on Object {
      return [];
    }
  }

  static Future<void> _appendJournal(Map<String, Object?> line) async {
    try {
      final dir = await getExternalStorageDirectory();
      if (dir == null) return;
      final file = File('${dir.path}/superseded.jsonl');
      await file.writeAsString(
        '${jsonEncode(line)}\n',
        mode: FileMode.append,
        flush: true,
      );
    } on Object catch (e) {
      debugPrint('booksync: no superseded journal: $e');
    }
  }

  /// Bookmarks queued for [server] and [user] (read by tests).
  static Future<List<Map<String, dynamic>>> queued(
    String server,
    String user,
  ) async => [
    for (final b in _readQueue(await _queueFile()))
      if (b['server'] == server && b['user'] == user) b,
  ];

  static Future<void> _flushing = Future.value();

  /// Sends the bookmarks queued for [server] and [user] with [post]
  /// (url, JSON body). Sent ones (and ones the server refuses for good)
  /// leave the queue; the rest wait for the next flush.
  static Future<void> flush(
    String server,
    String user,
    Future<http.Response> Function(Uri url, String body) post,
  ) => _flushing = _flushing.then((_) async {
    try {
      final queue = await _queueFile();
      if (!queue.existsSync()) return;
      final done = <Map<String, dynamic>>[];
      for (final b in _readQueue(queue)) {
        if (b['server'] != server || b['user'] != user) continue;
        try {
          final response = await post(
            Uri.parse('$server/api/me/item/${b['itemId']}/bookmark'),
            jsonEncode({'time': b['time'], 'title': b['title']}),
          );
          final code = response.statusCode;
          if (code == 200 ||
              (code >= 400 &&
                  code < 500 &&
                  !const {401, 403, 408, 429}.contains(code))) {
            done.add(b);
          }
        } on Object catch (e) {
          debugPrint('booksync: bookmark not sent yet: $e');
          break; // Offline: the rest would fail too.
        }
      }
      if (done.isEmpty) return;
      // Re-read: a record() may have queued more meanwhile.
      final left = _readQueue(queue)
        ..removeWhere(
          (b) => done.any(
            (d) =>
                d['server'] == b['server'] &&
                d['user'] == b['user'] &&
                d['itemId'] == b['itemId'] &&
                d['time'] == b['time'],
          ),
        );
      left.isEmpty
          ? queue.deleteSync()
          : queue.writeAsStringSync(jsonEncode(left), flush: true);
    } on Object catch (e) {
      debugPrint('booksync: could not send bookmarks: $e');
    }
  });

  /// Whether bookmarks wait to be sent (cheap, for callers on a hot path).
  static Future<bool> anyQueued() async => (await _queueFile()).existsSync();

  /// The file tracks' durations in a session or saved session.json: its
  /// `audioTracks`, or for an HLS session the item's `media.tracks`.
  static List<double>? trackDurationsOf(Map<String, dynamic> session) {
    List<double>? of(Object? list) => list is List && list.isNotEmpty
        ? [
            for (final t in list.cast<Map<String, dynamic>>())
              (t['duration'] as num).toDouble(),
          ]
        : null;
    final audio = session['audioTracks'];
    final hls =
        audio is List &&
        audio.any((t) => t is Map && '${t['contentUrl']}'.contains('.m3u8'));
    if (!hls) return of(audio);
    final item = session['libraryItem'];
    final media = item is Map ? item['media'] : null;
    return of(media is Map ? media['tracks'] : null);
  }

  /// Different files: another count, or a track over 0.5 s longer or
  /// shorter. Unknown ([a] or [b] null or empty) counts as the same.
  static bool recut(List<double>? a, List<double>? b) {
    if (a == null || b == null || a.isEmpty || b.isEmpty) return false;
    if (a.length != b.length) return true;
    for (var i = 0; i < a.length; i++) {
      if ((a[i] - b[i]).abs() > 0.5) return true;
    }
    return false;
  }

  static File _staleFile(String dir) => File('$dir/stale.json');

  /// Marks the download in [dir] stale: the server's files changed.
  static void markStale(
    String dir, {
    required List<double>? download,
    required List<double>? server,
  }) {
    try {
      if (!Directory(dir).existsSync()) return;
      _staleFile(dir).writeAsStringSync(
        jsonEncode({
          'ts': DateTime.now().millisecondsSinceEpoch,
          'downloadTracks': download,
          'serverTracks': server,
        }),
        flush: true,
      );
    } on Object catch (e) {
      debugPrint('booksync: could not mark $dir stale: $e');
    }
  }

  static bool isStale(String dir) => _staleFile(dir).existsSync();

  /// A finished re-download is current again.
  static void clearStale(String dir) {
    try {
      final f = _staleFile(dir);
      if (f.existsSync()) f.deleteSync();
    } on Object catch (e) {
      debugPrint('booksync: could not clear $dir stale: $e');
    }
  }

  /// The saved session.json of the download in [dir], or null.
  static Map<String, dynamic>? savedSession(String dir) {
    try {
      final f = File('$dir/session.json');
      if (!f.existsSync()) return null;
      return jsonDecode(f.readAsStringSync()) as Map<String, dynamic>;
    } on Object {
      return null;
    }
  }
}
