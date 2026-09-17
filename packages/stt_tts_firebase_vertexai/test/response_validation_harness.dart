import 'dart:io';

import 'response_validation_cases.dart';

void main() {
  var checks = 0;
  runResponseValidationChecks((name, body) {
    body();
    checks++;
    stdout.writeln('PASS $checks: $name');
  });
}
