#!/usr/bin/env python3
"""Preserve local iOS 15 signing settings when XcodeGen rebuilds its project."""
import argparse
import datetime
import json
import os
from pathlib import Path
import shutil
import subprocess
import uuid

ROOT = Path(__file__).resolve().parents[1] / "ios15"
PROJECT = "NiceVideos15.xcodeproj"
SIGNING_KEYS = {"PRODUCT_BUNDLE_IDENTIFIER", "DEVELOPMENT_TEAM", "CODE_SIGN_STYLE",
                "CODE_SIGN_IDENTITY", "PROVISIONING_PROFILE_SPECIFIER", "PROVISIONING_PROFILE",
                "CODE_SIGN_ENTITLEMENTS"}


def configurations(project, owner):
    objects = project["objects"]
    identifiers = objects[owner["buildConfigurationList"]]["buildConfigurations"]
    return {objects[key]["name"]: objects[key].get("buildSettings", {}) for key in identifiers}


def signing_overlay(project):
    objects = project["objects"]
    inherited = configurations(project, objects[project["rootObject"]])
    target = next((item for item in objects.values() if item.get("isa") == "PBXNativeTarget"
                   and item.get("name") == "NiceVideos15"), None)
    if target is None:
        raise ValueError("原工程中缺少 NiceVideos15 target，停止以避免覆盖。")
    values = {}
    for configuration, settings in configurations(project, target).items():
        merged = dict(inherited.get(configuration, {}))
        merged.update({key: value for key, value in settings.items()
                       if value not in (None, "", "$(inherited)", "${inherited}")})
        values[configuration] = {key: value for key, value in merged.items()
                                 if key.split("[", 1)[0] in SIGNING_KEYS
                                 and value not in (None, "", "$(inherited)", "${inherited}")}
    return {"settings": {"configs": values}}


def prepare(root, output):
    root = root.resolve()
    if output.resolve().parent != root:
        raise ValueError("临时 spec 必须放在 ios15 目录中。")
    spec = {"include": ["project.yml"]}
    project = root / PROJECT
    if project.exists():
        result = subprocess.run(["/usr/bin/plutil", "-convert", "json", "-o", "-",
                                 str(project / "project.pbxproj")], capture_output=True, text=True, check=True)
        spec["targets"] = {"NiceVideos15": signing_overlay(json.loads(result.stdout))}
        stamp = datetime.datetime.now(datetime.timezone.utc).strftime("%Y%m%dT%H%M%SZ")
        backup = root / ".project-backups" / (stamp + "-" + uuid.uuid4().hex[:8])
        shutil.copytree(project, backup / PROJECT)
        print("原 iOS 15 工程已备份：" + str(backup))
    overrides = {key: value for key, value in {
        "DEVELOPMENT_TEAM": os.getenv("NICEVIDEOS_SIGNING_TEAM"),
        "PRODUCT_BUNDLE_IDENTIFIER": os.getenv("NICEVIDEOS_SIGNING_BUNDLE"),
    }.items() if value}
    if overrides:
        settings = spec.setdefault("targets", {}).setdefault("NiceVideos15", {}).setdefault("settings", {})
        settings.setdefault("base", {}).update(overrides)
        for values in settings.get("configs", {}).values():
            values.update(overrides)
    output.write_text(json.dumps(spec, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=["prepare"])
    parser.add_argument("--output", required=True, type=Path)
    args = parser.parse_args()
    try:
        prepare(ROOT, args.output)
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError) as error:
        parser.exit(1, f"无法保留原 iOS 15 签名配置：{error}\n")
