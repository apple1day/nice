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
import signal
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


def run(command, *, capture=False, cwd=None, env=None, log_path=None):
    try:
        if log_path is not None:
            if capture:
                raise SigningError("内部错误：日志模式不能同时捕获命令输出。")
            with Path(log_path).open("w", encoding="utf-8") as log:
                log.write("$ " + " ".join(map(str, command)) + "\n")
                log.flush()
                process = subprocess.Popen(command, cwd=cwd, env=env,
                                           stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                           text=True, encoding="utf-8", errors="replace",
                                           start_new_session=True)
                try:
                    for line in process.stdout:
                        print(line, end="", flush=True)
                        log.write(line)
                        log.flush()
                    status = process.wait()
                    if status:
                        raise subprocess.CalledProcessError(status, command)
                except BaseException:
                    # Stop the build/install process before recovering its profiles.
                    # Xcode may have subprocesses, so terminate the whole session.
                    try:
                        os.killpg(process.pid, signal.SIGTERM)
                    except ProcessLookupError:
                        pass
                    try:
                        process.wait(timeout=5)
                    except subprocess.TimeoutExpired:
                        pass
                    finally:
                        # A group leader may exit before its descendants.
                        try:
                            os.killpg(process.pid, signal.SIGKILL)
                        except ProcessLookupError:
                            pass
                        process.wait()
                    raise
                finally:
                    process.stdout.close()
            return None
        result = subprocess.run(command, cwd=cwd, env=env, check=True,
                                stdout=subprocess.PIPE if capture else None,
                                stderr=subprocess.PIPE if capture else None,
                                timeout=30 if capture else None)
        return result.stdout if capture else None
    except (OSError, subprocess.CalledProcessError, subprocess.TimeoutExpired) as error:
        detail = getattr(error, "stderr", b"") or b""
        location = f"\n完整日志：{log_path}" if log_path is not None else ""
        raise SigningError(f"执行失败：{' '.join(map(str, command))}\n"
                           f"{detail.decode(errors='replace').strip() or error}{location}") from error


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
    return utc_date(value).astimezone().strftime("%Y-%m-%d %H:%M:%S %Z")


def utc_date(value):
    return (value.replace(tzinfo=dt.timezone.utc) if value.tzinfo is None
            else value.astimezone(dt.timezone.utc))


def backup_directory(home):
    desktop = home / "Desktop"
    desktop.mkdir(parents=True, exist_ok=True)
    return Path(tempfile.mkdtemp(prefix="NiceVideos-Profiles-" +
                                dt.datetime.now().strftime("%Y%m%d-%H%M%S-"), dir=desktop))


def write_manifest(backup, entries):
    temporary = backup / "manifest.json.tmp"
    with temporary.open("w", encoding="utf-8") as output:
        output.write(json.dumps({"version": 1, "entries": entries}, ensure_ascii=False,
                                indent=2) + "\n")
        output.flush()
        os.fsync(output.fileno())
    temporary.replace(backup / "manifest.json")


