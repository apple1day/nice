import contextlib
import datetime as dt
import io
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

import ios15_project
import refresh_signing as signing


class ProfileBackupTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.home = Path(self.temp.name)
        self.bundles = {key: item["bundle"] for key, item in signing.VARIANTS.items()}
        self.records = {}
        self.output = io.StringIO()
        self.redirect = contextlib.redirect_stdout(self.output)
        self.redirect.__enter__()
        self.addCleanup(self.redirect.__exit__, None, None, None)

    def add(self, name, bundle, cache=0):
        directory = self.home / signing.CACHE_PATHS[cache]
        directory.mkdir(parents=True, exist_ok=True)
        source = directory / (name + ".mobileprovision")
        source.write_bytes(name.encode())
        self.records[source] = {"UUID": name, "Entitlements": {"application-identifier": "TEAM." + bundle},
                                "ExpirationDate": dt.datetime(2026, 12, 10), "ProvisionedDevices": ["phone"]}
        return source

    def test_both_variants_and_children_move_shared_profiles_stay(self):
        chosen = [self.add("full", self.bundles["ios"]),
                  self.add("lite", self.bundles["ios15"], 1),
                  self.add("tests", self.bundles["ios"] + ".uitests.xctrunner")]
        unchosen = [self.add("broad", "com.anxiong.*"), self.add("all", "*"),
                    self.add("lookalike", "com.anxiong.nicevideos150"),
                    self.add("other", "com.example.other")]
        backup, entries = signing.reset_profiles(self.home, self.bundles, decode=self.records.__getitem__)
        self.assertEqual(len(entries), 3)
        self.assertTrue(all(not path.exists() for path in chosen))
        self.assertTrue(all(path.exists() for path in unchosen))
        self.assertTrue(all((backup / entry["backup"]).is_file() for entry in entries))
        self.assertEqual(json.loads((backup / "manifest.json").read_text())["entries"], entries)

    def test_only_ios15_leaves_full_app_and_tests(self):
        full = self.add("full", self.bundles["ios"])
        lite = self.add("lite", self.bundles["ios15"])
        signing.reset_profiles(self.home, {"ios15": self.bundles["ios15"]}, decode=self.records.__getitem__)
        self.assertTrue(full.exists())
        self.assertFalse(lite.exists())

    def test_dry_run_does_not_move_or_create_backup(self):
        source = self.add("lite", self.bundles["ios15"])
        backup, entries = signing.reset_profiles(self.home, self.bundles,
                                                 decode=self.records.__getitem__, dry_run=True)
        self.assertIsNone(backup)
        self.assertEqual(len(entries), 1)
        self.assertTrue(source.exists())
        self.assertFalse((self.home / "Desktop").exists())

    def test_restore_keeps_new_xcode_profile_and_retains_backup(self):
        original = self.add("full", self.bundles["ios"])
        lite = self.add("lite", self.bundles["ios15"])
        backup, entries = signing.reset_profiles(self.home, self.bundles, decode=self.records.__getitem__)
        original.write_bytes(b"new from Xcode")
        signing.restore_profiles(backup, self.home)
        self.assertEqual(original.read_bytes(), b"new from Xcode")
        self.assertEqual(lite.read_bytes(), b"lite")
        self.assertTrue(all((backup / entry["backup"]).is_file() for entry in entries))

    def test_interrupted_backup_keeps_manifest_and_restores_completed_removals(self):
        first = self.add("a-full", self.bundles["ios"])
        second = self.add("b-lite", self.bundles["ios15"])
        real_copy = shutil.copy2
        def fail_second(source, target, *args, **kwargs):
            if Path(source) == second:
                raise OSError("disk error")
            return real_copy(source, target, *args, **kwargs)
        with patch.object(signing.shutil, "copy2", side_effect=fail_second):
            with self.assertRaises((signing.SigningError, OSError)):
                signing.reset_profiles(self.home, self.bundles, decode=self.records.__getitem__)
        backup = next((self.home / "Desktop").iterdir())
        entries = json.loads((backup / "manifest.json").read_text())["entries"]
        self.assertTrue(any((backup / entry["backup"]).is_file() for entry in entries))
        self.assertEqual(first.read_bytes(), b"a-full")
        self.assertEqual(second.read_bytes(), b"b-lite")

    def test_restore_rejects_paths_outside_profile_cache_before_writing(self):
        original = self.add("full", self.bundles["ios"])
        backup, entries = signing.reset_profiles(self.home, self.bundles, decode=self.records.__getitem__)
        entries[0]["source"] = str(self.home / "unrelated.txt")
        signing.write_manifest(backup, entries)
        with self.assertRaises(signing.SigningError):
            signing.restore_profiles(backup, self.home)
        self.assertFalse(original.exists())
        self.assertFalse((self.home / "unrelated.txt").exists())

    def test_undecodable_profiles_and_symlink_files_are_not_moved(self):
        source = self.add("bad", self.bundles["ios"])
        alias = source.with_name("alias.mobileprovision")
        alias.symlink_to(source)
        def failed_decode(path):
            raise signing.SigningError("bad CMS")
        backup, entries = signing.reset_profiles(self.home, self.bundles, decode=failed_decode)
        self.assertIsNone(backup)
        self.assertEqual(entries, [])
        self.assertTrue(source.exists())
        self.assertTrue(alias.is_symlink())


    def test_failed_restore_copy_does_not_leave_partial_profile(self):
        original = self.add("full", self.bundles["ios"])
        backup, _ = signing.reset_profiles(self.home, self.bundles, decode=self.records.__getitem__)
        def interrupted(source, target):
            target.write(b"partial")
            raise OSError("write interrupted")
        with patch.object(signing.shutil, "copyfileobj", side_effect=interrupted):
            with self.assertRaises(OSError):
                signing.restore_profiles(backup, self.home)
        self.assertFalse(original.exists())
        self.assertEqual(list(original.parent.glob(".nice-restore-*")), [])
        signing.restore_profiles(backup, self.home)
        self.assertEqual(original.read_bytes(), b"full")


