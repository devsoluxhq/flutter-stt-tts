"""Behavioral tests for non-destructive bootstrap and source packaging."""
from __future__ import annotations

import hashlib
import os
from pathlib import Path
import plistlib
import subprocess
import tempfile
import unittest
from unittest.mock import patch
import zipfile

import project


# Identifiers follow Flutter's iOS template; the fixture keeps the structure
# that matters here: project-level, Runner and RunnerTests configurations.
CONFIGURATION_IDS = {
    'Project': {'Debug': '97C147031CF9000F007C117D', 'Release': '97C147041CF9000F007C117D',
                'Profile': '249021D3217E4FDB00AE95B9'},
    'Runner': {'Debug': '97C147061CF9000F007C117D', 'Release': '97C147071CF9000F007C117D',
               'Profile': '249021D4217E4FDB00AE95B9'},
    'RunnerTests': {'Debug': '331C8088294A63A400263BE5', 'Release': '331C8089294A63A400263BE5',
                    'Profile': '331C808A294A63A400263BE5'},
}


def xcode_configuration(identifier, name, settings):
    lines = ''.join('\t\t\t\t' + line + '\n' for line in sorted(settings))
    return (f'\t\t{identifier} /* {name} */ = {{\n\t\t\tisa = XCBuildConfiguration;\n'
            f'\t\t\tbuildSettings = {{\n{lines}\t\t\t}};\n\t\t\tname = {name};\n\t\t}};\n')


def xcode_project(deployment_setting, runner_configurations, runner_extra=()):
    blocks = []
    for name in ('Debug', 'Release', 'Profile'):
        blocks.append(xcode_configuration(CONFIGURATION_IDS['Project'][name], name, [
            'CLANG_ENABLE_MODULES = YES;', deployment_setting + ' = 11.0;', 'SDKROOT = iphoneos;']))
        if name in runner_configurations:
            runner = ['INFOPLIST_FILE = Runner/Info.plist;',
                      'LD_RUNPATH_SEARCH_PATHS = (\n\t\t\t\t\t"$(inherited)",\n\t\t\t\t\t"@executable_path/Frameworks",\n\t\t\t\t);',
                      'PRODUCT_NAME = "$(TARGET_NAME)";', 'SWIFT_VERSION = 5.0;', *runner_extra]
            blocks.append(xcode_configuration(CONFIGURATION_IDS['Runner'][name], name, runner))
        blocks.append(xcode_configuration(CONFIGURATION_IDS['RunnerTests'][name], name, [
            'GENERATE_INFOPLIST_FILE = YES;', 'PRODUCT_NAME = "$(TARGET_NAME)";',
            'TEST_HOST = "$(BUILT_PRODUCTS_DIR)/Runner.app/$(BUNDLE_EXECUTABLE_FOLDER_PATH)/Runner";']))
    return ('// !$*UTF8*$!\n{\n\tobjects = {\n\n/* Begin XCBuildConfiguration section */\n'
            + ''.join(blocks) + '/* End XCBuildConfiguration section */\n\t};\n}\n')


def configuration(text, target, name):
    identifier = CONFIGURATION_IDS[target][name]
    start = text.index(f'{identifier} /* {name} */ = {{')
    return text[start:text.index(f'name = {name};', start)]


class ProjectToolTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.directory = Path(self.temporary.name)
        self.root = self.directory / 'project'
        self.root.mkdir()

    def write(self, relative, content='source'):
        file = self.root / relative
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_text(content)
        return file

    def test_source_archive_excludes_runtimes_models_credentials_and_caches(self):
        self.write('lib/voice.dart')
        self.write('build/libfake.so')
        self.write('native/prebuilt/linux/x64/artifacts.json')
        self.write('ios/Frameworks/library/Info.plist')
        self.write('example/weights.litertlm')
        self.write('example/.env.production')
        self.write('example/android/key.properties')
        self.write('packages/client/native/target/debug/client')
        self.write('example/linux/flutter/ephemeral/temporary-config.cmake')
        self.write('packages/client/native/vendor/async-openai/src/lib.rs')
        self.write('packages/client/native/vendor/async-openai/.cargo_vcs_info.json')
        self.write('example/android/gradle/wrapper/gradle-wrapper.jar')
        destination = self.directory / 'project.zip'
        result = project.archive_source(self.root, destination)
        self.assertEqual(result['source_files'], 4)
        with zipfile.ZipFile(destination) as archive:
            names = set(archive.namelist())
            self.assertIn('stt-tts/packages/client/native/vendor/async-openai/.cargo_vcs_info.json', names)
            self.assertIn('stt-tts/example/android/gradle/wrapper/gradle-wrapper.jar', names)
            manifest = archive.read('stt-tts/MANIFEST.sha256').decode().splitlines()
            for row in manifest:
                digest, path = row.split('  ', 1)
                self.assertEqual(hashlib.sha256(archive.read('stt-tts/' + path)).hexdigest(), digest)

    def test_archive_bytes_are_independent_of_source_mtime(self):
        source = self.write('lib/voice.dart')
        first, second = self.directory / 'first.zip', self.directory / 'second.zip'
        project.archive_source(self.root, first)
        os.utime(source, (123456, 123456))
        project.archive_source(self.root, second)
        self.assertEqual(first.read_bytes(), second.read_bytes())

    def test_archive_rejects_destination_inside_source(self):
        with self.assertRaisesRegex(project.ProjectError, 'outside'):
            project.archive_source(self.root, self.root / 'recursive.zip')

    def test_archive_rejects_source_symlinks(self):
        target = self.directory / 'private.txt'
        target.write_text('outside source tree')
        (self.root / 'escaped.dart').symlink_to(target)
        with self.assertRaisesRegex(project.ProjectError, 'symlinks'):
            project.archive_source(self.root, self.directory / 'escaped.zip')

    def test_bootstrap_preserves_existing_source_and_platform(self):
        self.write('example/pubspec.yaml', 'name: custom_example')
        self.write('example/lib/main.dart', 'authored application')
        self.write('example/linux/custom.txt', 'custom native host')

        def create(arguments, **unused):
            staged = Path(arguments[-1])
            (staged / 'windows').mkdir(parents=True)
            (staged / 'windows/CMakeLists.txt').write_text('include(flutter/generated_plugins.cmake)')
            (staged / 'lib').mkdir()
            (staged / 'lib/main.dart').write_text('default template')
            (staged / 'pubspec.yaml').write_text('default dependencies')
            return subprocess.CompletedProcess(arguments, 0)

        with patch.object(project, 'flutter_version', return_value={'frameworkVersion': '3.50.3'}), \
             patch.object(project.subprocess, 'run', side_effect=create):
            result = project.bootstrap_example(self.root, 'flutter', ('linux', 'windows'))
        self.assertEqual(result['platforms'], ['windows'])
        self.assertEqual((self.root / 'example/lib/main.dart').read_text(), 'authored application')
        self.assertEqual((self.root / 'example/pubspec.yaml').read_text(), 'name: custom_example')
        self.assertEqual((self.root / 'example/linux/custom.txt').read_text(), 'custom native host')
        self.assertTrue((self.root / 'example/windows/CMakeLists.txt').is_file())

    def test_failed_flutter_scaffold_does_not_touch_example(self):
        self.write('example/pubspec.yaml', 'name: example')
        self.write('example/lib/main.dart', 'authored')
        with patch.object(project, 'flutter_version', return_value={'frameworkVersion': '3.50.3'}), \
             patch.object(project.subprocess, 'run', side_effect=subprocess.CalledProcessError(1, 'flutter')):
            with self.assertRaises(subprocess.CalledProcessError):
                project.bootstrap_example(self.root, 'flutter', ('windows',))
        self.assertFalse((self.root / 'example/windows').exists())
        self.assertEqual((self.root / 'example/lib/main.dart').read_text(), 'authored')

    def test_failed_host_copy_rolls_back_only_new_directories(self):
        self.write('example/pubspec.yaml', 'name: example')
        self.write('example/lib/main.dart', 'authored')
        self.write('example/linux/custom.txt', 'existing customization')

        def create(arguments, **unused):
            staged = Path(arguments[-1])
            (staged / 'windows').mkdir(parents=True)
            (staged / 'windows/CMakeLists.txt').write_text('include(flutter/generated_plugins.cmake)')
            return subprocess.CompletedProcess(arguments, 0)

        def fail_copy(source, destination, **unused):
            (destination / 'partial.txt').write_text('incomplete copy')
            raise OSError('synthetic disk write failure')

        with patch.object(project, 'flutter_version', return_value={'frameworkVersion': '3.50.3'}), \
             patch.object(project.subprocess, 'run', side_effect=create), \
             patch.object(project.shutil, 'copytree', side_effect=fail_copy):
            with self.assertRaisesRegex(OSError, 'disk write failure'):
                project.bootstrap_example(self.root, 'flutter', ('linux', 'windows'))
        self.assertFalse((self.root / 'example/windows').exists())
        self.assertEqual((self.root / 'example/linux/custom.txt').read_text(), 'existing customization')

    def write_apple_host(self, runner_configurations=('Debug', 'Release', 'Profile'), runner_extra=()):
        for platform, setting in (('ios', 'IPHONEOS_DEPLOYMENT_TARGET'), ('macos', 'MACOSX_DEPLOYMENT_TARGET')):
            self.write(platform + '/Runner/Info.plist', plistlib.dumps({'CFBundleName': 'existing'}).decode())
            self.write(platform + '/Runner.xcodeproj/project.pbxproj',
                       xcode_project(setting, runner_configurations, runner_extra))
            self.write(platform + '/Podfile', "# platform :" + ('ios' if platform == 'ios' else 'osx') + ", '11.0'\n")
        for name in ('DebugProfile.entitlements', 'Release.entitlements'):
            self.write('macos/Runner/' + name, plistlib.dumps({'com.apple.security.app-sandbox': True}).decode())

    def test_apple_permissions_and_deployment_floors_are_applied(self):
        self.write_apple_host()
        project.configure_host_permissions(self.root, ('ios', 'macos'))
        for platform in ('ios', 'macos'):
            data = plistlib.loads((self.root / platform / 'Runner/Info.plist').read_bytes())
            self.assertEqual(data['CFBundleName'], 'existing')
            self.assertIn('NSMicrophoneUsageDescription', data)
        data = plistlib.loads((self.root / 'macos/Runner/Release.entitlements').read_bytes())
        self.assertTrue(data['com.apple.security.device.audio-input'])
        self.assertTrue(data['com.apple.security.app-sandbox'])
        self.assertIn('= 16.0;', (self.root / 'ios/Runner.xcodeproj/project.pbxproj').read_text())
        self.assertIn('= 13.0;', (self.root / 'macos/Runner.xcodeproj/project.pbxproj').read_text())

    def test_apple_archives_keep_bridge_exports(self):
        self.write_apple_host()
        project.configure_host_permissions(self.root, ('ios', 'macos'))
        for platform in ('ios', 'macos'):
            text = (self.root / platform / 'Runner.xcodeproj/project.pbxproj').read_text()
            for name in ('Release', 'Profile'):
                settings = configuration(text, 'Runner', name)
                self.assertEqual(settings.count('STRIP_STYLE'), 1)
                # Xcode's alphabetical key order is preserved.
                self.assertLess(settings.index('PRODUCT_NAME'), settings.index('STRIP_STYLE = "non-global";'))
                self.assertLess(settings.index('STRIP_STYLE'), settings.index('SWIFT_VERSION'))
            self.assertNotIn('STRIP_STYLE', configuration(text, 'Runner', 'Debug'))
            for name in ('Debug', 'Release', 'Profile'):
                self.assertNotIn('STRIP_STYLE', configuration(text, 'Project', name))
                self.assertNotIn('STRIP_STYLE', configuration(text, 'RunnerTests', name))

    def test_apple_strip_style_replaces_an_existing_value_idempotently(self):
        self.write_apple_host(runner_extra=('STRIP_STYLE = all;',))
        project.configure_host_permissions(self.root, ('ios',))
        first = (self.root / 'ios/Runner.xcodeproj/project.pbxproj').read_text()
        for name in ('Release', 'Profile'):
            settings = configuration(first, 'Runner', name)
            self.assertEqual(settings.count('STRIP_STYLE'), 1)
            self.assertIn('STRIP_STYLE = "non-global";', settings)
        self.assertIn('STRIP_STYLE = all;', configuration(first, 'Runner', 'Debug'))
        project.configure_host_permissions(self.root, ('ios',))
        self.assertEqual((self.root / 'ios/Runner.xcodeproj/project.pbxproj').read_text(), first)

    def test_apple_strip_style_requires_runner_release_and_profile(self):
        self.write_apple_host(runner_configurations=('Debug', 'Release'))
        with self.assertRaisesRegex(project.ProjectError, 'STRIP_STYLE'):
            project.configure_host_permissions(self.root, ('ios',))

    def test_android_permission_and_minimum_api_are_applied(self):
        self.write('android/app/src/main/AndroidManifest.xml', '<manifest><application/></manifest>')
        self.write('android/app/build.gradle.kts', 'defaultConfig { minSdk = flutter.minSdkVersion }')
        project.configure_host_permissions(self.root, ('android',))
        self.assertIn('android.permission.RECORD_AUDIO', (self.root / 'android/app/src/main/AndroidManifest.xml').read_text())
        self.assertIn('minSdk = 26', (self.root / 'android/app/build.gradle.kts').read_text())

    def test_wrong_cached_header_is_rejected_without_network(self):
        self.write('include/sherpa-onnx/c-api/c-api.h', 'wrong source version')
        with patch.object(project.urllib.request, 'urlopen') as download:
            with self.assertRaisesRegex(project.ProjectError, 'unexpected digest'):
                project.fetch_header(self.root / 'include')
            download.assert_not_called()

    def test_check_reports_missing_active_platforms(self):
        with self.assertRaisesRegex(project.ProjectError, 'android/CMakeLists.txt'):
            project.check_project(self.root)

    def copy_checked_sources(self):
        source = Path(__file__).resolve().parent.parent
        for name in project.REQUIRED_FILES:
            self.write(name, (source / name).read_text())

    def test_check_accepts_shared_apple_sources(self):
        self.copy_checked_sources()
        self.assertEqual(project.check_project(self.root, require_example=False)['status'], 'passed')

    def test_check_rejects_swift_package_without_native_input_gate(self):
        self.copy_checked_sources()
        manifest = self.root / 'macos/stt_tts/Package.swift'
        manifest.write_text(manifest.read_text().replace('verifyNativeInputs()\n\nlet package', 'let package'))
        with self.assertRaisesRegex(project.ProjectError, 'macos Swift package must verify'):
            project.check_project(self.root, require_example=False)

    def test_check_rejects_swift_package_without_per_build_gate(self):
        self.copy_checked_sources()
        manifest = self.root / 'ios/stt_tts/Package.swift'
        manifest.write_text(manifest.read_text().replace('plugins: ["SttTtsVerifyNativeInputs"]', 'plugins: []'))
        with self.assertRaisesRegex(project.ProjectError, 'ios Swift package must verify'):
            project.check_project(self.root, require_example=False)

    def test_check_rejects_forwarding_header_with_private_copy(self):
        self.copy_checked_sources()
        self.write('ios/stt_tts/Sources/stt_tts/include/stt_tts_audio.h', '#include "local_copy.h"\n')
        with self.assertRaisesRegex(project.ProjectError, 'ios must expose the single shared C header'):
            project.check_project(self.root, require_example=False)


if __name__ == '__main__':
    unittest.main()
