#!/usr/bin/env python3
"""Reproducible source checks, host bootstrap and source-only packaging.

No command creates native runtime binaries, model files, or audit attestations.
Runtime input verification is delegated to the project's reviewed audit gate.
"""
from __future__ import annotations

import argparse
import fnmatch
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
import urllib.request
import zipfile

PROJECT = Path(__file__).resolve().parent.parent
PLATFORMS = ('android', 'ios', 'macos', 'linux', 'windows')
HEADER_URL = 'https://raw.githubusercontent.com/k2-fsa/sherpa-onnx/v1.13.8/sherpa-onnx/c-api/c-api.h'
HEADER_SHA256 = '2a1b95084be8fd1deb3228fcad2fd3f7f0258b64582f7402281ec174c7b7f4ce'
REQUIRED_FILES = (
    'pubspec.yaml', 'LICENSE', 'analysis_options.yaml', 'lib/stt_tts.dart',
    'lib/src/local_voice_brain.dart', 'lib/src/audio_native.dart', 'lib/brain.dart',
    'lib/src/brain/brain_router.dart', 'native/include/stt_tts_audio.h',
    'native/src/stt_tts_audio.cc', 'cmake/stt_tts_native.cmake',
    'cmake/apple_pod_support.rb', 'android/build.gradle',
    'android/CMakeLists.txt', 'android/src/main/AndroidManifest.xml',
    'ios/stt_tts.podspec', 'ios/stt_tts/Package.swift',
    'ios/stt_tts/Sources/stt_tts/stt_tts_audio.cc',
    'ios/stt_tts/Sources/stt_tts/include/stt_tts_audio.h',
    'ios/stt_tts/Plugins/SttTtsVerifyNativeInputs/plugin.swift',
    'macos/stt_tts.podspec', 'macos/stt_tts/Package.swift',
    'macos/stt_tts/Sources/stt_tts/stt_tts_audio.cc',
    'macos/stt_tts/Sources/stt_tts/include/stt_tts_audio.h',
    'macos/stt_tts/Plugins/SttTtsVerifyNativeInputs/plugin.swift',
    'linux/CMakeLists.txt', 'windows/CMakeLists.txt',
    'tool/audit_native_artifacts.py', 'docs/native_audit.schema.json',
    'tool/apply_sherpa_hardening.py',
    'native/patches/sherpa-onnx-1.13.8-owned-results.patch',
    'native/patches/sherpa-onnx-1.13.8-provenance.json',
)
EXCLUDED_DIRS = {
    '.git', '.dart_tool', '.gradle', '.symlinks', '.idea', '__pycache__',
    'build', 'target', 'Pods', 'coverage', 'node_modules', '.pub-cache', '.pub',
    'ephemeral', '.plugin_symlinks', '.build', '.swiftpm',
}
EXCLUDED_NAMES = {
    '.DS_Store', '.packages', '.flutter-plugins', '.flutter-plugins-dependencies',
    'local.properties', 'key.properties', 'MANIFEST.sha256',
}
EXCLUDED_PATTERNS = (
    '.env', '.env.*', '*.pyc', '*.pyo', '*.jks', '*.keystore', '*.p12', '*.p8',
    '*.mobileprovision', '*.onnx', '*.litertlm', '*.gguf', '*.task', '*.pcm',
    '*.wav', '*.so', '*.so.*', '*.dll', '*.dylib', '*.a', '*.o', '*.obj', '*.lib',
    '*.exe', '*.aar', '*.zip', '*.tar.gz', '*.tgz',
    '*.bin',
)


class ProjectError(Exception):
    """An explicit prerequisite is missing or an operation would lose work."""


def require(condition: bool, message: str) -> None:
    if not condition:
        raise ProjectError(message)


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open('rb') as source:
        for block in iter(lambda: source.read(1024 * 1024), b''):
            digest.update(block)
    return digest.hexdigest()


def scalar(document: str, key: str) -> str | None:
    match = re.search(r'^' + re.escape(key) + r':\s*([^\n#]+)', document, re.MULTILINE)
    return match.group(1).strip().strip('\"\'') if match else None


