import 'package:material_ui/material_ui.dart';

import 'runtime_session.dart';
import 'voice_example_app.dart';
import 'voice_example_controller.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(
    VoiceExampleApp(
      controller: VoiceExampleController(factory: LocalExampleSessionFactory()),
    ),
  );
}
