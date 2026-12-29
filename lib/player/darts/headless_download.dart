// booksync (BSYNC-n91xfm): download or delete the download of a book that is
// not open on the watch, for the browser remote's "Download on watch".
//
// No player and no play session: the item is read with
// GET /api/items/<id>?expanded=1 (tracks, chapters, files) and queued in
// [DownloadManager] as the same [DownloadJob] an open book queues, with the
// same session.json, so the book opens offline later exactly like one
// downloaded from the player. Nothing here moves the watch's playback or
// posts progress.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:abs_wear/login/data/auth_session.dart';
import 'package:abs_wear/player/darts/audio_player.dart';
import 'package:abs_wear/player/darts/booksync.dart';
import 'package:abs_wear/player/darts/download_manager.dart';
import 'package:abs_wear/player/darts/superseded.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

class HeadlessDownloads {
  HeadlessDownloads({
    http.Client? client,
    Future<Directory> Function()? docs,
    DownloadManager? manager,
    Future<int?> Function(String path)? freeBytes,
  }) : _client = client,
       _docs = docs ?? getApplicationDocumentsDirectory,
       _manager = manager ?? DownloadManager.instance,
       _freeBytes = freeBytes ?? BookSyncPlatform.freeBytes;

  static HeadlessDownloads instance = HeadlessDownloads();

  final http.Client? _client;
  final Future<Directory> Function() _docs;
  final DownloadManager _manager;
  final Future<int?> Function(String path) _freeBytes;

  /// Item ids whose item request is in flight (a second command joins none:
  /// it answers `noop`).
  final Set<String> _starting = {};

  /// Starts [itemId]'s download: `done` (started), `noop` (running, starting
  /// or already complete), `no_space`, `unreachable` (no server or token) or
  /// `error`. Returns once the job is queued; the download runs on (it
  /// waits for Wi-Fi itself) and its progress shows in [state].
  Future<String> download(String itemId) async {
    final auth = AuthSession.instance;
    final token = auth.accessToken;
    final serverUrl = auth.serverUrl;
    if (token.isEmpty || serverUrl.isEmpty) return 'unreachable';
    if (_manager.jobFor(itemId) != null || !_starting.add(itemId)) {
      return 'noop';
    }
    final client = _client ?? http.Client();
    try {
      final dir = '${(await _docs()).path}/$itemId';
      final item = await _getJson(
        client,
        token,
        '$serverUrl/api/items/$itemId?expanded=1',
      );
      if (item == null) return 'unreachable';
      final built = _build(item, itemId, serverUrl);
      if (built == null) return 'error';
      final (tracks, meta) = built;
      if (await _complete(dir, tracks)) return 'noop';
      final progress = await _getJson(
        client,
        token,
        '$serverUrl/api/me/progress/$itemId',
      );
      meta['currentTime'] = (progress?['currentTime'] as num?)?.toDouble() ?? 0;
      var needed = AudioPlayerController.downloadReserveBytes;
      for (final t in tracks) {
        if (!localTrackFile(dir, t).existsSync()) needed += t.size;
      }
      final free = await _freeBytes(dir.substring(0, dir.lastIndexOf('/')));
      if (free != null && free < needed) return 'no_space';
      unawaited(
        _manager.enqueue(
          DownloadJob(
            key: itemId,
            dir: dir,
            title: meta['displayTitle'] as String? ?? '',
            serverUrl: serverUrl,
            token: token,
            libraryItemId: itemId,
            tracks: tracks,
            hasCover: meta['hasCover'] as bool? ?? false,
            sessionMeta: meta,
            client: _client,
          ),
        ),
      );
      return 'done';
    } on Object catch (e) {
      debugPrint('booksync: headless download of $itemId failed: $e');
      return 'error';
    } finally {
      _starting.remove(itemId);
      if (_client == null) client.close();
    }
  }

  /// Deletes [itemId]'s download (stopping a running one first). `done`, or
  /// `noop` when nothing is stored.
  Future<String> delete(String itemId) async {
    final job = _manager.jobFor(itemId);
    if (job != null) {
      _manager.cancel(itemId);
      await job.result;
    }
    final dir = Directory('${(await _docs()).path}/$itemId');
    if (!dir.existsSync()) return 'noop';
    dir.deleteSync(recursive: true);
    return 'done';
  }

