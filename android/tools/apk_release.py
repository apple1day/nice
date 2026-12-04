#!/usr/bin/env python3
"""Verify actual APK identity before giving it a versioned distribution name."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
VERSION_FILE = ROOT / "version.properties"
VERSION_NAME = re.compile(r"[0-9]+\.[0-9]+\.[0-9]+(?:-[0-9A-Za-z]+(?:[.-][0-9A-Za-z]+)*)?")
CHANNELS = {
    "downloads": ("com.anxiong.nicevideos.mobile.downloads", ""),
    "mobile": ("com.anxiong.nicevideos.mobile", "-Mobile"),
    "preview": ("com.anxiong.nicevideos.vr.preview", "-Preview"),
    "vrpreview": ("com.anxiong.nicevideos.vr.preview.vrplayer", "-VR-Preview"),
}


def read_version(path=VERSION_FILE):
    values = {}
    for raw in Path(path).read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        key, sep, value = line.partition("=")
        if not sep or key not in {"versionName", "versionCode"} or key in values:
            raise ValueError("Invalid or duplicate entry in version.properties")
        values[key] = value
    name, code = values.get("versionName", ""), values.get("versionCode", "")
    if not VERSION_NAME.fullmatch(name) or not re.fullmatch(r"[1-9][0-9]*", code):
        raise ValueError("version.properties needs a safe versionName and positive versionCode")
    if int(code) > 2100000000:
        raise ValueError("versionCode exceeds Android's maximum")
    return {"versionName": name, "versionCode": int(code)}


def sdk_tool(name):
    override = os.environ.get("NICE_ANDROID_BUILD_TOOLS")
    if override:
        candidates = [Path(override) / name]
    else:
        sdk = os.environ.get("ANDROID_HOME") or os.environ.get("ANDROID_SDK_ROOT")
        directories = list((Path(sdk) / "build-tools").glob("*")) if sdk else []
        directories = [p for p in directories if re.fullmatch(r"[0-9]+(?:\.[0-9]+)*", p.name)]
        # Match the documented/CI build tools when available instead of silently
        # changing verifier behaviour with the runner image's newest SDK.
        directories.sort(key=lambda p: (p.name == "35.0.0", tuple(map(int, p.name.split(".")))), reverse=True)
        candidates = [p / name for p in directories]
        on_path = shutil.which(name)
        if on_path:
            candidates.append(Path(on_path))
    for candidate in candidates:
        if candidate.is_file() and os.access(candidate, os.X_OK):
            return str(candidate)
    raise ValueError("Cannot find %s; set ANDROID_HOME or NICE_ANDROID_BUILD_TOOLS" % name)


def run_tool(name, *args):
    result = subprocess.run([sdk_tool(name), *map(str, args)], check=True,
                            text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    return result.stdout


def apk_identity(apk):
    if not Path(apk).is_file():
        raise ValueError("APK does not exist: %s" % apk)
    badging = run_tool("aapt", "dump", "badging", apk)
    lines = [line for line in badging.splitlines() if line.startswith("package: ")]
    if len(lines) != 1:
        raise ValueError("APK must have exactly one package declaration")
    attributes = dict(re.findall(r"([A-Za-z]+)='([^']*)'", lines[0]))
    code = attributes.get("versionCode", "")
    if not code.isdecimal() or int(code) < 1:
        raise ValueError("APK has no valid versionCode")
    return {"packageName": attributes.get("name", ""),
            "versionName": attributes.get("versionName", ""), "versionCode": int(code)}


def certificates(apk):
    output = run_tool("apksigner", "verify", "--verbose", "--print-certs", apk)
    # apksigner uses SDK-range labels for v3.1 signers. Source-stamp certificates
    # and public-key hashes must not be mistaken for APK signing certificates.
    signer = r"(?:#[0-9]+|\(minSdkVersion=[0-9]+(?: \(dev release=true\))?, maxSdkVersion=[0-9]+\))"
    pattern = re.compile(r"Signer " + signer + r" certificate SHA-256 digest: ([0-9a-fA-F]{64})")
    digests = [match.group(1).lower() for line in output.splitlines()
               for match in [pattern.fullmatch(line.strip())] if match]
    if not digests:
        raise ValueError("APK signature verification returned no signing certificate:\n" + output[:3000])
    return sorted(set(digests))


def validate_current(identity, channel, version):
    if identity["packageName"] != CHANNELS[channel][0]:
        raise ValueError("APK package does not match the %s channel" % channel)
    if any(identity[key] != version[key] for key in ("versionName", "versionCode")):
        raise ValueError("APK version does not match version.properties; rebuild before packaging")


def validate_upgrade(current, previous, current_certs, previous_certs):
    if current["packageName"] != previous["packageName"]:
        raise ValueError("Previous APK has a different package; this is not an in-place update")
    if current["versionCode"] <= previous["versionCode"]:
        raise ValueError("Update versionCode must be greater than the published baseline")
    if current_certs != previous_certs:
        raise ValueError("Signing certificate differs from the published APK; preserve the existing app")


def sha256(path):
    digest = hashlib.sha256()
    with Path(path).open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def package_apk(args):
    version = read_version()
    identity = apk_identity(args.apk)
    validate_current(identity, args.channel, version)
    certs = certificates(args.apk)
    is_update = args.channel in {"downloads", "mobile"}
    baseline = None
    if is_update:
        if not args.previous_apk:
            raise ValueError("Signed mobile/downloads packaging requires --previous-apk")
        baseline = apk_identity(args.previous_apk)
        validate_upgrade(identity, baseline, certs, certificates(args.previous_apk))
    elif args.previous_apk:
        raise ValueError("Preview is a separate installation, not a compatible update channel")
    filename = "NiceVideos-Android-%s%s.apk" % (version["versionName"], CHANNELS[args.channel][1])
    destination = Path(args.output_dir)
    destination.mkdir(parents=True, exist_ok=True)
    output = destination / filename
    if output.resolve() != Path(args.apk).resolve():
        shutil.copyfile(args.apk, output)
    digest = sha256(output)
    manifest = {**identity, "channel": args.channel, "file": filename, "sha256": digest,
                "signingCertificateSha256": certs, "compatibleUpdate": is_update,
                "previousVersionCode": baseline["versionCode"] if baseline else None}
    (destination / "SHA256SUMS").write_text("%s  %s\n" % (digest, filename), encoding="utf-8")
    (destination / "release.json").write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
    print(json.dumps(manifest))


def kit_metadata(args):
    identity = apk_identity(args.apk)
    validate_current(identity, "mobile", read_version())
    values = {**identity, "payloadSha256": sha256(args.apk)}
    output = Path(args.output)
    output.parent.mkdir(parents=True, exist_ok=True)
    output.write_text("".join("%s=%s\n" % (key, value) for key, value in values.items()), encoding="utf-8")
    print(json.dumps(values))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    version = commands.add_parser("version")
    version.add_argument("--github-env")
    version.add_argument("--github-output")
    package = commands.add_parser("package")
    package.add_argument("--apk", required=True)
    package.add_argument("--channel", required=True, choices=CHANNELS)
    package.add_argument("--previous-apk")
    package.add_argument("--output-dir", required=True)
    kit = commands.add_parser("kit-metadata")
    kit.add_argument("--apk", required=True)
    kit.add_argument("--output", required=True)
    args = parser.parse_args()
    if args.command == "version":
        values = read_version()
        text = "VERSION_NAME=%s\nVERSION_CODE=%s\n" % (values["versionName"], values["versionCode"])
        for target in (args.github_env, args.github_output):
            if target:
                with Path(target).open("a", encoding="utf-8") as stream:
                    stream.write(text)
        print(text, end="")
    elif args.command == "package":
        package_apk(args)
    else:
        kit_metadata(args)


if __name__ == "__main__":
    try:
        main()
    except (ValueError, OSError, subprocess.CalledProcessError) as error:
        print("APK verification failed: %s" % error, file=sys.stderr)
        if isinstance(error, subprocess.CalledProcessError) and error.stderr:
            print(error.stderr, file=sys.stderr)
        sys.exit(1)
