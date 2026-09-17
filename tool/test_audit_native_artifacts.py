"""Release-gate regression tests; fixtures are not certified native artifacts."""

import copy
import json
from pathlib import Path
import tempfile
import unittest

from audit_native_artifacts import AuditError, audit, digest_file


class NativeAuditTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.binary = self.root / "libaudio.so"
        self.binary.write_bytes(b"\x7fELF" + b"fake-native-for-gate-test")
        evidence = []
        for kind in ("build-graph", "link-map", "dependencies", "symbols", "package-lock"):
            path = self.root / (kind + ".txt")
            path.write_text("test evidence for " + kind)
            evidence.append({"kind": kind, "path": path.name, "sha256": digest_file(path)})
        self.data = {
            "schema": 2, "project_version": "1.0.0", "profile": "text-audio-only",
            "stage": "native-inputs", "target": "linux-x64",
            "review": {"reviewer": "test-reviewer", "revision": "fixture-only",
                       "complete_native_inventory": True, "text_audio_only": True,
                       "unresolved_findings": []},
            "evidence": evidence,
            "dart_packages": {"flutter_gemma": "1.8.3", "flutter_gemma_litertlm": "1.6.4"},
            "native_packages": {"sherpa-onnx": "1.13.8", "onnxruntime": "1.28.2",
                                "litert-lm": "native-v0.16.0-fixture"},
            "linked_targets": ["sherpa-onnx-c-api", "litert_lm_c_api"],
            "binaries": [{"path": self.binary.name, "sha256": digest_file(self.binary),
                          "components": ["sherpa-onnx-c-api", "onnxruntime"]}],
        }
        self.manifest = self.root / "audit.json"

    def run_audit(self, data=None, **kwargs):
        self.manifest.write_text(json.dumps(self.data if data is None else data))
        return audit(self.root, self.manifest, "native-inputs", "linux-x64", **kwargs)

    def test_accepts_complete_hash_bound_inventory(self):
        result = self.run_audit(required_files=[self.binary])
        self.assertEqual(result["status"], "passed")
        self.assertEqual(result["binary_count"], 1)

    def test_rejects_binary_changed_after_review(self):
        self.binary.write_bytes(b"\x7fELFtampered")
        with self.assertRaisesRegex(AuditError, "SHA-256 mismatch"):
            self.run_audit()

    def test_rejects_injected_library(self):
        (self.root / "unlisted.dll").write_bytes(b"MZunknown")
        with self.assertRaisesRegex(AuditError, "incomplete"):
            self.run_audit()

    def test_rejects_static_visual_target_even_without_visual_filename(self):
        self.data["linked_targets"].append("//mediapipe/tasks/cc/vision:image_segmenter")
        with self.assertRaisesRegex(AuditError, "Excluded visual component"):
            self.run_audit()

    def test_rejects_missing_build_evidence(self):
        self.data["evidence"] = self.data["evidence"][1:]
        with self.assertRaisesRegex(AuditError, "all required"):
            self.run_audit()

    def test_rejects_unresolved_review(self):
        self.data["review"]["unresolved_findings"] = ["Unclassified embedded target"]
        with self.assertRaisesRegex(AuditError, "Unresolved"):
            self.run_audit()

    def test_rejects_target_and_stage_substitution(self):
        for name, value in (("target", "windows-x64"), ("stage", "final-app")):
            data = copy.deepcopy(self.data)
            data[name] = value
            with self.assertRaisesRegex(AuditError, "stage or target"):
                self.run_audit(data)

    def test_rejects_imported_runtime_outside_review(self):
        with self.assertRaisesRegex(AuditError, "absent from"):
            self.run_audit(required_files=[self.root / "symbols.txt"])

    def test_rejects_evidence_path_escape(self):
        self.data["evidence"][0]["path"] = "../outside.txt"
        with self.assertRaisesRegex(AuditError, "relative and contained"):
            self.run_audit()

    def test_rejects_moved_gemma_baseline(self):
        self.data["dart_packages"]["flutter_gemma"] = "2.0.0"
        with self.assertRaisesRegex(AuditError, "reviewed Gemma"):
            self.run_audit()

    def test_rejects_moved_sherpa_baseline(self):
        self.data["native_packages"]["sherpa-onnx"] = "1.13.7"
        with self.assertRaisesRegex(AuditError, "reviewed sherpa"):
            self.run_audit()

    def test_rejects_unidentified_runtime_version(self):
        del self.data["native_packages"]["onnxruntime"]
        with self.assertRaisesRegex(AuditError, "native_packages.onnxruntime"):
            self.run_audit()

    def test_rejects_thin_archive_with_external_member(self):
        archive = self.root / "libescape.a"
        archive.write_bytes(b"!<thin>\nexternal-member.o")
        self.data["binaries"].append({"path": archive.name,
                                      "sha256": digest_file(archive),
                                      "components": ["speech-frontend"]})
        with self.assertRaisesRegex(AuditError, "Thin archive is not self-contained"):
            self.run_audit()

    def test_rejects_native_file_symlink_escaping_root(self):
        with tempfile.TemporaryDirectory() as other:
            external = Path(other) / "external.so"
            external.write_bytes(b"\x7fELFoutside")
            (self.root / "escaped.so").symlink_to(external)
            with self.assertRaisesRegex(AuditError, "Symlink escapes"):
                self.run_audit()

    def test_rejects_native_directory_symlink_escaping_root(self):
        with tempfile.TemporaryDirectory() as other:
            (self.root / "escaped-directory").symlink_to(other, target_is_directory=True)
            with self.assertRaisesRegex(AuditError, "Symlink escapes"):
                self.run_audit()

    def test_accepts_internal_soname_symlink_once(self):
        (self.root / "libaudio.so.1").symlink_to(self.binary.name)
        result = self.run_audit(required_files=[self.root / "libaudio.so.1"])
        self.assertEqual(result["binary_count"], 1)
        self.assertEqual(result["binary_files"], [str(self.binary.resolve())])

    def test_rejects_native_inventory_alias_duplicates(self):
        alias = self.root / "libaudio.so.1"
        alias.symlink_to(self.binary.name)
        entry = copy.deepcopy(self.data["binaries"][0])
        entry["path"] = alias.name
        self.data["binaries"].append(entry)
        with self.assertRaisesRegex(AuditError, "Duplicate native inventory"):
            self.run_audit()

    def test_rejects_noncanonical_cross_platform_path(self):
        for value in ("./libaudio.so", "part//libaudio.so", "C:libaudio.so"):
            data = copy.deepcopy(self.data)
            data["binaries"][0]["path"] = value
            with self.assertRaisesRegex(AuditError, "relative and contained"):
                self.run_audit(data)

    def test_rejects_stale_schema(self):
        self.data["schema"] = 1
        with self.assertRaisesRegex(AuditError, "schema 2"):
            self.run_audit()


if __name__ == "__main__":
    unittest.main()