def reset_profiles(home, bundles, *, decode=profile, dry_run=False, teams=None, backup=None):
    """Back up selected explicit IDs before removal, recovering any partial failure."""
    entries = []
    skipped = 0
    try:
        if backup is not None and not dry_run:
            write_manifest(backup, entries)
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
                team_ids = info.get("TeamIdentifier", [])
                if not variant or (teams is not None and teams.get(variant) not in team_ids):
                    continue
                entry = {"source": str(source), "variant": variant, "app_id": app_id,
                         "uuid": info.get("UUID"), "expiry": timestamp(info.get("ExpirationDate")),
                         "expiry_utc": (utc_date(info["ExpirationDate"]).isoformat()
                                        if isinstance(info.get("ExpirationDate"), dt.datetime) else None),
                         "devices": info.get("ProvisionedDevices", []), "team_ids": team_ids,
                         "provisions_all_devices": info.get("ProvisionsAllDevices") is True,
                         "remove_requested": not dry_run}
                if dry_run:
                    print(f"[预览] {variant}: {app_id}，到期 {entry['expiry']}\n  {source}")
                    entries.append(entry)
                    continue
                if backup is None:
                    backup = backup_directory(home)
                    print(f"本次备份位置：{backup}", flush=True)
                    write_manifest(backup, entries)
                destination = backup / str(len(entries) + 1)
                destination.mkdir(mode=0o700)
                entry["backup"] = str(destination.relative_to(backup) / source.name)
                (destination / "original-path.txt").write_text(str(source) + "\n", encoding="utf-8")
                # A complete copy and recovery journal must both exist before the
                # original is removed. Failed copies never affect the original.
                temporary = destination / (source.name + ".tmp")
                try:
                    shutil.copy2(str(source), str(temporary))
                    with temporary.open("rb") as saved:
                        os.fsync(saved.fileno())
                    temporary.replace(backup / entry["backup"])
                finally:
                    temporary.unlink(missing_ok=True)
                entries.append(entry)
                write_manifest(backup, entries)
                source.unlink()
                print(f"已备份并移走 [{variant}]：{app_id}\n旧到期时间：{entry['expiry']}", flush=True)
        action = "将匹配" if dry_run else "共移走"
        for variant in bundles:
            print(f"{variant}: {action} {sum(item['variant'] == variant for item in entries)} 份描述文件。")
        if skipped:
            print(f"另有 {skipped} 份无法解码的描述文件，已跳过。")
        if backup:
            print(f"需要恢复时：sh refresh.sh --restore '{backup}'")
        return backup, entries
    except BaseException as error:
        if backup is not None and (backup / "manifest.json").is_file():
            print("缓存处理未完成，恢复本次已移走的描述文件。", file=sys.stderr)
            try:
                restore_profiles(backup, home)
            except (SigningError, OSError, ValueError, KeyError) as recovery_error:
                print(f"自动恢复未全部完成：{recovery_error}\n备份保留在：{backup}", file=sys.stderr)
        if isinstance(error, OSError):
            raise SigningError(f"备份/移走描述文件失败：{error}\n备份保留在：{backup}") from error
        raise


def restore_profiles(backup, home, *, variants=None):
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
                or destination.suffix != ".mobileprovision"):
            raise SigningError("备份清单含非预期路径，停止恢复。")
        if variants is None or entry.get("variant") in variants:
            pairs.append((source, destination))
    errors = []
    for source, destination in pairs:
        if destination.exists() or destination.is_symlink():
            print(f"保留当前文件，未覆盖：{destination}", file=sys.stderr)
            continue
        temporary = None
        try:
            if not source.is_file():
                raise SigningError(f"原文件和备份均不存在，无法恢复：{destination}；备份路径：{source}")
            destination.parent.mkdir(parents=True, exist_ok=True)
            # Copy completely first, then publish atomically without overwriting.
            with tempfile.NamedTemporaryFile(dir=destination.parent, prefix=".nice-restore-", delete=False) as output:
                temporary = Path(output.name)
                with source.open("rb") as original:
                    shutil.copyfileobj(original, output)
                output.flush()
                os.fsync(output.fileno())
            os.link(temporary, destination)
        except FileExistsError:
            print(f"保留当前文件，未覆盖：{destination}", file=sys.stderr)
            continue
        except (SigningError, OSError) as error:
            errors.append(error)
            print(f"恢复失败：{error}", file=sys.stderr)
            continue
        finally:
            if temporary is not None:
                temporary.unlink(missing_ok=True)
        restored += 1
    print(f"已恢复 {restored} 份描述文件；原备份继续保留在 {backup}。", file=sys.stderr)
    if errors:
        raise errors[0]
    return restored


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


