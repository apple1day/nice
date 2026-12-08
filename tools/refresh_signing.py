#!/usr/bin/env python3
"""Reset or renew NiceVideos' two independent iOS signing profiles on a Mac."""
from __future__ import annotations

import argparse
import datetime as dt
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
VARIANTS = {
    "ios": {"name": "NiceVideos", "bundle": "com.anxiong.nicevideos", "minimum": 17},
    "ios15": {"name": "NiceVideos15", "bundle": "com.anxiong.nicevideos15", "minimum": 15},
}
CACHE_PATHS = (
    "Library/Developer/Xcode/UserData/Provisioning Profiles",
    "Library/MobileDevice/Provisioning Profiles",
)


class SigningError(RuntimeError):
    pass


def run(command, *, capture=False, cwd=None, env=None):
    try:
        result = subprocess.run(command, cwd=cwd, env=env, check=True,
                                stdout=subprocess.PIPE if capture else None,
                                stderr=subprocess.PIPE if capture else None,
                                timeout=30 if capture else None)
        return result.stdout if capture else None
    except (OSError, subprocess.CalledProcessError, subprocess.TimeoutExpired) as error:
        detail = getattr(error, "stderr", b"") or b""
        raise SigningError(f"执行失败：{' '.join(map(str, command))}\n"
                           f"{detail.decode(errors='replace').strip() or error}") from error


def profile(path):
    return plistlib.loads(run(["security", "cms", "-D", "-i", str(path)], capture=True))


def matching_variant(app_id, bundles):
    if not isinstance(app_id, str) or "." not in app_id:
        return None
    bundle = app_id.split(".", 1)[1]
    if "*" in bundle:
        return None
    for variant, expected in sorted(bundles.items(), key=lambda item: len(item[1]), reverse=True):
        if bundle == expected or bundle.startswith(expected + "."):
            return variant
    return None


def timestamp(value):
    if not isinstance(value, dt.datetime):
        return "未知"
    return value.replace(tzinfo=dt.timezone.utc).astimezone().strftime("%Y-%m-%d %H:%M:%S %Z")


def write_manifest(backup, entries):
    temporary = backup / "manifest.json.tmp"
    temporary.write_text(json.dumps({"version": 1, "entries": entries}, ensure_ascii=False,
                                    indent=2) + "\n", encoding="utf-8")
    temporary.replace(backup / "manifest.json")


def reset_profiles(home, bundles, *, decode=profile, dry_run=False):
    """Only move exact App IDs and dotted children; keep a durable recovery manifest."""
    backup = None
    entries = []
    skipped = 0
    for relative in CACHE_PATHS:
        directory = home / relative
        if directory.is_symlink():
            raise SigningError(f"描述文件缓存目录是符号链接，未处理：{directory}")
        if not directory.is_dir():
            continue
        for source in sorted(directory.glob("*.mobileprovision")):
            if source.is_symlink() or not source.is_file():
                continue
            try:
                info = decode(source)
                app_id = info.get("Entitlements", {}).get("application-identifier")
            except (SigningError, ValueError, plistlib.InvalidFileException, OSError):
                skipped += 1
                continue
            variant = matching_variant(app_id, bundles)
            if not variant:
                continue
            entry = {"source": str(source), "variant": variant, "app_id": app_id,
                     "uuid": info.get("UUID"), "expiry": timestamp(info.get("ExpirationDate")),
                     "expiry_utc": (info["ExpirationDate"].isoformat()
                                    if isinstance(info.get("ExpirationDate"), dt.datetime) else None),
                     "devices": info.get("ProvisionedDevices", [])}
            if dry_run:
                print(f"[预览] {variant}: {app_id}，到期 {entry['expiry']}\n  {source}")
                entries.append(entry)
                continue
            if backup is None:
                desktop = home / "Desktop"
                desktop.mkdir(parents=True, exist_ok=True)
                backup = Path(tempfile.mkdtemp(prefix="NiceVideos-Profiles-" +
                                              dt.datetime.now().strftime("%Y%m%d-%H%M%S-"),
                                              dir=desktop))
                print(f"本次备份位置：{backup}", flush=True)
            destination = backup / str(len(entries) + 1)
            destination.mkdir(mode=0o700)
            entry["backup"] = str(destination.relative_to(backup) / source.name)
            (destination / "original-path.txt").write_text(str(source) + "\n", encoding="utf-8")
            # Persist intent before moving. Interrupted moves can safely be retried/restored.
            entries.append(entry)
            write_manifest(backup, entries)
            try:
                shutil.move(str(source), str(backup / entry["backup"]))
            except OSError as error:
                raise SigningError(f"移动失败：{source}\n备份保留在 {backup}；"
                                   f"可用 sh refresh.sh --restore '{backup}' 恢复。\n{error}") from error
            print(f"已备份并移走 [{variant}]：{app_id}\n旧到期时间：{entry['expiry']}", flush=True)
    action = "将匹配" if dry_run else "共移走"
    for variant in bundles:
        print(f"{variant}: {action} {sum(item['variant'] == variant for item in entries)} 份描述文件。")
    if skipped:
        print(f"另有 {skipped} 份无法解码的描述文件，已跳过。")
    if backup:
        print(f"需要恢复时：sh refresh.sh --restore '{backup}'")
    return backup, entries


