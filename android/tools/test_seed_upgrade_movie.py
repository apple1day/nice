"""Exercise old-app fixture polling without an Android device or real-time sleeps."""
import json
from pathlib import Path
import shlex
import subprocess
import tempfile
import unittest
from unittest import mock
import xml.etree.ElementTree as ET

import seed_upgrade_movie as seed


MOVIE = {
    "id": "763335aa-bbfe-4449-a118-4d88597229fd",
    "disk": "d3759045-3da6-4366-8028-0b381e8b20a1.mp4",
    "name": seed.NAME,
    "state": "ready",
    "job": 1,
    "bytes": 70787,
    "favorite": False,
}


def catalog(state="ready", *, extra=None, job=1):
    root = ET.Element("map")
    ET.SubElement(root, "string", name="server").text = "http://127.0.0.1:8106"
    movie = {**MOVIE, "state": state, "job": job}
    ET.SubElement(root, "string", name="movie." + movie["id"]).text = json.dumps(movie)
    if extra is not None:
        ET.SubElement(root, "string", name="preserved-setting").text = extra
    return ET.tostring(root)


class Clock:
    def __init__(self):
        self.now = 0.0

    def monotonic(self):
        return self.now

    def sleep(self, seconds):
        self.now += seconds


class DownloadPollingTests(unittest.TestCase):
    def run_download(self, snapshots, *, timeout=3):
        self.writes = []
        self.events = []
        iterator = iter(snapshots)
        self.clock = Clock()

        def preferences(filename, data=None):
            if data is not None:
                self.writes.append((filename, data))
                self.events.append(("write", filename))
                return b""
            self.events.append(("read", filename))
            current = next(iterator)
            if isinstance(current, Exception):
                raise current
            return current

        def adb(*args, **kwargs):
            self.events.append(("adb", args))
            return b""

        with mock.patch.object(seed, "preferences", side_effect=preferences), \
                mock.patch.object(seed, "adb", side_effect=adb) as self.adb, \
                mock.patch.object(seed, "tap") as self.tap, \
                mock.patch.object(seed.time, "monotonic", side_effect=self.clock.monotonic), \
                mock.patch.object(seed.time, "sleep", side_effect=self.clock.sleep):
            return seed.download(8106, timeout=timeout, poll_interval=0.5)

    def assert_single_download_action(self):
        self.assertEqual(self.tap.call_args_list, [mock.call("服务器"), mock.call("下载")])
        starts = [call for call in self.adb.call_args_list if call.args[:4] == ("shell", "am", "start", "-W")]
        self.assertEqual(len(starts), 1)

    def test_empty_truncated_then_ready_uses_post_stop_committed_snapshot(self):
        movie = self.run_download([b"", b"<map><string", catalog("transfer"),
                                   catalog(), catalog(extra="written-before-stop")])
        self.assertTrue(movie["favorite"])
        self.assert_single_download_action()
        self.assertEqual(len(self.writes), 3)
        updated = ET.fromstring(self.writes[1][1])
        self.assertEqual(updated.find("string[@name='preserved-setting']").text, "written-before-stop")
        self.assertEqual(ET.fromstring(self.writes[2][1]).find("long").get("value"), "12500")
        stops = [i for i, event in enumerate(self.events)
                 if event == ("adb", ("shell", "am", "force-stop", seed.PACKAGE))]
        final_write = next(i for i in range(stops[-1] + 1, len(self.events))
                           if self.events[i] == ("write", seed.LIBRARY))
        self.assertIn(("read", seed.LIBRARY), self.events[stops[-1] + 1:final_write])

    def test_missing_file_snapshot_is_retryable(self):
        missing = seed.CatalogSnapshotUnavailable("file was renamed")
        movie = self.run_download([missing, catalog(), catalog()])
        self.assertEqual(movie["id"], MOVIE["id"])
        self.assert_single_download_action()

    def test_complete_xml_with_invalid_json_fails_immediately(self):
        broken_json = b'<map><string name="movie.test">{</string></map>'
        with self.assertRaises(json.JSONDecodeError):
            self.run_download([broken_json])
        self.assertEqual(self.clock.now, 0)
        self.assertEqual(len(self.writes), 1)
        self.assert_single_download_action()

    def test_complete_xml_with_invalid_movie_schema_fails_immediately(self):
        with self.assertRaisesRegex(ValueError, "record is incomplete"):
            self.run_download([b'<map><string name="movie.test">{}</string></map>'])
        self.assertEqual(self.clock.now, 0)
        self.assertEqual(len(self.writes), 1)

    def test_adb_permission_failure_is_not_retried(self):
        error = subprocess.CalledProcessError(1, ["adb", "shell"], stderr=b"run-as: Permission denied")
        with self.assertRaises(subprocess.CalledProcessError):
            self.run_download([error])
        self.assertEqual(self.clock.now, 0)
        self.assertEqual(len(self.writes), 1)
        self.assert_single_download_action()

    def test_persistent_invalid_catalog_times_out_without_reclicking(self):
        with self.assertRaisesRegex(RuntimeError, "did not complete.*deadline"):
            self.run_download([b"<map>"] * 4, timeout=2)
        self.assertEqual(self.clock.now, 2)
        self.assertEqual(len(self.writes), 1)  # Only the initial server fixture.
        self.assert_single_download_action()

    def test_failed_download_still_fails_immediately(self):
        with self.assertRaisesRegex(RuntimeError, "Old app download failed"):
            self.run_download([catalog("failed")])
        self.assertEqual(self.clock.now, 0)
        self.assertEqual(len(self.writes), 1)
        self.assert_single_download_action()

    def test_post_stop_read_retries_and_preserves_committed_state(self):
        movie = self.run_download([catalog(), b"<map>", catalog(extra="committed")])
        self.assertTrue(movie["favorite"])
        self.assertEqual(self.clock.now, 0.5)
        self.assert_single_download_action()

    def test_changed_job_after_stop_is_not_overwritten(self):
        with self.assertRaisesRegex(RuntimeError, "changed before its committed snapshot"):
            self.run_download([catalog(), catalog(job=2)])
        self.assertEqual(len(self.writes), 1)
        self.assert_single_download_action()

    def test_post_stop_failed_record_is_not_overwritten(self):
        with self.assertRaisesRegex(RuntimeError, "Old app download failed"):
            self.run_download([catalog(), catalog("failed")])
        self.assertEqual(len(self.writes), 1)


class PreferenceFileTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        (self.root / "shared_prefs").mkdir()
        self.primary = self.root / seed.LIBRARY
        self.backup = Path(str(self.primary) + ".bak")

        def local_app_shell(*args, data=None):
            self.assertEqual(args[:2], ("shell", "-T"))
            command = shlex.split(args[2])
            self.assertEqual(command[:4], ["run-as", seed.PACKAGE, "sh", "-c"])
            return subprocess.run(["bash", "-c", command[4]], cwd=self.root,
                                  input=data, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                  check=True).stdout

        self.patch = mock.patch.object(seed, "adb", side_effect=local_app_shell)
        self.patch.start()
        self.addCleanup(self.patch.stop)

    def test_backup_is_authoritative_while_primary_is_incomplete(self):
        self.primary.write_bytes(b"<map>")
        self.backup.write_bytes(catalog())
        self.assertEqual(seed.preferences(seed.LIBRARY), catalog())

    def test_missing_primary_without_backup_is_retryable_snapshot_failure(self):
        with self.assertRaises(seed.CatalogSnapshotUnavailable):
            seed.preferences(seed.LIBRARY)

    def test_permission_error_cannot_masquerade_as_missing_snapshot(self):
        error = subprocess.CalledProcessError(75, ["adb", "shell"], stderr=b"cat: Permission denied")
        with mock.patch.object(seed, "adb", side_effect=error), self.assertRaises(subprocess.CalledProcessError):
            seed.preferences(seed.LIBRARY)

    def test_complete_fixture_write_replaces_primary_and_removes_stale_backup(self):
        self.primary.write_bytes(b"<map>")
        self.backup.write_bytes(catalog("transfer"))
        value = catalog(extra="new fixture")
        seed.preferences(seed.LIBRARY, value)
        self.assertEqual(self.primary.read_bytes(), value)
        self.assertFalse(self.backup.exists())
        self.assertEqual(list(self.primary.parent.glob("*.fixture-*")), [])


if __name__ == "__main__":
    unittest.main()
