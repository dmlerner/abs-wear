import 'package:abs_wear/player/app_volume.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Channel MainActivity's MediaVolume answers: the media stream in whole
/// system steps.
@visibleForTesting
const mediaVolumeChannel = MethodChannel('media_volume');

/// The media stream's system step [index] out of [max] (15 on the watch
/// speaker), on [output] ("speaker", `bt:<name>:<address>`; null if the
/// platform didn't say).
@immutable
class MediaVolume {
  const MediaVolume(this.index, this.max, [this.output]);

  factory MediaVolume._from(Object? reply) {
    final map = reply! as Map<Object?, Object?>;
    return MediaVolume(
      map['index']! as int,
      map['max']! as int,
      map['output'] as String?,
    );
  }

  final int index;
  final int max;
  final String? output;

  /// From 0 to 1.
  double get level => max <= 0 ? 0 : index / max;

  @override
  bool operator ==(Object other) =>
      other is MediaVolume &&
      other.index == index &&
      other.max == max &&
      other.output == output;

  @override
  int get hashCode => Object.hash(index, max, output);

  @override
  String toString() => 'MediaVolume($index/$max on $output)';
}

/// The media volume now.
Future<MediaVolume> getMediaVolume() async =>
    MediaVolume._from(await mediaVolumeChannel.invokeMethod<Object?>('get'));

/// Moves the media volume by [steps] whole system steps (clamped, no system
/// panel) and returns where it ended up. A change made here is the app's own
/// volume for that output (app_volume.dart).
Future<MediaVolume> stepMediaVolume(int steps) async {
  final volume = MediaVolume._from(
    await mediaVolumeChannel.invokeMethod<Object?>('step', {'steps': steps}),
  );
  if (steps != 0) await AppVolume.instance.remember(volume);
  return volume;
}

/// Sets the media volume to [index], but never above [atMost], and only while
/// media still plays on [output] (else unchanged). Returns the volume after.
Future<MediaVolume> setMediaVolume(
  int index, {
  required int atMost,
  String? output,
}) async => MediaVolume._from(
  await mediaVolumeChannel.invokeMethod<Object?>('set', {
    'index': index,
    'atMost': atMost,
    'output': ?output,
  }),
);

/// How many crown events make one volume step, slowest first. The Pixel
/// Watch crown sends many small events per turn; upstream moved 5% on each.
const crownEventsPerStepChoices = [12, 9, 6, 4, 2];

/// Default: about 15 steps over a few full turns.
const defaultCrownEventsPerStep = 6;

const _crownKey = 'crownEventsPerStep';

/// Crown volume sensitivity (events per step), saved on the watch. Set from
/// the Controls page; the crown reads it on every turn.
final ValueNotifier<int> crownEventsPerStep = ValueNotifier(
  defaultCrownEventsPerStep,
);

bool _crownLoaded = false;

/// Reads the saved sensitivity once per app run.
Future<void> loadCrownEventsPerStep() async {
  if (_crownLoaded) return;
  _crownLoaded = true;
  try {
    final prefs = await SharedPreferences.getInstance();
    final saved = prefs.getInt(_crownKey);
    if (saved != null && crownEventsPerStepChoices.contains(saved)) {
      crownEventsPerStep.value = saved;
    }
    _loadCrownVolumeMode(prefs);
  } on Object catch (e) {
    debugPrint('Could not read crown sensitivity: $e');
  }
}

/// Moves the sensitivity one choice faster ([faster]) or slower and saves it.
Future<void> changeCrownEventsPerStep({required bool faster}) async {
  const choices = crownEventsPerStepChoices;
  var i = choices.indexOf(crownEventsPerStep.value);
  if (i < 0) i = choices.indexOf(defaultCrownEventsPerStep);
  final next = choices[(i + (faster ? 1 : -1)).clamp(0, choices.length - 1)];
  crownEventsPerStep.value = next;
  try {
    await (await SharedPreferences.getInstance()).setInt(_crownKey, next);
  } on Object catch (e) {
    debugPrint('Could not save crown sensitivity: $e');
  }
}

/// booksync (todo wy32): what turning the crown on the player does.
/// [off] (the default, Alex kept changing the volume by mistake): nothing.
/// [on]: one step per [crownEventsPerStep] events. [bigTurn]: the first
/// [crownBigTurnDeadZone] events of a run do nothing, then steps as [on]
/// (affine, not linear: a small accidental twist never moves the volume).
enum CrownVolumeMode { off, on, bigTurn }

const CrownVolumeMode defaultCrownVolumeMode = CrownVolumeMode.off;

/// Crown events a [CrownVolumeMode.bigTurn] run must pass before the first
/// step: about most of a full turn of the Pixel Watch crown (the default
/// speed makes ~15 steps over a few turns, so ~5 steps' worth).
const crownBigTurnDeadZone = 30;

const _modeKey = 'crownVolumeMode';

/// The crown mode, saved on the watch. Set from the Controls page.
final ValueNotifier<CrownVolumeMode> crownVolumeMode = ValueNotifier(
  defaultCrownVolumeMode,
);

/// Moves to the next mode (off, on, big turn, off...) and saves it.
Future<void> cycleCrownVolumeMode() async {
  const modes = CrownVolumeMode.values;
  final next = modes[(crownVolumeMode.value.index + 1) % modes.length];
  crownVolumeMode.value = next;
  try {
    await (await SharedPreferences.getInstance()).setString(
      _modeKey,
      next.name,
    );
  } on Object catch (e) {
    debugPrint('Could not save crown mode: $e');
  }
}

void _loadCrownVolumeMode(SharedPreferences prefs) {
  final saved = prefs.getString(_modeKey);
  for (final mode in CrownVolumeMode.values) {
    if (mode.name == saved) crownVolumeMode.value = mode;
  }
}

/// Forgets the loaded state, for tests.
@visibleForTesting
void resetCrownEventsPerStep() {
  _crownLoaded = false;
  crownEventsPerStep.value = defaultCrownEventsPerStep;
  crownVolumeMode.value = defaultCrownVolumeMode;
}

/// Speaker icon for a volume [level] from 0 to 1.
IconData volumeIcon(double level) {
  if (level <= 0) return Icons.volume_off_rounded;
  if (level < 0.5) return Icons.volume_down_rounded;
  return Icons.volume_up_rounded;
}