def check_project(root: Path, require_example: bool = True) -> dict:
    """Check layout and compile-time separation without resolving cloud SDKs."""
    root = root.resolve()
    missing = [name for name in REQUIRED_FILES if not (root / name).is_file()]
    if require_example:
        missing += [name for name in ('example/pubspec.yaml', 'example/lib/main.dart')
                    if not (root / name).is_file()]
    require(not missing, 'Missing project files: ' + ', '.join(missing))
    pubspec = (root / 'pubspec.yaml').read_text()
    require(scalar(pubspec, 'name') == 'stt_tts', 'Package name must be stt_tts.')
    require(scalar(pubspec, 'version') == '1.0.0', 'Project version must be 1.0.0.')
    for platform in PLATFORMS:
        declaration = rf'^      {platform}:\s*\n        ffiPlugin:\s*true\s*$'
        require(bool(re.search(declaration, pubspec, re.MULTILINE)),
                f'Missing standard FFI plugin declaration: {platform}')
    require(bool(re.search(r'^  flutter_gemma_litertlm:\s*[\"\']?1\.6\.4[\"\']?\s*$',
                           pubspec, re.MULTILINE)), 'LiteRT-LM must remain pinned to 1.6.4.')
    forbidden = r'(?:stt_tts_openai|stt_tts_firebase_vertexai|async_openai|firebase_vertexai|firebase_ai|sherpa_onnx|whisper_rs)'
    require(not re.search(r'^  ' + forbidden + r':', pubspec, re.MULTILINE),
            'Core pubspec includes an optional provider or prohibited audio wrapper.')
    for path in (root / 'lib').rglob('*.dart'):
        require(not re.search(r'^(?:import|export)\s+[\"\']package:' + forbidden + '/',
                              path.read_text(), re.MULTILINE),
                f'Core imports a provider/wrapper directly: {path.relative_to(root)}')
    for platform in ('ios', 'macos'):
        # CocoaPods and Swift Package Manager share these forwarding files.
        sources = root / platform / 'stt_tts/Sources/stt_tts'
        for forwarding, shared, purpose in (
                ('stt_tts_audio.cc', 'native/src/stt_tts_audio.cc', 'compile the single shared native implementation'),
                ('include/stt_tts_audio.h', 'native/include/stt_tts_audio.h', 'expose the single shared C header')):
            source = sources / forwarding
            includes = re.findall(r'^#include\s+"([^"]+)"', source.read_text(), re.MULTILINE)
            require(len(includes) == 1 and (source.parent / includes[0]).resolve() ==
                    (root / shared).resolve(),
                    f'{platform} must {purpose}.')
        manifest = (root / platform / 'stt_tts/Package.swift').read_text()
        build_check = (root / platform / 'stt_tts/Plugins/SttTtsVerifyNativeInputs/plugin.swift').read_text()
        require('verifyNativeInputs()\n\nlet package' in manifest and
                'cmake/apple_pod_support.rb' in manifest and 'FlutterFramework' in manifest and
                'plugins: ["SttTtsVerifyNativeInputs"]' in manifest and
                'prebuildCommand' in build_check and 'cmake/apple_pod_support.rb' in build_check,
                f'{platform} Swift package must verify audited native inputs before declaring the package.')
    schemas = list((root / 'docs').glob('*.schema.json'))
    for path in schemas:
        json.loads(path.read_text())
    return {'status': 'passed', 'package': 'stt_tts', 'version': '1.0.0',
            'active_platforms': list(PLATFORMS), 'schema_files': len(schemas),
            'example_present': require_example, 'native_release_certified': False}


def flutter_executable(explicit: str | None) -> str:
    candidate = explicit or shutil.which('flutter')
    require(bool(candidate), 'Flutter is not available. Supply --flutter /absolute/path/to/flutter.')
    path = Path(candidate).expanduser().resolve()
    require(path.is_file(), f'Flutter executable is missing: {path}')
    return str(path)


def flutter_version(executable: str) -> dict:
    completed = subprocess.run(flutter_command(executable) + ['--version', '--machine'], text=True,
                               stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                               check=True, timeout=90)
    # First-run Flutter messages may precede its machine JSON.
    raw = completed.stdout
    start = raw.find('{')
    require(start >= 0, 'Flutter did not return machine-readable version metadata.')
    metadata = json.loads(raw[start:])
    match = re.match(r'^(\d+)\.(\d+)\.(\d+)', metadata.get('frameworkVersion', ''))
    require(bool(match) and tuple(map(int, match.groups())) >= (3, 50, 3),
            'The project toolchain baseline requires Flutter 3.50.3 or later.')
    return metadata


