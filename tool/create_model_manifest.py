#!/usr/bin/env python3
"""Inventory actual local model files without downloading or modifying weights."""

from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import re
import tempfile


class ManifestError(ValueError):
    pass


FAMILIES = {
    "sherpa-onnx-c-api": {
        "whisper", "zipformer-transducer", "zipformer-ctc", "vits", "piper"
    },
    "litertlm": {"qwen3", "gemma4", "other-certified-text"},
}
REQUIRED_ROLES = {
    "whisper": {"encoder", "decoder", "tokens"},
    "zipformer-transducer": {"encoder", "decoder", "joiner", "tokens"},
    "zipformer-ctc": {"model", "tokens"},
    "vits": {"model", "tokens"},
    "piper": {"model", "tokens"},
    "qwen3": {"model"},
    "gemma4": {"model"},
    "other-certified-text": {"model"},
}
REPEATED_ROLES = {"phonemizer", "rule-fst", "rule-far", "resource", "license"}
MAX_FILES = 8192
MAX_FILE_BYTES = 32 * 1024**3
MAX_BUNDLE_BYTES = 128 * 1024**3
_DEVICE_NAMES = {"CON", "PRN", "AUX", "NUL", *(f"COM{i}" for i in range(1, 10)), *(f"LPT{i}" for i in range(1, 10))}


def portable_path(value: str) -> str:
    if not value or len(value) > 512 or any(not 32 <= ord(c) <= 126 for c in value):
        raise ManifestError("File paths must be bounded printable relative paths.")
    if "\\" in value or ":" in value or value.startswith("/"):
        raise ManifestError("Use portable relative paths with forward slashes.")
    parts = value.split("/")
    if len(parts) > 32:
        raise ManifestError("A relative model path may contain at most 32 components.")
    if any(part in ("", ".", "..") or part.endswith((".", " ")) or
           part.split(".")[0].upper() in _DEVICE_NAMES or
           any(c in part for c in '<>"|?*') for part in parts):
        raise ManifestError("Path contains a nonportable or traversal component.")
    if parts[0].casefold() in {"_manifest.json", "manifest.json"}:
        raise ManifestError("Manifest filenames are reserved, not model inputs.")
    return PurePosixPath(value).as_posix()


def checked_path(root: Path, relative: str, *, directory: bool = False) -> Path:
    relative = portable_path(relative)
    current = root
    for part in relative.split("/"):
        current = current / part
        if current.is_symlink():
            raise ManifestError("Model source symlinks are not accepted.")
    try:
        resolved = current.resolve(strict=True)
        resolved.relative_to(root)
    except (OSError, ValueError) as exc:
        raise ManifestError("Model file is missing or outside the selected source.") from exc
    if not (resolved.is_dir() if directory else resolved.is_file()):
        raise ManifestError("Expected a regular model file or resource directory.")
    return resolved


def file_record(root: Path, role: str, relative: str) -> dict[str, object]:
    if not re.fullmatch(r"[a-z][a-z0-9-]{0,63}", role):
        raise ManifestError("Roles must be lowercase identifiers of at most 64 characters.")
    relative = portable_path(relative)
    source = checked_path(root, relative)
    digest = hashlib.sha256()
    with source.open("rb") as stream:
        before = os.fstat(stream.fileno())
        if not 1 <= before.st_size <= MAX_FILE_BYTES:
            raise ManifestError("Each model input must be nonempty and at most 32 GiB.")
        count = 0
        while chunk := stream.read(1024 * 1024):
            count += len(chunk)
            if count > before.st_size:
                raise ManifestError("A model input changed while it was being read.")
            digest.update(chunk)
        after = os.fstat(stream.fileno())
    current = checked_path(root, relative).stat()
    identity = lambda stat: (stat.st_dev, stat.st_ino, stat.st_size, stat.st_mtime_ns, stat.st_ctime_ns)
    if count != before.st_size or identity(before) != identity(after) or identity(after) != identity(current):
        raise ManifestError("A model input changed while it was being read.")
    return {"role": role, "path": relative, "bytes": count, "sha256": digest.hexdigest()}


