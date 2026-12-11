"""Regression checks for fixed-device renewal and recovery without Apple services."""
import contextlib
import datetime as dt
import io
import json
import os
from pathlib import Path
import plistlib
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from unittest.mock import patch

import refresh_signing as signing


TEAM = "RIGHTTEAM"
PREFIX = "LEGACYAPPID"
DEVICES = {
    "ios": {"id": "new-phone", "name": "Modern", "major": 26, "version": "26.4"},
    "ios15": {"id": "old-phone", "name": "Legacy", "major": 15, "version": "15.8"},
}


class SigningFixture(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.home = Path(temporary.name)
        self.output = io.StringIO()
        self.stack = contextlib.ExitStack()
        self.addCleanup(self.stack.close)
        self.stack.enter_context(contextlib.redirect_stdout(self.output))
        self.stack.enter_context(contextlib.redirect_stderr(self.output))
        self.bundles = {key: value["bundle"] for key, value in signing.VARIANTS.items()}

    def info(self, variant="ios", *, team=TEAM, bundle=None, days=3):
        now = dt.datetime.now(dt.timezone.utc).replace(tzinfo=None)
        return {
            "UUID": "profile-" + variant,
            "TeamIdentifier": [team],
            "Entitlements": {
                "application-identifier": PREFIX + "." + (bundle or self.bundles[variant]),
                "com.apple.developer.team-identifier": team,
            },
            "CreationDate": now - dt.timedelta(days=1),
            "ExpirationDate": now + dt.timedelta(days=days),
            "ProvisionedDevices": [DEVICES[variant]["id"]],
        }

    def add_profile(self, name, variant="ios", *, team=TEAM, bundle=None, cache=0):
        directory = self.home / signing.CACHE_PATHS[cache]
        directory.mkdir(parents=True, exist_ok=True)
        path = directory / (name + ".mobileprovision")
        path.write_bytes(plistlib.dumps(self.info(variant, team=team, bundle=bundle)))
        return path

    @staticmethod
    def decode(path):
        return plistlib.loads(path.read_bytes())


class TeamScopedRecoveryTests(SigningFixture):
    def test_team_scope_accepts_legacy_app_prefix_and_retains_other_profiles(self):
        chosen = [self.add_profile("main"),
                  self.add_profile("child", bundle=self.bundles["ios"] + ".widget", cache=1)]
        retained = [self.add_profile("foreign", team="OTHERTEAM"),
                    self.add_profile("other-version", "ios15"),
                    self.add_profile("shared", bundle="com.anxiong.*"),
                    self.add_profile("similar", bundle=self.bundles["ios"] + "150")]
        backup, entries = signing.reset_profiles(
            self.home, {"ios": self.bundles["ios"]}, teams={"ios": TEAM}, decode=self.decode)
        self.assertEqual(len(entries), len(chosen))
        self.assertTrue(all(not path.exists() for path in chosen))
        self.assertTrue(all(path.exists() for path in retained))
        self.assertTrue(all((backup / entry["backup"]).is_file() for entry in entries))

    def test_unknown_team_profile_is_not_removed(self):
        path = self.add_profile("unknown")
        info = self.decode(path)
        info.pop("TeamIdentifier")
        path.write_bytes(plistlib.dumps(info))
        _, entries = signing.reset_profiles(
            self.home, {"ios": self.bundles["ios"]}, teams={"ios": TEAM}, decode=self.decode)
        self.assertEqual(entries, [])
        self.assertTrue(path.exists())

    def test_copy_failure_restores_profiles_already_removed(self):
        first = self.add_profile("a-first")
        second = self.add_profile("b-second")
        originals = {path: path.read_bytes() for path in (first, second)}
        original_copy = shutil.copy2

        def fail_second(source, destination, *args, **kwargs):
            if Path(source) == second:
                raise OSError("simulated full disk")
            return original_copy(source, destination, *args, **kwargs)

        with patch.object(signing.shutil, "copy2", side_effect=fail_second):
            with self.assertRaises((signing.SigningError, OSError)):
                signing.reset_profiles(self.home, self.bundles,
                                       teams={"ios": TEAM, "ios15": TEAM}, decode=self.decode)
        for path, expected in originals.items():
            self.assertEqual(path.read_bytes(), expected)
        backup = next((self.home / "Desktop").iterdir())
        manifest = json.loads((backup / "manifest.json").read_text())
        self.assertTrue(any((backup / entry["backup"]).is_file() for entry in manifest["entries"]))

    def test_subset_restore_preserves_successful_version_and_new_cache(self):
        installed = self.add_profile("installed", "ios")
        missing = self.add_profile("missing", "ios15")
        replaced = self.add_profile("replaced", "ios15", cache=1)
        original_missing = missing.read_bytes()
        backup, _ = signing.reset_profiles(self.home, self.bundles, decode=self.decode)
        replaced.write_bytes(b"new Xcode profile")
        signing.restore_profiles(backup, self.home, variants=["ios15"])
        self.assertFalse(installed.exists())
        self.assertEqual(missing.read_bytes(), original_missing)
        self.assertEqual(replaced.read_bytes(), b"new Xcode profile")


class EmbeddedIdentityTests(SigningFixture):
    def setUp(self):
        super().setUp()
        self.app = self.home / "NiceVideos.app"
        self.app.mkdir()
        (self.app / "Info.plist").write_bytes(plistlib.dumps({
            "CFBundleIdentifier": self.bundles["ios"]}))

    def report(self, info):
        with patch.object(signing, "profile", return_value=info):
            return signing.signature_report(self.app, self.bundles["ios"],
                                            DEVICES["ios"], [], expected_team=TEAM)

    def test_team_is_checked_independently_of_app_identifier_prefix(self):
        info = self.info()
        report = self.report(info)
        self.assertEqual(report["team"], TEAM)
        self.assertEqual(report["creation"], signing.timestamp(info["CreationDate"]))
        self.assertIsNone(report["extended"])

    def test_profile_from_wrong_team_is_rejected(self):
        with self.assertRaises(signing.SigningError):
            self.report(self.info(team="OTHERTEAM"))

    def test_device_omission_or_wrong_device_is_rejected(self):
        for devices in (None, [], ["different-phone"]):
            with self.subTest(devices=devices):
                info = self.info()
                if devices is None:
                    info.pop("ProvisionedDevices")
                else:
                    info["ProvisionedDevices"] = devices
                with self.assertRaises(signing.SigningError):
                    self.report(info)

    def test_expired_profile_is_rejected(self):
        with self.assertRaises(signing.SigningError):
            self.report(self.info(days=-1))


class RenewalRecoveryTests(SigningFixture):
    def run_renewal(self, variants, *, fail_stage=None, fail_variant="ios", new_cache=False,
                    interrupt=False, same_expiry=False):
        self.originals = {variant: self.add_profile("old-" + variant, variant) for variant in variants}
        self.original_bytes = {variant: path.read_bytes() for variant, path in self.originals.items()}
        self.installations = []
        arguments = ["--force-renew", "--team", TEAM, "--device-ios", DEVICES["ios"]["id"],
                     "--device-ios15", DEVICES["ios15"]["id"]]
        args = signing.parser().parse_args(arguments)

        def maybe_fail(stage, variant):
            if stage == fail_stage and variant == fail_variant:
                if new_cache:
                    self.originals[variant].write_bytes(b"new Xcode profile")
                if interrupt:
                    raise KeyboardInterrupt()
                raise signing.SigningError("simulated " + stage + " failure")

        def fake_run(command, **kwargs):
            if command[0] == "security":
                return Path(command[-1]).read_bytes()
            if command[0] == "xcodebuild":
                name = command[command.index("-scheme") + 1]
                variant = next(key for key, value in signing.VARIANTS.items() if value["name"] == name)
                self.assertFalse(self.originals[variant].exists(), "old profile must be removed before build")
                maybe_fail("build", variant)
                derived = Path(command[command.index("-derivedDataPath") + 1])
                app = derived / "Build/Products/Debug-iphoneos" / (name + ".app")
                app.mkdir(parents=True)
                (app / "Info.plist").write_bytes(plistlib.dumps({"CFBundleIdentifier": self.bundles[variant]}))
                info = (plistlib.loads(self.original_bytes[variant]) if same_expiry
                        else self.info(variant, days=7))
                info["UUID"] = "new-profile-" + variant
                (app / "embedded.mobileprovision").write_bytes(plistlib.dumps(info))
            elif command[0] == "codesign":
                variant = "ios15" if Path(command[-1]).name == "NiceVideos15.app" else "ios"
                maybe_fail("verify", variant)
            elif command[0] == "ios-deploy" or command[:4] == ["xcrun", "devicectl", "device", "install"]:
                variant = "ios15" if Path(command[-1]).name == "NiceVideos15.app" else "ios"
                maybe_fail("install", variant)
                self.installations.append(variant)
            return None

        def settings(variant):
            return {"DEVELOPMENT_TEAM": TEAM, "PRODUCT_BUNDLE_IDENTIFIER": self.bundles[variant]}

        with patch.object(signing.shutil, "which", return_value="tool"), \
                patch.object(signing, "devices", return_value=list(DEVICES.values())), \
                patch.object(signing, "project_settings", side_effect=settings), \
                patch.object(signing, "run", side_effect=fake_run):
            signing.renew(variants, args, self.home)

    def test_build_failure_restores_old_profile(self):
        with self.assertRaises(signing.SigningError):
            self.run_renewal(["ios"], fail_stage="build")
        self.assertEqual(self.originals["ios"].read_bytes(), self.original_bytes["ios"])
        self.assertEqual(self.installations, [])

    def test_verification_failure_restores_without_installing(self):
        with self.assertRaises(signing.SigningError):
            self.run_renewal(["ios"], fail_stage="verify")
        self.assertEqual(self.originals["ios"].read_bytes(), self.original_bytes["ios"])
        self.assertEqual(self.installations, [])

    def test_install_failure_keeps_new_xcode_cache(self):
        with self.assertRaises(signing.SigningError):
            self.run_renewal(["ios"], fail_stage="install", new_cache=True)
        self.assertEqual(self.originals["ios"].read_bytes(), b"new Xcode profile")
        self.assertEqual(self.installations, [])

    def test_interrupt_restores_removed_profile(self):
        with self.assertRaises(KeyboardInterrupt):
            self.run_renewal(["ios"], fail_stage="build", interrupt=True)
        self.assertEqual(self.originals["ios"].read_bytes(), self.original_bytes["ios"])

    def test_second_version_failure_retains_first_success(self):
        with self.assertRaises(signing.SigningError):
            self.run_renewal(["ios", "ios15"], fail_stage="install", fail_variant="ios15")
        self.assertEqual(self.installations, ["ios"])
        self.assertFalse(self.originals["ios"].exists())
        self.assertEqual(self.originals["ios15"].read_bytes(), self.original_bytes["ios15"])

    def test_new_uuid_with_same_expiry_is_not_reported_as_extended_or_restored(self):
        self.run_renewal(["ios"], same_expiry=True)
        self.assertEqual(self.installations, ["ios"])
        self.assertFalse(self.originals["ios"].exists())
        self.assertIn("未延长", self.output.getvalue())


class FixedEntryPointTests(unittest.TestCase):
    targets = {
        "ios": "00008110-00016DD90AD8401E",
        "ios15": "15c7218f4662ee07d73eebeb2c6a8d55fb8e46c8",
    }

    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="fixed signing ")
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        for variant in self.targets:
            shutil.copy2(signing.ROOT / ("refresh-" + variant + "-signing.sh"), self.root)
        (self.root / "refresh.sh").write_text("""#!/bin/sh
exec python3 - "$@" <<'PY'
import json, os, sys
sys.path.insert(0, os.environ['SIGNING_TEST_TOOLS'])
from refresh_signing import parser
arguments = parser().parse_args(sys.argv[1:])
with open(os.environ['SIGNING_TEST_CAPTURE'], 'w') as stream:
    json.dump(vars(arguments), stream)
PY
""")
        self.capture = self.root / "arguments.json"
        self.environment = dict(os.environ, DEVICE="unexpected-phone", DEVICE_IOS="unexpected-ios",
                                DEVICE_IOS15="unexpected-ios15", TEAM_IOS="OLDTEAM", TEAM_IOS15="OLDTEAM",
                                SIGNING_TEST_TOOLS=str(signing.ROOT / "tools"),
                                SIGNING_TEST_CAPTURE=str(self.capture))

    def invoke(self, variant, *arguments):
        return subprocess.run(["bash", str(self.root / ("refresh-" + variant + "-signing.sh")), *arguments],
                              cwd=self.root.parent, env=self.environment, text=True,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=False)

    def test_fixed_target_wins_over_inherited_device_environment_from_any_directory(self):
        for variant, expected in self.targets.items():
            with self.subTest(variant=variant):
                result = self.invoke(variant)
                self.assertEqual(result.returncode, 0, result.stderr)
                arguments = json.loads(self.capture.read_text())
                self.assertEqual(arguments["variant"], variant)
                self.assertEqual(arguments["device_" + variant], expected)
                self.assertTrue(arguments["renew"])

    def test_explicit_team_reaches_selected_variant(self):
        for variant in self.targets:
            with self.subTest(variant=variant):
                result = self.invoke(variant, "--team", TEAM)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(json.loads(self.capture.read_text())["team_" + variant], TEAM)

    def test_device_or_variant_override_is_rejected_before_delegation(self):
        for variant in self.targets:
            for arguments in (("--device", "unexpected"), ("--variant", "all"), ("--team",)):
                with self.subTest(variant=variant, arguments=arguments):
                    result = self.invoke(variant, *arguments)
                    self.assertNotEqual(result.returncode, 0)
                    self.assertFalse(self.capture.exists())

    def test_help_does_not_start_renewal(self):
        for variant in self.targets:
            with self.subTest(variant=variant):
                result = self.invoke(variant, "--help")
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertFalse(self.capture.exists())