def flutter_command(executable: str) -> list[str]:
    # A supplied Python launcher can prepare a sandbox-owned SDK. Ordinary
    # installed Flutter executables are invoked directly without a shell.
    return [sys.executable, executable] if executable.endswith('.py') else [executable]


# Xcode archives (`flutter build ipa`, Product > Archive) strip the app
# executable with the Runner target's Strip Style. The application default,
# "all", empties the export trie, so DynamicLibrary.process() can no longer
# resolve the stt_tts_* bridge. "non-global" (strip -x) keeps global exports,
# as Flutter's iOS and macOS C interop guides instruct.
RUNNER_STRIP_STYLE = 'non-global'
RUNNER_STRIP_CONFIGURATIONS = ('Release', 'Profile')
_BUILD_CONFIGURATION = re.compile(
    r'(?P<head>/\* \w+ \*/ = \{\s*isa = XCBuildConfiguration;[^{}]*?buildSettings = \{)'
    r'(?P<settings>[^{}]*?)(?P<tail>\n[ \t]*\};\s*name = (?P<name>\w+);)')


def set_runner_strip_style(text: str, label: str) -> str:
    """Set STRIP_STYLE on the Runner app target's Release and Profile configurations."""
    patched: list[str] = []

    def patch(match: re.Match) -> str:
        settings, name = match['settings'], match['name']
        # Only the application target reads Runner/Info.plist; RunnerTests
        # and the Flutter Assemble aggregate target keep their own settings.
        if name not in RUNNER_STRIP_CONFIGURATIONS or not re.search(
                r'^[ \t]*INFOPLIST_FILE[ \t]*=[ \t]*Runner/Info\.plist;', settings, re.MULTILINE):
            return match[0]
        patched.append(name)
        value = f'"{RUNNER_STRIP_STYLE}"'
        settings, count = re.subn(r'^([ \t]*)STRIP_STYLE[ \t]*=[^;\n]*;', r'\g<1>STRIP_STYLE = ' + value + ';',
                                  settings, flags=re.MULTILINE)
        if not count:
            lines = settings.split('\n')
            keyed = [(index, line) for index, line in enumerate(lines) if line.strip()]
            require(bool(keyed), f'{label} has an empty Runner {name} configuration.')
            indent = keyed[0][1][:len(keyed[0][1]) - len(keyed[0][1].lstrip())]
            # Keep Xcode's alphabetical key order so a later Xcode save is a no-op.
            position = next((index for index, line in keyed
                             if line.startswith(indent) and not line[len(indent)].isspace()
                             and line.strip().strip('"').split(' ')[0] > 'STRIP_STYLE'), len(lines))
            lines.insert(position, f'{indent}STRIP_STYLE = {value};')
            settings = '\n'.join(lines)
        return match['head'] + settings + match['tail']

    text = _BUILD_CONFIGURATION.sub(patch, text)
    require(sorted(patched) == sorted(RUNNER_STRIP_CONFIGURATIONS),
            f'{label} must have exactly one Runner Release and one Runner Profile configuration '
            f'to set STRIP_STYLE; found {sorted(patched) or "none"}.')
    return text