def build_manifest(args: argparse.Namespace) -> dict[str, object]:
    supplied_root = Path(args.source).absolute()
    if supplied_root.is_symlink():
        raise ManifestError("The source directory itself must not be a symlink.")
    root = supplied_root.resolve(strict=True)
    if not root.is_dir():
        raise ManifestError("The source must be a directory.")
    if not re.fullmatch(r"[a-z0-9][a-z0-9_-]{0,63}", args.bundle_id):
        raise ManifestError("Invalid bundle ID.")
    if not args.version or len(args.version) > 64 or any(ord(c) < 32 for c in args.version):
        raise ManifestError("Version must be a printable value of 1–64 characters.")
    if args.family not in FAMILIES[args.engine]:
        raise ManifestError("The selected model family does not belong to this engine.")
    licenses = list(dict.fromkeys(args.license))
    if len(licenses) > 128 or any(not value.strip() or len(value) > 2048 or any(ord(c) < 32 for c in value) for value in licenses):
        raise ManifestError("Supply actual model license identifiers or source references.")
    languages = list(dict.fromkeys(args.language or []))
    if len(languages) > 512 or any(not 2 <= len(value) <= 32 or any(ord(c) < 32 for c in value) for value in languages):
        raise ManifestError("Language identifiers must be 2–32 printable characters.")
    inputs: list[tuple[str, str]] = []
    for item in args.file or []:
        role, separator, relative = item.partition("=")
        if not separator:
            raise ManifestError("Each --file must have the form role=relative/path.")
        inputs.append((role, portable_path(relative)))
    if args.phonemizer:
        relative = portable_path(args.phonemizer)
        if relative != "espeak-ng-data":
            raise ManifestError("The phonemizer directory must be espeak-ng-data.")
        phonemizer = checked_path(root, relative, directory=True)
        for directory, names, files in os.walk(phonemizer, followlinks=False):
            for name in names:
                if (Path(directory) / name).is_symlink():
                    raise ManifestError("Resource directories must not contain symlinks.")
            for name in sorted(files):
                inputs.append(("phonemizer", (Path(directory) / name).relative_to(root).as_posix()))
                if len(inputs) > MAX_FILES:
                    raise ManifestError("A bundle may contain at most 8192 declared files.")
    if not 1 <= len(inputs) <= MAX_FILES:
        raise ManifestError("Declare between 1 and 8192 model/resource files.")
    paths: set[str] = set()
    roles: set[str] = set()
    parent_spellings: dict[str, str] = {}
    for role, relative in inputs:
        canonical = relative.casefold()
        if canonical in paths:
            raise ManifestError("Duplicate paths, including case collisions, are not accepted.")
        paths.add(canonical)
        parts = relative.split("/")
        for length in range(1, len(parts)):
            parent = "/".join(parts[:length])
            previous = parent_spellings.setdefault(parent.casefold(), parent)
            if previous != parent:
                raise ManifestError("Directory case aliases are not portable across platforms.")
        if role in roles and role not in REPEATED_ROLES:
            raise ManifestError("A singleton model role was supplied more than once.")
        roles.add(role)
        if role == "phonemizer" and not relative.startswith("espeak-ng-data/"):
            raise ManifestError("Phonemizer files must be inside espeak-ng-data/.")
    if paths.intersection(parent_spellings):
        raise ManifestError("A declared file path cannot also be a directory.")
    if not REQUIRED_ROLES[args.family].issubset(roles):
        raise ManifestError("The selected model family is missing required file roles.")
    allowed = REQUIRED_ROLES[args.family] | REPEATED_ROLES
    if args.family in {"vits", "piper"}:
        allowed |= {"lexicon"}
        if not {"lexicon", "phonemizer"}.intersection(roles):
            raise ManifestError("The voice needs a lexicon or its complete phonemizer data.")
    if roles - allowed:
        raise ManifestError("A file role is incompatible with the selected model family.")
    if args.engine == "litertlm":
        if not args.text_only:
            raise ManifestError("A text-model manifest requires explicit --text-only attestation.")
        model_paths = [p for role, p in inputs if role == "model"]
        if not model_paths[0].lower().endswith(".litertlm"):
            raise ManifestError("The language model must use the .litertlm format.")
    is_asr = args.family in {"whisper", "zipformer-transducer", "zipformer-ctc"}
    if is_asr and args.sample_rate not in (None, 16000):
        raise ManifestError("ASR input is 16000 Hz.")
    if args.family in {"vits", "piper"} and args.sample_rate is None:
        raise ManifestError("Supply the voice's actual --sample-rate.")
    if args.sample_rate is not None and not 8000 <= args.sample_rate <= 192000:
        raise ManifestError("Sample rate must be between 8000 and 192000 Hz.")
    records = [file_record(root, role, relative) for role, relative in sorted(inputs, key=lambda item: item[1])]
    if sum(int(record["bytes"]) for record in records) > MAX_BUNDLE_BYTES:
        raise ManifestError("The aggregate bundle exceeds 128 GiB.")
    result: dict[str, object] = {
        "schemaVersion": 1, "bundleId": args.bundle_id, "bundleVersion": args.version,
        "engine": args.engine, "family": args.family, "files": records,
        "licenses": licenses, "languages": languages,
        "backends": list(dict.fromkeys(args.backend or ["cpu"])),
    }
    if is_asr:
        result.update(sampleRate=16000, channels=1, featureDim=args.feature_dim)
    elif args.sample_rate is not None:
        result.update(sampleRate=args.sample_rate, channels=1)
    if args.engine == "litertlm":
        result["textOnly"] = True
    if args.context_tokens is not None:
        if not 1024 <= args.context_tokens <= 1048576 or args.engine != "litertlm":
            raise ManifestError("Context tokens require a language model and 1024–1048576 tokens.")
        result["contextTokens"] = args.context_tokens
    if args.quantization:
        if len(args.quantization) > 128 or any(ord(c) < 32 for c in args.quantization):
            raise ManifestError("Invalid quantization descriptor.")
        result["quantization"] = args.quantization
    if args.speaker_count is not None:
        if args.family not in {"vits", "piper"} or not 1 <= args.speaker_count <= 65536:
            raise ManifestError("Speaker count must describe a voice with 1–65536 speakers.")
        result["speakerCount"] = args.speaker_count
    return result


