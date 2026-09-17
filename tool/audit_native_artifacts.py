#!/usr/bin/env python3
"""Verify a reviewed, hash-bound text/audio native inventory before packaging.

This verifies the supplied release evidence; it does not reverse-engineer a
binary or prove a review truthful. CI must obtain the inventories from the real
build, review the source closure, and audit the final application independently.
"""

from __future__ import annotations

import argparse
import hashlib
import json
from pathlib import Path, PurePosixPath
import re
import sys
from typing import Any


class AuditError(Exception):
    """Release evidence is missing, inconsistent, or violates the profile."""


FORBIDDEN = (
    "opencv", "diffusers", "stablediffusion", "visionencoder",
    "imageencoder", "imagegenerator", "imagesegmenter", "objectdetector",
    "facedetector", "imageclassification", "mediapipetasksvision",
    "mediapipetasksccvision", "mediapipetaskscvision",
)
EVIDENCE_KINDS = {"build-graph", "link-map", "dependencies", "symbols", "package-lock"}
MAGIC = (
    b"\x7fELF", b"MZ", b"!<arch>\n", b"!<thin>\n",
    b"\xfe\xed\xfa\xce", b"\xce\xfa\xed\xfe",
    b"\xfe\xed\xfa\xcf", b"\xcf\xfa\xed\xfe",
    b"\xca\xfe\xba\xbe", b"\xbe\xba\xfe\xca",
    b"\xca\xfe\xba\xbf", b"\xbf\xba\xfe\xca",
)
DIGEST = re.compile(r"[0-9a-f]{64}\Z")


def require(condition: bool, message: str) -> None:
    if not condition:
        raise AuditError(message)


def string(value: Any, name: str) -> str:
    require(isinstance(value, str) and bool(value.strip()), f"{name} must be a nonempty string")
    return value


def reject_component(name: str) -> None:
    normalized = re.sub(r"[^a-z0-9]", "", name.lower())
    require(not any(term in normalized for term in FORBIDDEN),
            f"Excluded visual component in native inventory: {name}")


def contained_path(root: Path, relative: Any) -> Path:
    value = string(relative, "artifact path")
    parts = PurePosixPath(value)
    require(not parts.is_absolute() and ".." not in parts.parts and "\\" not in value
            and ":" not in value and "\x00" not in value and value == parts.as_posix(),
            f"Artifact path must be relative and contained: {value}")
    candidate = (root / value).resolve(strict=True)
    require(candidate.is_relative_to(root), f"Artifact path escapes audit root: {value}")
    require(candidate.is_file(), f"Artifact is not a regular file: {value}")
    return candidate


def digest_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def verify_file(root: Path, entry: Any) -> Path:
    require(isinstance(entry, dict), "Inventory file entry must be an object")
    path = contained_path(root, entry.get("path"))
    expected = entry.get("sha256")
    require(isinstance(expected, str) and bool(DIGEST.fullmatch(expected)),
            f"Missing SHA-256 for {entry.get('path')}")
    require(digest_file(path) == expected, f"SHA-256 mismatch: {entry.get('path')}")
    return path


def native_files(root: Path) -> set[Path]:
    found: set[Path] = set()
    # Directory symlinks are not traversed. Every permitted target is inside
    # root and is therefore found at its real location in this same traversal.
    for entry in root.rglob("*"):
        if entry.is_symlink():
            target = entry.resolve(strict=True)
            require(target.is_relative_to(root), f"Symlink escapes audit root: {entry}")
        if not entry.is_file():
            continue
        with entry.open("rb") as stream:
            prefix = stream.read(8)
        # Thin archives store paths to external object files; hashing the .a
        # does not hash the code that the linker subsequently consumes.
        require(prefix != b"!<thin>\n",
                f"Thin archive is not self-contained; materialize a regular archive: {entry}")
        name = entry.name.lower()
        has_native_name = (
            name.endswith((".dll", ".dylib", ".a", ".lib", ".so", ".exe"))
            or ".so." in name
        )
        if has_native_name or any(prefix.startswith(magic) for magic in MAGIC):
            found.add(entry.resolve(strict=True))
    return found