def restore_profiles(backup, home):
    backup = backup.expanduser().resolve()
    manifest = json.loads((backup / "manifest.json").read_text(encoding="utf-8"))
    if manifest.get("version") != 1 or not isinstance(manifest.get("entries"), list):
        raise SigningError("无法识别此备份的 manifest.json。")
    cache_roots = {(home / path).resolve() for path in CACHE_PATHS}
    restored = 0
    # Validate the complete manifest before copying any file.
    pairs = []
    for entry in manifest["entries"]:
        source = backup / entry["backup"]
        destination = Path(entry["source"])
        if (source.is_symlink() or backup not in source.resolve().parents
                or destination.parent.resolve() not in cache_roots
                or destination.suffix != ".mobileprovision" or destination.is_symlink()):
            raise SigningError("备份清单含非预期路径，停止恢复。")
        pairs.append((source, destination))
    for source, destination in pairs:
        if not source.is_file():
            print(f"跳过未移动/已恢复的文件：{source}")
            continue
        destination.parent.mkdir(parents=True, exist_ok=True)
        temporary = None
        try:
            # Copy completely first, then publish atomically without overwriting.
            with tempfile.NamedTemporaryFile(dir=destination.parent, prefix=".nice-restore-", delete=False) as output:
                temporary = Path(output.name)
                with source.open("rb") as original:
                    shutil.copyfileobj(original, output)
                output.flush()
                os.fsync(output.fileno())
            os.link(temporary, destination)
        except FileExistsError:
            print(f"保留当前文件，未覆盖：{destination}")
            continue
        finally:
            if temporary is not None:
                temporary.unlink(missing_ok=True)
        restored += 1
    print(f"已恢复 {restored} 份描述文件；原备份继续保留在 {backup}。")


def project_settings(variant):
    """Read local signing without resolving Pods or running xcodebuild."""
    name = VARIANTS[variant]["name"]
    project = ROOT / variant / (name + ".xcodeproj") / "project.pbxproj"
    if not project.exists():
        return {}
    document = json.loads(run(["/usr/bin/plutil", "-convert", "json", "-o", "-", str(project)], capture=True))
    objects = document["objects"]
    def debug_settings(owner):
        configuration_list = objects[owner["buildConfigurationList"]]
        for key in configuration_list["buildConfigurations"]:
            if objects[key]["name"] == "Debug":
                return objects[key].get("buildSettings", {})
        raise SigningError(f"{name} 缺少 Debug 配置。")
    inherited = dict(debug_settings(objects[document["rootObject"]]))
    target = next((item for item in objects.values() if item.get("isa") == "PBXNativeTarget"
                   and item.get("name") == name), None)
    if target is None:
        raise SigningError(f"无法读取 {name} 的签名设置。")
    inherited.update({key: value for key, value in debug_settings(target).items()
                      if value not in (None, "", "$(inherited)", "${inherited}")})
    # Resolve simple setting references without invoking Xcode's dependency resolver.
    def expanded(value):
        value = str(value)
        for _ in range(10):
            new = re.sub(r"\$\(([^)]+)\)|\$\{([^}]+)\}",
                         lambda match: str(inherited.get(match[1] or match[2], match[0])), value)
            if new == value:
                return new
            value = new
        return value
    return {key: expanded(value) for key, value in inherited.items()}


def valid_bundle(bundle):
    if not re.fullmatch(r"[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+", bundle):
        raise SigningError(f"Bundle ID 必须是明确的反向域名，不能含变量或通配符：{bundle}")
    return bundle


def validate_bundles(bundles):
    for bundle in bundles.values():
        valid_bundle(bundle)
    if len(set(bundles.values())) != len(bundles):
        raise SigningError("两个版本不能使用相同的 Bundle ID，否则后安装的版本会覆盖另一个版本。")


