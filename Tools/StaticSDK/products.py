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

"""Bind tested executables to an exact checkout and compare their signed copies."""

import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

from sdk import HERE, ROOT, LOCK, read, sha

HELPER = "container-semantic-helper"
RECEIPT = "tested.json"


def receipt(directory, products):
    commit = read("git", "-C", ROOT, "rev-parse", "HEAD")
    if os.environ.get("GITHUB_SHA", commit) != commit:
        raise ValueError("checkout differs from workflow commit")
    return dict(commit=commit, sdk=sha(LOCK), components=sha(HERE / "components.lock.json"),
                binaries={name: sha(directory / name) for name in products})


def check(directory, products):
    expected = json.loads((directory / RECEIPT).read_text())
    if expected != receipt(directory, products):
        raise ValueError("tested binaries, checkout or dependencies changed")


def snapshot(source, destination, products):
    destination.mkdir(parents=True, exist_ok=False)
    for name in products:
        parent = ROOT / ".build" / HELPER if name == HELPER else source
        shutil.copy2(parent / name, destination / name)
    data = receipt(destination, products)
    (destination / RECEIPT).write_text(json.dumps(data, indent=2) + "\n")
    version = read(destination / "container", "--version")
    if f"commit: {data['commit'][:7]}" not in version or "build: release" not in version:
        raise ValueError(f"incorrect build provenance: {version}")
    print(version)
    subprocess.run([destination / "container", "--help"], check=True, stdout=subprocess.DEVNULL)


def payload(binary, scratch):
    # Signing changes the size of __LINKEDIT, even after removing the signature.
    # Give both disposable copies the same ad hoc signature before comparison.
    path = scratch / "copy"
    shutil.copy2(binary, path)
    subprocess.run(["codesign", "--remove-signature", path], check=True)
    subprocess.run(["codesign", "--sign", "-", "--timestamp=none", "--identifier", "compare", path], check=True)
    return sha(path)


def compare(directory, stage, products):
    check(directory, products)
    with tempfile.TemporaryDirectory() as temp:
        for name in products:
            installed = {"container-build": "build", "container-builder": "builder"}.get(name, name)
            matches = [p for p in stage.rglob(installed) if p.is_file() and not p.is_symlink()]
            if len(matches) != 1:
                raise ValueError(f"expected one staged {installed}")
            binary = matches[0]
            subprocess.run(["codesign", "--verify", "--strict", binary], check=True)
            if payload(directory / name, Path(temp)) != payload(binary, Path(temp)):
                raise ValueError(f"signing changed the payload of {name}")
            print(f"Verified signed payload: {name}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode", choices=["snapshot", "check", "compare"])
    parser.add_argument("directory", type=Path)
    parser.add_argument("products", nargs="+")
    parser.add_argument("--stage", type=Path)
    parser.add_argument("--source", type=Path)
    args = parser.parse_args()
    products = [*args.products, HELPER]
    if args.mode == "snapshot":
        snapshot(args.source, args.directory, products)
    elif args.mode == "compare":
        compare(args.directory, args.stage, products)
    else:
        check(args.directory, products)


if __name__ == "__main__":
    main()