def configure_host_permissions(host: Path, platforms: tuple[str, ...]) -> None:
    description = 'Speech is processed on this device to answer your voice requests.'
    for platform in ('ios', 'macos'):
        if platform not in platforms:
            continue
        plist = host / platform / 'Runner/Info.plist'
        require(plist.is_file(), f'Flutter scaffold omitted {plist.relative_to(host)}.')
        data = plistlib.loads(plist.read_bytes())
        data['NSMicrophoneUsageDescription'] = description
        plist.write_bytes(plistlib.dumps(data, sort_keys=False))
        project = host / platform / 'Runner.xcodeproj/project.pbxproj'
        require(project.is_file(), f'Flutter scaffold omitted {project.relative_to(host)}.')
        setting = 'IPHONEOS_DEPLOYMENT_TARGET' if platform == 'ios' else 'MACOSX_DEPLOYMENT_TARGET'
        minimum = '16.0' if platform == 'ios' else '13.0'
        text, replacements = re.subn(setting + r'\s*=\s*[^;]+;',
                                      setting + ' = ' + minimum + ';', project.read_text())
        require(replacements > 0, f'Flutter scaffold has no {setting} build setting.')
        project.write_text(set_runner_strip_style(text, str(project.relative_to(host))))
        podfile = host / platform / 'Podfile'
        if podfile.is_file():
            sdk = 'ios' if platform == 'ios' else 'osx'
            text = podfile.read_text()
            declaration = f"platform :{sdk}, '{minimum}'"
            text, count = re.subn(r'^\s*#?\s*platform\s+:' + sdk + r'\s*,[^\n]*',
                                  declaration, text, flags=re.MULTILINE)
            podfile.write_text(text if count else declaration + '\n' + text)
    if 'macos' in platforms:
        for name in ('DebugProfile.entitlements', 'Release.entitlements'):
            file = host / 'macos/Runner' / name
            require(file.is_file(), f'Flutter scaffold omitted {file.relative_to(host)}.')
            data = plistlib.loads(file.read_bytes())
            data['com.apple.security.device.audio-input'] = True
            file.write_bytes(plistlib.dumps(data, sort_keys=False))
    if 'android' in platforms:
        manifest = host / 'android/app/src/main/AndroidManifest.xml'
        text = manifest.read_text()
        if 'android.permission.RECORD_AUDIO' not in text:
            require('<application' in text, 'Android scaffold has no application element.')
            text = text.replace('<application',
                '<uses-permission android:name="android.permission.RECORD_AUDIO"/>\n    <application', 1)
            manifest.write_text(text)
        for name in ('build.gradle.kts', 'build.gradle'):
            gradle = host / 'android/app' / name
            if not gradle.is_file():
                continue
            text, count = re.subn(r'minSdk\s*=\s*flutter\.minSdkVersion', 'minSdk = 26', gradle.read_text())
            if not count:
                text, count = re.subn(r'minSdkVersion\s+flutter\.minSdkVersion', 'minSdkVersion 26', gradle.read_text())
            require(count > 0, 'Android scaffold minimum SDK format changed; inspect its application build file.')
            gradle.write_text(text)
            break
        else:
            raise ProjectError('Android scaffold has no recognized application Gradle file.')
    for platform in ('linux', 'windows'):
        if platform not in platforms:
            continue
        cmake = host / platform / 'CMakeLists.txt'
        text = cmake.read_text()
        marker = 'include(flutter/generated_plugins.cmake)'
        require(marker in text, f'{platform} scaffold plugin include changed; review native audit forwarding.')
        forwarding = '''# Forward reviewed input configuration before adding FFI plugins.
foreach(setting IN ITEMS STT_TTS_NATIVE_AUDIT_ROOT STT_TTS_NATIVE_AUDIT_MANIFEST STT_TTS_NATIVE_AUDIT_TOOL)
  if(DEFINED ENV{${setting}} AND NOT "$ENV{${setting}}" STREQUAL "")
    set(${setting} "$ENV{${setting}}" CACHE PATH "Reviewed stt_tts release input" FORCE)
  endif()
endforeach()

'''
        cmake.write_text(text.replace(marker, forwarding + marker, 1))


