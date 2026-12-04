#!/usr/bin/env python3
"""Exercise update-kit refusal and naming behavior without accessing signing keys.

The ZIP fixtures and Java/age mocks are deliberately not real Android signatures.
CI separately signs and verifies the actual APK with apksigner.
"""

import hashlib
import io
import json
import os
from pathlib import Path
import shutil
import subprocess
import tarfile
import tempfile
import unittest
import zipfile


SCRIPT = Path(__file__).with_name("sign_mobile_update.command")
OWNER_CERT = "94b219553d6b9f07108b25d9be09764e94445e9f140200635e33ba7626f6a21b"
MOCK_TOOL = r'''#!/usr/bin/env python3
import json, os, shutil, sys, zipfile
from pathlib import Path

tool, args = Path(sys.argv[0]).name, sys.argv[1:]
with open(os.environ["NICE_SIGN_TEST_LOG"], "a") as out:
    out.write(json.dumps({"tool": tool, "args": args}) + "\n")
if tool == "age" and args[0] == "--decrypt":
    shutil.copyfile(os.environ["NICE_SIGN_TEST_ARCHIVE"], args[args.index("-o") + 1])
    sys.exit(0)
if tool == "java" and args == ["-version"]:
    print('openjdk version "17.0.0"', file=sys.stderr)
    sys.exit(0)
if tool == "java" and args[:1] == ["-jar"]:
    if args[2] == "sign":
        with zipfile.ZipFile(args[-1]) as source, zipfile.ZipFile(args[args.index("--out") + 1], "w") as target:
            for entry in source.infolist():
                target.writestr(entry, source.read(entry.filename))
            target.writestr("META-INF/NICE.SF", os.environ["NICE_SIGN_TEST_CERT"])
            if os.environ.get("NICE_SIGN_TEST_CHANGE_PAYLOAD"):
                target.writestr("unexpected-resource", b"changed by mock signer")
        sys.exit(0)
    if args[2] == "verify":
        try:
            with zipfile.ZipFile(args[-1]) as archive:
                certificate = archive.read("META-INF/NICE.SF").decode()
        except (OSError, KeyError, zipfile.BadZipFile):
            sys.exit(1)
        print("Signer #1 certificate SHA-256 digest: " + certificate)
        sys.exit(0)
sys.exit("Unexpected mock tool invocation")
'''