def audit(root: Path, manifest: Path, stage: str, target: str,
          required_files: list[Path] | None = None) -> dict[str, Any]:
    require(stage in {"native-inputs", "final-app"}, "Unknown native audit stage")
    string(target, "audit target")
    root = root.resolve(strict=True)
    require(root.is_dir(), "Audit root must be a directory containing the complete native bundle")
    manifest = manifest.resolve(strict=True)
    with manifest.open(encoding="utf-8") as source:
        data = json.load(source)
    require(isinstance(data, dict), "Audit manifest must be an object")
    require(type(data.get("schema")) is int and data.get("schema") == 2
            and data.get("project_version") == "1.0.0",
            "Audit manifest must identify stt_tts 1.0.0 / schema 2")
    require(data.get("profile") == "text-audio-only", "A reviewed text-audio-only profile is required")
    require(data.get("stage") == stage and data.get("target") == target,
            "Audit stage or target does not match this build")
    review = data.get("review")
    require(isinstance(review, dict), "Source-closure review is required")
    string(review.get("reviewer"), "review.reviewer")
    string(review.get("revision"), "review.revision")
    require(review.get("complete_native_inventory") is True,
            "Reviewer must attest a complete native inventory")
    require(review.get("text_audio_only") is True,
            "Reviewer must attest the source closure contains only approved text/audio functions")
    require(review.get("unresolved_findings") == [], "Unresolved native review findings block packaging")

    evidence = data.get("evidence")
    require(isinstance(evidence, list), "Hashed native build evidence is required")
    evidence_kinds: set[str] = set()
    verified = {manifest}
    for entry in evidence:
        require(isinstance(entry, dict), "Evidence entry must be an object")
        kind = entry.get("kind")
        require(isinstance(kind, str) and kind in EVIDENCE_KINDS,
                f"Unknown evidence kind: {kind}")
        evidence_kinds.add(kind)
        verified.add(verify_file(root, entry))
    require(evidence_kinds == EVIDENCE_KINDS,
            "Build graph, link map, loader dependencies, symbols and package lock evidence are all required")

    packages = data.get("dart_packages")
    require(isinstance(packages, dict), "Resolved Dart package inventory is required")
    require(packages.get("flutter_gemma") == "1.8.3" and
            packages.get("flutter_gemma_litertlm") == "1.6.4",
            "Release evidence must resolve the reviewed Gemma 1.8.3 / LiteRT-LM 1.6.4 baseline")
    for package, version in packages.items():
        string(version, f"resolved package version for {package}")
        require(package not in {"sherpa_onnx", "whisper_rs", "flutter_gemma_mediapipe",
                                "flutter_gemma_onnx", "flutter_gemma_diffusers"},
                f"Excluded high-level/visual engine dependency: {package}")

    native_packages = data.get("native_packages")
    require(isinstance(native_packages, dict), "Native source/runtime version inventory is required")
    require(native_packages.get("sherpa-onnx") == "1.13.8",
            "Native evidence must identify the reviewed sherpa-onnx 1.13.8 baseline")
    for package in ("onnxruntime", "litert-lm"):
        string(native_packages.get(package), f"native_packages.{package}")
    for package, version in native_packages.items():
        reject_component(string(package, "native package"))
        string(version, f"native package version for {package}")

    linked_targets = data.get("linked_targets")
    require(isinstance(linked_targets, list) and bool(linked_targets),
            "Complete linked target inventory is required")
    for item in linked_targets:
        reject_component(string(item, "linked target"))

    binaries = data.get("binaries")
    require(isinstance(binaries, list) and bool(binaries), "Native binary inventory is required")
    listed: set[Path] = set()
    for entry in binaries:
        path = verify_file(root, entry)
        require(path not in listed, f"Duplicate native inventory owner: {entry.get('path')}")
        listed.add(path)
        verified.add(path)
        reject_component(entry["path"])
        components = entry.get("components")
        require(isinstance(components, list) and bool(components),
                f"Native component inventory is required: {entry['path']}")
        for component in components:
            reject_component(string(component, "native component"))

    actual = native_files(root)
    require(listed == actual,
            "Native inventory is incomplete or contains nonnative files; "
            f"unlisted={sorted(str(p.relative_to(root)) for p in actual - listed)}, "
            f"unexpected={sorted(str(p.relative_to(root)) for p in listed - actual)}")
    for item in required_files or []:
        required = item.resolve(strict=True)
        require(required in listed, f"Build input is absent from the reviewed inventory: {item}")
    return {
        "status": "passed", "stage": stage, "target": target,
        "binary_count": len(listed),
        "native_packages": native_packages,
        "binary_files": sorted(str(path) for path in listed),
        "verified_files": sorted(str(path) for path in verified),
    }


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, required=True)
    parser.add_argument("--manifest", type=Path, required=True)
    parser.add_argument("--stage", choices=("native-inputs", "final-app"), required=True)
    parser.add_argument("--target", required=True)
    parser.add_argument("--require-file", type=Path, action="append", default=[])
    args = parser.parse_args()
    try:
        result = audit(args.root, args.manifest, args.stage, args.target, args.require_file)
    except (AuditError, OSError, ValueError) as error:
        print(f"Native audit rejected: {error}", file=sys.stderr)
        return 1
    print(json.dumps(result, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
