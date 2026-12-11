import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:stt_tts_example/voice_example_app.dart';
import 'package:stt_tts_example/voice_example_controller.dart';

import 'support/fake_session.dart';

void main() {
  testWidgets(
    'desktop initial screen lays out without native model acquisition',
    (tester) async {
      tester.view.physicalSize = const Size(1200, 1100);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final shadowsWereDisabled = debugDisableShadows;
      debugDisableShadows = false;
      try {
        const screenshotFont = String.fromEnvironment(
          'STT_TTS_SCREENSHOT_FONT',
        );
        if (screenshotFont.isNotEmpty) {
          await tester.runAsync(() async {
            final loader = FontLoader('Roboto')
              ..addFont(
                File(screenshotFont).readAsBytes().then(ByteData.sublistView),
              );
            await loader.load();
          });
        }
        const screenshotIcons = String.fromEnvironment(
          'STT_TTS_SCREENSHOT_ICONS',
        );
        if (screenshotIcons.isNotEmpty) {
          await tester.runAsync(() async {
            final loader = FontLoader('MaterialIcons')
              ..addFont(
                File(screenshotIcons).readAsBytes().then(ByteData.sublistView),
              );
            await loader.load();
          });
        }
        final factory = FakeFactory(FakeSession());
        final controller = VoiceExampleController(factory: factory);
        final boundaryKey = GlobalKey();
        await tester.pumpWidget(
          RepaintBoundary(
            key: boundaryKey,
            child: VoiceExampleApp(controller: controller),
          ),
        );
        await tester.pump();
        expect(factory.loads, 0);
        expect(tester.takeException(), isNull);

        // An explicit test-run flag may export the honest initial screen for visual
        // review. No model or native inference response is substituted into the UI.
        const screenshotPath = String.fromEnvironment(
          'STT_TTS_SCREENSHOT_PATH',
        );
        if (screenshotPath.isNotEmpty) {
          final boundary =
              boundaryKey.currentContext!.findRenderObject()!
                  as RenderRepaintBoundary;
          await tester.runAsync(() async {
            final image = await boundary.toImage(pixelRatio: 1);
            try {
              final png = await image.toByteData(
                format: ui.ImageByteFormat.png,
              );
              if (png == null) {
                throw StateError('The rendered image could not be encoded.');
              }
              await File(screenshotPath).writeAsBytes(
                png.buffer.asUint8List(png.offsetInBytes, png.lengthInBytes),
                flush: true,
              );
            } finally {
              image.dispose();
            }
          });
        }
        await tester.pumpWidget(const SizedBox());
        await tester.pump();
      } finally {
        debugDisableShadows = shadowsWereDisabled;
      }
    },
  );
}
