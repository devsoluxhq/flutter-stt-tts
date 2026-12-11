#!/usr/bin/env python3
"""Run actual project contract/widget tests with a genuine minimal Flutter graph.

Production pub get/analyze and native release checks remain separate. This graph
contains no inference engine or native runtime download hooks. Source mappings
refer to the actual project files; no Flutter APIs or project implementations
are replaced. Hardware channel tests deliberately use Flutter's channel mocks.
"""
from __future__ import annotations

import argparse
import json
from pathlib import Path
import subprocess
import sys

from project import flutter_command, flutter_executable, flutter_version

PROJECT = Path(__file__).resolve().parents[1]
GROUPS = {
    'pipeline': [
        ('Voice pipeline source', 'test/voice_pipeline_test.dart'),
        ('Sentence source', 'test/sentence_segmenter_test.dart'),
    ],
    'audio': [
        ('Audio channel source', 'packages/stt_tts_audio_device/test/native_audio_device_test.dart'),
    ],
    'example': [
        ('Example controller source', 'example/test/voice_example_controller_test.dart'),
        ('Example widget source', 'example/test/voice_example_widget_test.dart'),
        ('Example render source', 'example/test/voice_example_snapshot_test.dart'),
    ],
}
PUBSPEC = '''name: stt_tts_source_validation
publish_to: none
environment:
  sdk: ^3.14.3
  flutter: '>=3.50.3'
dependencies:
  flutter:
    sdk: flutter
  characters: ^1.4.1
  ffi: ^2.2.0
  path: ^1.9.1
  crypto: ^3.0.8
  material_ui: ^1.13.0
dev_dependencies:
  flutter_test:
    sdk: flutter
  flutter_lints: ^6.0.0
'''


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--flutter', help='Flutter executable or a Python SDK launcher')
    parser.add_argument('--work-dir', type=Path, default=PROJECT / 'build/flutter_contract_tests')
    parser.add_argument('--groups', default=','.join(GROUPS), help='Comma-separated pipeline,audio,example')
    parser.add_argument('--prepare-only', action='store_true')
    parser.add_argument('--screenshot', type=Path, help='Optional actual Flutter initial-screen PNG output')
    parser.add_argument('--screenshot-font', type=Path, help='Optional real font file for the rendered screenshot')
    parser.add_argument('--screenshot-icons', type=Path, help='Optional actual Material Icons font file for the rendered screenshot')
    options = parser.parse_args()
    groups = options.groups.split(',')
    if not groups or any(group not in GROUPS for group in groups):
        parser.error('--groups must select pipeline, audio and/or example')
    work = options.work_dir.resolve()
    if work == PROJECT or work in PROJECT.parents:
        parser.error('--work-dir must be a dedicated generated directory')
    executable = flutter_executable(options.flutter)
    version = flutter_version(executable)
    work.mkdir(parents=True, exist_ok=True)
    (work / 'test').mkdir(exist_ok=True)
    existing_pubspec = work / 'pubspec.yaml'
    if existing_pubspec.exists() and existing_pubspec.read_text() != PUBSPEC:
        parser.error('--work-dir contains another package; choose a dedicated generated directory')
    existing_pubspec.write_text(PUBSPEC)
    command = flutter_command(executable)
    subprocess.run(command + ['pub', 'get'], cwd=work, check=True)
    config_path = work / '.dart_tool/package_config.json'
    config = json.loads(config_path.read_text())
    source_packages = {
        'stt_tts': PROJECT,
        'stt_tts_audio_device': PROJECT / 'packages/stt_tts_audio_device',
        'stt_tts_example': PROJECT / 'example',
    }
    config['packages'] = [entry for entry in config['packages'] if entry['name'] not in source_packages]
    for name, source in source_packages.items():
        config['packages'].append({
            'name': name,
            'rootUri': source.as_uri() + '/',
            'packageUri': 'lib/',
            'languageVersion': '3.14',
        })
    config_path.write_text(json.dumps(config, indent=2) + '\n')
    suites = [suite for group in groups for suite in GROUPS[group]]
    code = ["import 'package:flutter_test/flutter_test.dart';"]
    for index, (_, relative) in enumerate(suites):
        source = PROJECT / relative
        if not source.is_file():
            parser.error(f'Actual project test source is missing: {relative}')
        code.append(f'import {json.dumps(source.as_uri())} as suite{index};')
    code.append('\nvoid main() {')
    for index, (name, _) in enumerate(suites):
        code.append(f'  group({json.dumps(name)}, suite{index}.main);')
    code.append('}\n')
    test = work / 'test/project_source_test.dart'
    test.write_text('\n'.join(code))
    (work / 'VALIDATION_SCOPE.json').write_text(json.dumps({
        'scope': 'actual Flutter engine; actual mapped source; no inference/native-download graph',
        'framework_version': version['frameworkVersion'],
        'framework_revision': version.get('frameworkRevision'),
        'dart_version': version.get('dartSdkVersion'),
        'groups': groups,
        'source_root': str(PROJECT),
        'production_dependency_analysis': 'run flutter analyze separately in each real package',
    }, indent=2) + '\n')
    print(f'Prepared actual-source Flutter tests: {work}', flush=True)
    if not options.prepare_only:
        # --no-pub preserves only the explicit source mappings just prepared.
        # No production SDK, native hook, or application pubspec is modified.
        test_command = command + ['test', '--no-pub', '--reporter', 'expanded']
        if options.screenshot is not None:
            output = options.screenshot.resolve()
            output.parent.mkdir(parents=True, exist_ok=True)
            test_command.append('--dart-define=STT_TTS_SCREENSHOT_PATH=' + str(output))
        if options.screenshot_font is not None:
            font = options.screenshot_font.resolve(strict=True)
            test_command.append('--dart-define=STT_TTS_SCREENSHOT_FONT=' + str(font))
        if options.screenshot_icons is not None:
            icons = options.screenshot_icons.resolve(strict=True)
            test_command.append('--dart-define=STT_TTS_SCREENSHOT_ICONS=' + str(icons))
        subprocess.run(test_command + [str(test)], cwd=work, check=True)
    return 0


if __name__ == '__main__':
    try:
        raise SystemExit(main())
    except subprocess.CalledProcessError as error:
        raise SystemExit(error.returncode) from None
