import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stt_tts_audio_device/stt_tts_audio_device.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('stt_tts_audio_device');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late List<MethodCall> calls;
  late Future<Object?> Function(MethodCall) native;
  NativeAudioDevice? device;

  PcmChunk chunk([Float32List? samples]) => PcmChunk(
    samples: samples ?? Float32List.fromList([0.25, -0.25]),
    sampleRate: 16000,
    turnId: 1,
    sequence: 0,
    responseEpoch: 1,
  );

  setUp(() {
    calls = [];
    device = null;
    native = (call) async => switch (call.method) {
      'open' => {'captureSampleRate': 16000, 'maxPlaybackSamples': 192000},
      'stopRecording' => Float32List.fromList([0.5, -0.5]),
      _ => null,
    };
    messenger.setMockMethodCallHandler(channel, (call) {
      calls.add(call);
      return native(call);
    });
  });
  tearDown(() async {
    await device?.dispose();
    messenger.setMockMethodCallHandler(channel, null);
  });

  test(
    'one native device lease and explicit disposal allow a fresh session',
    () async {
      device = await NativeAudioDevice.open();
      await expectLater(
        NativeAudioDevice.open(),
        throwsA(isA<AudioDeviceException>()),
      );
      await device!.dispose();
      expect(device!.cleanupComplete, isTrue);
      expect(
        () => device!.startRecording(),
        throwsA(isA<AudioDeviceException>()),
      );
      device = await NativeAudioDevice.open();
      expect(calls.where((call) => call.method == 'open'), hasLength(2));
    },
  );

  test(
    'bounded PTT preserves Float32 capture and auto-limit retrieval contract',
    () async {
      device = await NativeAudioDevice.open();
      await device!.startRecording(
        maxDuration: const Duration(milliseconds: 250),
      );
      expect(device!.isRecording, isTrue);
      final start = calls.singleWhere(
        (call) => call.method == 'startRecording',
      );
      expect((start.arguments as Map<Object?, Object?>)['maxSamples'], 4000);
      final samples = await device!.stopRecording();
      expect(samples, orderedEquals([0.5, -0.5]));
      expect(device!.isRecording, isFalse);
    },
  );

  test('stopRecording serializes behind a pending native start', () async {
    final gate = Completer<void>();
    final defaultNative = native;
    native = (call) async {
      if (call.method == 'startRecording') {
        await gate.future;
        return null;
      }
      return defaultNative(call);
    };
    device = await NativeAudioDevice.open();
    final started = device!.startRecording();
    final stopped = device!.stopRecording();
    await Future<void>.delayed(Duration.zero);
    expect(calls.where((call) => call.method == 'stopRecording'), isEmpty);
    gate.complete();
    await started;
    expect(await stopped, hasLength(2));
  });

  test(
    'playback flush preserves an independent active capture lease',
    () async {
      device = await NativeAudioDevice.open();
      await device!.startRecording();
      await device!.stop();
      expect(device!.isRecording, isTrue);
      expect(calls.where((call) => call.method == 'cancelRecording'), isEmpty);
      expect(await device!.stopRecording(), hasLength(2));
    },
  );

  test(
    'capture and playback reject overlap and invalid bounded input',
    () async {
      device = await NativeAudioDevice.open();
      expect(
        () => device!.startRecording(maxDuration: Duration.zero),
        throwsA(isA<AudioDeviceException>()),
      );
      expect(
        () => device!.startRecording(maxDuration: const Duration(seconds: 31)),
        throwsA(isA<AudioDeviceException>()),
      );
      await device!.startRecording();
      expect(() => device!.play(chunk()), throwsA(isA<AudioDeviceException>()));
      await device!.cancelRecording();
      expect(
        () => device!.play(chunk(Float32List.fromList([double.nan]))),
        throwsA(isA<AudioDeviceException>()),
      );
      expect(
        () => device!.play(chunk(Float32List(16001))),
        throwsA(isA<AudioDeviceException>()),
      );
      expect(calls.where((call) => call.method == 'play'), isEmpty);
    },
  );

  test(
    'play waits for consumption and stop releases it before reusing the session',
    () async {
      final played = Completer<void>();
      final stopped = Completer<void>();
      final defaultNative = native;
      native = (call) async {
        if (call.method == 'play') {
          await played.future;
          return null;
        }
        if (call.method == 'stop' && !stopped.isCompleted) {
          played.complete();
          await stopped.future;
          return null;
        }
        return defaultNative(call);
      };
      device = await NativeAudioDevice.open();
      var consumed = false;
      final output = device!.play(chunk()).then((_) => consumed = true);
      await Future<void>.delayed(Duration.zero);
      expect(consumed, isFalse);
      expect(() => device!.play(chunk()), throwsA(isA<AudioDeviceException>()));
      final silence = device!.stop();
      await Future<void>.delayed(Duration.zero);
      expect(consumed, isTrue);
      expect(
        () => device!.startRecording(),
        throwsA(isA<AudioDeviceException>()),
      );
      stopped.complete();
      await Future.wait<void>([output, silence]);
      await device!.startRecording();
      await device!.cancelRecording();
      expect(calls.where((call) => call.method == 'dispose'), isEmpty);
    },
  );

  test('play owns a bounded snapshot of caller PCM', () async {
    final original = Float32List.fromList([0.25, -0.25]);
    device = await NativeAudioDevice.open();
    final pending = device!.play(chunk(original));
    original[0] = 0.9;
    await pending;
    final args =
        calls.singleWhere((call) => call.method == 'play').arguments
            as Map<Object?, Object?>;
    expect((args['samples'] as Float32List)[0], 0.25);
  });

  test(
    'finite synthesis overshoot is saturated at the device boundary',
    () async {
      device = await NativeAudioDevice.open();
      await device!.play(chunk(Float32List.fromList([1.2, -1.2, 0.5])));
      final args =
          calls.singleWhere((call) => call.method == 'play').arguments
              as Map<Object?, Object?>;
      expect(args['samples'], orderedEquals([1.0, -1.0, 0.5]));
    },
  );

  test(
    'permission rejection is sanitized and a subsequent open can retry',
    () async {
      final defaultNative = native;
      native = (call) async {
        if (call.method == 'open') {
          throw PlatformException(
            code: 'permissionDenied',
            message: 'untrusted details',
          );
        }
        return defaultNative(call);
      };
      await expectLater(
        NativeAudioDevice.open(),
        throwsA(
          isA<AudioDeviceException>().having(
            (error) => error.code,
            'code',
            AudioDeviceErrorCode.permissionDenied,
          ),
        ),
      );
      native = defaultNative;
      device = await NativeAudioDevice.open();
    },
  );

  test(
    'malformed native capture fails without forwarding unsafe PCM',
    () async {
      final defaultNative = native;
      native = (call) async {
        if (call.method == 'stopRecording') {
          return Float32List.fromList([double.infinity]);
        }
        return await defaultNative(call);
      };
      device = await NativeAudioDevice.open();
      await device!.startRecording();
      await expectLater(
        device!.stopRecording(),
        throwsA(
          isA<AudioDeviceException>().having(
            (error) => error.code,
            'code',
            AudioDeviceErrorCode.captureFailed,
          ),
        ),
      );
    },
  );

  test('native capture cannot exceed the requested duration', () async {
    final defaultNative = native;
    native = (call) async {
      if (call.method == 'stopRecording') return Float32List(4001);
      return await defaultNative(call);
    };
    device = await NativeAudioDevice.open();
    await device!.startRecording(
      maxDuration: const Duration(milliseconds: 250),
    );
    await expectLater(
      device!.stopRecording(),
      throwsA(isA<AudioDeviceException>()),
    );
  });

  test('wrong capture result type becomes a typed failure', () async {
    final defaultNative = native;
    native = (call) async {
      if (call.method == 'stopRecording') return 'invalid native PCM';
      return await defaultNative(call);
    };
    device = await NativeAudioDevice.open();
    await device!.startRecording();
    await expectLater(
      device!.stopRecording(),
      throwsA(
        isA<AudioDeviceException>().having(
          (error) => error.code,
          'code',
          AudioDeviceErrorCode.captureFailed,
        ),
      ),
    );
  });

  test('wrong open result type releases its acquired native owner', () async {
    final defaultNative = native;
    native = (call) async {
      if (call.method == 'open') return 'invalid native metadata';
      return await defaultNative(call);
    };
    await expectLater(
      NativeAudioDevice.open(),
      throwsA(isA<AudioDeviceException>()),
    );
    expect(calls.where((call) => call.method == 'dispose'), hasLength(1));
    native = defaultNative;
    device = await NativeAudioDevice.open();
  });

  test(
    'invalid open metadata cleans up before a new acquisition is allowed',
    () async {
      final defaultNative = native;
      native = (call) async {
        if (call.method == 'open') {
          return {'captureSampleRate': 48000, 'maxPlaybackSamples': 192000};
        }
        return await defaultNative(call);
      };
      await expectLater(
        NativeAudioDevice.open(),
        throwsA(isA<AudioDeviceException>()),
      );
      expect(calls.where((call) => call.method == 'dispose'), hasLength(1));
      native = defaultNative;
      device = await NativeAudioDevice.open();
    },
  );

  test(
    'disposal stops capture and playback before releasing the native owner',
    () async {
      device = await NativeAudioDevice.open();
      await device!.startRecording();
      final one = device!.dispose();
      final two = device!.dispose();
      expect(identical(one, two), isTrue);
      await one;
      final methods = calls.map((call) => call.method).toList();
      expect(
        methods.indexOf('cancelRecording'),
        lessThan(methods.indexOf('dispose')),
      );
      expect(methods.indexOf('stop'), lessThan(methods.indexOf('dispose')));
      expect(device!.cleanupComplete, isTrue);
    },
  );
}