def bootstrap_example(root: Path, executable: str, platforms: tuple[str, ...]) -> dict:
    require(platforms and all(item in PLATFORMS for item in platforms), 'Unsupported host platform selection.')
    example = root / 'example'
    require((example / 'pubspec.yaml').is_file() and (example / 'lib/main.dart').is_file(),
            'Create the example pubspec and application source before generating its native hosts.')
    metadata = flutter_version(executable)
    missing = tuple(item for item in platforms if not (example / item).exists())
    if not missing:
        return {'status': 'unchanged', 'preserved_platforms': list(platforms)}
    # Generate into scratch first. No Flutter template command touches the
    # authored application files or an already customized platform directory.
    with tempfile.TemporaryDirectory(prefix='stt-tts-host-') as temporary:
        staged = Path(temporary) / 'stt_tts_example'
        subprocess.run(flutter_command(executable) + ['create', '--no-pub', '--empty',
                        '--platforms=' + ','.join(missing), '--project-name', 'stt_tts_example',
                        '--org', 'dev.stt_tts', str(staged)], check=True)
        configure_host_permissions(staged, missing)
        for platform in missing:
            require((staged / platform).is_dir(), f'Flutter did not generate {platform}.')
        created: list[Path] = []
        try:
            for platform in missing:
                destination = example / platform
                # Exclusive directory creation distinguishes our new directory
                # from a host another process/user created during generation.
                destination.mkdir()
                created.append(destination)
                shutil.copytree(staged / platform, destination, dirs_exist_ok=True)
        except BaseException:
            for destination in reversed(created):
                shutil.rmtree(destination)
            raise
        for name in ('.metadata', '.gitignore'):
            if (staged / name).is_file() and not (example / name).exists():
                shutil.copy2(staged / name, example / name)
    return {'status': 'created', 'platforms': list(missing),
            'preserved_platforms': [item for item in platforms if item not in missing],
            'flutter_version': metadata['frameworkVersion'],
            'next': 'Apply the host build settings in docs/BUILDING.md, provision audited runtimes, then flutter pub get.'}


def fetch_header(destination: Path) -> dict:
    header = destination.resolve() / 'sherpa-onnx/c-api/c-api.h'
    if header.exists():
        require(sha256_file(header) == HEADER_SHA256, f'Existing C API header has an unexpected digest: {header}')
        return {'status': 'cached', 'header': str(header), 'sha256': HEADER_SHA256}
    with urllib.request.urlopen(HEADER_URL, timeout=30) as response:
        data = response.read(2 * 1024 * 1024 + 1)
    require(len(data) <= 2 * 1024 * 1024, 'C API header download exceeds its bounded source-file budget.')
    require(hashlib.sha256(data).hexdigest() == HEADER_SHA256, 'Downloaded C API header checksum does not match v1.13.8.')
    header.parent.mkdir(parents=True, exist_ok=True)
    temporary = header.with_suffix('.h.part')
    temporary.write_bytes(data)
    temporary.replace(header)
    return {'status': 'downloaded', 'header': str(header), 'sha256': HEADER_SHA256}


def source_files(root: Path):
    for directory, subdirectories, filenames in os.walk(root, followlinks=False):
        base = Path(directory)
        subdirectories[:] = sorted(name for name in subdirectories if name not in EXCLUDED_DIRS)
        for name in subdirectories:
            require(not (base / name).is_symlink(), f'Source archive does not follow directory symlinks: {base / name}')
        for name in sorted(filenames):
            file = base / name
            relative = file.relative_to(root)
            parts = relative.parts
            # Provisioned runtime sets (including their metadata and model
            # phonemizer data) never become accidental source distributions.
            runtime_directory = ('Frameworks' in parts or
                len(parts) >= 2 and parts[0:2] in (('native', 'prebuilt'), ('native', 'artifacts')) or
                len(parts) >= 3 and parts[0] == 'packages' and parts[2] == 'artifacts')
            if runtime_directory or name in EXCLUDED_NAMES or any(fnmatch.fnmatch(name, pattern) for pattern in EXCLUDED_PATTERNS):
                continue
            if name.endswith('.jar') and relative.as_posix() != 'example/android/gradle/wrapper/gradle-wrapper.jar':
                continue
            require(not file.is_symlink(), f'Source archive does not follow file symlinks: {relative}')
            yield relative, file


def archive_source(root: Path, destination: Path) -> dict:
    root, destination = root.resolve(), destination.resolve()
    require(not destination.is_relative_to(root), 'Place the source ZIP outside the project directory.')
    files = list(source_files(root))
    destination.parent.mkdir(parents=True, exist_ok=True)
    entries: list[tuple[str, bytes]] = []
    manifest = []
    for relative, path in files:
        content = path.read_bytes()
        name = relative.as_posix()
        manifest.append(hashlib.sha256(content).hexdigest() + '  ' + name)
        entries.append((name, content))
    entries.append(('MANIFEST.sha256', ('\n'.join(manifest) + '\n').encode()))
    descriptor, name = tempfile.mkstemp(prefix='stt-tts-source-', suffix='.zip', dir=destination.parent)
    os.close(descriptor)
    temporary = Path(name)
    try:
        with zipfile.ZipFile(temporary, 'w', zipfile.ZIP_DEFLATED, compresslevel=9) as output:
            for relative, content in sorted(entries):
                info = zipfile.ZipInfo('stt-tts/' + relative, date_time=(1980, 1, 1, 0, 0, 0))
                info.create_system = 3
                mode = 0o755 if Path(relative).name == 'gradlew' or relative.endswith('.sh') else 0o644
                info.external_attr = (0o100000 | mode) << 16
                info.compress_type = zipfile.ZIP_DEFLATED
                output.writestr(info, content)
        temporary.replace(destination)
    finally:
        temporary.unlink(missing_ok=True)
    return {'status': 'created', 'archive': str(destination), 'source_files': len(files),
            'sha256': sha256_file(destination), 'runtime_and_model_globs_excluded': True,
            'native_release_certified': False}


