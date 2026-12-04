"""Run the local build entry point with isolated fake JDK/Gradle tools."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


SCRIPT = Path(__file__).resolve().parents[1] / "build-apk.sh"


class BuildPreflightTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.android = self.root / "project" / "android"
        self.android.mkdir(parents=True)
        self.script = self.android / "build-apk.sh"
        shutil.copyfile(SCRIPT, self.script)
        self.bin = self.root / "fake-bin"
        self.bin.mkdir()
        self.log = self.root / "gradle.log"
        self.package_log = self.root / "package.log"
        self.env = os.environ.copy()
        for name in ("JAVA_HOME", "NICE_MOBILE_STORE_FILE", "NICE_MOBILE_STORE_PASS"):
            self.env.pop(name, None)
        self.env.update(PATH=str(self.bin) + os.pathsep + os.defpath,
                        BUILD_TEST_LOG=str(self.log), BUILD_TEST_PACKAGE_LOG=str(self.package_log))
        self.tool(self.bin / "uname", "printf 'Linux\\n'\n")
        self.tool(self.bin / "python3", '''
case "${1:-}" in
  --version) printf 'Python 3.11.0\\n' ;;
  *)
    if [[ "${2:-}" == version ]]; then
      printf 'VERSION_NAME=1.3.14\\nVERSION_CODE=26\\n'
    else
      printf '%s\\n' "$@" > "$BUILD_TEST_PACKAGE_LOG"
    fi
    ;;
esac
''')
        self.tool(self.android / "gradlew", '''
printf 'JAVA_HOME=%s\\nSTORE=%s\\n' "${JAVA_HOME:-}" "${NICE_MOBILE_STORE_FILE:-}" > "$BUILD_TEST_LOG"
printf '%s\\n' "$@" >> "$BUILD_TEST_LOG"
''')

    def tool(self, path, body):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text("#!/bin/bash\nset -eu\n" + body)
        path.chmod(0o755)

    def jdk(self, version="17.0.12", *, name="jdk", runtime=True, compiler=True):
        home = self.root / name
        if runtime:
            self.tool(home / "bin/java", "printf 'openjdk version \"%s\"\\n' '" + version + "' >&2\n")
        if compiler:
            self.tool(home / "bin/javac", "printf 'javac %s\\n' '" + version + "'\n")
        return home

    def run_build(self, channel="preview"):
        return subprocess.run(["bash", str(self.script), channel], cwd=self.root,
                              env=self.env, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                              timeout=10)

    def test_java_stub_is_detected_by_execution_before_gradle(self):
        self.tool(self.bin / "java", "echo 'Unable to locate a Java Runtime.' >&2\nexit 1\n")
        self.tool(self.bin / "javac", "printf 'javac 17.0.12\\n'\n")
        result = self.run_build()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Java could not start", result.stderr)
        self.assertFalse(self.log.exists())

    def test_explicit_valid_jdk_with_spaces_is_honored(self):
        home = self.jdk("21.0.6", name="JDK With Spaces")
        self.env["JAVA_HOME"] = str(home)
        self.tool(self.bin / "java", "exit 1\n")
        self.tool(self.bin / "javac", "exit 1\n")
        result = self.run_build()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("JAVA_HOME=" + str(home), self.log.read_text())
        self.assertIn(":app:assembleDebug", self.log.read_text())
        self.assertIn("app/build/distributions/1.3.14-preview", self.package_log.read_text())

    def test_explicit_invalid_java_home_is_not_replaced_by_working_path_jdk(self):
        home = self.jdk()
        self.env["PATH"] = str(home / "bin") + os.pathsep + self.env["PATH"]
        self.env["JAVA_HOME"] = str(self.root / "missing-jdk")
        self.tool(self.bin / "uname", "printf 'Darwin\\n'\n")
        result = self.run_build()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("JAVA_HOME is set but unusable", result.stderr)
        self.assertIn("brew install --cask temurin@17", result.stderr)
        self.assertIn('export JAVA_HOME="$(/usr/libexec/java_home -v 17)"', result.stderr)
        self.assertFalse(self.log.exists())

    def test_working_path_jdk_is_supported_without_java_home(self):
        home = self.jdk()
        self.env["PATH"] = str(home / "bin") + os.pathsep + self.env["PATH"]
        result = self.run_build()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(self.log.exists())

    def test_old_and_too_new_java_are_rejected_before_gradle(self):
        for version in ("1.8.0_412", "11.0.24", "24.0.1"):
            with self.subTest(version=version):
                self.env["JAVA_HOME"] = str(self.jdk(version))
                result = self.run_build()
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("unsupported", result.stderr)
                self.assertFalse(self.log.exists())

    def test_runtime_without_compiler_is_not_a_full_jdk(self):
        self.env["JAVA_HOME"] = str(self.jdk(compiler=False))
        result = self.run_build()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("a JRE alone is not enough", result.stderr)
        self.assertFalse(self.log.exists())

    def test_unusable_python_fails_before_gradle(self):
        self.env["JAVA_HOME"] = str(self.jdk())
        self.tool(self.bin / "python3", "exit 1\n")
        result = self.run_build()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Python 3 is required", result.stderr)
        self.assertFalse(self.log.exists())

    def test_downloads_preserves_relative_signing_path_and_baseline(self):
        self.env["JAVA_HOME"] = str(self.jdk())
        self.env["NICE_MOBILE_STORE_FILE"] = "keys/original store.p12"
        self.env["NICE_MOBILE_STORE_PASS"] = "fixture-password"
        result = self.run_build("downloads")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("STORE=" + str(self.root / "keys/original store.p12"), self.log.read_text())
        self.assertIn("-PstandaloneDownloads", self.log.read_text())
        self.assertIn(":app:assembleMobile", self.log.read_text())
        self.assertIn("releases/1.3.12/NiceVideos-Android-1.3.12.apk", self.package_log.read_text())
        self.assertNotIn("fixture-password", result.stdout + result.stderr)

    def test_signed_channel_still_requires_original_credentials(self):
        result = self.run_build("mobile")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("original NICE_MOBILE_STORE_FILE", result.stderr)
        self.assertFalse(self.log.exists())


if __name__ == "__main__":
    unittest.main()
