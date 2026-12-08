#!/usr/bin/env python3
"""Read development-signing assets and save post-install receipts (stdlib only).

Shared verbatim by vrPlay, NiceVideos and Cassette. Schema version 1.
Call record_install ONLY after the device install command succeeds. A receipt is
evidence of that installation, not a live query of the phone or revocation state.
"""

import argparse
import datetime as dt
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import plistlib
import re
import shutil
import ssl
import stat
import subprocess
import sys
import tempfile
import zipfile

UTC = dt.timezone.utc
APP_KEYS = ("vrplay", "nice-ios", "nice-ios15", "cassette")
SCHEMA_VERSION = 1
COMMAND_TIMEOUT = 20


class SigningRecordError(ValueError):
    pass


def utc_now():
    return dt.datetime.now(UTC)


def iso_utc(value):
    if value.tzinfo is None:
        value = value.replace(tzinfo=UTC)
    return value.astimezone(UTC).isoformat(timespec="seconds").replace("+00:00", "Z")


def parse_utc(value):
    if not isinstance(value, str):
        raise SigningRecordError("日期必须是带时区的 ISO 8601 字符串")
    try:
        parsed = dt.datetime.fromisoformat(value.replace("Z", "+00:00"))
    except ValueError as error:
        raise SigningRecordError("无法解析 UTC 日期：" + value) from error
    if parsed.tzinfo is None:
        raise SigningRecordError("日期缺少时区：" + value)
    return parsed.astimezone(UTC)


def state_directory(value=None):
    return Path(value or os.environ.get("SIGNING_MONITOR_DIR") or
                Path.home() / "Library/Application Support/AppSigningMonitor").expanduser()


def run_tool(arguments, cwd=None):
    if shutil.which(arguments[0]) is None:
        raise SigningRecordError("缺少命令 {}；读取安装包需要 macOS 的签名工具".format(arguments[0]))
    try:
        result = subprocess.run(arguments, cwd=cwd, capture_output=True,
                                timeout=COMMAND_TIMEOUT, env=dict(os.environ, LC_ALL="C"))
    except (OSError, subprocess.TimeoutExpired) as error:
        raise SigningRecordError("{} 执行失败或超时：{}".format(arguments[0], error)) from error
    if result.returncode:
        detail = result.stderr.decode("utf-8", "replace").strip()[-600:]
        raise SigningRecordError("{} 返回 {}：{}".format(arguments[0], result.returncode, detail))
    return result.stdout


def read_plist(data):
    try:
        value = plistlib.loads(data)
    except Exception as error:
        raise SigningRecordError("plist 无法解析：{}".format(error)) from error
    if not isinstance(value, dict):
        raise SigningRecordError("plist 内容不是字典")
    return value


def bundle_info(app):
    info = read_plist((Path(app) / "Info.plist").read_bytes())
    identifier = info.get("CFBundleIdentifier")
    if not isinstance(identifier, str) or not identifier.strip():
        raise SigningRecordError("Info.plist 缺少 CFBundleIdentifier")
    # Exclude macOS, Mac Catalyst, and simulator products from this iOS tool.
    platform = str(info.get("DTPlatformName", "")).lower()
    platforms = info.get("CFBundleSupportedPlatforms", [])
    if platform in ("macosx", "iphonesimulator", "watchsimulator") or any(
            p in ("MacOSX", "iPhoneSimulator", "WatchSimulator") for p in platforms):
        raise SigningRecordError("这是 Mac 或模拟器产物，不是 iPhone 开发签名安装包")
    return info


def read_embedded_profile(app):
    path = Path(app) / "embedded.mobileprovision"
    if not path.is_file():
        raise SigningRecordError("缺少 embedded.mobileprovision")
    raw = path.read_bytes()
    profile = read_plist(run_tool(["security", "cms", "-D", "-i", str(path)]))
    return profile, hashlib.sha256(raw).hexdigest()