def parser() -> argparse.ArgumentParser:
    result = argparse.ArgumentParser(description=__doc__)
    result.add_argument("--source", required=True, help="Directory containing actual model files")
    result.add_argument("--bundle-id", required=True)
    result.add_argument("--version", default="1.0.0")
    result.add_argument("--engine", choices=sorted(FAMILIES), required=True)
    result.add_argument("--family", choices=sorted(set.union(*FAMILIES.values())), required=True)
    result.add_argument("--license", action="append", required=True, help="Actual model license identifier/reference; repeat for multiple licenses")
    result.add_argument("--language", action="append")
    result.add_argument("--backend", action="append", choices=("cpu", "gpu", "npu"))
    result.add_argument("--file", action="append", help="role=relative/path; repeat per model/ancillary file")
    result.add_argument("--phonemizer", help="espeak-ng-data; inventories every regular file recursively")
    result.add_argument("--sample-rate", type=int)
    result.add_argument("--feature-dim", type=int, choices=(80, 128), default=80)
    result.add_argument("--context-tokens", type=int)
    result.add_argument("--speaker-count", type=int)
    result.add_argument("--quantization")
    result.add_argument("--text-only", action="store_true", help="Attest that the selected model was qualified for text-only use; not a binary audit")
    result.add_argument("--replace", action="store_true", help="Replace only the generated manifest.json; model files are never changed")
    return result


def main(argv: list[str] | None = None) -> int:
    arguments = parser().parse_args(argv)
    temporary: Path | None = None
    try:
        manifest = build_manifest(arguments)
        target = Path(arguments.source).resolve(strict=True) / "manifest.json"
        if target.is_symlink() or (target.exists() and not arguments.replace):
            raise ManifestError("manifest.json already exists; inspect it or use --replace deliberately.")
        encoded = (json.dumps(manifest, ensure_ascii=False, indent=2) + "\n").encode("utf-8")
        if len(encoded) > 8 * 1024**2:
            raise ManifestError("The serialized manifest exceeds 8 MiB.")
        with tempfile.NamedTemporaryFile(prefix=".manifest-", dir=target.parent, delete=False) as stream:
            temporary = Path(stream.name)
            stream.write(encoded)
            stream.flush()
            os.fsync(stream.fileno())
        if arguments.replace:
            os.replace(temporary, target)
        else:
            # Atomic no-clobber publication on supported local filesystems.
            os.link(temporary, target)
            temporary.unlink()
        temporary = None
        print(f"Created {target} with {len(manifest['files'])} verified file records.")
        return 0
    except (ManifestError, OSError) as error:
        print(f"Manifest creation failed: {error}", file=__import__("sys").stderr)
        return 2
    finally:
        if temporary is not None:
            temporary.unlink(missing_ok=True)


if __name__ == "__main__":
    raise SystemExit(main())