class SignMobileUpdateTest(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory(prefix="nice-sign-test-")
        self.addCleanup(self.directory.cleanup)
        self.root = Path(self.directory.name)
        self.bundle = self.root / "update kit"
        self.bundle.mkdir()
        self.script = self.bundle / "sign_mobile_update.command"
        shutil.copyfile(SCRIPT, self.script)
        self.payload = self.bundle / "payload.apk"
        with zipfile.ZipFile(self.payload, "w") as archive:
            archive.writestr("AndroidManifest.xml", b"test manifest, not an Android APK")
            archive.writestr("classes.dex", b"test application content")
        (self.bundle / "apksigner.jar").write_text("test-only placeholder", encoding="utf-8")
        self.recovery = self.bundle / "NiceVideos-Mobile-Recovery.tar.age"
        self.recovery.write_text("test-only encrypted backup placeholder", encoding="utf-8")
        self.identity = self.root / "test-identity.txt"
        self.identity.write_text("test-only placeholder, not a private key", encoding="utf-8")
        self.archive = self.root / "test-recovery.tar"
        with tarfile.open(self.archive, "w") as archive:
            for name, content in [("release.p12", b"test-only store, not a key"),
                                  ("password.txt", b"test-only password")]:
                entry = tarfile.TarInfo(name)
                entry.size = len(content)
                archive.addfile(entry, io.BytesIO(content))
        self.bin = self.root / "bin"
        self.bin.mkdir()
        for name in ("java", "age"):
            mock = self.bin / name
            mock.write_text(MOCK_TOOL, encoding="utf-8")
            mock.chmod(0o755)
        self.log = self.root / "mock-calls.jsonl"
        self.metadata = self.bundle / "payload.properties"
        self.fields = {
            "packageName": "com.anxiong.nicevideos.mobile",
            "versionName": "1.3.14",
            "versionCode": "26",
            "payloadSha256": hashlib.sha256(self.payload.read_bytes()).hexdigest(),
        }
        self.write_metadata()

    def write_metadata(self, **changes):
        fields = dict(self.fields, **changes)
        self.metadata.write_text("".join(f"{key}={value}\n" for key, value in fields.items()), encoding="utf-8")

    def output(self, version="1.3.14"):
        return self.bundle / f"NiceVideos-Android-{version}-Update.apk"

    def run_script(self, **extra_env):
        env = os.environ.copy()
        env.pop("NICE_MOBILE_RECOVERY_FILE", None)
        env.update({
            "PATH": str(self.bin) + os.pathsep + env.get("PATH", ""),
            "NICE_SSH_IDENTITY": str(self.identity),
            "NICE_SIGN_TEST_LOG": str(self.log),
            "NICE_SIGN_TEST_ARCHIVE": str(self.archive),
            "NICE_SIGN_TEST_CERT": OWNER_CERT,
        })
        env.update(extra_env)
        return subprocess.run(["bash", str(self.script)], cwd=self.root, env=env,
                              capture_output=True, text=True, timeout=20)

    def calls(self):
        return [json.loads(line) for line in self.log.read_text().splitlines()] if self.log.exists() else []

    def assert_refused_before_tools(self, result):
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.calls(), [], result.stderr)
        self.assertFalse(self.output().exists())

    def assert_no_decrypt_or_sign(self):
        self.assertFalse(any(call["tool"] == "age" or "sign" in call["args"] for call in self.calls()))

    def test_current_version_output_ignores_stale_1312_filename(self):
        stale = self.output("1.3.12")
        stale.write_bytes(b"keep the old update package")
        result = self.run_script()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(self.output().is_file())
        self.assertEqual(stale.read_bytes(), b"keep the old update package")
        self.assertIn("1.3.14（26）", result.stdout)
        with zipfile.ZipFile(self.output()) as signed:
            self.assertEqual(signed.read("classes.dex"), b"test application content")

    def test_prerelease_and_build_suffix_are_safe_filename_components(self):
        version = "1.4.0-rc.2+build.7"
        self.write_metadata(versionName=version, versionCode="27")
        result = self.run_script()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(self.output(version).is_file())

    def test_malformed_or_incomplete_metadata_is_never_executed(self):
        original = self.metadata.read_text()
        marker = self.root / "must-not-be-created"
        cases = [
            original.replace("versionCode=26\n", ""),
            original + "versionName=9.9.9\n",
            original + "unknown=value\n",
            original + "invalid line\n",
            original.replace("versionName=1.3.14", f"versionName=1.3.14$(touch {marker})"),
        ]
        for contents in cases:
            with self.subTest(metadata=contents):
                self.metadata.write_text(contents)
                self.assert_refused_before_tools(self.run_script())
                self.assertFalse(marker.exists())

    def test_invalid_field_values_fail_before_tools(self):
        cases = [
            {"packageName": "com.anxiong.nicevideos.mobile.downloads"},
            {"versionName": "../1.3.14"},
            {"versionName": "1.3.14/other"},
            {"versionCode": "0"},
            {"versionCode": "-1"},
            {"versionCode": "2x"},
            {"payloadSha256": "not-a-sha256"},
        ]
        for fields in cases:
            with self.subTest(fields=fields):
                self.write_metadata(**fields)
                self.assert_refused_before_tools(self.run_script())

    def test_payload_hash_is_checked_even_before_reusing_existing_output(self):
        self.assertEqual(self.run_script().returncode, 0)
        previous = self.output().read_bytes()
        self.log.write_text("")
        with zipfile.ZipFile(self.payload, "a") as archive:
            archive.writestr("new-resource", b"payload from another build")
        result = self.run_script()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("SHA-256 不匹配", result.stderr)
        self.assertEqual(self.calls(), [])
        self.assertEqual(self.output().read_bytes(), previous)

    def test_missing_recovery_explains_how_to_supply_original_backup(self):
        self.recovery.unlink()
        result = self.run_script()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("NICE_MOBILE_RECOVERY_FILE", result.stderr)
        self.assertIn("原有", result.stderr)
        self.assert_no_decrypt_or_sign()
        self.assertFalse(self.output().exists())

    def test_recovery_override_accepts_relative_and_absolute_local_paths(self):
        original = self.root / "original backup.age"
        self.recovery.rename(original)
        for path in (original.name, str(original)):
            with self.subTest(path=path):
                result = self.run_script(NICE_MOBILE_RECOVERY_FILE=path)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertTrue(self.output().exists())
                age_call = next(call for call in self.calls() if call["tool"] == "age")
                self.assertEqual(age_call["args"][-1], path)
                self.output().unlink()
                self.log.write_text("")

    def test_identical_existing_output_is_verified_and_reused_without_recovery(self):
        self.assertEqual(self.run_script().returncode, 0)
        previous = self.output().read_bytes()
        self.recovery.unlink()
        self.log.write_text("")
        result = self.run_script()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("已有覆盖更新包", result.stdout)
        self.assertEqual(self.output().read_bytes(), previous)
        self.assertTrue(any("verify" in call["args"] for call in self.calls()))
        self.assert_no_decrypt_or_sign()

    def test_different_existing_output_is_preserved(self):
        self.output().write_bytes(b"another file with the current version name")
        result = self.run_script()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("已有不同的同名文件", result.stderr)
        self.assertEqual(self.output().read_bytes(), b"another file with the current version name")
        self.assert_no_decrypt_or_sign()

    def test_wrong_certificate_or_changed_payload_is_not_published(self):
        for extra_env, error in [
            ({"NICE_SIGN_TEST_CERT": "0" * 64}, "签名校验失败"),
            ({"NICE_SIGN_TEST_CHANGE_PAYLOAD": "1"}, "输出文件内容校验失败"),
        ]:
            with self.subTest(extra_env=extra_env):
                result = self.run_script(**extra_env)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(error, result.stderr)
                self.assertFalse(self.output().exists())
                self.assertEqual(list(self.bundle.glob(".nice-update.*")), [])


if __name__ == "__main__":
    unittest.main()
