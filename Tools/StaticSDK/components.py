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

"""Pin independent helper and Linux inputs to the files used to produce them."""

import argparse
import json
from pathlib import Path
import re
import shutil
import subprocess
import tarfile
import tempfile

from sdk import HERE, ROOT, fingerprint, inventory, read, restore, sha

LOCK = HERE / "components.lock.json"
REPO = "stephenlclarke/container"
# Component, source paths, destination, executable or OCI archive.
COMPONENTS = {
    "generators": (["Package.resolved"], ".local/generators", "protoc-gen-swift"),
    "semantic-helper": (["Tools/ContainerSemanticHelper"], ".build/container-semantic-helper",
                        "container-semantic-helper"),
    "cluster-shim": (["cluster-shim/Makefile", "cluster-shim/Package.swift", "cluster-shim/Package.resolved",
                      "cluster-shim/Sources"], "cluster-shim/bin", "cluster-shim"),
    "journald": (["Tools/ContainerJournaldService"], ".build/container-journald-service",
                 "container-journald-service.oci.tar"),
    "gelf": (["Tools/ContainerGELFService"], "bin/services/container-gelf-service", "container-gelf-service.oci.tar"),
}


def inputs(name):
    if name == "generators":
        pins = {pin["identity"]: pin["state"]["revision"]
                for pin in json.loads((ROOT / "Package.resolved").read_text())["pins"]}
        revisions = {key: pins[key] for key in ("swift-protobuf", "grpc-swift-protobuf", "grpc-swift-2")}
        tools = json.loads((HERE / "sdk.lock.json").read_text())["toolchain"]
        return fingerprint([tools, revisions, "release-generators-v1"])
    files = read("git", "-C", ROOT, "ls-files", "--", *COMPONENTS[name][0]).splitlines()
    if not files:
        raise ValueError(f"missing sources for {name}")
    sources = {path: sha(ROOT / path) for path in files}
    if name == "cluster-shim":
        workflow = (ROOT / ".github/workflows/cluster-shim.yml").read_text()
        sources["image"] = re.search(r"container: (.*@sha256:[a-f0-9]{64})", workflow)[1]
    return fingerprint(sources)


def members(name):
    product = COMPONENTS[name][2]
    if name == "generators":
        return [product, "protoc-gen-grpc-swift-2"]
    if name == "cluster-shim":
        return [product]
    return [product, product.removesuffix(".oci.tar") + ".manifest.json"]


def verify(name, directory):
    if name == "generators":
        for member in members(name):
            subprocess.run(["codesign", "--verify", "--strict", directory / member], check=True)
        return
    product = directory / members(name)[0]
    if name == "cluster-shim":
        with product.open("rb") as stream:
            header = stream.read(20)
        if header[:6] != b"\x7fELF\x02\x01" or header[18:] != b"\xb7\x00":
            raise ValueError("expected Linux arm64 cluster-shim")
        return
    option = "--binary" if name == "semantic-helper" else "--archive"
    subprocess.run(["python3", ROOT / COMPONENTS[name][0][0] / "build.py", "verify", option,
                    product, "--manifest", directory / members(name)[1]], check=True)


def pack(name, source, output):
    verify(name, source)
    output.mkdir(parents=True, exist_ok=True)
    path = output / f"{name}.tar.gz"
    with tempfile.TemporaryDirectory() as temp:
        stage = Path(temp)
        with tarfile.open(path, "w:gz", compresslevel=3) as archive:
            for member in members(name):
                shutil.copyfile(source / member, stage / member)
                archive.add(stage / member, arcname=member)
        digest = sha(path)
        return dict(inputs=inputs(name), sha256=digest, inventory=inventory(stage),
                    tag=f"container-input-{name}-{digest[:20]}", target=read("git", "-C", ROOT, "rev-parse", "HEAD"))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("names", nargs="+", choices=list(COMPONENTS))
    parser.add_argument("--cache", type=Path, default=Path.home() / "Library/Caches/ContainerFamily/components")
    parser.add_argument("--pack", type=Path, help="write changed archives and a candidate lock to this directory")
    parser.add_argument("--check", action="store_true")
    args = parser.parse_args()
    lock = json.loads(LOCK.read_text())
    for name in args.names:
        destination = ROOT / COMPONENTS[name][1]
        entry = lock[name]
        if entry["tag"] != f"container-input-{name}-{entry['sha256'][:20]}":
            raise ValueError(f"invalid component tag for {name}")
        if entry["inputs"] != inputs(name):
            if not args.pack:
                raise ValueError(f"{name} changed. Refresh its published archive and lock.")
            lock[name] = pack(name, destination, args.pack)
        elif not args.check and not args.pack:
            args.cache.mkdir(parents=True, exist_ok=True)
            source = restore(name, entry, args.cache, REPO)
            destination.mkdir(parents=True, exist_ok=True)
            for member in members(name):
                shutil.copyfile(source / member, destination / member)
                if name == "generators" or member in ("cluster-shim", "container-semantic-helper"):
                    (destination / member).chmod(0o755)
            verify(name, destination)
    if args.pack:
        args.pack.mkdir(parents=True, exist_ok=True)
        (args.pack / LOCK.name).write_text(json.dumps(lock, indent=2) + "\n")


if __name__ == "__main__":
    main()