def signature_report(app, bundle, device, previous, expected_team=None):
    info = plistlib.loads((app / "Info.plist").read_bytes())
    if info.get("CFBundleIdentifier") != bundle:
        raise SigningError(f"构建结果标识不匹配：{info.get('CFBundleIdentifier')}，期望 {bundle}。")
    embedded = profile(app / "embedded.mobileprovision")
    app_id = embedded.get("Entitlements", {}).get("application-identifier", "")
    if "." not in app_id or app_id.split(".", 1)[1] != bundle:
        raise SigningError(f"构建结果描述文件标识不匹配：{app_id}。")
    team_ids = embedded.get("TeamIdentifier", [])
    if expected_team is not None and expected_team not in team_ids:
        raise SigningError(f"构建结果描述文件 Team 不匹配：{team_ids}，期望 {expected_team}，未安装。")
    expiration = embedded.get("ExpirationDate")
    if not isinstance(expiration, dt.datetime):
        raise SigningError("构建结果缺少签名到期时间，未安装。")
    expiration = utc_date(expiration)
    remaining = expiration - dt.datetime.now(dt.timezone.utc)
    if remaining.total_seconds() <= 0:
        raise SigningError("构建结果签名已经过期，未安装。")
    provisioned = embedded.get("ProvisionedDevices", [])
    selected = device["id"].lower()
    if (selected not in {str(item).lower() for item in provisioned}
            and embedded.get("ProvisionsAllDevices") is not True):
        raise SigningError("构建结果描述文件不包含所选设备，未安装。")
    same_device = [entry for entry in previous
                   if str(entry.get("app_id", "")).partition(".")[2] == bundle
                   and (expected_team is None or expected_team in entry.get("team_ids", []))
                   and (selected in {str(item).lower() for item in entry.get("devices", [])}
                        or entry.get("provisions_all_devices") is True)]
    old_expiries = [utc_date(dt.datetime.fromisoformat(entry["expiry_utc"]))
                    for entry in same_device if entry.get("expiry_utc")]
    extended = None if not old_expiries else expiration > max(old_expiries)
    seconds = int(remaining.total_seconds())
    return {"expiry": timestamp(expiration), "remaining": f"{seconds // 86400} 天 {(seconds % 86400) // 3600} 小时",
            "uuid": embedded.get("UUID", "未知"), "extended": extended,
            "creation": timestamp(embedded.get("CreationDate")),
            "team": expected_team or ",".join(team_ids) or "未知"}


