#!/usr/bin/env python3
##===----------------------------------------------------------------------===##
## Copyright © 2026 Apple Inc. and the container project authors.
##
## Licensed under the Apache License, Version 2.0 (the "License");
## you may not use this file except in compliance with the License.
## You may obtain a copy of the License at
##
## https://www.apache.org/licenses/LICENSE-2.0
##
## Unless required by applicable law or agreed to in writing, software
## distributed under the License is distributed on an "AS IS" BASIS,
## WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
## See the License for the specific language governing permissions and
## limitations under the License.
##===----------------------------------------------------------------------===##

"""Restore and verify the pinned Container static libraries."""

from __future__ import annotations

import argparse
import fcntl
import hashlib
import json
from pathlib import Path
import re
import shutil
import subprocess
import tarfile
import tempfile

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
LOCK = HERE / "sdk.lock.json"
BASE = "swift-dependencies"
FORKS = ("containerization", "container-engine-api")
LAYERS = (*FORKS, BASE)


def sha(path):
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def read(*args):
    return subprocess.check_output(args, text=True, stderr=subprocess.STDOUT).strip()


def toolchain():
    sdk = Path(read("xcrun", "--sdk", "macosx", "--show-sdk-path"))
    compiler = Path(read("xcrun", "-f", "swiftc"))
    return {
        "xcode": read("xcodebuild", "-version"),
        "swiftc": sha(compiler),
        "sdk": sha(sdk / "SDKSettings.json"),
        "architecture": read("uname", "-m"),
    }


def repository(layer):
    return "stephenlclarke/" + ("container" if layer == BASE else layer)


def fingerprint(value):
    return hashlib.sha256(json.dumps(value, sort_keys=True).encode()).hexdigest()


def dependency_manifest(root):
    """Use the real package declarations, omitting application products and sources."""
    text = (root / "Package.swift").read_text()
    products = sorted(set(re.findall(r'\.product\(name: "[^"]+", package: "[^"]+"\)', text)))
    start = text.index("    dependencies: [\n        .package")
    end = text.index("    targets: [\n        .executableTarget")
    header = text[:text.index("    products: [")] + text[start:end]
    return (header + '    targets: [.executableTarget(name: "StaticInputs", dependencies: ["Yams",\n'
            + ",\n".join(products) + '\n], path: "StaticInputs")])\n')


def declarations(root):
    manifest = dependency_manifest(root)
    return fingerprint(manifest[manifest.index("let containerizationRevision"):])


def validate(lock, root, tools):
    if lock["schema"] != 1 or set(lock["layers"]) != set(LAYERS):
        raise ValueError("invalid SDK layer set")
    if tools != lock["toolchain"]:
        raise ValueError("compiler, architecture or SDK mismatch")
    if sha(root / "Package.resolved") != lock["resolved"] or declarations(root) != lock["declarations"]:
        raise ValueError("dependency pins changed, refresh the SDK first")
    pins = {p["identity"]: p for p in json.loads((root / "Package.resolved").read_text())["pins"]}
    for name in FORKS:
        pin = pins[name]
        if pin["location"] != f"https://github.com/{repository(name)}.git":
            raise ValueError(f"unexpected fork for {name}")
        if lock["layers"][name]["target"] != pin["state"]["revision"]:
            raise ValueError(f"stale SDK for {name}")
    for name, entry in lock["layers"].items():
        if not re.fullmatch("[a-f0-9]{64}", entry["sha256"]):
            raise ValueError("invalid SDK digest")
        if entry["tag"] != f"container-sdk-{name}-{entry['sha256'][:20]}":
            raise ValueError("invalid SDK tag")


def download(name, entry, archive, repo):
    subprocess.run(["gh", "release", "download", entry["tag"], "--repo", repo,
                    "--pattern", f"{name}.tar.gz", "--output", archive], check=True)


def unpack(archive, destination):
    # Permit only regular files. Do not rely on tarfile's version-dependent defaults.
    with tarfile.open(archive, "r:gz") as tar:
        for member in tar:
            path = Path(member.name)
            if not member.isfile() or path.is_absolute() or ".." in path.parts:
                raise ValueError("unsafe SDK archive member")
            output = destination / path
            output.parent.mkdir(parents=True, exist_ok=True)
            with tar.extractfile(member) as source, output.open("xb") as target:
                shutil.copyfileobj(source, target)


def inventory(directory):
    result = {}
    for file in sorted(directory.rglob("*")):
        if file.is_symlink():
            raise ValueError(f"unexpected SDK symlink {file}")
        if file.is_file():
            result[str(file.relative_to(directory))] = sha(file)
    return fingerprint(result)


def restore(name, entry, cache, repo=None):
    repo = repo or repository(name)
    key = entry["sha256"]
    if not re.fullmatch("[a-f0-9]{64}", key):
        raise ValueError("invalid cache key")
    directory = cache / key
    if directory.is_symlink():
        raise ValueError(f"unsafe layer path for {name}")
    if directory.is_dir() and inventory(directory) == entry["inventory"]:
        print(f"Reusing verified {name} {key[:12]}", flush=True)
        return directory
    with tempfile.TemporaryDirectory(dir=cache) as temp:
        staging = Path(temp)
        archive = staging / "archive"
        download(name, entry, archive, repo)
        if sha(archive) != key:
            raise ValueError(f"archive checksum mismatch for {name}")
        contents = staging / "contents"
        contents.mkdir()
        unpack(archive, contents)
        if inventory(contents) != entry["inventory"]:
            raise ValueError(f"incorrect SDK contents for {name}")
        if directory.exists():
            directory.rename(staging / "damaged")
        contents.rename(directory)
        print(f"Restored {repo} {entry['tag']}", flush=True)
    return directory


def link(path, target):
    if path.is_symlink() and path.readlink() == target:
        return
    if path.exists() or path.is_symlink():
        raise ValueError(f"unexpected file at {path}")
    path.symlink_to(target)


def prepare(work, layers):
    work.mkdir(parents=True, exist_ok=True)
    for name in ("Sources", "Tests", "Tools"):
        link(work / name, ROOT / name)
    (work / ".build").mkdir(exist_ok=True)
    link(work / ".build/container-semantic-helper", ROOT / ".build/container-semantic-helper")
    (work / "sdk").mkdir(exist_ok=True)
    for name, directory in layers.items():
        link(work / "sdk" / name, directory)
    # SwiftPM removes Package.resolved from a package with no remote dependencies.
    # Keep the source lock outside SwiftPM's writable workspace.
    link(work / "SDK.resolved", ROOT / "Package.resolved")
    manifest = (ROOT / "Package.swift").read_text().replace('"Package.resolved"', '"SDK.resolved"')
    manifest += (HERE / "Manifest.swift.inc").read_text()
    target = work / "Package.swift"
    if not target.exists() or target.read_text() != manifest:
        target.write_text(manifest)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--cache", type=Path, default=Path.home() / "Library/Caches/ContainerFamily/sdk")
    parser.add_argument("--work", type=Path, required=True)
    parser.add_argument("--check", action="store_true")
    args = parser.parse_args()
    lock = json.loads(LOCK.read_text())
    validate(lock, ROOT, toolchain())
    if args.check:
        return
    cache = args.cache.resolve()
    cache.mkdir(parents=True, exist_ok=True)
    with (cache / "lock").open("a") as stream:
        fcntl.flock(stream, fcntl.LOCK_EX)
        layers = {name: restore(name, lock["layers"][name], cache) for name in LAYERS}
    prepare(args.work.resolve(), layers)


if __name__ == "__main__":
    main()
