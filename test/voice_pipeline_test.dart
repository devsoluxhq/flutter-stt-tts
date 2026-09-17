import 'package:flutter_test/flutter_test.dart';

import 'brain_router_harness.dart' as router;
import 'brain_router_race_harness.dart' as races;
import 'brain_router_revision_harness.dart' as readiness;
import 'sentence_regression_harness.dart' as sentences;
import 'voice_coordinator_harness.dart' as coordinator;

void main() {
  test('routing and fallback contract groups', router.main);
  test('independent routing race groups', races.main);
  test('readiness and response classification groups', readiness.main);
  test('Unicode and sentence streaming groups', sentences.main);
  test('voice turn lifecycle and playback groups', coordinator.main);
}
