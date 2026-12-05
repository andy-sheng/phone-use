#!/usr/bin/env python3
"""Publish the verified archives and signed Sparkle feed in one GitHub release."""
import argparse
import base64
import hashlib
import json
import subprocess
import xml.etree.ElementTree as ET
from pathlib import Path

from importlib.util import module_from_spec, spec_from_file_location

ROOT = Path(__file__).resolve().parents[1]


def api(path, *, method="GET", data=None, optional=False):
    command = ["gh", "api", "--method", method, path]
    if data is not None:
        command += ["--input", "-"]
    result = subprocess.run(command, input=json.dumps(data) if data is not None else None,
                            capture_output=True, text=True)
    if result.returncode:
        if optional and "(HTTP 404)" in result.stderr:
            return None
        raise RuntimeError(result.stderr.strip())
    return json.loads(result.stdout) if result.stdout.strip() else None


def find_release(repository, tag):
    release = api(f"repos/{repository}/releases/tags/{tag}", optional=True)
    if release is not None:
        return release
    # GitHub can return 404 for a draft's tag before that tag has been created.
    # Drafts are visible in the authenticated release list and must be reused.
    page = 1
    while True:
        releases = api(f"repos/{repository}/releases?per_page=100&page={page}")
        matches = [item for item in releases if item["tag_name"] == tag]
        if len(matches) > 1:
            raise ValueError("Multiple drafts share this tag; inspect them before publishing")
        if matches:
            return matches[0]
        if len(releases) < 100:
            return None
        page += 1


def upload_draft_assets(repository, tag, paths, existing):
    assets = {asset["name"]: asset for asset in existing}
    for path in paths:
        with path.open("rb") as stream:
            digest = "sha256:" + hashlib.file_digest(stream, "sha256").hexdigest()
        if assets.get(path.name, {}).get("digest") == digest:
            print(f"Reusing verified draft asset {path.name}", flush=True)
            continue
        print(f"Uploading draft asset {path.name}...", flush=True)
        result = subprocess.run(["gh", "release", "upload", tag, "--repo", repository,
                                 "--clobber", str(path)], capture_output=True, text=True)
        if result.returncode:
            raise RuntimeError(result.stderr.strip())


def publish(output):
    manifest = json.loads((output / "release-manifest.json").read_text())
    repository = manifest["repository"]
    spec = spec_from_file_location("release_helpers", ROOT / "scripts/release.py")
    helpers = module_from_spec(spec)
    spec.loader.exec_module(helpers)
    helpers.valid_repository(repository)
    version = helpers.valid_version(manifest["version"])
    product_id = manifest.get("product", "phone-use")
    if product_id not in helpers.PRODUCTS:
        raise ValueError("Unknown release product")
    product = helpers.PRODUCTS[product_id]
    if manifest["feed"] != product.feed_url(repository):
        raise ValueError("Unexpected update feed for the release product")
    if manifest["notarization"]["status"] != "Accepted":
        raise ValueError("Refusing to publish an unnotarized release")
    repo = api(f"repos/{repository}")
    if repo["private"]:
        raise ValueError("Update downloads require a public release repository")
    tag = f"{product.tag_prefix}{version}"
    stem = f"{product_id}-{version}-arm64"
    expected_names = {"appcast.xml", f"{stem}.zip", f"{stem}.dmg", f"{stem}.html"}
    if set(manifest["artifacts"]) != expected_names:
        raise ValueError("Expected signed feed, release notes, ZIP and DMG")
    artifacts = []
    for name, expected in manifest["artifacts"].items():
        path = output / name
        with path.open("rb") as stream:
            if hashlib.file_digest(stream, "sha256").hexdigest() != expected:
                raise ValueError(f"Artifact checksum mismatch: {name}")
        artifacts += [path, path.with_name(name + ".sha256")]
    artifacts.append(output / "release-manifest.json")
    release = find_release(repository, tag)
    if release is None:
        release = api(f"repos/{repository}/releases", method="POST", data={
            "tag_name": tag, "target_commitish": manifest["source_commit"], "name": f"{product.app_name} {version}",
            "draft": True, "body": ("macOS 15+ · Apple Silicon\n\n已完成 Developer ID 签名和 Apple 公证。"
                                    f"打开 DMG，将 {product.app_name} 拖入 Applications 安装。")})
    if release["draft"]:
        upload_draft_assets(repository, tag, artifacts, release["assets"])
        release = api(f"repos/{repository}/releases/{release['id']}")
    assets = {asset["name"]: asset for asset in release["assets"]}
    for name, expected in manifest["artifacts"].items():
        if name not in assets or assets[name].get("digest") != f"sha256:{expected}":
            raise ValueError("Release asset does not match this build; published releases are never overwritten")
    print("Remote archive checksums verified.", flush=True)
    if release["draft"]:
        api(f"repos/{repository}/releases/{release['id']}", method="PATCH", data={
            "draft": False, "make_latest": "true"})
    print(f"Published https://github.com/{repository}/releases/tag/{tag}")
    print(f"Signed update feed: {manifest['feed']}")


def migrate_legacy_feed(output):
    manifest = json.loads((output / "release-manifest.json").read_text())
    if not manifest.get("migrate_legacy_feed"):
        return
    if manifest["repository"] != "andy-sheng/phone-use" or manifest["notarization"]["status"] != "Accepted":
        raise ValueError("Expected a verified PhoneUse release")
    signed_feed = (output / "appcast.xml").read_bytes()
    if hashlib.sha256(signed_feed).hexdigest() != manifest["artifacts"]["appcast.xml"]:
        raise ValueError("Signed feed does not match the verified release")

    # Old clients only read the root feed. A conditional contents update preserves
    # Automation's subdirectory and permits retry after a partial publish.
    path = "repos/andy-sheng/phone-use-releases/contents/appcast.xml"
    old = api(path + "?ref=gh-pages")
    contents = base64.b64decode(old["content"])
    if contents == signed_feed:
        return
    versions = ET.fromstring(contents).findall(
        "./channel/item/{http://www.andymatuschak.org/xml-namespaces/sparkle}version")
    if any(int(version.text) >= manifest["build"] for version in versions):
        raise ValueError("Refusing to overwrite a newer or conflicting legacy feed")
    api(path, method="PUT", data={
        "message": f"Move PhoneUse updates to the source repository ({manifest['version']})",
        "branch": "gh-pages", "sha": old["sha"], "content": base64.b64encode(signed_feed).decode("ascii"),
    })


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, default=ROOT / "dist")
    parser.add_argument("--migrate-legacy-feed", action="store_true", help="bridge existing installs after publishing")
    args = parser.parse_args()
    try:
        if args.migrate_legacy_feed:
            migrate_legacy_feed(args.output)
        else:
            publish(args.output)
    except (ValueError, RuntimeError) as error:
        raise SystemExit(str(error))