def spec_team(variant):
    text = (ROOT / variant / "project.yml").read_text(encoding="utf-8")
    value = re.search(r"^\s*DEVELOPMENT_TEAM:\s*([^\s#]+)", text, re.MULTILINE)
    return value.group(1).strip("\"'") if value else None


def spec_bundle(variant):
    text = (ROOT / variant / "project.yml").read_text(encoding="utf-8")
    value = re.search(r"^\s*PRODUCT_BUNDLE_IDENTIFIER:\s*([^\s#]+)", text, re.MULTILINE)
    bundle = value.group(1).strip("\"'") if value else VARIANTS[variant]["bundle"]
    if not re.fullmatch(r"[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+", bundle):
        raise SigningError(f"{variant}/project.yml 的 Bundle ID 需要在命令行使用 --bundle-{variant} 明确指定。")
    return bundle


def devices():
    rows = json.loads(run(["xcrun", "xcdevice", "list"], capture=True))
    candidates = []
    for row in rows:
        if (row.get("simulator") or row.get("platform") != "com.apple.platform.iphoneos"
                or row.get("available") is False or row.get("error")):
            continue
        version = str(row.get("operatingSystemVersion", ""))
        major = re.match(r"\d+", version)
        if not major:
            continue
        candidates.append({"id": row["identifier"], "name": row.get("name", "iPhone/iPad"),
                           "major": int(major.group()), "version": version})
    return candidates


def choose_device(candidates, variant, requested):
    minimum = VARIANTS[variant]["minimum"]
    compatible = [item for item in candidates if item["major"] >= minimum]
    if requested:
        chosen = [item for item in candidates if item["id"] == requested]
        if not chosen:
            raise SigningError(f"未找到 {variant} 指定的设备 {requested}。请使用上面列出的 UDID。")
        if chosen[0]["major"] < minimum:
            raise SigningError(f"{variant} 要求 iOS {minimum}+，设备为 {chosen[0]['version']}。"
                               "iOS 15/16 设备请使用 --variant ios15。")
        return chosen[0]
    if len(compatible) == 1:
        return compatible[0]
    if not compatible:
        raise SigningError(f"没有兼容 {variant}（iOS {minimum}+）的可用真机。"
                           "请连接并解锁设备；iOS 15/16 设备使用 --variant ios15。")
    raise SigningError(f"{variant} 可用设备不止一台，请追加 --device-{variant} '设备UDID'，"
                       "或 --device '设备UDID' 为两个版本指定同一设备。")


def installer_command(device, app):
    if device["major"] >= 17:
        return ["xcrun", "devicectl", "device", "install", "app", "--device", device["id"], str(app)]
    return ["ios-deploy", "--id", device["id"], "--bundle", str(app)]


def signature_report(app, bundle, device, previous):
    info = plistlib.loads((app / "Info.plist").read_bytes())
    if info.get("CFBundleIdentifier") != bundle:
        raise SigningError(f"构建结果标识不匹配：{info.get('CFBundleIdentifier')}，期望 {bundle}。")
    embedded = profile(app / "embedded.mobileprovision")
    app_id = embedded.get("Entitlements", {}).get("application-identifier", "")
    if "." not in app_id or app_id.split(".", 1)[1] != bundle:
        raise SigningError(f"构建结果描述文件标识不匹配：{app_id}。")
    expiration = embedded.get("ExpirationDate")
    if not isinstance(expiration, dt.datetime):
        raise SigningError("构建结果缺少签名到期时间，未安装。")
    expiration = expiration.replace(tzinfo=dt.timezone.utc)
    remaining = expiration - dt.datetime.now(dt.timezone.utc)
    if remaining.total_seconds() <= 0:
        raise SigningError("构建结果签名已经过期，未安装。")
    provisioned = embedded.get("ProvisionedDevices", [])
    if provisioned and device["id"] not in provisioned:
        raise SigningError("构建结果描述文件不包含所选设备，未安装。")
    same_device = [entry for entry in previous if entry["app_id"] == app_id
                   and (not entry["devices"] or device["id"] in entry["devices"])]
    old_expiries = [dt.datetime.fromisoformat(entry["expiry_utc"]).replace(tzinfo=dt.timezone.utc)
                    for entry in same_device if entry.get("expiry_utc")]
    extended = None if not old_expiries else expiration > max(old_expiries)
    seconds = int(remaining.total_seconds())
    return {"expiry": timestamp(expiration), "remaining": f"{seconds // 86400} 天 {(seconds % 86400) // 3600} 小时",
            "uuid": embedded.get("UUID", "未知"), "extended": extended}


