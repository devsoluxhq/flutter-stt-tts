import hashlib
import json
from pathlib import Path
import tempfile
import unittest

from create_model_manifest import ManifestError, build_manifest, main, parser


class ManifestCreationTest(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        (self.root / "model.litertlm").write_bytes(b"test fixture, not an inference model")
        self.options = ["--source", str(self.root), "--bundle-id", "fixture", "--engine", "litertlm",
                        "--family", "qwen3", "--license", "fixture-license", "--text-only",
                        "--file", "model=model.litertlm"]

    def build(self, extra=()):
        return build_manifest(parser().parse_args([*self.options, *extra]))

    def test_hashes_actual_bytes_and_writes(self):
        self.assertEqual(main(self.options), 0)
        data = json.loads((self.root / "manifest.json").read_text())
        record = data["files"][0]
        self.assertEqual(record["sha256"], hashlib.sha256((self.root / "model.litertlm").read_bytes()).hexdigest())
        self.assertEqual(record["bytes"], (self.root / "model.litertlm").stat().st_size)

    def test_does_not_overwrite_manifest_without_explicit_flag(self):
        (self.root / "manifest.json").write_text("original")
        self.assertEqual(main(self.options), 2)
        self.assertEqual((self.root / "manifest.json").read_text(), "original")
        self.assertEqual(main([*self.options, "--replace"]), 0)

    def test_rejects_duplicate_and_case_colliding_paths(self):
        with self.assertRaises(ManifestError):
            self.build(["--file", "resource=MODEL.LITERTLM"])

    def test_rejects_path_traversal_and_nonportable_names(self):
        for name in ("../secret", "/secret", "a/../b", "a\\b", "C:/a", "CON.bin", "a//b", "a./b", "é.bin", "x/" * 33 + "a"):
            with self.subTest(name=name), self.assertRaises(ManifestError):
                self.build(["--file", f"resource={name}"])

    def test_rejects_parent_directory_case_aliases(self):
        for name in ("Dir", "dir"):
            (self.root / name).mkdir()
        (self.root / "Dir/a").write_text("one")
        (self.root / "dir/b").write_text("two")
        with self.assertRaises(ManifestError):
            self.build(["--file", "resource=Dir/a", "--file", "resource=dir/b"])

    def test_rejects_symlinks_and_empty_files(self):
        (self.root / "alias").symlink_to(self.root / "model.litertlm")
        with self.assertRaises(ManifestError):
            self.build(["--file", "resource=alias"])
        (self.root / "empty").touch()
        with self.assertRaises(ManifestError):
            self.build(["--file", "resource=empty"])

    def test_requires_text_attestation_and_family_roles(self):
        with self.assertRaises(ManifestError):
            build_manifest(parser().parse_args([x for x in self.options if x != "--text-only"]))
        with self.assertRaises(ManifestError):
            self.build(["--family", "whisper", "--engine", "sherpa-onnx-c-api"])

    def test_piper_inventories_full_phonemizer_tree(self):
        (self.root / "voice.onnx").write_bytes(b"voice fixture")
        (self.root / "tokens.txt").write_text("tokens")
        resource = self.root / "espeak-ng-data" / "lang"
        resource.mkdir(parents=True)
        for i in range(300):
            (resource / f"language-{i}").write_text("resource")
        options = ["--source", str(self.root), "--bundle-id", "voice", "--engine", "sherpa-onnx-c-api",
                   "--family", "piper", "--license", "fixture-license", "--sample-rate", "22050",
                   "--file", "model=voice.onnx", "--file", "tokens=tokens.txt", "--phonemizer", "espeak-ng-data"]
        data = build_manifest(parser().parse_args(options))
        self.assertEqual(len(data["files"]), 302)
        self.assertEqual(data["sampleRate"], 22050)
        (resource / "escape").symlink_to(self.root, target_is_directory=True)
        with self.assertRaises(ManifestError):
            build_manifest(parser().parse_args(options))

    def test_rejects_illegal_option_combinations(self):
        for options in (["--sample-rate", "1"], ["--speaker-count", "1"], ["--context-tokens", "1"],
                        ["--file", "encoder=model.litertlm"], ["--version", "bad\nversion"]):
            with self.subTest(options=options), self.assertRaises(ManifestError):
                self.build(options)


if __name__ == "__main__":
    unittest.main()