def doctor(root: Path, explicit_flutter: str | None) -> dict:
    result = check_project(root)
    programs = ('python3', 'cmake', 'ninja', 'ruby', 'cargo', 'rustc', 'g++')
    result['tools'] = {name: shutil.which(name) for name in programs}
    try:
        executable = flutter_executable(explicit_flutter)
        version = flutter_version(executable)
        result['flutter'] = {'path': executable, 'version': version['frameworkVersion'],
                             'dart': version.get('dartSdkVersion')}
    except (ProjectError, subprocess.SubprocessError, json.JSONDecodeError) as error:
        result['flutter'] = {'available': False, 'reason': str(error)}
        result['status'] = 'prerequisites-missing'
    result['release_requirements'] = [
        'Audited native runtimes and native-inputs report for the selected target',
        'Verified application model manifest and locally provisioned model files',
        'Target platform SDK, selected compiler/NDK and documented host settings',
        'Final-app audit, model/device tests and release metadata before publication',
    ]
    return result


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--root', type=Path, default=PROJECT)
    commands = parser.add_subparsers(dest='command', required=True)
    commands.add_parser('check', help='Check active source/project structure without native artifacts.')
    diagnostics = commands.add_parser('doctor', help='Report installed tools and remaining release prerequisites.')
    diagnostics.add_argument('--flutter')
    bootstrap = commands.add_parser('bootstrap-example', help='Generate missing Flutter example hosts, preserving authored files.')
    bootstrap.add_argument('--flutter')
    bootstrap.add_argument('--platforms', default=','.join(PLATFORMS))
    header = commands.add_parser('fetch-sherpa-header', help='Fetch only the pinned, checksummed C API header for native fault probes.')
    header.add_argument('--output', type=Path, default=PROJECT / 'build/validation/include')
    archive = commands.add_parser('archive', help='Create a reproducible source ZIP without models, runtimes or credentials.')
    archive.add_argument('--output', type=Path, required=True)
    verify = commands.add_parser('verify-inputs', help='Run the mandatory native-input audit; never creates attestations.')
    verify.add_argument('--audit-root', type=Path, required=True)
    verify.add_argument('--manifest', type=Path, required=True)
    verify.add_argument('--target', required=True)
    args = parser.parse_args()
    root = args.root.resolve()
    try:
        if args.command == 'check':
            result = check_project(root)
        elif args.command == 'doctor':
            result = doctor(root, args.flutter)
        elif args.command == 'bootstrap-example':
            result = bootstrap_example(root, flutter_executable(args.flutter),
                                       tuple(dict.fromkeys(args.platforms.split(','))))
        elif args.command == 'fetch-sherpa-header':
            result = fetch_header(args.output)
        elif args.command == 'archive':
            check_project(root)
            result = archive_source(root, args.output)
        else:
            return subprocess.call([sys.executable, str(root / 'tool/audit_native_artifacts.py'),
                '--root', str(args.audit_root.resolve()), '--manifest', str(args.manifest.resolve()),
                '--stage', 'native-inputs', '--target', args.target])
    except (ProjectError, OSError, ValueError, subprocess.SubprocessError) as error:
        print('Project operation failed: ' + str(error), file=sys.stderr)
        return 1
    print(json.dumps(result, indent=2, sort_keys=True))
    return 0 if result['status'] != 'prerequisites-missing' else 2


if __name__ == '__main__':
    raise SystemExit(main())