def renew(variants, args, home):
    needed = ["xcodebuild", "xcrun", "xcodegen", "codesign"] + (["pod"] if "ios" in variants else [])
    for command in needed:
        if not shutil.which(command):
            raise SigningError(f"缺少 {command}。请安装 Xcode、XcodeGen；完整版另需 CocoaPods。")
    candidates = devices()
    for device in candidates:
        print(f"可用真机：{device['name']}  iOS {device['version']}  UDID={device['id']}")
    plans = {}
    for variant in variants:
        device = choose_device(candidates, variant, getattr(args, "device_" + variant) or args.device)
        if device["major"] < 17 and not shutil.which("ios-deploy"):
            raise SigningError("向 iOS 15/16 真机安装需要 ios-deploy，请先运行 brew install ios-deploy。")
        old_settings = project_settings(variant)
        plans[variant] = {"device": device,
                         "team": getattr(args, "team_" + variant) or args.team or old_settings.get("DEVELOPMENT_TEAM") or spec_team(variant),
                         "bundle": getattr(args, "bundle_" + variant) or old_settings.get("PRODUCT_BUNDLE_IDENTIFIER") or spec_bundle(variant)}
    validate_bundles({variant: plans[variant]["bundle"] for variant in variants})
    for variant, plan in plans.items():
        if not plan["team"] or not re.fullmatch(r"[A-Za-z0-9]+", plan["team"]):
            raise SigningError(f"{variant} 尚未选择明确的开发团队。可追加 --team '你的TeamID'，"
                               f"或先在 {VARIANTS[variant]['name']} 的 Signing & Capabilities 选择 Team。")
    # Generate both projects before moving any cached profile. Do not lose existing Team/App IDs.
    for variant in variants:
        print(f"\n准备 {variant} 工程…", flush=True)
        environment = dict(os.environ)
        # Only explicit overrides should replace every configuration. Existing Debug
        # and Release identities are independently preserved by setup's overlay.
        for key, value in {
            "NICEVIDEOS_SIGNING_BUNDLE": getattr(args, "bundle_" + variant),
            "NICEVIDEOS_SIGNING_TEAM": getattr(args, "team_" + variant) or args.team,
        }.items():
            if value:
                environment[key] = value
            else:
                environment.pop(key, None)
        run(["bash", str(ROOT / variant / "setup.sh")], env=environment)
    bundles = {variant: plans[variant]["bundle"] for variant in variants}
    backup, previous = reset_profiles(home, bundles)
    reports = []
    # Separate fresh build directories prevent reuse of an old embedded provisioning profile.
    with tempfile.TemporaryDirectory(prefix="NiceVideos-Renew-") as build_root:
        for variant in variants:
            plan = plans[variant]
            name = VARIANTS[variant]["name"]
            derived = Path(build_root) / variant
            project = (["-workspace", str(ROOT / variant / (name + ".xcworkspace"))]
                       if variant == "ios" else ["-project", str(ROOT / variant / (name + ".xcodeproj"))])
            print(f"\n构建并续签 {name} → {plan['device']['name']} ({plan['bundle']})…", flush=True)
            command = ["xcodebuild", *project, "-scheme", name, "-configuration", "Debug",
                       "-destination", "id=" + plan["device"]["id"], "-derivedDataPath", str(derived),
                       "-allowProvisioningUpdates", "-allowProvisioningDeviceRegistration",
                       "DEVELOPMENT_TEAM=" + plan["team"], "PRODUCT_BUNDLE_IDENTIFIER=" + plan["bundle"],
                       "CODE_SIGN_STYLE=Automatic", "CODE_SIGN_IDENTITY=Apple Development",
                       "PROVISIONING_PROFILE_SPECIFIER=", "PROVISIONING_PROFILE=",
                       "CODE_SIGNING_ALLOWED=YES", "build"]
            try:
                run(command)
                app = derived / "Build/Products/Debug-iphoneos" / (name + ".app")
                run(["codesign", "--verify", "--deep", "--strict", str(app)])
                report = signature_report(app, plan["bundle"], plan["device"], previous)
                run(installer_command(plan["device"], app))
                reports.append((variant, report))
                print(f"{name} 覆盖安装完成。实际到期：{report['expiry']}，剩余约 {report['remaining']}。", flush=True)
                # Installation is already successful. Save its evidence before the
                # temporary build disappears, without turning a receipt failure
                # into a failed installation or overwriting another device's record.
                try:
                    from signing_receipt import record_install
                    receipt = record_install("nice-" + variant, app, plan["device"]["id"],
                                             expected_bundle_id=plan["bundle"])
                    print(f"统一到期检查记录：{receipt}", flush=True)
                except Exception as error:
                    print(f"警告：{name} 已安装成功，但签名到期记录保存失败：{error}\n"
                          "本次未更新统一检查记录；保留的旧记录可能不代表本次安装。",
                          file=sys.stderr, flush=True)
                if report["extended"] is False:
                    print("注意：本次描述文件到期时间未延长，Apple/Xcode 仍返回相同或更早的到期时间。", flush=True)
            except (SigningError, OSError, ValueError, KeyError):
                if reports:
                    print("已完成的版本：" + "、".join(item[0] for item in reports), file=sys.stderr)
                if backup:
                    print(f"旧描述文件备份仍在：{backup}\n恢复缓存：sh refresh.sh --restore '{backup}'", file=sys.stderr)
                raise
    print("\n有效期以各版本本次签名包的 embedded.mobileprovision 为准；缓存重置不保证延长为七天。")
    for variant, report in reports:
        state = "未延长" if report["extended"] is False else ("已延长" if report["extended"] else "无旧文件可比较")
        print(f"{variant}: 到期 {report['expiry']}；剩余约 {report['remaining']}；{state}；UUID={report['uuid']}")


