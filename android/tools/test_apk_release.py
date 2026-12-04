#!/usr/bin/env python3
"""Packaging contract tests; real aapt/signing/install checks run in Android CI."""
import argparse
import contextlib
import hashlib
import io
import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest import mock

import apk_release as release


class ReleaseTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.apk = self.root / "app-mobile.apk"
        self.apk.write_bytes(b"current build content")
        self.old = self.root / "old.apk"
        self.old.write_bytes(b"published predecessor")
        self.version = {"versionName": "1.3.14", "versionCode": 26}
        self.identity = {"packageName": release.CHANNELS["downloads"][0], **self.version}
        self.previous = {**self.identity, "versionName": "1.3.12", "versionCode": 24}
        self.output = self.root / "dist"

    def args(self, channel="downloads", previous=True):
        return argparse.Namespace(apk=self.apk, previous_apk=self.old if previous else None,
                                  channel=channel, output_dir=self.output)

    def package(self, args, current=None, previous=None, certs=None):
        with mock.patch.object(release, "read_version", return_value=self.version), \
                mock.patch.object(release, "apk_identity", side_effect=[current or self.identity,
                                                                        previous or self.previous]), \
                mock.patch.object(release, "certificates", side_effect=certs or [["a" * 64], ["a" * 64]]), \
                contextlib.redirect_stdout(io.StringIO()):
            release.package_apk(args)

    def test_real_identity_drives_versioned_artifact_and_hash(self):
        self.package(self.args())
        manifest = json.loads((self.output / "release.json").read_text())
        output = self.output / manifest["file"]
        self.assertEqual(output.name, "NiceVideos-Android-1.3.14.apk")
        self.assertEqual(output.read_bytes(), self.apk.read_bytes())
        self.assertEqual(manifest["sha256"], hashlib.sha256(output.read_bytes()).hexdigest())
        self.assertTrue(manifest["compatibleUpdate"])
        self.assertEqual(manifest["previousVersionCode"], 24)
        self.assertEqual((self.output / "SHA256SUMS").read_text(),
                         "%s  %s\n" % (manifest["sha256"], output.name))

    def test_previous_version_cannot_be_renamed_as_new(self):
        with self.assertRaisesRegex(ValueError, "rebuild"):
            self.package(self.args(), current=self.previous)
        self.assertFalse(self.output.exists())

    def test_wrong_current_package_cannot_be_labelled_downloads(self):
        with self.assertRaisesRegex(ValueError, "channel"):
            self.package(self.args(), current={**self.identity, "packageName": release.CHANNELS["preview"][0]})
        self.assertFalse(self.output.exists())

    def test_same_version_name_but_wrong_code_is_rejected(self):
        with self.assertRaisesRegex(ValueError, "version"):
            self.package(self.args(), current={**self.identity, "versionCode": 25})

    def test_update_requires_published_baseline(self):
        with self.assertRaisesRegex(ValueError, "previous-apk"):
            self.package(self.args(previous=False))

    def test_matching_name_different_package_is_not_an_upgrade(self):
        with self.assertRaisesRegex(ValueError, "different package"):
            self.package(self.args(), previous={**self.previous, "packageName": release.CHANNELS["mobile"][0]})

    def test_different_certificate_cannot_replace_installed_app(self):
        with self.assertRaisesRegex(ValueError, "certificate differs"):
            self.package(self.args(), certs=[["a" * 64], ["b" * 64]])
        self.assertFalse(self.output.exists())

    def test_equal_and_downgrade_codes_rejected(self):
        for code in (26, 27):
            with self.subTest(code=code), self.assertRaisesRegex(ValueError, "greater"):
                self.package(self.args(), previous={**self.previous, "versionCode": code})

    def test_preview_is_explicitly_a_separate_installation(self):
        self.package(self.args("preview", previous=False),
                     current={**self.identity, "packageName": release.CHANNELS["preview"][0]})
        manifest = json.loads((self.output / "release.json").read_text())
        self.assertFalse(manifest["compatibleUpdate"])
        self.assertIsNone(manifest["previousVersionCode"])
        self.assertEqual(manifest["file"], "NiceVideos-Android-1.3.14-Preview.apk")

    def test_preview_cannot_claim_update_baseline(self):
        with self.assertRaisesRegex(ValueError, "separate installation"):
            self.package(self.args("preview"),
                         current={**self.identity, "packageName": release.CHANNELS["preview"][0]})

    def test_future_version_only_changes_version_source(self):
        self.version = {"versionName": "2.0.1", "versionCode": 50}
        self.package(self.args(), current={**self.identity, **self.version})
        manifest = json.loads((self.output / "release.json").read_text())
        self.assertEqual(manifest["file"], "NiceVideos-Android-2.0.1.apk")
        self.assertEqual(manifest["versionCode"], 50)

    def test_kit_metadata_is_bound_to_owner_payload_bytes(self):
        metadata = self.root / "kit" / "payload.properties"
        owner = {**self.identity, "packageName": release.CHANNELS["mobile"][0]}
        with mock.patch.object(release, "read_version", return_value=self.version), \
                mock.patch.object(release, "apk_identity", return_value=owner), \
                contextlib.redirect_stdout(io.StringIO()):
            release.kit_metadata(argparse.Namespace(apk=self.apk, output=metadata))
        values = dict(line.split("=", 1) for line in metadata.read_text().splitlines())
        self.assertEqual(values["packageName"], owner["packageName"])
        self.assertEqual(values["versionName"], "1.3.14")
        self.assertEqual(values["versionCode"], "26")
        self.assertEqual(values["payloadSha256"], hashlib.sha256(self.apk.read_bytes()).hexdigest())

    def test_package_line_is_read_from_aapt_not_the_filename(self):
        with mock.patch.object(release, "run_tool", return_value=(
                "package: name='com.example.app' versionCode='123' versionName='4.5.6' platformBuildVersionName='15'\n"
                "sdkVersion:'26'\n")):
            self.assertEqual(release.apk_identity(self.apk),
                             {"packageName": "com.example.app", "versionCode": 123, "versionName": "4.5.6"})

    def test_version_file_rejects_duplicates_and_shell_payloads(self):
        invalid = ["versionName=1.3.14\nversionCode=26\nversionCode=24\n",
                   "versionName=$(touch /tmp/no)\nversionCode=26\n",
                   "versionName=../1.3.14\nversionCode=26\n",
                   "versionName=1.3.14\nversionCode=0\n",
                   "versionName=1.3.14\nversionCode=2100000001\n",
                   "versionName=1.3.14\nversionCode=26\nunknown=x\n"]
        path = self.root / "version.properties"
        for content in invalid:
            path.write_text(content)
            with self.subTest(content=content), self.assertRaises(ValueError):
                release.read_version(path)

    def test_unsigned_apk_cannot_be_packaged(self):
        with mock.patch.object(release, "run_tool", return_value="DOES NOT VERIFY\n"):
            with self.assertRaisesRegex(ValueError, "no signing certificate"):
                release.certificates(self.apk)

    def test_certificate_output_excludes_source_stamp_and_public_keys(self):
        output = ("Verifies\nSigner #1 certificate SHA-256 digest: " + "a" * 64 + "\r\n"
                  "Signer #1 public key SHA-256 digest: " + "b" * 64 + "\n"
                  "Source Stamp Signer certificate SHA-256 digest: " + "c" * 64 + "\n")
        with mock.patch.object(release, "run_tool", return_value=output):
            self.assertEqual(release.certificates(self.apk), ["a" * 64])

    def test_v31_sdk_range_signers_are_recognized(self):
        output = ("Signer (minSdkVersion=33, maxSdkVersion=2147483647) certificate SHA-256 digest: " + "A" * 64 + "\n"
                  "Signer (minSdkVersion=28, maxSdkVersion=32) certificate SHA-256 digest: " + "a" * 64 + " \n")
        with mock.patch.object(release, "run_tool", return_value=output):
            self.assertEqual(release.certificates(self.apk), ["a" * 64])

    def test_declared_build_tools_are_preferred_over_new_runner_tools(self):
        for version in ("35.0.0", "36.1.0", "37.0.0"):
            tool = self.root / "build-tools" / version / "apksigner"
            tool.parent.mkdir(parents=True)
            tool.write_text("#!/bin/sh\nexit 0\n")
            tool.chmod(0o755)
        with mock.patch.dict(os.environ, {"ANDROID_HOME": str(self.root)}, clear=True):
            self.assertEqual(release.sdk_tool("apksigner"),
                             str(self.root / "build-tools" / "35.0.0" / "apksigner"))


if __name__ == "__main__":
    unittest.main()