def profile_metadata(profile, bundle_id):
    entitlements = profile.get("Entitlements")
    if not isinstance(entitlements, dict):
        raise SigningRecordError("描述文件缺少 Entitlements")
    app_id = entitlements.get("application-identifier")
    if not isinstance(app_id, str) or "." not in app_id:
        raise SigningRecordError("描述文件缺少 application-identifier")
    prefix, pattern = app_id.split(".", 1)
    prefixes = profile.get("ApplicationIdentifierPrefix")
    if prefixes and (not isinstance(prefixes, list) or prefix not in prefixes):
        raise SigningRecordError("描述文件 App ID 前缀不匹配")
    # Apple's wildcard is a terminal '*', not shell character classes or '?'.
    matches = pattern == bundle_id or (pattern.endswith("*") and
              pattern.count("*") == 1 and bundle_id.startswith(pattern[:-1]))
    if not matches:
        raise SigningRecordError("描述文件 App ID 与 {} 不匹配".format(bundle_id))
    teams = profile.get("TeamIdentifier")
    if not isinstance(teams, list) or not teams or not all(isinstance(x, str) and x for x in teams):
        raise SigningRecordError("描述文件缺少有效 TeamIdentifier")
    entitlement_team = entitlements.get("com.apple.developer.team-identifier")
    if entitlement_team and entitlement_team not in teams:
        raise SigningRecordError("描述文件 Team ID 不匹配")
    dates = {}
    for key, target in (("CreationDate", "profile_created_at"), ("ExpirationDate", "profile_expires_at")):
        value = profile.get(key)
        if not isinstance(value, dt.datetime):
            raise SigningRecordError("描述文件缺少有效日期：" + key)
        dates[target] = iso_utc(value)
    if parse_utc(dates["profile_expires_at"]) <= parse_utc(dates["profile_created_at"]):
        raise SigningRecordError("描述文件到期时间必须晚于签发时间")
    return dict(dates, team_ids=teams, profile_uuid=str(profile.get("UUID", "")),
                application_identifier=app_id)


def signer_metadata(app, profile):
    # DeveloperCertificates is an allow-list; only codesign0 is the actual leaf.
    with tempfile.TemporaryDirectory(prefix="app-signature-cert-") as temporary:
        run_tool(["codesign", "-d", "--extract-certificates", str(Path(app).resolve())], cwd=temporary)
        cert_path = Path(temporary) / "codesign0"
        if not cert_path.is_file():
            raise SigningRecordError("无法提取实际签名证书（可能是临时签名）")
        certificate = cert_path.read_bytes()
        if certificate not in profile.get("DeveloperCertificates", []):
            raise SigningRecordError("实际签名证书不在描述文件允许的证书列表中")
        output = run_tool(["openssl", "x509", "-inform", "DER", "-in", str(cert_path),
                           "-noout", "-enddate"]).decode("ascii", "strict").strip()
        if not output.startswith("notAfter="):
            raise SigningRecordError("无法读取实际签名证书的 NotAfter")
        try:
            expires = dt.datetime.fromtimestamp(ssl.cert_time_to_seconds(output.split("=", 1)[1]), UTC)
        except (ValueError, OverflowError) as error:
            raise SigningRecordError("实际签名证书日期无法解析") from error
        return {"signer_not_after": iso_utc(expires),
                "signer_sha256": hashlib.sha256(certificate).hexdigest()}


def components_in(app):
    result = [app]
    for directory, dirs, _ in os.walk(app, followlinks=False):
        dirs[:] = sorted(d for d in dirs if d not in ("Frameworks", "_CodeSignature", ".git"))
        for name in dirs:
            path = Path(directory) / name
            if path.suffix in (".app", ".appex"):
                if path.is_symlink():
                    raise SigningRecordError("嵌套 App/扩展不能是符号链接：" + str(path))
                result.append(path)
    return result


def inspect_app(path, expected_bundle_id=None):
    app = Path(path).expanduser().resolve()
    if app.suffix.lower() != ".app" or not app.is_dir():
        raise SigningRecordError("找不到 .app 目录：" + str(app))
    info = bundle_info(app)
    bundle_id = info["CFBundleIdentifier"]
    if expected_bundle_id and bundle_id != expected_bundle_id:
        raise SigningRecordError("Bundle ID 为 {}，预期为 {}".format(bundle_id, expected_bundle_id))
    result = {"schema_version": SCHEMA_VERSION, "source_kind": "local_app",
              "artifact_path": str(app), "bundle_id": bundle_id,
              "version": str(info.get("CFBundleShortVersionString", "")),
              "build": str(info.get("CFBundleVersion", "")),
              "observed_at": iso_utc(utc_now()), "components": [], "issues": [],
              "signature_verified": False, "complete": False, "expires_at": None}
    try:
        run_tool(["codesign", "--verify", "--deep", "--strict", str(app)])
        result["signature_verified"] = True
    except SigningRecordError as error:
        result["issues"].append("本地签名校验未通过：" + str(error))
    for component in components_in(app):
        relative = str(component.relative_to(app))
        item = {"path": relative, "bundle_id": None, "issues": []}
        try:
            child_info = info if component == app else bundle_info(component)
            item["bundle_id"] = child_info["CFBundleIdentifier"]
            if component != app and not item["bundle_id"].startswith(bundle_id + "."):
                raise SigningRecordError("嵌套 App/扩展 Bundle ID 不属于主 App")
            profile, digest = read_embedded_profile(component)
            item.update(profile_metadata(profile, item["bundle_id"]))
            item["profile_sha256"] = digest
            item.update(signer_metadata(component, profile))
        except (OSError, ValueError, TypeError, UnicodeError) as error:
            item["issues"].append(str(error))
        result["components"].append(item)
        result["issues"].extend("{}：{}".format(relative, issue) for issue in item["issues"])
    teams = {tuple(sorted(c.get("team_ids", []))) for c in result["components"] if c.get("team_ids")}
    if len(teams) > 1:
        result["issues"].append("主 App 与扩展的开发团队不同")
    limits = [(parse_utc(c[key]), c.get("bundle_id"), key) for c in result["components"]
              for key in ("profile_expires_at", "signer_not_after") if c.get(key)]
    if limits:
        earliest = min(limits, key=lambda x: x[0])
        result.update(expires_at=iso_utc(earliest[0]), limiting_component=earliest[1],
                      limiting_asset=earliest[2])
    result["complete"] = bool(result["components"]) and not result["issues"]
    return result


