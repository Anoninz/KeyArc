"""Capture source identity at build time without changing the release VERSION."""

import argparse
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import plistlib
import re
import subprocess

ROOT = Path(__file__).resolve().parents[1]


def git(*args):
    return subprocess.check_output(
        ["git", "--no-optional-locks", *args], cwd=ROOT, encoding="utf-8"
    ).strip()


def build_info():
    actions = os.environ.get("GITHUB_ACTIONS") == "true"
    channel = os.environ.get("KEYARC_CHANNEL", "ci" if actions else "dev")
    if channel not in {"release", "ci", "dev"}:
        raise ValueError("KEYARC_CHANNEL must be release, ci or dev")
    if (ROOT / ".git").exists():
        commit = git("rev-parse", "HEAD")
        branch = git("branch", "--show-current") or "detached"
        dirty = bool(git("status", "--porcelain", "--untracked-files=normal"))
    else:
        commit, branch, dirty = "", "unknown", False
    if actions:
        # A PR checkout can be a synthetic merge. Keep the actual checkout SHA.
        branch = os.getenv("GITHUB_HEAD_REF") or os.getenv("GITHUB_REF_NAME") or branch
    return dict(channel=channel, branch=branch, commit=commit, dirty=dirty,
                deviceSharing=os.getenv("KEYARC_DEVICE_SHARING") == "1",
                builtAt=datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
                runID=os.getenv("GITHUB_RUN_ID", "") if actions else "")


def package_suffix(info):
    if info["channel"] == "release":
        return ""
    branch = re.sub(r"[^A-Za-z0-9._-]+", "-", info["branch"]).strip("-.")[:64] or "branch"
    if info["channel"] not in {"dev", "ci"} or not re.fullmatch(r"[0-9a-f]*", info["commit"]):
        raise ValueError("Invalid build identity")
    sha = info["commit"][:7] or "unknown"
    dirty = "-dirty" if info["dirty"] else ""
    return f"-{info['channel']}-{branch}-{sha}{dirty}"


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--plist", type=Path)
    args = parser.parse_args()
    info = build_info()
    if args.plist:
        plist = plistlib.loads(args.plist.read_bytes())
        plist["KeyArcBuild"] = info
        plist["KeyArcPackageSuffix"] = package_suffix(info)
        args.plist.write_bytes(plistlib.dumps(plist, sort_keys=False))
    else:
        print(json.dumps(info, separators=(",", ":")))
