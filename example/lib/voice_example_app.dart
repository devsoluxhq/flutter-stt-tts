import 'dart:async';

import 'package:material_ui/material_ui.dart';

import 'session_contracts.dart';
import 'voice_example_controller.dart';

class VoiceExampleApp extends StatefulWidget {
  const VoiceExampleApp({required this.controller, super.key});

  final VoiceExampleController controller;

  @override
  State<VoiceExampleApp> createState() => _VoiceExampleAppState();
}

class _VoiceExampleAppState extends State<VoiceExampleApp>
    with WidgetsBindingObserver {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      widget.controller.resume();
    } else {
      unawaited(widget.controller.suspend());
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    widget.controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'stt-tts · Local voice',
    debugShowCheckedModeBanner: false,
    theme: ThemeData(
      useMaterial3: true,
      colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xff00766f)),
      inputDecorationTheme: const InputDecorationTheme(
        border: OutlineInputBorder(),
      ),
    ),
    darkTheme: ThemeData(
      useMaterial3: true,
      colorScheme: ColorScheme.fromSeed(
        seedColor: const Color(0xff63d7c7),
        brightness: Brightness.dark,
      ),
      inputDecorationTheme: const InputDecorationTheme(
        border: OutlineInputBorder(),
      ),
    ),
    home: _VoiceHome(controller: widget.controller),
  );
}

class _VoiceHome extends StatefulWidget {
  const _VoiceHome({required this.controller});

  final VoiceExampleController controller;

  @override
  State<_VoiceHome> createState() => _VoiceHomeState();
}

class _VoiceHomeState extends State<_VoiceHome> {
  final _recognizer = TextEditingController();
  final _voice = TextEditingController();
  final _reasoning = TextEditingController();
  final _form = GlobalKey<FormState>();

