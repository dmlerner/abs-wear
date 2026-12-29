import 'dart:async';

import 'package:abs_wear/player/app_volume.dart';
import 'package:abs_wear/player/darts/audio_player.dart';
import 'package:flutter/widgets.dart';

/// Play/pause for on-screen buttons.
///
/// booksync (todo 7j5q): plays on whatever output the watch has, its own
/// speaker included, with no "no headphones" prompt (upstream asked first).
Future<void> togglePlayChecked(
  BuildContext context,
  AudioPlayerController controller,
) async {
  // booksync (te5y): casting, the watch plays nothing.
  if (controller.casting) return await controller.togglePlayPause();
  // booksync (todo 2tb1): one Play at a time; taps while it starts are
  // ignored (the button shows a spinner).
  if (controller.starting.value) return;
  if (!controller.toggleWouldPlay) {
    // A hurried second tap that lands just as the play starts (the spinner
    // turned into Pause under the finger) isn't a pause.
    final started = controller.playStartedAt;
    if (started != null &&
        DateTime.now().difference(started) < playTapGrace) {
      return;
    }
    return await controller.togglePlayPause();
  }
  controller.starting.value = true;
  try {
    // booksync: the fork's own volume for this output, before audio starts
    // (bounded, so a stuck platform call never blocks Play).
    await AppVolume.instance.onPlay().timeout(
      const Duration(milliseconds: 500),
      onTimeout: () {},
    );
    await controller.togglePlayPause();
    controller.playStartedAt = DateTime.now();
  } finally {
    controller.starting.value = false;
  }
}

/// booksync (todo 2tb1): how long after a Play a tap on Pause is ignored.
const playTapGrace = Duration(milliseconds: 800);