def parser():
    result = argparse.ArgumentParser(description="NiceVideos 双版本签名：默认备份/重置两个版本的本地描述文件缓存。")
    result.add_argument("--variant", choices=["all", "ios", "ios15"], default="all", help="要处理的版本，默认 all")
    action = result.add_mutually_exclusive_group()
    action.add_argument("--renew", action="store_true", help="重置后自动重新构建、签名并覆盖安装")
    action.add_argument("--restore", type=Path, metavar="备份目录", help="恢复备份；不覆盖已存在的描述文件")
    action.add_argument("--dry-run", action="store_true", help="只列出待移走的描述文件")
    result.add_argument("--device", default=os.getenv("DEVICE"), help="两个版本共用的真机 UDID（也可用 DEVICE）")
    result.add_argument("--team", default=os.getenv("DEVELOPMENT_TEAM") or os.getenv("TEAM"), help="开发团队 ID；默认读取原工程")
    for variant in VARIANTS:
        result.add_argument("--device-" + variant, default=os.getenv("DEVICE_" + variant.upper()), help=variant + " 的真机 UDID")
        result.add_argument("--team-" + variant, default=os.getenv("TEAM_" + variant.upper()), help=variant + " 的开发团队 ID")
        result.add_argument("--bundle-" + variant, default=os.getenv("BUNDLE_" + variant.upper()), help=variant + " 的自定义 Bundle ID")
    return result


def main():
    args = parser().parse_args()
    if sys.platform != "darwin":
        raise SigningError("此脚本仅适用于 macOS，请在安装 Xcode 的 Mac 上运行。")
    if subprocess.run(["pgrep", "-x", "Xcode"], stdout=subprocess.DEVNULL).returncode == 0:
        raise SigningError("请先按 Command + Q 完全退出 Xcode，再运行。")
    os.umask(0o077)
    home = Path.home()
    if args.restore:
        restore_profiles(args.restore, home)
        return
    variants = list(VARIANTS) if args.variant == "all" else [args.variant]
    if args.renew:
        renew(variants, args, home)
        return
    bundles = {}
    for variant in variants:
        override = getattr(args, "bundle_" + variant)
        # Existing generated projects may contain a custom bundle ID selected in Xcode.
        settings = project_settings(variant) if not override else {}
        bundles[variant] = override or settings.get("PRODUCT_BUNDLE_IDENTIFIER") or spec_bundle(variant)
    validate_bundles(bundles)
    reset_profiles(home, bundles, dry_run=args.dry_run)
    if not args.dry_run:
        print("\n已完成缓存重置，尚未重新签名或安装。")
        for variant in variants:
            print(f"{variant}: 运行 bash open-{variant}.command，在 Xcode 选择原 Team 和真机后按 ⌘R。")
        print(f"自动构建/覆盖安装：sh refresh.sh --variant {args.variant} --renew")
        print("有效期以新签名包的实际描述文件为准，缓存重置不保证获得新的七天有效期。")


if __name__ == "__main__":
    try:
        main()
    except (SigningError, OSError, ValueError, KeyError) as error:
        print(f"错误：{error}", file=sys.stderr)
        sys.exit(1)