class DeviceAndExpiryTests(unittest.TestCase):
    modern = {"name": "New phone", "id": "new", "major": 26, "version": "26.2"}
    old = {"name": "Old phone", "id": "old", "major": 15, "version": "15.8.4"}

    def test_ios15_cannot_accidentally_receive_full_version(self):
        with self.assertRaisesRegex(signing.SigningError, "--variant ios15"):
            signing.choose_device([self.old], "ios", "old")
        self.assertEqual(signing.choose_device([self.old], "ios15", None), self.old)

    def test_multiple_devices_need_explicit_selection(self):
        with self.assertRaisesRegex(signing.SigningError, "--device-ios15"):
            signing.choose_device([self.modern, self.old], "ios15", None)
        self.assertEqual(signing.choose_device([self.modern, self.old], "ios", None), self.modern)
        self.assertEqual(signing.choose_device([self.modern, self.old], "ios15", "old"), self.old)

    def test_installer_uses_correct_os_route_without_uninstall(self):
        modern = signing.installer_command(self.modern, Path("app.app"))
        old = signing.installer_command(self.old, Path("app.app"))
        self.assertEqual(modern[:5], ["xcrun", "devicectl", "device", "install", "app"])
        self.assertEqual(old, ["ios-deploy", "--id", "old", "--bundle", "app.app"])
        self.assertNotIn("--uninstall", old)

    def test_expiry_reads_embedded_profile_and_detects_no_extension(self):
        with tempfile.TemporaryDirectory() as directory:
            app = Path(directory)
            bundle = signing.VARIANTS["ios15"]["bundle"]
            (app / "Info.plist").write_bytes(plistlib.dumps({"CFBundleIdentifier": bundle}, fmt=plistlib.FMT_BINARY))
            expiry = dt.datetime.now(dt.timezone.utc).replace(tzinfo=None) + dt.timedelta(days=2)
            embedded = {"Entitlements": {"application-identifier": "TEAM." + bundle},
                        "ExpirationDate": expiry, "ProvisionedDevices": ["old"], "UUID": "same"}
            previous = [{"app_id": "TEAM." + bundle, "devices": ["old"], "expiry_utc": expiry.isoformat()}]
            with patch.object(signing, "profile", return_value=embedded):
                report = signing.signature_report(app, bundle, self.old, previous)
                self.assertFalse(report["extended"])
                self.assertEqual(report["uuid"], "same")
                self.assertNotIn("7 天", report["remaining"])
                embedded["ExpirationDate"] = expiry + dt.timedelta(days=4)
                self.assertTrue(signing.signature_report(app, bundle, self.old, previous)["extended"])
                embedded["ProvisionedDevices"] = ["someone-else"]
                with self.assertRaisesRegex(signing.SigningError, "不包含所选设备"):
                    signing.signature_report(app, bundle, self.old, previous)

    def test_first_preflight_failure_does_not_clear_any_profile(self):
        args = signing.parser().parse_args(["--renew", "--variant", "ios"])
        with patch.object(signing.shutil, "which", return_value="tool"), \
                patch.object(signing, "devices", return_value=[self.old]), \
                patch.object(signing, "reset_profiles") as reset:
            with self.assertRaises(signing.SigningError):
                signing.renew(["ios"], args, Path("/unused"))
            reset.assert_not_called()


    def test_missing_team_stops_before_generation_and_backup(self):
        args = signing.parser().parse_args(["--renew", "--variant", "ios15"])
        with patch.object(signing.shutil, "which", return_value="tool"), \
                patch.object(signing, "devices", return_value=[self.modern]), \
                patch.object(signing, "project_settings", return_value={}), \
                patch.object(signing, "spec_team", return_value=None), \
                patch.object(signing, "run") as run, \
                patch.object(signing, "reset_profiles") as reset:
            with self.assertRaisesRegex(signing.SigningError, "--team"):
                signing.renew(["ios15"], args, Path("/unused"))
            run.assert_not_called()
            reset.assert_not_called()

    def test_identical_bundle_ids_rejected_before_generation(self):
        args = signing.parser().parse_args(["--renew", "--team", "TEAM", "--bundle-ios", "com.same.app", "--bundle-ios15", "com.same.app"])
        with patch.object(signing.shutil, "which", return_value="tool"), \
                patch.object(signing, "devices", return_value=[self.modern]), \
                patch.object(signing, "project_settings", return_value={}), \
                patch.object(signing, "run") as run, \
                patch.object(signing, "reset_profiles") as reset:
            with self.assertRaisesRegex(signing.SigningError, "相同的 Bundle ID"):
                signing.renew(["ios", "ios15"], args, Path("/unused"))
            run.assert_not_called()
            reset.assert_not_called()

    def test_renew_builds_both_separately_and_clears_stale_manual_profile_flags(self):
        args = signing.parser().parse_args(["--renew", "--team", "TEAM"])
        commands = []
        events = []
        def fake_run(command, **kwargs):
            commands.append((command, kwargs))
            events.append(command[0])
        def settings(variant):
            return {"PRODUCT_BUNDLE_IDENTIFIER": signing.VARIANTS[variant]["bundle"], "DEVELOPMENT_TEAM": "OLDTEAM"}
        def reset(*args, **kwargs):
            events.append("reset")
            return None, []
        report = {"expiry": "future", "remaining": "2 天 0 小时", "uuid": "new", "extended": None}
        with patch.object(signing.shutil, "which", return_value="tool"), \
                patch.object(signing, "devices", return_value=[self.modern]), \
                patch.object(signing, "project_settings", side_effect=settings), \
                patch.object(signing, "run", side_effect=fake_run), \
                patch.object(signing, "reset_profiles", side_effect=reset), \
                patch.object(signing, "signature_report", return_value=report):
            with tempfile.TemporaryDirectory() as directory:
                signing.renew(["ios", "ios15"], args, Path(directory))
        self.assertEqual(events[:3], ["bash", "bash", "reset"])
        builds = [command for command, _ in commands if command[0] == "xcodebuild"]
        self.assertEqual(len(builds), 2)
        self.assertIn("-workspace", builds[0])
        self.assertIn("-project", builds[1])
        self.assertNotEqual(builds[0][builds[0].index("-derivedDataPath") + 1], builds[1][builds[1].index("-derivedDataPath") + 1])
        for command in builds:
            self.assertIn("PROVISIONING_PROFILE_SPECIFIER=", command)
            self.assertIn("PROVISIONING_PROFILE=", command)
            self.assertIn("CODE_SIGN_IDENTITY=Apple Development", command)
            self.assertIn("CODE_SIGN_STYLE=Automatic", command)
        for command, kwargs in commands[:2]:
            self.assertEqual(kwargs["env"]["NICEVIDEOS_SIGNING_TEAM"], "TEAM")
            self.assertNotIn("NICEVIDEOS_SIGNING_BUNDLE", kwargs["env"])


