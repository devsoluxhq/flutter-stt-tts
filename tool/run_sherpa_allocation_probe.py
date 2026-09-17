#!/usr/bin/env python3
"""Compile exact upstream ownership paths and inject allocation failures."""

from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile

from apply_sherpa_hardening import PATCH_ROOT, apply_unified


def between(source: str, start: str, end: str) -> str:
    first = source.index(start)
    return source[first:source.index(end, first)]


def fixture(source: str) -> str:
    entries = {
        "RECOGNIZER_CREATE": between(source, "const SherpaOnnxOfflineRecognizer *SherpaOnnxCreateOfflineRecognizer(", "\nvoid SherpaOnnxOfflineRecognizerSetConfig"),
        "RECOGNIZER_DESTROY": between(source, "void SherpaOnnxDestroyOfflineRecognizer(", "\nconst SherpaOnnxOfflineStream *SherpaOnnxCreateOfflineStream("),
        "TTS_CREATE": between(source, "const SherpaOnnxOfflineTts *SherpaOnnxCreateOfflineTts(", "\nvoid SherpaOnnxDestroyOfflineTts("),
        "TTS_DESTROY": between(source, "void SherpaOnnxDestroyOfflineTts(", "\nint32_t SherpaOnnxOfflineTtsSampleRate("),
        "RESULT_CREATE": between(source, "const SherpaOnnxOfflineRecognizerResult *SherpaOnnxGetOfflineStreamResult(", "\nvoid SherpaOnnxDestroyOfflineRecognizerResult("),
        "RESULT_DESTROY": between(source, "void SherpaOnnxDestroyOfflineRecognizerResult(", "\nconst char *SherpaOnnxGetOfflineStreamResultAsJson("),
        "AUDIO_DESTROY": between(source, "void SherpaOnnxDestroyOfflineTtsGeneratedAudio(", "\n#else"),
    }
    block = between(source, "static const SherpaOnnxGeneratedAudio *SherpaOnnxOfflineTtsGenerateInternal(", "\nconst SherpaOnnxGeneratedAudio *SherpaOnnxOfflineTtsGenerate(")
    tails = re.findall(r"  (?:SherpaOnnxGeneratedAudio \*ans = new SherpaOnnxGeneratedAudio;|auto ans = std::make_unique<SherpaOnnxGeneratedAudio>\(\);).*?  return ans(?:\.release\(\))?;", block, re.DOTALL)
    if len(tails) != 2:
        raise ValueError("Expected exactly two native result ownership tails.")
    entries.update(AUDIO_TAIL_1=tails[0], AUDIO_TAIL_2=tails[1])
    template = (Path(__file__).parent / "native_validation/upstream_allocation_fixture.cc.in").read_text()
    for name, value in entries.items():
        template = template.replace(f"@@{name}@@", value)
    if "@@" in template:
        raise ValueError("Unfilled fixture marker.")
    return template


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source-file", type=Path, required=True, help="Exact unpatched c-api.cc from v1.13.8")
    parser.add_argument("--header-root", type=Path, required=True, help="Directory containing sherpa-onnx/c-api/c-api.h")
    parser.add_argument("--compiler", default="g++")
    parser.add_argument("--sanitizers", action="store_true")
    arguments = parser.parse_args()
    metadata = json.loads((PATCH_ROOT / "sherpa-onnx-1.13.8-provenance.json").read_text())
    original = arguments.source_file.read_bytes()
    if hashlib.sha256(original).hexdigest() != metadata["source_sha256"]:
        parser.error("Upstream source checksum mismatch.")
    header = arguments.header_root / "sherpa-onnx/c-api/c-api.h"
    if hashlib.sha256(header.read_bytes()).hexdigest() != "2a1b95084be8fd1deb3228fcad2fd3f7f0258b64582f7402281ec174c7b7f4ce":
        parser.error("Complete upstream header checksum mismatch.")
    patch = (PATCH_ROOT / metadata["patch_file"]).read_bytes()
    if hashlib.sha256(patch).hexdigest() != metadata["patch_sha256"]:
        parser.error("Patch checksum mismatch.")
    patched = apply_unified(original.decode(), patch.decode())
    if hashlib.sha256(patched.encode()).hexdigest() != metadata["patched_sha256"]:
        parser.error("Patched source checksum mismatch.")
    with tempfile.TemporaryDirectory(prefix="sherpa-allocation-") as temporary:
        directory = Path(temporary)
        for name, source in (("original", original.decode()), ("patched", patched)):
            translation = directory / f"{name}.cc"
            executable = directory / name
            translation.write_text(fixture(source))
            flags = ["-std=c++17", "-Wall", "-Wextra", "-Werror", "-Wno-sign-compare", "-pedantic", "-O0", "-g"]
            if arguments.sanitizers:
                flags += ["-fsanitize=address,undefined", "-fno-omit-frame-pointer"]
            subprocess.run([arguments.compiler, *flags, "-I", str(arguments.header_root.resolve()), str(translation), "-o", str(executable)], check=True)
            env = os.environ.copy()
            if arguments.sanitizers:
                env["ASAN_OPTIONS"] = "detect_leaks=0"
            result = subprocess.run([str(executable)], text=True, capture_output=True, env=env)
            print(f"{name}: exit {result.returncode}")
            print(result.stdout, end="")
            print(result.stderr, end="")
            if name == "original" and (result.returncode != 1 or "leaked" not in result.stderr):
                raise RuntimeError("The original source did not reproduce the expected ownership defect.")
            if name == "patched" and result.returncode != 0:
                raise RuntimeError("The patched ownership paths failed.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