@unittest.skipUnless(os.name == "posix", "Process-group recovery requires POSIX")
class LoggedCommandRecoveryTests(unittest.TestCase):
    def test_interrupted_logged_command_stops_grandchild_even_when_leader_exits(self):
        with tempfile.TemporaryDirectory(prefix="signing process recovery ") as temporary:
            root = Path(temporary)
            child = root / "child.py"
            child.write_text("""import json, os, signal, subprocess, sys
from pathlib import Path
state = Path(sys.argv[2])
if sys.argv[1] == 'parent':
    state.with_suffix('.group').write_text(str(os.getpgrp()))
    subprocess.Popen([sys.executable, __file__, 'grandchild', str(state)])
else:
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
    state.with_suffix('.tmp').write_text(json.dumps({'pid': os.getpid(), 'group': os.getpgrp()}))
    state.with_suffix('.tmp').replace(state)
while True:
    signal.pause()
""")
            runner = root / "runner.py"
            runner.write_text("""import signal, sys
sys.path.insert(0, sys.argv[1])
import refresh_signing
def interrupt(signum, frame):
    raise KeyboardInterrupt()
signal.signal(signal.SIGTERM, interrupt)
try:
    refresh_signing.run([sys.executable, sys.argv[2], 'parent', sys.argv[3]], log_path=sys.argv[4])
except KeyboardInterrupt:
    sys.exit(0)
sys.exit(2)
""")
            state = root / "child.json"
            process = subprocess.Popen([sys.executable, str(runner), str(signing.ROOT / "tools"),
                                        str(child), str(state), str(root / "build.log")],
                                       stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
            try:
                deadline = time.monotonic() + 5
                while not state.exists() and process.poll() is None and time.monotonic() < deadline:
                    time.sleep(0.02)
                self.assertTrue(state.exists(), "test child failed to become ready")
                details = json.loads(state.read_text())
                process.send_signal(signal.SIGTERM)
                output, errors = process.communicate(timeout=8)
                self.assertEqual(process.returncode, 0, output + errors)
                status = subprocess.run(["ps", "-o", "stat=", "-p", str(details["pid"])],
                                        text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
                # A briefly unreaped zombie has no running process or open output pipe.
                self.assertTrue(not status.stdout.strip() or status.stdout.strip().startswith("Z"),
                                "grandchild remained running after recovery: " + status.stdout)
            finally:
                group_file = state.with_suffix(".group")
                if group_file.exists():
                    group = int(group_file.read_text())
                    if group > 1 and group != os.getpgrp():
                        try:
                            os.killpg(group, signal.SIGKILL)
                        except ProcessLookupError:
                            pass
                if process.poll() is None:
                    process.kill()
                process.communicate(timeout=5)


if __name__ == "__main__":
    unittest.main()