def inspect_artifact(path, expected_bundle_id=None):
    path = Path(path).expanduser().resolve()
    if path.suffix.lower() != ".ipa":
        return inspect_app(path, expected_bundle_id)
    # Explicit IPA input only. Never automatically treat a repository's source
    # IPA as the payload re-signed and installed by a separate command.
    with tempfile.TemporaryDirectory(prefix="app-signature-ipa-") as temporary:
        try:
            with zipfile.ZipFile(path) as archive:
                members = archive.infolist()
                if len(members) > 20000 or sum(m.file_size for m in members) > 1024 ** 3:
                    raise SigningRecordError("IPA 超过检查上限（20000 项 / 解压后 1 GiB）")
                seen = set()
                for member in members:
                    parts = PurePosixPath(member.filename).parts
                    if not parts or member.filename.startswith("/") or ".." in parts or "\\" in member.filename:
                        raise SigningRecordError("IPA 包含非法路径")
                    if parts in seen:
                        raise SigningRecordError("IPA 包含重复路径")
                    seen.add(parts)
                    if stat.S_ISLNK(member.external_attr >> 16):
                        raise SigningRecordError("IPA 包含符号链接，请指定可信的已解压 .app")
                archive.extractall(temporary)
                # zipfile discards Unix executable bits; preserve regular modes
                # before codesign reads the extracted bundle, stripping set-ID.
                for member in sorted(members, key=lambda m: len(PurePosixPath(m.filename).parts), reverse=True):
                    mode = (member.external_attr >> 16) & 0o777
                    if mode:
                        (Path(temporary) / member.filename).chmod(mode)
        except zipfile.BadZipFile as error:
            raise SigningRecordError("IPA 不是有效的 ZIP 文件") from error
        apps = list((Path(temporary) / "Payload").glob("*.app"))
        if len(apps) != 1:
            raise SigningRecordError("IPA Payload 中必须恰好包含一个主 App")
        result = inspect_app(apps[0], expected_bundle_id)
        result.update(source_kind="local_ipa", artifact_path=str(path))
        return result


def atomic_json(path, value):
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    descriptor, name = tempfile.mkstemp(prefix="." + path.name + ".", dir=str(path.parent))
    try:
        with os.fdopen(descriptor, "w", encoding="utf-8") as stream:
            os.fchmod(stream.fileno(), 0o600)
            json.dump(value, stream, ensure_ascii=False, indent=2, allow_nan=False)
            stream.write("\n")
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(name, path)
    finally:
        if os.path.exists(name):
            os.unlink(name)


def record_install(app_key, app_path, device_id, expected_bundle_id=None, state_dir=None):
    """Persist the just-successfully-installed payload, before it is deleted."""
    if app_key not in APP_KEYS or not isinstance(device_id, str) or not device_id.strip():
        raise SigningRecordError("安装记录需要有效 App key 和设备标识")
    result = inspect_app(app_path, expected_bundle_id)
    # Partial metadata remains explicitly partial; it can never claim health.
    # Root identity must be readable even if one extension has a broken profile.
    result.update(app_key=app_key, source_kind="install_receipt", install_succeeded=True,
                  installed_at=iso_utc(utc_now()), device_id=device_id.strip(),
                  current_device_verified=False)
    identity = [app_key, result["bundle_id"], device_id.strip().casefold()]
    digest = hashlib.sha256(json.dumps(identity, separators=(",", ":")).encode("utf-8")).hexdigest()[:24]
    destination = state_directory(state_dir) / ("installed-" + app_key + "-" + digest + ".json")
    atomic_json(destination, result)
    return destination


