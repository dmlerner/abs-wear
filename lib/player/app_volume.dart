import 'package:abs_wear/player/volume.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// booksync: the fork's own media volume, one per output (BSYNC-59agxm).
///
/// Android keeps one media volume per output, shared by every app. This keeps
/// the fork's: the level set with the crown or the Controls buttons, and the
/// level the stream was at when fork playback paused (so a lowering made any
/// other way while listening counts too), saved per output ("speaker" or one
/// Bluetooth headset). When fork playback starts or resumes, the stream is set
/// back to the saved value for the output it plays on: up or down to it, never
/// above it. With nothing saved for an output the volume is left alone, so it
/// never goes higher than it already is.
///
/// The volume is not put back when playback pauses: a media button could then
/// start playback at the louder level before this lowers it again.
class AppVolume {
  AppVolume._();

  static final instance = AppVolume._();

  /// SharedPreferences key prefix; the value is "index/max".
  static const keyPrefix = 'appVolume.';

  /// The output the last [onPlay] found, for [onPause].
  String? _playingOn;

  static bool _known(String? output) =>
      output != null && output.isNotEmpty && output != 'unknown';

  /// Saves [volume] as the app's volume for its output.
  Future<void> remember(MediaVolume volume) async {
    final output = volume.output;
    if (!_known(output) || volume.max <= 0) return;
    try {
      await (await SharedPreferences.getInstance()).setString(
        '$keyPrefix$output',
        '${volume.index}/${volume.max}',
      );
    } on Object catch (e) {
      debugPrint('Could not save the app volume: $e');
    }
  }

  /// The saved volume for [output], or null.
  Future<MediaVolume?> savedFor(String output) async {
    final raw = (await SharedPreferences.getInstance()).getString(
      '$keyPrefix$output',
    );
    final parts = raw?.split('/');
    if (parts == null || parts.length != 2) return null;
    final index = int.tryParse(parts[0]);
    final max = int.tryParse(parts[1]);
    if (index == null || max == null || max <= 0 || index < 0) return null;
    return MediaVolume(index, max, output);
  }

  /// [saved] in the steps of an output with [max] steps, rounded down.
  @visibleForTesting
  static int target(MediaVolume saved, int max) => saved.max == max
      ? saved.index.clamp(0, max)
      : (saved.index * max ~/ saved.max).clamp(0, max);

  /// Fork playback starts or resumes (call it before playing when possible):
  /// sets the stream to the saved value for the current output.
  Future<void> onPlay() async {
    try {
      final now = await getMediaVolume();
      final output = now.output;
      _playingOn = output;
      if (!_known(output)) return;
      final saved = await savedFor(output!);
      if (saved == null) return;
      final to = target(saved, now.max);
      if (to == now.index) return;
      await setMediaVolume(to, atMost: to, output: output);
    } on Object catch (e) {
      debugPrint('Could not apply the app volume: $e');
    }
  }

  /// Fork playback paused or stopped: keeps the level it played at, unless
  /// the output changed meanwhile (a headset dropped).
  Future<void> onPause() async {
    final playedOn = _playingOn;
    _playingOn = null;
    if (!_known(playedOn)) return;
    try {
      final now = await getMediaVolume();
      if (now.output == playedOn) await remember(now);
    } on Object catch (e) {
      debugPrint('Could not save the app volume: $e');
    }
  }

  /// Forgets the playing output, for tests.
  @visibleForTesting
  void reset() => _playingOn = null;
}
