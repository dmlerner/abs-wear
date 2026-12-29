// booksync (todo te5y): the HTTP client of the desktop's booksync-cast
// service (booksync `docs/cast.md`), which casts books from ABS to Google
// Cast devices. The watch is only its remote.

import 'dart:async';
import 'dart:convert';

import 'package:abs_wear/login/data/auth_session.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

/// A Google Cast device (or group) the service can see.
@immutable
class CastDevice {
  const CastDevice({
    required this.id,
    required this.name,
    this.model = '',
    this.kind = 'cast',
  });

  factory CastDevice.fromJson(Map<String, dynamic> json) => CastDevice(
    id: json['id'] as String,
    name: (json['name'] as String?) ?? '',
    model: (json['model'] as String?) ?? '',
    kind: (json['kind'] as String?) ?? 'cast',
  );

  final String id;
  final String name;
  final String model;

  /// `audio` (a speaker), `cast` (a TV/stick) or `group`.
  final String kind;
}

/// The service's cast state. With [active] false, the other fields describe
/// the last cast, if any ([position] may be null).
@immutable
class CastStatus {
  const CastStatus({
    required this.active,
    this.device,
    this.deviceName = '',
    this.itemId,
    this.episodeId,
    this.position,
    this.duration,
    this.playing = false,
    this.state = 'idle',
    this.speed = 1,
    this.volume,
    this.muted = false,
    this.error,
  });

  factory CastStatus.fromJson(Map<String, dynamic> json) {
    double? num_(Object? v) => (v as num?)?.toDouble();
    return CastStatus(
      active: json['active'] == true,
      device: json['device'] as String?,
      deviceName: (json['deviceName'] as String?) ?? '',
      itemId: json['itemId'] as String?,
      episodeId: json['episodeId'] as String?,
      position: num_(json['position']),
      duration: num_(json['duration']),
      playing: json['playing'] == true,
      state: (json['state'] as String?) ?? 'idle',
      speed: num_(json['speed']) ?? 1,
      volume: num_(json['volume']),
      muted: json['muted'] == true,
      error: json['error'] as String?,
    );
  }

  static const idle = CastStatus(active: false);

  final bool active;
  final String? device;
  final String deviceName;
  final String? itemId;
  final String? episodeId;
  final double? position;
  final double? duration;
  final bool playing;

  /// loading, playing, paused, buffering, idle or error.
  final String state;
  final double speed;

  /// 0..1, null when the device didn't say.
  final double? volume;
  final bool muted;
  final String? error;

  bool get busy => state == 'loading' || state == 'buffering';

  CastStatus copyWith({
    bool? active,
    double? position,
    bool? playing,
    double? speed,
    double? volume,
  }) => CastStatus(
    active: active ?? this.active,
    device: device,
    deviceName: deviceName,
    itemId: itemId,
    episodeId: episodeId,
    position: position ?? this.position,
    duration: duration,
    playing: playing ?? this.playing,
    state: state,
    speed: speed ?? this.speed,
    volume: volume ?? this.volume,
    muted: muted,
    error: error,
  );
}

/// A failed request: no answer ([unreachable]), or the service's `error`.
class CastException implements Exception {
  const CastException(this.message, {this.statusCode});

  final String message;

  /// Null when the service could not be reached at all.
  final int? statusCode;

  bool get unreachable => statusCode == null;

  @override
  String toString() => 'CastException($statusCode): $message';
}

/// booksync-cast over the app's tailnet forwarder (`127.0.0.1:13379` goes
/// to the desktop the way `:13378` goes to ABS), with the ABS token.
class CastClient {
  CastClient({
    required this.client,
    required this.token,
    this.baseUrl = defaultUrl,
    this.timeout = const Duration(seconds: 8),
  });

  static const defaultUrl = 'http://127.0.0.1:13379';

  final http.Client client;

  /// The login's ABS access token; [AuthSession] swaps in a refreshed one.
  final String token;
  final String baseUrl;
  final Duration timeout;

  Future<List<CastDevice>> devices() async {
    final json = await _send('GET', '/cast/devices');
    final list = (json['devices'] as List?) ?? const [];
    return [
      for (final d in list) CastDevice.fromJson(d as Map<String, dynamic>),
    ];
  }

  Future<CastStatus> status({Duration? timeout}) async =>
      CastStatus.fromJson(await _send('GET', '/cast/status', null, timeout));

  Future<CastStatus> start({
    required String device,
    required String itemId,
    required double position,
    String? episodeId,
    double speed = 1,
  }) async => CastStatus.fromJson(
    await _send('POST', '/cast/start', {
      'device': device,
      'itemId': itemId,
      'episodeId': episodeId,
      'position': position,
      'speed': speed,
    }),
  );

  /// `play`, `pause`, `seek` ([position]), `skip` ([delta]), `volume`
  /// ([volumeDelta] or [volume]), `speed` ([speed]) or `stop`.
  Future<CastStatus> control(
    String action, {
    double? position,
    double? delta,
    double? volumeDelta,
    double? volume,
    double? speed,
    double? seconds,
  }) async => CastStatus.fromJson(
    await _send('POST', '/cast/control', {
      'action': action,
      'position': ?position,
      'delta': ?delta,
      'volumeDelta': ?volumeDelta,
      'volume': ?volume,
      'speed': ?speed,
      'seconds': ?seconds,
    }),
  );

  Future<Map<String, dynamic>> _send(
    String method,
    String path, [
    Map<String, Object?>? body,
    Duration? timeout,
  ]) async {
    final uri = Uri.parse('$baseUrl$path');
    http.Response response;
    try {
      response = await AuthSession.instance.send(token, (t) {
        final headers = {
          'Authorization': 'Bearer $t',
          if (body != null) 'Content-Type': 'application/json',
        };
        final request = method == 'GET'
            ? client.get(uri, headers: headers)
            : client.post(uri, headers: headers, body: jsonEncode(body));
        return request.timeout(timeout ?? this.timeout);
      });
    } on Object catch (e) {
      throw CastException('$e');
    }
    Map<String, dynamic>? json;
    try {
      json = jsonDecode(response.body) as Map<String, dynamic>?;
    } on Object {
      json = null;
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      final error = json?['error'];
      throw CastException(
        error is String && error.isNotEmpty
            ? error
            : 'HTTP ${response.statusCode}',
        statusCode: response.statusCode,
      );
    }
    if (json == null) {
      throw CastException('bad reply', statusCode: response.statusCode);
    }
    return json;
  }
}
