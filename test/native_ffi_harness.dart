// Run with an uninstrumented shared library built from the REAL bridge and
// fake_sherpa.cc. Arguments: absolute shared-library path and model-fixture path.
// This tests ABI wiring and ownership, not actual model quality or ORT behavior.
import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:stt_tts/src/audio_native.dart';

void check(bool condition, String message) {
  if (!condition) throw StateError(message);
}

Future<void> fails(
  Future<Object?> Function() operation,
  AudioErrorCode code,
) async {
  AudioNativeException? caught;
  try {
    await operation();
  } on AudioNativeException catch (error) {
    caught = error;
  }
  check(caught?.code == code, 'Expected $code, observed $caught');
}

Future<void> main(List<String> arguments) async {
  if (arguments.length != 2) {
    throw ArgumentError('Expected absolute library and model-fixture paths.');
  }
  final libraryPath = arguments[0];
  final model = arguments[1];
  final probe = DynamicLibrary.open(libraryPath);
  final counter = probe
      .lookupFunction<Int32 Function(Int32), int Function(int)>(
        'stt_tts_probe_counter',
      );
  final setFaults = probe
      .lookupFunction<Void Function(Int32), void Function(int)>(
        'stt_tts_probe_set_faults',
      );
  final setDelay = probe
      .lookupFunction<Void Function(Int32), void Function(int)>(
        'stt_tts_probe_set_delay',
      );

  AudioModelConfig configuration({
    String? ttsModel,
    String? lexicon,
    String? dataDirectory,
    int generatedLimit = 5760000,
  }) => AudioModelConfig(
    asr: AsrConfig(
      kind: AsrModelKind.whisper,
      tokensPath: model,
      encoderPath: model,
      decoderPath: model,
      numThreads: 1,
    ),
    tts: TtsConfig(
      modelPath: ttsModel ?? model,
      tokensPath: model,
      lexiconPath: lexicon ?? model,
      dataDir: dataDirectory,
      numThreads: 1,
    ),
    maxGeneratedSamples: generatedLimit,
  );
  Future<NativeAudioEngine> open({AudioModelConfig? config}) =>
      NativeAudioEngine.open(
        config ?? configuration(),
        libraryPath: libraryPath,
      );
  void assertNoTransientOwners() {
    check(
      counter(1) == 0 && counter(2) == 0 && counter(4) == 0,
      'A stream/result/generated PCM owner remains live',
    );
  }

  void assertAllReleased() {
    assertNoTransientOwners();
    check(
      counter(0) == 0 && counter(3) == 0,
      'Native model owners remain live',
    );
  }

  var passed = 0;
  Future<void> run(String name, Future<void> Function() body) async {
    await body().timeout(const Duration(seconds: 5));
    assertAllReleased();
    stdout.writeln('PASS $name');
    passed++;
  }

  final pcm = Float32List.fromList([0.1, -0.2, 0.3]);

  await run(
    'real FFI ABI, worker handshake and copied PCM survive native destruction',
    () async {
      final audio = await open();
      check(
        counter(0) == 1 && counter(3) == 1,
        'Expected one ASR and one TTS owner',
      );
      check(
        audio.ttsSampleRate == 22050,
        'Voice sample rate metadata was lost',
      );
      check(
        await audio.transcribe(pcm) == 'hello',
        'UTF-8 ASR result not transferred',
      );
      final samples = await audio.synthesize('Hello voice.');
      assertNoTransientOwners();
      check(
        samples.length == 2 &&
            (samples[0] - 0.1).abs() < 1e-6 &&
            (samples[1] + 0.1).abs() < 1e-6,
        'PCM was freed before ownership copy',
      );
      await audio.dispose();
      check(
        (samples[0] - 0.1).abs() < 1e-6,
        'Dart PCM depended on disposed native model',
      );
    },
  );

  await run(
    'finite normalized PCM and UTF-8/text budgets reject before unsafe calls',
    () async {
      final audio = await open();
      final priorDecodes = counter(5);
      final priorTts = counter(6);
      await fails(
        () => audio.transcribe(Float32List(0)),
        AudioErrorCode.invalidArgument,
      );
      await fails(
        () => audio.transcribe(Float32List.fromList([double.nan])),
        AudioErrorCode.invalidArgument,
      );
      await fails(
        () => audio.transcribe(Float32List.fromList([1.01])),
        AudioErrorCode.invalidArgument,
      );
      await fails(() => audio.synthesize(' '), AudioErrorCode.invalidArgument);
      await fails(
        () => audio.synthesize('bad\u0000text'),
        AudioErrorCode.invalidArgument,
      );
      await fails(
        () => audio.synthesize('界' * 2000),
        AudioErrorCode.invalidArgument,
      );
      check(
        counter(5) == priorDecodes && counter(6) == priorTts,
        'Rejected data entered native inference',
      );
      await audio.dispose();
    },
  );

  await run(
    'native exceptions and synthesis budget errors free every transient owner',
    () async {
      final audio = await open();
      for (final mask in [1, 2, 4]) {
        setFaults(mask);
        if (mask == 1) {
          await fails(
            () => audio.transcribe(pcm),
            AudioErrorCode.inferenceFailed,
          );
        } else {
          await fails(
            () => audio.synthesize('Fail safely.'),
            AudioErrorCode.inferenceFailed,
          );
        }
        assertNoTransientOwners();
      }
      setFaults(0);
      check(
        await audio.transcribe(pcm) == 'hello',
        'Worker could not recover after typed inference error',
      );
      await audio.dispose();
    },
  );

  await run(
    'nonfinite generated PCM is rejected before the managed playback boundary',
    () async {
      final audio = await open();
      try {
        for (final mask in [8, 16]) {
          setFaults(mask);
          await fails(
            () => audio.synthesize('Invalid model output.'),
            AudioErrorCode.inferenceFailed,
          );
          assertNoTransientOwners();
        }
      } finally {
        setFaults(0);
        await audio.dispose();
      }
    },
  );

  await run(
    'oversized and malformed ASR text is rejected in native code with RAII cleanup',
    () async {
      final audio = await open();
      try {
        for (final mask in [32, 64]) {
          setFaults(mask);
          await fails(
            () => audio.transcribe(pcm),
            AudioErrorCode.inferenceFailed,
          );
          assertNoTransientOwners();
        }
      } finally {
        setFaults(0);
        await audio.dispose();
      }
    },
  );

  await run(
    'supplied lexicon must exist even when espeak resources are also configured',
    () async {
      NativeAudioEngine? unexpected;
      try {
        await fails(
          () async => unexpected = await open(
            config: configuration(
              lexicon: '$model.missing-lexicon',
              dataDirectory: File(model).parent.path,
            ),
          ),
          AudioErrorCode.invalidArgument,
        );
      } finally {
        await unexpected?.dispose();
      }
    },
  );

  await run(
    'Dart output cap releases valid native PCM rejected at managed boundary',
    () async {
      final audio = await open(config: configuration(generatedLimit: 1));
      await fails(
        () => audio.synthesize('Two samples.'),
        AudioErrorCode.nativeInternal,
      );
      assertNoTransientOwners();
      await audio.dispose();
    },
  );

  await run(
    'failed second worker initialization cleans first model and all ports',
    () async {
      await fails(
        () => open(config: configuration(ttsModel: '$model.missing')),
        AudioErrorCode.invalidArgument,
      );
    },
  );

  await run(
    'ASR and TTS workers overlap while UI event loop continues',
    () async {
      final audio = await open();
      setDelay(80);
      var ticks = 0;
      final timer = Timer.periodic(
        const Duration(milliseconds: 5),
        (_) => ticks++,
      );
      final transcript = audio.transcribe(pcm);
      final voice = audio.synthesize('Concurrent independent worker.');
      await fails(() => audio.transcribe(pcm), AudioErrorCode.busy);
      await fails(
        () => audio.synthesize('Queue must stay bounded.'),
        AudioErrorCode.busy,
      );
      await Future.wait<Object>([transcript, voice]);
      timer.cancel();
      setDelay(0);
      check(ticks >= 3, 'Native inference blocked the main Dart event loop');
      await audio.dispose();
    },
  );

  await run(
    'dispose drains in-flight FFI, rejects new requests and is idempotent',
    () async {
      final audio = await open();
      setDelay(80);
      final work = audio.transcribe(pcm);
      final closing = audio.dispose();
      final closingAgain = audio.dispose();
      check(
        identical(closing, closingAgain),
        'Disposal did not preserve its future',
      );
      await fails(() => audio.synthesize('Too late.'), AudioErrorCode.closed);
      check(
        await work == 'hello',
        'Disposal dropped the in-flight native result',
      );
      await closing;
      setDelay(0);
      await fails(() => audio.transcribe(pcm), AudioErrorCode.closed);
    },
  );

  await run('25 complete worker lifecycles leave no native owners', () async {
    for (var iteration = 0; iteration < 25; iteration++) {
      final audio = await open();
      await audio.transcribe(pcm);
      final samples = await audio.synthesize('Repeated lifecycle.');
      await audio.dispose();
      check(samples.length == 2, 'Repeated lifecycle result corrupted');
      assertAllReleased();
    }
  });
  stdout.writeln(
    '$passed Dart-to-native FFI/isolate groups passed against actual bridge; fake sherpa backend.',
  );
}