def renew(variants, args, home):
    print("\n[1/5] 检查真机与工程签名配置", flush=True)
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
        print(f"目标设备 [{variant}]：{plan['device']['name']} ({plan['device']['id']})\n"
              f"构建目标：{VARIANTS[variant]['name']}\nBundle ID：{plan['bundle']}\nTeam：{plan['team']}")
    log_root = backup_directory(home)
    print(f"备份及日志：{log_root}", flush=True)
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
        run(["bash", str(ROOT / variant / "setup.sh")], env=environment,
            log_path=log_root / (variant + "-setup.log"))
    bundles = {variant: plans[variant]["bundle"] for variant in variants}
    print("\n[2/5] 备份并移走当前 Team 下所选版本的专用描述文件", flush=True)
    print("保留其他 Team、其他版本及共享通配描述文件。", flush=True)
    backup = log_root
    reports = []
    pending = set(variants)
    # Separate fresh build directories prevent reuse of an old embedded provisioning profile.
    try:
        backup, previous = reset_profiles(home, bundles,
                                          teams={variant: plans[variant]["team"] for variant in variants},
                                          backup=log_root)
        with tempfile.TemporaryDirectory(prefix="NiceVideos-Renew-") as build_root:
            for variant in variants:
                plan = plans[variant]
                name = VARIANTS[variant]["name"]
                derived = Path(build_root) / variant
                project = (["-workspace", str(ROOT / variant / (name + ".xcworkspace"))]
                           if variant == "ios" else ["-project", str(ROOT / variant / (name + ".xcodeproj"))])
                print(f"\n[3/5] 联网请求签名并重新编译 {name}", flush=True)
                command = ["xcodebuild", *project, "-scheme", name, "-configuration", "Debug",
                           "-destination", "id=" + plan["device"]["id"], "-derivedDataPath", str(derived),
                           "-allowProvisioningUpdates", "-allowProvisioningDeviceRegistration",
                           "DEVELOPMENT_TEAM=" + plan["team"], "PRODUCT_BUNDLE_IDENTIFIER=" + plan["bundle"],
                           "CODE_SIGN_STYLE=Automatic", "CODE_SIGN_IDENTITY=Apple Development",
                           "PROVISIONING_PROFILE_SPECIFIER=", "PROVISIONING_PROFILE=",
                           "CODE_SIGNING_ALLOWED=YES", "-quiet", "clean", "build"]
                run(command, log_path=log_root / (variant + "-build.log"))
                app = derived / "Build/Products/Debug-iphoneos" / (name + ".app")
                print(f"\n[4/5] 验证 {name} 实际签名与嵌入描述文件", flush=True)
                verify_log = log_root / (variant + "-verify.log")
                run(["codesign", "--verify", "--deep", "--strict", str(app)], log_path=verify_log)
                report = signature_report(app, plan["bundle"], plan["device"], previous,
                                          expected_team=plan["team"])
                details = (f"签名组件：{plan['bundle']}\n描述文件 UUID：{report['uuid']}\n"
                           f"创建时间：{report.get('creation', '未知')}\n到期时间：{report['expiry']}\n")
                print(details, flush=True)
                with verify_log.open("a", encoding="utf-8") as output:
                    output.write(details)
                print(f"\n[5/5] 覆盖安装 {name} 到 {plan['device']['name']}", flush=True)
                run(installer_command(plan["device"], app), log_path=log_root / (variant + "-install.log"))
                # Installation owns the newly generated profiles even when Apple
                # returned the same expiry. Never roll back a completed variant.
                pending.remove(variant)
                reports.append((variant, report))
                print(f"{name} 覆盖安装完成。实际到期：{report['expiry']}，剩余约 {report['remaining']}。", flush=True)
                if report["extended"] is False:
                    print("注意：本次描述文件到期时间未延长，Apple/Xcode 仍返回相同或更早的到期时间。", flush=True)
    except BaseException:
        if reports:
            print("已完成的版本：" + "、".join(item[0] for item in reports), file=sys.stderr)
        if backup and pending:
            print("安装尚未完成，恢复未完成版本的旧描述文件。", file=sys.stderr)
            try:
                restore_profiles(backup, home, variants=pending)
            except (SigningError, OSError, ValueError, KeyError) as recovery_error:
                print(f"自动恢复未全部完成：{recovery_error}\n请检查备份清单：{backup / 'manifest.json'}", file=sys.stderr)
        print(f"备份及完整日志：{log_root}", file=sys.stderr)
        raise
    print("\n有效期以各版本本次签名包的 embedded.mobileprovision 为准；缓存重置不保证延长为七天。")
    for variant, report in reports:
        state = "未延长" if report["extended"] is False else ("已延长" if report["extended"] else "无旧文件可比较")
        print(f"{variant}: 到期 {report['expiry']}；剩余约 {report['remaining']}；{state}；UUID={report['uuid']}")
    print(f"备份及完整日志：{log_root}")


def parser():
    result = argparse.ArgumentParser(description="NiceVideos 双版本签名：默认备份/重置两个版本的本地描述文件缓存。")
    result.add_argument("--variant", choices=["all", "ios", "ios15"], default="all", help="要处理的版本，默认 all")
    action = result.add_mutually_exclusive_group()
    action.add_argument("--renew", "--force-renew", dest="renew", action="store_true",
                        help="先备份并移走专用缓存，再重新构建、签名并覆盖安装；两个选项等价")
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
    def interrupted(signum, _frame):
        # Do not raise SigningError here: profile decoding intentionally catches
        # that exception to skip damaged caches. Interrupts must reach rollback.
        raise KeyboardInterrupt(signum)

    for name in ("SIGINT", "SIGTERM", "SIGHUP"):
        signal.signal(getattr(signal, name), interrupted)
    try:
        main()
    except KeyboardInterrupt as error:
        signum = error.args[0] if error.args and isinstance(error.args[0], int) else signal.SIGINT
        print("\n操作已中断；已尝试恢复尚未安装版本的描述文件，备份和日志继续保留。", file=sys.stderr)
        sys.exit(128 + signum)
    except (SigningError, OSError, ValueError, KeyError) as error:
        print(f"错误：{error}", file=sys.stderr)
        sys.exit(1)