  /// `downloads` for the hub: one entry per stored or running book other than
  /// [except] (the open book reports itself): `running` (+`pct`), `done` or
  /// `stale`. Partial folders without a job are left out (a retry resumes).
  Future<Map<String, Object?>> state({String? except}) async {
    final out = <String, Object?>{};
    for (final job in _manager.jobs) {
      if (job.key == except) continue;
      final p = job.progress.value;
      out[job.key] = {'s': 'running', if (p != null) 'pct': (p * 100).round()};
    }
    try {
      final root = await _docs();
      for (final e in root.listSync()) {
        if (e is! Directory) continue;
        final id = e.uri.pathSegments.lastWhere((s) => s.isNotEmpty);
        if (id == except || out.containsKey(id)) continue;
        final meta = File('${e.path}/session.json');
        if (!meta.existsSync()) continue;
        try {
          final json = jsonDecode(meta.readAsStringSync());
          final tracks = _tracksOf(json as Map<String, dynamic>);
          if (tracks.isNotEmpty && await _complete(e.path, tracks)) {
            out[id] = {'s': Superseded.isStale(e.path) ? 'stale' : 'done'};
          }
        } on Object {
          continue; // an unreadable folder is not reported
        }
      }
    } on Object catch (e) {
      debugPrint('booksync: headless download state: $e');
    }
    return out;
  }

  static List<BookTrack> _tracksOf(Map<String, dynamic> meta) {
    final files =
        ((meta['libraryItem'] as Map?)?['libraryFiles'] as List? ?? const [])
            .cast<Map<String, dynamic>>();
    return _parseTracks(meta['audioTracks'], files);
  }

  static List<BookTrack> _parseTracks(
    Object? list,
    List<Map<String, dynamic>> files,
  ) {
    final sizes = <String, int>{};
    for (final f in files) {
      final size = (f['metadata'] as Map?)?['size'];
      if (size is num) sizes[f['ino'] as String] = size.toInt();
    }
    return [
      for (final t in (list is List ? list : const <Object?>[]))
        BookTrack.fromJson((t! as Map).cast<String, dynamic>(), sizes),
    ]..sort((a, b) => a.startOffset.compareTo(b.startOffset));
  }

  Future<bool> _complete(String dir, List<BookTrack> tracks) async =>
      tracks.isNotEmpty &&
      tracks.every((t) => localTrackFile(dir, t).existsSync()) &&
      !Superseded.isStale(dir);

  /// The tracks and the session.json content, in the shape
  /// `AudioPlayerController._applySession` saves.
  (List<BookTrack>, Map<String, dynamic>)? _build(
    Map<String, dynamic> item,
    String itemId,
    String serverUrl,
  ) {
    final media = item['media'];
    if (media is! Map<String, dynamic>) return null;
    final files = (item['libraryFiles'] as List? ?? const [])
        .cast<Map<String, dynamic>>();
    final tracks = _parseTracks(media['tracks'], files);
    if (tracks.isEmpty) return null;
    final metadata = media['metadata'] as Map<String, dynamic>? ?? const {};
    final title = metadata['title'] as String? ?? '';
    final authors = (metadata['authors'] as List? ?? const [])
        .map((a) => (a as Map)['name'])
        .whereType<String>()
        .join(', ');
    return (
      tracks,
      <String, dynamic>{
        'server': serverUrl,
        'itemId': itemId,
        'duration': (media['duration'] as num?)?.toDouble() ?? 0,
        'currentTime': 0,
        'displayTitle': title,
        'displayAuthor': authors,
        'hasCover': media['coverPath'] != null,
        'mediaMetadata': {'title': title},
        'audioTracks': [for (final t in tracks) t.toJson()],
        'chapters': media['chapters'] ?? const <Object?>[],
        'libraryItem': {
          'libraryFiles': [
            for (final f in files)
              {
                'ino': f['ino'],
                'metadata': {'size': (f['metadata'] as Map?)?['size']},
              },
          ],
        },
      },
    );
  }

  Future<Map<String, dynamic>?> _getJson(
    http.Client client,
    String token,
    String url,
  ) async {
    final response = await AuthSession.instance.send(
      token,
      (t) => client
          .get(Uri.parse(url), headers: {'Authorization': 'Bearer $t'})
          .timeout(const Duration(seconds: 20)),
    );
    if (response.statusCode != 200) return null;
    return jsonDecode(response.body) as Map<String, dynamic>;
  }
}