  @override
  void dispose() {
    _recognizer.dispose();
    _voice.dispose();
    _reasoning.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    body: SafeArea(
      child: AnimatedBuilder(
        animation: widget.controller,
        builder: (context, _) => SingleChildScrollView(
          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 28),
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 1120),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _header(context),
                  const SizedBox(height: 28),
                  LayoutBuilder(
                    builder: (context, constraints) {
                      final setup = _setupCard(context);
                      final conversation = _conversationCard(context);
                      if (constraints.maxWidth < 840) {
                        return Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            setup,
                            const SizedBox(height: 20),
                            conversation,
                          ],
                        );
                      }
                      return Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Expanded(flex: 4, child: setup),
                          const SizedBox(width: 20),
                          Expanded(flex: 6, child: conversation),
                        ],
                      );
                    },
                  ),
                  const SizedBox(height: 20),
                  Text(
                    'Your recording and conversation stay on this device. '
                    'This example has no cloud provider installed.',
                    style: Theme.of(context).textTheme.bodySmall,
                    textAlign: TextAlign.center,
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    ),
  );

  Widget _header(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Wrap(
        spacing: 16,
        runSpacing: 8,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Text('stt-tts', style: Theme.of(context).textTheme.headlineLarge),
          const Chip(
            avatar: Icon(Icons.offline_bolt_outlined, size: 18),
            label: Text('Local voice · 1.0.0'),
          ),
        ],
      ),
      const SizedBox(height: 8),
      Text(
        'Speak, think, reply — on your device.',
        style: Theme.of(context).textTheme.titleLarge,
      ),
    ],
  );

  Widget _setupCard(BuildContext context) {
    final controller = widget.controller;
    final loading = controller.phase == ExamplePhase.loading;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Form(
          key: _form,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                '1. Load your models',
                style: Theme.of(context).textTheme.titleLarge,
              ),
              const SizedBox(height: 12),
              const Text(
                'Choose an existing folder for each model. Each folder needs '
                'a manifest.json describing its files. Verified copies are '
                'kept in this app’s storage.',
              ),
              const SizedBox(height: 20),
              _folderField(
                _recognizer,
                'Speech recognition folder',
                controller.canLoad,
              ),
              const SizedBox(height: 16),
              _folderField(_voice, 'Voice folder', controller.canLoad),
              const SizedBox(height: 16),
              _folderField(
                _reasoning,
                'Reasoning model folder',
                controller.canLoad,
              ),
              const SizedBox(height: 20),
              FilledButton.icon(
                onPressed: controller.canLoad
                    ? () {
                        if (!_form.currentState!.validate()) return;
                        FocusScope.of(context).unfocus();
                        unawaited(
                          controller.load(
                            ModelImportPaths(
                              recognizer: _recognizer.text.trim(),
                              voice: _voice.text.trim(),
                              reasoning: _reasoning.text.trim(),
                            ),
                          ),
                        );
                      }
                    : null,
                icon: const Icon(Icons.download_done_outlined),
                label: Text(loading ? 'Loading models…' : 'Load models'),
              ),
              if (loading) ...[
                const SizedBox(height: 16),
                const LinearProgressIndicator(),
                const SizedBox(height: 8),
                const Text(
                  'The first load includes a short check of all three models.',
                ),
              ],
              if (controller.hasSession) ...[
                const SizedBox(height: 10),
                OutlinedButton.icon(
                  onPressed: controller.canUnload
                      ? () => unawaited(controller.unload())
                      : null,
                  icon: const Icon(Icons.eject_outlined),
                  label: const Text('Unload models'),
                ),
              ],
              const SizedBox(height: 16),
              Text(
                'Use the setup guide in example/README.md to prepare model folders '
                'and build the app for your platform.',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _folderField(
    TextEditingController controller,
    String label,
    bool enabled,
  ) => TextFormField(
    controller: controller,
    enabled: enabled,
    autocorrect: false,
    enableSuggestions: false,
    maxLength: 4096,
    decoration: InputDecoration(
      labelText: label,
      helperText: 'Absolute folder path accessible to this app',
      counterText: '',
    ),
    validator: (value) => value == null || value.trim().isEmpty
        ? 'Enter the model folder path.'
        : null,
  );

  Widget _conversationCard(BuildContext context) {
    final controller = widget.controller;
    final scheme = Theme.of(context).colorScheme;
    final recording = controller.phase == ExamplePhase.recording;
    final busy = switch (controller.phase) {
      ExamplePhase.loading ||
      ExamplePhase.startingRecording ||
      ExamplePhase.answering ||
      ExamplePhase.cancelling ||
      ExamplePhase.unloading => true,
      _ => false,
    };
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Wrap(
              spacing: 12,
              runSpacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text(
                  '2. Have a conversation',
                  style: Theme.of(context).textTheme.titleLarge,
                ),
                Chip(label: Text(controller.route)),
              ],
            ),
            const SizedBox(height: 16),
            Semantics(
              liveRegion: true,
              child: Text(
                controller.status,
                style: Theme.of(context).textTheme.bodyLarge,
              ),
            ),
            if (busy) ...[
              const SizedBox(height: 12),
              const LinearProgressIndicator(),
            ],
            if (controller.errorMessage case final message?) ...[
              const SizedBox(height: 16),
              Container(
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  color: scheme.errorContainer,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Semantics(liveRegion: true, child: Text(message)),
              ),
            ],
            const SizedBox(height: 24),
            FilledButton.icon(
              style: FilledButton.styleFrom(
                minimumSize: const Size.fromHeight(64),
              ),
              onPressed: recording
                  ? () => unawaited(controller.finishRecording())
                  : controller.canRecord
                  ? () => unawaited(controller.startRecording())
                  : null,
              icon: Icon(
                recording ? Icons.stop_circle_outlined : Icons.mic_none,
              ),
              label: Text(recording ? 'Finish and send' : 'Start recording'),
            ),
            const SizedBox(height: 10),
            Text(
              recording
                  ? '${(controller.recordedDuration.inMilliseconds / 1000).toStringAsFixed(1)} '
                        '/ ${controller.recordingLimit.inSeconds} seconds'
                  : 'Tap to speak. Recording stops automatically after 30 seconds.',
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.bodySmall,
            ),
            if (controller.canCancel) ...[
              const SizedBox(height: 10),
              TextButton.icon(
                onPressed: () => unawaited(controller.cancel()),
                icon: const Icon(Icons.close),
                label: const Text('Cancel'),
              ),
            ],
            const SizedBox(height: 28),
            _textPanel(
              context,
              'You said',
              controller.transcript,
              'Your words will appear here.',
            ),
            const SizedBox(height: 20),
            if (controller.resetNotice case final notice?) ...[
              Text(notice, style: Theme.of(context).textTheme.bodySmall),
              const SizedBox(height: 8),
            ],
            _textPanel(
              context,
              'Reply',
              controller.answer,
              'The local reply will appear here and play aloud.',
            ),
          ],
        ),
      ),
    );
  }

  Widget _textPanel(
    BuildContext context,
    String title,
    String text,
    String empty,
  ) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Text(title, style: Theme.of(context).textTheme.titleSmall),
      const SizedBox(height: 8),
      Container(
        width: double.infinity,
        constraints: const BoxConstraints(minHeight: 88),
        padding: const EdgeInsets.all(16),
        decoration: BoxDecoration(
          color: Theme.of(context).colorScheme.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(12),
        ),
        child: SelectableText(
          text.isEmpty ? empty : text,
          style: Theme.of(context).textTheme.bodyLarge,
        ),
      ),
    ],
  );
}
