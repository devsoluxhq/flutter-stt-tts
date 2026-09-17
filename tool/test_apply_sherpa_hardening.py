import difflib
import hashlib
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import apply_sherpa_hardening as hardening


class OwnershipPatchTest(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.source = self.root / "source"
        self.patch_root = self.root / "patches"
        self.target = self.source / "sherpa-onnx/c-api/c-api.cc"
        self.target.parent.mkdir(parents=True)
        self.patch_root.mkdir()
        self.before = "first\nraw pointer\nlast\n"
        self.after = "first\nscoped owner\nlast\n"
        self.diff = "".join(difflib.unified_diff(self.before.splitlines(keepends=True), self.after.splitlines(keepends=True),
                                              fromfile="a/sherpa-onnx/c-api/c-api.cc", tofile="b/sherpa-onnx/c-api/c-api.cc"))
        digest = lambda value: hashlib.sha256(value.encode()).hexdigest()
        self.metadata = {"source_path": "sherpa-onnx/c-api/c-api.cc", "source_sha256": digest(self.before),
                         "patched_sha256": digest(self.after), "patch_sha256": digest(self.diff), "patch_file": "change.patch"}
        (self.patch_root / "change.patch").write_text(self.diff)
        (self.patch_root / "sherpa-onnx-1.13.8-provenance.json").write_text(json.dumps(self.metadata))
        self.target.write_text(self.before)
        self.override = patch.object(hardening, "PATCH_ROOT", self.patch_root)
        self.override.start()
        self.addCleanup(self.override.stop)

    def test_check_then_apply_then_idempotent(self):
        self.assertEqual(hardening.harden(self.source, check=True), "patch-applicable")
        self.assertEqual(self.target.read_text(), self.before)
        self.assertEqual(hardening.harden(self.source), "patched")
        self.assertEqual(self.target.read_text(), self.after)
        self.assertEqual(hardening.harden(self.source), "already-patched")

    def test_source_drift_is_rejected_without_mutation(self):
        self.target.write_text("different source")
        with self.assertRaises(ValueError):
            hardening.harden(self.source)
        self.assertEqual(self.target.read_text(), "different source")

    def test_changed_patch_is_rejected_without_mutation(self):
        (self.patch_root / "change.patch").write_text(self.diff + "\n")
        with self.assertRaises(ValueError):
            hardening.harden(self.source)
        self.assertEqual(self.target.read_text(), self.before)

    def test_symlink_target_is_rejected(self):
        other = self.root / "other.cc"
        other.write_text(self.before)
        self.target.unlink()
        self.target.symlink_to(other)
        with self.assertRaises(ValueError):
            hardening.harden(self.source)
        self.assertEqual(other.read_text(), self.before)

    def test_exact_context_and_counts_are_required(self):
        with self.assertRaises(ValueError):
            hardening.apply_unified("wrong\nraw pointer\nlast\n", self.diff)
        with self.assertRaises(ValueError):
            hardening.apply_unified(self.before, self.diff.replace("@@ -1,3 +1,3 @@", "@@ -1,2 +1,3 @@"))


if __name__ == "__main__":
    unittest.main()
