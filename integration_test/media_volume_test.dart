// booksync (BSYNC-59agxm): the media_volume channel on a real Android engine.
// Run on a headless emulator started with -no-audio (never on Alex's
// devices: it changes the media volume):
//   flutter test integration_test/media_volume_test.dart -d emulator-5640 \
//     --flavor development
import 'package:abs_wear/player/app_volume.dart';
import 'package:abs_wear/player/volume.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('steps, sets with a cap, names the output', (tester) async {
    final prefs = await SharedPreferences.getInstance();
    final keys = prefs.getKeys().where(
      (k) => k.startsWith(AppVolume.keyPrefix),
    );
    for (final k in keys.toList()) {
      await prefs.remove(k);
    }
    final start = await getMediaVolume();
    debugPrint('media volume at start: $start');
    expect(start.max, greaterThan(0));
    expect(start.output, isNotNull);
    final output = start.output!;

    // A set is capped by atMost.
    final capped = await setMediaVolume(start.max, atMost: 3, output: output);
    expect(capped.index, 3);
    // A set for another output changes nothing.
    final skipped = await setMediaVolume(0, atMost: 0, output: 'bt:none:00');
    expect(skipped.index, 3);

    // A step is the app's volume for this output; play goes back to it.
    final stepped = await stepMediaVolume(1);
    expect(stepped.index, 4);
    final saved = await AppVolume.instance.savedFor(output);
    expect(saved?.index, 4);
    await setMediaVolume(1, atMost: 1, output: output);
    await AppVolume.instance.onPlay();
    expect((await getMediaVolume()).index, 4);
    await setMediaVolume(9, atMost: 9, output: output);
    await AppVolume.instance.onPlay();
    expect((await getMediaVolume()).index, 4);

    await setMediaVolume(start.index, atMost: start.index, output: output);
    expect((await getMediaVolume()).index, start.index);
  });
}
