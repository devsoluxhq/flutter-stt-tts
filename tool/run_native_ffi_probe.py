"""Build and run the Linux Dart/FFI ownership probe with a fake sherpa backend.

Uses the actual native bridge and actual Dart NativeAudioEngine. It does not
link ONNX Runtime or execute real models. No sanitizer runtime is injected into
the Dart process. Supply the complete, unmodified v1.13.8 sherpa C API header.
"""

from __future__ import annotations

import argparse
import hashlib
from pathlib import Path
import subprocess
import sys


EXPECTED_HEADER_SHA256 = (
    "2a1b95084be8fd1deb3228fcad2fd3f7f0258b64582f7402281ec174c7b7f4ce"
)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--sherpa-include", required=True, type=Path,
        help="Directory containing sherpa-onnx/c-api/c-api.h from v1.13.8.",
    )
    parser.add_argument("--dart", default="dart", help="Dart executable.")
    parser.add_argument("--cxx", default="g++", help="Linux C++ compiler.")
    parser.add_argument(
        "--packages", type=Path,
        help="Optional package_config.json for a standalone Dart context.",
    )
    parser.add_argument("--build-dir", type=Path)
    arguments = parser.parse_args()
    if sys.platform != "linux":
        parser.error("This review probe is Linux-only; release CI covers other ABIs.")

    project = Path(__file__).resolve().parent.parent
    header_root = arguments.sherpa_include.resolve()
    header = header_root / "sherpa-onnx" / "c-api" / "c-api.h"
    if not header.is_file():
        parser.error(f"Complete pinned C API header not found: {header}")
    digest = hashlib.sha256(header.read_bytes()).hexdigest()
    if digest != EXPECTED_HEADER_SHA256:
        parser.error("C API header differs from the verified v1.13.8 header.")

    build = (arguments.build_dir or project / "build" / "native-ffi-probe").resolve()
    build.mkdir(parents=True, exist_ok=True)
    library = build / "libstt_tts_audio.so"
    fixture = build / "model-fixture"
    fixture.write_text("Fake fixture bytes; no inference weights.\n")
    subprocess.run([
        arguments.cxx, "-std=c++17", "-shared", "-fPIC", "-O1", "-pthread",
        "-Wall", "-Wextra", "-Werror", "-pedantic",
        "-I", str(project / "native" / "include"), "-I", str(header_root),
        str(project / "native" / "src" / "stt_tts_audio.cc"),
        str(project / "tool" / "native_validation" / "fake_sherpa.cc"),
        "-o", str(library),
    ], check=True)
    dart_command = [arguments.dart]
    if arguments.packages is not None:
        dart_command.append(f"--packages={arguments.packages.resolve()}")
    dart_command.extend([
        str(project / "test" / "native_ffi_harness.dart"),
        str(library), str(fixture),
    ])
    return subprocess.call(dart_command)


if __name__ == "__main__":
    raise SystemExit(main())
