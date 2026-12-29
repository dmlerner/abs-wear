import 'package:abs_wear/player/app_volume.dart';
import 'package:abs_wear/player/volume.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// booksync (BSYNC-59agxm): the fork's own media volume per output.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // A fake media stream: one index per output, like Android.
  late Map<String, int> indexOf;
  late String output;
  late int max;
  late List<MethodCall> calls;

  Future<Map<String, int>> prefs() async {
    final p = await SharedPreferences.getInstance();
    return {
      for (final k in p.getKeys())
        if (k.startsWith(AppVolume.keyPrefix)) k: -1,
    };
  }

  Future<String?> saved(String out) async =>
      (await SharedPreferences.getInstance()).getString(
        '${AppVolume.keyPrefix}$out',
      );

  setUp(() {
    indexOf = {'speaker': 8, 'bt:Buds:AB:CD': 5};
    output = 'speaker';
    max = 15;
    calls = [];
    AppVolume.instance.reset();
    SharedPreferences.setMockInitialValues({});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(mediaVolumeChannel, (call) async {
          calls.add(call);
          final args = (call.arguments as Map<Object?, Object?>?) ?? {};
          switch (call.method) {
            case 'step':
              indexOf[output] = (indexOf[output]! + (args['steps']! as int))
                  .clamp(0, max);
            case 'set':
              final want = args['output'] as String?;
              if (want == null || want == output) {
                final index = args['index']! as int;
                final atMost = args['atMost']! as int;
                indexOf[output] = (index < atMost ? index : atMost).clamp(
                  0,
                  max,
                );
              }
          }
          return {'index': indexOf[output], 'max': max, 'output': output};
        });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(mediaVolumeChannel, null);
  });

  test('nothing saved: play leaves the volume alone', () async {
    await AppVolume.instance.onPlay();

    expect(indexOf['speaker'], 8);
    expect(calls.where((c) => c.method == 'set'), isEmpty);
    expect(await prefs(), isEmpty);
  });

  test('a crown/Controls step is saved for its output', () async {
    await stepMediaVolume(-3);
    expect(await saved('speaker'), '5/15');

    output = 'bt:Buds:AB:CD';
    await stepMediaVolume(2);
    expect(await saved('bt:Buds:AB:CD'), '7/15');
    expect(await saved('speaker'), '5/15');
  });

  test('a read (crown run start) saves nothing', () async {
    await getMediaVolume();
    await stepMediaVolume(0);
    expect(await prefs(), isEmpty);
  });

  test('play sets the saved value: down, and up to it', () async {
    await stepMediaVolume(-4); // speaker 4
    indexOf['speaker'] = 11; // another app raised it
    await AppVolume.instance.onPlay();
    expect(indexOf['speaker'], 4);

    indexOf['speaker'] = 2; // another app lowered it
    await AppVolume.instance.onPlay();
    expect(indexOf['speaker'], 4, reason: 'back up to the saved value only');
  });

  test('each output gets its own value', () async {
    await stepMediaVolume(-6); // speaker 2
    output = 'bt:Buds:AB:CD';
    await stepMediaVolume(4); // buds 9

    output = 'speaker';
    indexOf['speaker'] = 10;
    await AppVolume.instance.onPlay();
    expect(indexOf['speaker'], 2);

    output = 'bt:Buds:AB:CD';
    indexOf['bt:Buds:AB:CD'] = 3;
    await AppVolume.instance.onPlay();
    expect(indexOf['bt:Buds:AB:CD'], 9);
  });

  test('a new headset with nothing saved is left alone', () async {
    await stepMediaVolume(-6); // speaker 2
    output = 'bt:Other:11:22';
    indexOf[output] = 6;
    await AppVolume.instance.onPlay();
    expect(indexOf[output], 6);
  });

  test('set is never above atMost and skipped if the output moved', () async {
    await setMediaVolume(14, atMost: 3, output: 'speaker');
    expect(indexOf['speaker'], 3);

    await setMediaVolume(1, atMost: 1, output: 'bt:Buds:AB:CD');
    expect(indexOf['speaker'], 3, reason: 'media is on the speaker');
  });

  test('pause keeps the level playback ended at, on the same output', () async {
    await stepMediaVolume(-1); // speaker 7
    await AppVolume.instance.onPlay();
    indexOf['speaker'] = 4; // lowered with the system panel while listening
    await AppVolume.instance.onPause();
    expect(await saved('speaker'), '4/15');
  });

  test('pause after the headset dropped saves nothing', () async {
    output = 'bt:Buds:AB:CD';
    await AppVolume.instance.onPlay();
    output = 'speaker'; // the system paused because the buds went away
    await AppVolume.instance.onPause();
    expect(await prefs(), isEmpty);
  });

  test('pause without a play first saves nothing', () async {
    await AppVolume.instance.onPause();
    expect(await prefs(), isEmpty);
  });

  test('unknown output: nothing saved or set', () async {
    output = 'unknown';
    indexOf[output] = 8;
    await stepMediaVolume(-2);
    await AppVolume.instance.onPlay();
    await AppVolume.instance.onPause();
    expect(await prefs(), isEmpty);
  });

  test('a saved value scales to an output with other steps', () {
    expect(AppVolume.target(const MediaVolume(5, 15), 15), 5);
    expect(AppVolume.target(const MediaVolume(5, 15), 25), 8);
    expect(AppVolume.target(const MediaVolume(15, 15), 10), 10);
    expect(AppVolume.target(const MediaVolume(1, 15), 10), 0);
  });

  test('no platform: play and pause do not throw', () async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(mediaVolumeChannel, null);
    await AppVolume.instance.onPlay();
    await AppVolume.instance.onPause();
  });
}