class ProjectPreservationTests(unittest.TestCase):
    def project(self):
        return {"rootObject": "root", "objects": {
            "root": {"buildConfigurationList": "root-list"},
            "root-list": {"buildConfigurations": ["root-debug", "root-release"]},
            "root-debug": {"name": "Debug", "buildSettings": {"DEVELOPMENT_TEAM": "DEBUGTEAM"}},
            "root-release": {"name": "Release", "buildSettings": {"DEVELOPMENT_TEAM": "RELEASETEAM"}},
            "app": {"isa": "PBXNativeTarget", "name": "NiceVideos15", "buildConfigurationList": "app-list"},
            "app-list": {"buildConfigurations": ["app-debug", "app-release"]},
            "app-debug": {"name": "Debug", "buildSettings": {"PRODUCT_BUNDLE_IDENTIFIER": "com.local.debug",
                            "DEVELOPMENT_TEAM": "$(inherited)", "MARKETING_VERSION": "old"}},
            "app-release": {"name": "Release", "buildSettings": {"PRODUCT_BUNDLE_IDENTIFIER": "com.local.release"}},
        }}

    def test_local_debug_and_release_signing_preserved_independently(self):
        configs = ios15_project.signing_overlay(self.project())["settings"]["configs"]
        self.assertEqual(configs["Debug"], {"DEVELOPMENT_TEAM": "DEBUGTEAM", "PRODUCT_BUNDLE_IDENTIFIER": "com.local.debug"})
        self.assertEqual(configs["Release"], {"DEVELOPMENT_TEAM": "RELEASETEAM", "PRODUCT_BUNDLE_IDENTIFIER": "com.local.release"})

    def test_fast_project_settings_uses_plutil_with_target_precedence(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            project = root / "ios15" / "NiceVideos15.xcodeproj"
            project.mkdir(parents=True)
            (project / "project.pbxproj").write_text("placeholder")
            data = self.project()
            data["objects"]["app-debug"]["buildSettings"]["DEVELOPMENT_TEAM"] = "$(inherited)"
            with patch.object(signing, "ROOT", root), patch.object(signing, "run", return_value=json.dumps(data).encode()) as run:
                settings = signing.project_settings("ios15")
            self.assertEqual(settings["DEVELOPMENT_TEAM"], "DEBUGTEAM")
            self.assertEqual(settings["PRODUCT_BUNDLE_IDENTIFIER"], "com.local.debug")
            self.assertEqual(run.call_args.args[0][0], "/usr/bin/plutil")

    def test_setup_backs_up_project_and_persists_explicit_overrides(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            project = root / ios15_project.PROJECT
            project.mkdir()
            (project / "project.pbxproj").write_text("old project")
            output = root / ".project-setup-test.json"
            response = subprocess.CompletedProcess([], 0, stdout=json.dumps(self.project()), stderr="")
            with patch.object(ios15_project.subprocess, "run", return_value=response), \
                    patch.dict(os.environ, {"NICEVIDEOS_SIGNING_TEAM": "NEWTEAM", "NICEVIDEOS_SIGNING_BUNDLE": "com.local.chosen"}):
                ios15_project.prepare(root, output)
            configs = json.loads(output.read_text())["targets"]["NiceVideos15"]["settings"]["configs"]
            self.assertEqual(configs["Debug"]["DEVELOPMENT_TEAM"], "NEWTEAM")
            self.assertEqual(configs["Release"]["PRODUCT_BUNDLE_IDENTIFIER"], "com.local.chosen")
            self.assertEqual(len(list((root / ".project-backups").glob("*/NiceVideos15.xcodeproj/project.pbxproj"))), 1)

    @unittest.skipUnless(sys.platform == "darwin" and shutil.which("xcodegen"), "Requires macOS/XcodeGen")
    def test_real_xcodegen_preserves_local_identity(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "Sources").mkdir()
            (root / "Sources/App.swift").write_text("import UIKit\n")
            spec = {"name": "NiceVideos15", "targets": {"NiceVideos15": {
                "type": "application", "platform": "iOS", "sources": ["Sources"],
                "settings": {"base": {"PRODUCT_BUNDLE_IDENTIFIER": "com.local.existing", "DEVELOPMENT_TEAM": "LOCALTEAM"}}}}}
            (root / "project.yml").write_text(json.dumps(spec))
            subprocess.run(["xcodegen", "generate"], cwd=root, check=True)
            spec["targets"]["NiceVideos15"]["settings"]["base"] = {"PRODUCT_BUNDLE_IDENTIFIER": "com.anxiong.nicevideos15"}
            (root / "project.yml").write_text(json.dumps(spec))
            output = root / ".project-setup-test.json"
            ios15_project.prepare(root, output)
            subprocess.run(["xcodegen", "generate", "--spec", str(output)], cwd=root, check=True)
            raw = subprocess.check_output(["/usr/bin/plutil", "-convert", "json", "-o", "-", str(root / ios15_project.PROJECT / "project.pbxproj")])
            configs = ios15_project.signing_overlay(json.loads(raw))["settings"]["configs"]
            for values in configs.values():
                self.assertEqual(values["PRODUCT_BUNDLE_IDENTIFIER"], "com.local.existing")
                self.assertEqual(values["DEVELOPMENT_TEAM"], "LOCALTEAM")


if __name__ == "__main__":
    unittest.main()