def validate_receipt(value):
    if not isinstance(value, dict) or value.get("schema_version") != SCHEMA_VERSION:
        raise SigningRecordError("安装记录格式或版本无法识别")
    if value.get("source_kind") != "install_receipt" or value.get("install_succeeded") is not True:
        raise SigningRecordError("不是安装成功回执")
    if value.get("app_key") not in APP_KEYS:
        raise SigningRecordError("安装记录 App key 无效")
    for key in ("bundle_id", "device_id"):
        if not isinstance(value.get(key), str) or not value[key].strip():
            raise SigningRecordError("安装记录缺少 " + key)
    parse_utc(value.get("installed_at"))
    components = value.get("components")
    if not isinstance(components, list) or not components:
        raise SigningRecordError("安装记录缺少组件")
    issues = value.get("issues")
    if not isinstance(issues, list) or not all(isinstance(x, str) for x in issues):
        raise SigningRecordError("安装记录 issues 格式无效")
    complete = value.get("complete") is True and value.get("signature_verified") is True and not issues
    limits = []
    paths = set()
    teams = set()
    for index, component in enumerate(components):
        if not isinstance(component, dict):
            raise SigningRecordError("安装记录组件格式无效")
        path, bundle = component.get("path"), component.get("bundle_id")
        if not isinstance(path, str) or not path or path in paths or ".." in PurePosixPath(path).parts or path.startswith("/"):
            raise SigningRecordError("安装记录组件路径无效或重复")
        paths.add(path)
        if index == 0:
            if path != "." or bundle != value["bundle_id"]:
                raise SigningRecordError("安装记录主 App 身份不匹配")
        elif not isinstance(bundle, str) or not bundle.startswith(value["bundle_id"] + "."):
            # Broken extension identity must remain incomplete, never all green.
            complete = False
        if not isinstance(component.get("issues"), list):
            raise SigningRecordError("安装记录组件 issues 格式无效")
        if component["issues"]:
            complete = False
        for key in ("profile_sha256", "signer_sha256"):
            if not isinstance(component.get(key), str) or not re.fullmatch(r"[0-9a-fA-F]{64}", component[key]):
                complete = False
        if not isinstance(component.get("profile_uuid"), str) or not component["profile_uuid"]:
            complete = False
        team_ids = component.get("team_ids")
        if not isinstance(team_ids, list) or not team_ids or not all(isinstance(x, str) and x for x in team_ids):
            complete = False
        else:
            teams.add(tuple(sorted(team_ids)))
        created = parse_utc(component["profile_created_at"]) if component.get("profile_created_at") else None
        if created is None:
            complete = False
        for key in ("profile_expires_at", "signer_not_after"):
            if component.get(key):
                expires = parse_utc(component[key])
                if key == "profile_expires_at" and created and expires <= created:
                    raise SigningRecordError("安装记录描述文件日期倒置")
                limits.append((expires, component.get("bundle_id"), key))
            else:
                complete = False
    if len(teams) != 1:
        complete = False
    result = dict(value, complete=complete, current_device_verified=False)
    if not complete and not issues:
        result["issues"] = ["安装记录的签名或组件资料不完整"]
    # Recompute instead of trusting a stale/mistyped aggregate date.
    if limits:
        earliest = min(limits, key=lambda x: x[0])
        result.update(expires_at=iso_utc(earliest[0]), limiting_component=earliest[1], limiting_asset=earliest[2])
    else:
        result.update(expires_at=None, complete=False)
    return result


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    recorder = commands.add_parser("record", help="仅供成功安装后的脚本调用")
    recorder.add_argument("--app-key", choices=APP_KEYS, required=True)
    recorder.add_argument("--app", required=True)
    recorder.add_argument("--device", required=True)
    recorder.add_argument("--bundle-id")
    recorder.add_argument("--state-dir")
    args = parser.parse_args(argv)
    try:
        result = record_install(args.app_key, args.app, args.device, args.bundle_id, args.state_dir)
    except (OSError, ValueError, TypeError) as error:
        print("无法保存签名安装记录：{}".format(error), file=sys.stderr)
        return 1
    print("已保存签名安装记录：{}".format(result))
    return 0


if __name__ == "__main__":
    sys.exit(main())
