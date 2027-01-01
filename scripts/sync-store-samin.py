#!/usr/bin/env python3
"""Sync official and beta releases from upstream store feeds into store-samin.json.

Keeps the private SideStore source up-to-date with upstream Nuvio Enhanced
stable (store.json) and beta (store-beta.json) releases even when custom
Samin builds are pending, skipped, or waiting for a macOS runner.
"""

import argparse
import json
import re
import subprocess
import sys
from pathlib import Path


def parse_args():
    parser = argparse.ArgumentParser(
        description="Sync upstream store.json and store-beta.json releases into store-samin.json"
    )
    parser.add_argument("--official-source", default=Path("store.json"), type=Path)
    parser.add_argument("--beta-source", default=Path("store-beta.json"), type=Path)
    parser.add_argument("--samin-source", default=Path("store-samin.json"), type=Path)
    return parser.parse_args()


def ver_key(v_dict):
    v_str = v_dict.get("version", "0.0.0")
    m = re.match(r"^(\d+)\.(\d+)\.(\d+)(?:-samin(\d+))?$", v_str)
    if m:
        major, minor, patch, samin_rev = m.groups()
        # Stable releases rank above pre-releases; -saminN ranks above matching stable.
        if samin_rev is not None:
            return (int(major), int(minor), int(patch), 2, int(samin_rev))
        return (int(major), int(minor), int(patch), 1, 0)
    m_pre = re.match(r"^(\d+)\.(\d+)\.(\d+)-[A-Za-z]+\.?(\d*)$", v_str)
    if m_pre:
        major, minor, patch, pre_num = m_pre.groups()
        return (int(major), int(minor), int(patch), 0, int(pre_num or 0))
    parts = [int(p) if p.isdigit() else 0 for p in re.split(r"[\.\-]", v_str)]
    return tuple(parts)


def load_store_data(filename: str, fallback_path: Path):
    # Try reading from upstream/enhanced git tree first (most up-to-date)
    for ref in [f"upstream/enhanced:{filename}", f"HEAD:{filename}"]:
        try:
            res = subprocess.run(
                ["git", "show", ref],
                capture_output=True,
                text=True,
                check=True,
                encoding="utf-8",
            )
            data = json.loads(res.stdout)
            if data.get("apps"):
                return data
        except Exception:
            pass

    if fallback_path.is_file():
        with fallback_path.open(encoding="utf-8") as f:
            return json.load(f)

    return None


def main():
    args = parse_args()
    if not args.samin_source.is_file():
        print(f"Error: {args.samin_source} not found", file=sys.stderr)
        return 1

    feed_specs = [
        ("store.json", args.official_source),
        ("store-beta.json", args.beta_source),
    ]
    loaded_feeds = []
    for filename, fallback_path in feed_specs:
        data = load_store_data(filename, fallback_path)
        if data:
            loaded_feeds.append((filename, data))
        else:
            print(f"Warning: Could not load upstream feed {filename}", file=sys.stderr)

    if not loaded_feeds:
        print("Error: Could not load any upstream store data from git or disk", file=sys.stderr)
        return 1

    with args.samin_source.open(encoding="utf-8") as f:
        samin_data = json.load(f)

    samin_app = next((a for a in samin_data.get("apps", []) if a.get("bundleIdentifier") == "com.nuvio.media"), None)
    if not samin_app:
        print("Error: Could not find com.nuvio.media in samin source file", file=sys.stderr)
        return 1

    samin_perms = samin_app.setdefault("appPermissions", {})
    samin_versions = samin_app.setdefault("versions", [])
    existing_ver_strings = {v["version"] for v in samin_versions}
    existing_build_strings = {v.get("buildVersion") for v in samin_versions if "buildVersion" in v}

    added_count = 0
    for filename, feed_data in loaded_feeds:
        feed_app = next((a for a in feed_data.get("apps", []) if a.get("bundleIdentifier") == "com.nuvio.media"), None)
        if not feed_app:
            print(f"Warning: Could not find com.nuvio.media in {filename}", file=sys.stderr)
            continue

        # Sync app permissions / privacy
        feed_perms = feed_app.get("appPermissions", {})
        if "privacy" in feed_perms and isinstance(feed_perms["privacy"], dict):
            samin_privacy = samin_perms.setdefault("privacy", {})
            for k, v in feed_perms["privacy"].items():
                if k not in samin_privacy:
                    samin_privacy[k] = v

        for upstream_ver in feed_app.get("versions", []):
            ver_str = upstream_ver.get("version")
            build_str = upstream_ver.get("buildVersion")
            if ver_str not in existing_ver_strings and build_str not in existing_build_strings:
                samin_versions.append(upstream_ver)
                existing_ver_strings.add(ver_str)
                if build_str:
                    existing_build_strings.add(build_str)
                added_count += 1
                print(f"Added upstream release from {filename}: {ver_str} (build {build_str})")

    # Sort descending by version
    samin_versions.sort(key=ver_key, reverse=True)

    with args.samin_source.open("w", encoding="utf-8", newline="\n") as f:
        json.dump(samin_data, f, ensure_ascii=False, indent=2)
        f.write("\n")

    print(f"Synced {added_count} new upstream releases into {args.samin_source}.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
