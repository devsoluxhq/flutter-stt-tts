import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:stt_tts_example/voice_example_app.dart';
import 'package:stt_tts_example/voice_example_controller.dart';

import 'support/fake_session.dart';

void main() {
  testWidgets(
    'mobile layout explains provisioning and disables recording until ready',
    (tester) async {
      tester.view.physicalSize = const Size(420, 1000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final controller = VoiceExampleController(
        factory: FakeFactory(FakeSession()),
      );
      await tester.pumpWidget(VoiceExampleApp(controller: controller));
      expect(find.text('stt-tts'), findsOneWidget);
      expect(find.text('Speech recognition folder'), findsOneWidget);
      expect(find.text('Voice folder'), findsOneWidget);
      expect(find.text('Reasoning model folder'), findsOneWidget);
      final record = tester.widget<FilledButton>(
        find.widgetWithText(FilledButton, 'Start recording'),
      );
      expect(record.onPressed, isNull);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    },
  );

  testWidgets('empty model form rejects loading before factory acquisition', (
    tester,
  ) async {
    final factory = FakeFactory(FakeSession());
    final controller = VoiceExampleController(factory: factory);
    await tester.pumpWidget(VoiceExampleApp(controller: controller));
    await tester.ensureVisible(find.text('Load models'));
    await tester.tap(find.text('Load models'));
    await tester.pump();
    expect(factory.loads, 0);
    expect(find.text('Enter the model folder path.'), findsNWidgets(3));
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets('valid form reaches recording and unload actions', (
    tester,
  ) async {
    final session = FakeSession();
    final factory = FakeFactory(session);
    final controller = VoiceExampleController(factory: factory);
    await tester.pumpWidget(VoiceExampleApp(controller: controller));
    final fields = find.byType(TextFormField);
    await tester.enterText(fields.at(0), '/models/asr');
    await tester.enterText(fields.at(1), '/models/tts');
    await tester.enterText(fields.at(2), '/models/brain');
    await tester.ensureVisible(find.text('Load models'));
    await tester.tap(find.text('Load models'));
    await tester.pumpAndSettle();
    expect(factory.loads, 1);
    expect(controller.canRecord, isTrue);
    await tester.ensureVisible(find.text('Start recording'));
    await tester.tap(find.text('Start recording'));
    await tester.pump();
    expect(session.starts, 1);
    expect(find.text('Finish and send'), findsOneWidget);
    await tester.ensureVisible(find.text('Cancel'));
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(controller.canRecord, isTrue);
    await tester.ensureVisible(find.text('Unload models'));
    await tester.tap(find.text('Unload models'));
    await tester.pumpAndSettle();
    expect(session.closes, 1);
    expect(controller.canLoad, isTrue);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });
}
