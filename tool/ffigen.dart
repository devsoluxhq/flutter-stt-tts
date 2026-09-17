import 'dart:io';

import 'package:ffigen/ffigen.dart';

/// Generate from the small, versioned project C ABI, not a guessed upstream
/// struct layout. Integrate the generated binding style with the chosen loader.
void main() {
  final root = Platform.script.resolve('../');
  final generator = FfiGenerator(
    output: Output(
      dartFile: root.resolve('lib/src/bindings_generated.dart'),
      style: const DynamicLibraryBindings(wrapperName: 'SttTtsNativeBindings'),
    ),
    headers: Headers(
      entryPoints: [root.resolve('native/include/stt_tts_audio.h')],
    ),
    functions: Functions(
      include: (declaration) => declaration.originalName.startsWith('stt_tts_'),
    ),
    structs: Structs(
      include: (declaration) => declaration.originalName.startsWith('SttTts'),
    ),
    enums: Enums(
      include: (declaration) => declaration.originalName.startsWith('SttTts'),
    ),
    typedefs: Typedefs(
      include: (declaration) => declaration.originalName.startsWith('SttTts'),
    ),
    macros: Macros.includeSet({
      'STT_TTS_AUDIO_ABI_VERSION',
      'STT_TTS_ERROR_MESSAGE_CAPACITY',
      'STT_TTS_MAX_PCM_SAMPLES',
      'STT_TTS_MAX_TEXT_BYTES',
      'STT_TTS_MAX_TRANSCRIPT_BYTES',
    }),
  );
  generator.generate();
}
