"""Exercise the exporter's actual on-device copy shell in a temporary local folder."""
import hashlib
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

import export_classic


@unittest.skipUnless(sys.platform.startswith("linux"), "The copy fixture needs Android-compatible stat/mv flags (Linux)")
class ClassicCopyTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.source = self.root / "source.mp4"
        self.payload = b"original movie\x00\xff" * 31
        self.source.write_bytes(self.payload)
        self.target = self.root / "exports"

    def copy(self, title="Video.mp4", digest=None):
        stem, suffix = export_classic.export_title(title, "source.mp4")
        return subprocess.run(
            ["sh", "-c", export_classic.EXPORT_COPY, "nice-export", str(self.target),
             stem, suffix, str(self.source), str(len(self.payload)),
             digest or hashlib.sha256(self.payload).hexdigest(), ""],
            capture_output=True, text=True,
        )

    def test_verified_copy_reuses_identical_file_and_keeps_source(self):
        first = self.copy()
        self.assertEqual(first.returncode, 0, first.stderr)
        self.assertEqual(first.stdout, "Copied\tVideo.mp4\n")
        self.assertEqual((self.target / "Video.mp4").read_bytes(), self.payload)
        repeated = self.copy()
        self.assertEqual(repeated.returncode, 0, repeated.stderr)
        self.assertEqual(repeated.stdout, "Reused\tVideo.mp4\n")
        self.assertEqual([item.name for item in self.target.iterdir()], ["Video.mp4"])
        self.assertEqual(self.source.read_bytes(), self.payload)

    def test_collision_preserves_existing_file_and_reuses_numbered_copy(self):
        self.target.mkdir()
        occupied = self.target / "Video.mp4"
        occupied.write_bytes(b"unrelated movie")
        first = self.copy()
        self.assertEqual(first.returncode, 0, first.stderr)
        self.assertEqual(first.stdout, "Copied\tVideo (1).mp4\n")
        self.assertEqual(occupied.read_bytes(), b"unrelated movie")
        self.assertEqual((self.target / "Video (1).mp4").read_bytes(), self.payload)
        self.assertEqual(self.copy().stdout, "Reused\tVideo (1).mp4\n")
        self.assertEqual(len(list(self.target.iterdir())), 2)

    def test_bad_digest_leaves_no_partial_export_and_preserves_source(self):
        failed = self.copy(digest="0" * 64)
        self.assertNotEqual(failed.returncode, 0)
        self.assertIn("Export verification failed", failed.stderr)
        self.assertEqual(list(self.target.iterdir()), [])
        self.assertEqual(self.source.read_bytes(), self.payload)

    def test_special_filename_is_literal_and_existing_symlink_is_preserved(self):
        title = "中文 ' $(touch injected) ; #.mp4"
        stem, suffix = export_classic.export_title(title, "source.mp4")
        self.target.mkdir()
        link = self.target / (stem + suffix)
        link.symlink_to(self.source)
        result = self.copy(title)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, "Copied\t" + stem + " (1)" + suffix + "\n")
        self.assertTrue(link.is_symlink())
        self.assertEqual((self.target / (stem + " (1)" + suffix)).read_bytes(), self.payload)
        self.assertFalse((self.target / "injected").exists())
        self.assertEqual(self.source.read_bytes(), self.payload)


if __name__ == "__main__":
    unittest.main()
