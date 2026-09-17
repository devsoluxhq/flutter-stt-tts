#!/usr/bin/env python3
"""Apply the exact reviewed ownership patch to a sherpa-onnx 1.13.8 source tree."""

from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import tempfile


PATCH_ROOT = Path(__file__).resolve().parents[1] / "native" / "patches"


def apply_unified(source: str, patch: str) -> str:
    """Apply only exact, non-overlapping hunks; no fuzzy matching or shell patch."""
    original = source.splitlines(keepends=True)
    lines = patch.splitlines(keepends=True)
    output: list[str] = []
    cursor = 0
    index = 2
    if not lines[0].startswith("--- a/") or not lines[1].startswith("+++ b/"):
        raise ValueError("Invalid patch header.")
    while index < len(lines):
        match = re.fullmatch(r"@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@\n?", lines[index])
        if not match:
            raise ValueError("Invalid patch hunk.")
        start = int(match[1]) - 1
        old_count = int(match[2] or 1)
        new_count = int(match[4] or 1)
        if start < cursor:
            raise ValueError("Overlapping patch hunks.")
        output.extend(original[cursor:start])
        cursor = start
        consumed = emitted = 0
        index += 1
        while index < len(lines) and not lines[index].startswith("@@ "):
            operation, content = lines[index][0], lines[index][1:]
            if operation in (" ", "-"):
                if cursor >= len(original) or original[cursor] != content:
                    raise ValueError("Patch context does not match the verified source.")
                cursor += 1
                consumed += 1
            if operation in (" ", "+"):
                output.append(content)
                emitted += 1
            if operation not in (" ", "+", "-"):
                raise ValueError("Unsupported patch line.")
            index += 1
        if consumed != old_count or emitted != new_count:
            raise ValueError("Patch line counts do not match their hunk.")
    output.extend(original[cursor:])
    return "".join(output)


def harden(source_root: Path, *, check: bool = False) -> str:
    metadata = json.loads((PATCH_ROOT / "sherpa-onnx-1.13.8-provenance.json").read_text())
    patch = (PATCH_ROOT / metadata["patch_file"]).read_bytes()
    if hashlib.sha256(patch).hexdigest() != metadata["patch_sha256"]:
        raise ValueError("Ownership patch checksum does not match its provenance.")
    target = source_root.resolve(strict=True) / metadata["source_path"]
    if target.is_symlink() or not target.is_file():
        raise ValueError("Expected a regular upstream C API source file.")
    target.resolve(strict=True).relative_to(source_root.resolve(strict=True))
    source = target.read_bytes()
    digest = hashlib.sha256(source).hexdigest()
    if digest == metadata["patched_sha256"]:
        return "already-patched"
    if digest != metadata["source_sha256"]:
        raise ValueError("Source is not the exact pinned baseline; review its changes separately.")
    result = apply_unified(source.decode("utf-8"), patch.decode("utf-8")).encode("utf-8")
    if hashlib.sha256(result).hexdigest() != metadata["patched_sha256"]:
        raise ValueError("Patched output checksum does not match its provenance.")
    if check:
        return "patch-applicable"
    temporary: Path | None = None
    try:
        mode = target.stat().st_mode & 0o777
        with tempfile.NamedTemporaryFile(prefix=".stt-tts-", dir=target.parent, delete=False) as stream:
            temporary = Path(stream.name)
            stream.write(result)
            stream.flush()
            os.fsync(stream.fileno())
        temporary.chmod(mode)
        if target.read_bytes() != source:
            raise ValueError("Upstream source changed during patch preparation.")
        os.replace(temporary, target)
        temporary = None
    finally:
        if temporary is not None:
            temporary.unlink(missing_ok=True)
    return "patched"


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source", type=Path, required=True, help="Root of the exact upstream checkout")
    parser.add_argument("--check", action="store_true", help="Verify applicability without changing source")
    arguments = parser.parse_args()
    try:
        print(harden(arguments.source, check=arguments.check))
        return 0
    except (OSError, ValueError, KeyError) as error:
        parser.exit(2, f"Ownership patch rejected: {error}\n")


if __name__ == "__main__":
    raise SystemExit(main())
