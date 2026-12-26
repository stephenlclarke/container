"""Read back a hosted ArgumentParser candidate without rebuilding it."""

import json
import os
from pathlib import Path
import re

import argument_parser as layer
from argument_candidate_events import invocation, require_matrix


def verify(candidate: Path, producer: Path, consumer: Path) -> str:
    receipt = json.loads((candidate / "candidate.json").read_text())
    head = os.environ["GITHUB_SHA"]
    consumer_head = os.environ["CONSUMER_REVISION"]
    layer.clean_source(producer, head)
    layer.clean_source(consumer, consumer_head)
    archive = candidate / "swift-argument-parser-darwin-arm64-opt.tar.gz"
    sha = receipt["archiveSHA256"]
    if not isinstance(sha, str) or not re.fullmatch("[0-9a-f]{64}", sha):
        raise ValueError("missing candidate archive checksum")
    manifest = layer.inspect(archive, sha)["manifest"]
    source = layer.pinned_revision(producer)
    if (receipt["archive"] != archive.name or receipt["producer"] != head
            or receipt["consumer"] != consumer_head or manifest["producerCommit"] != head
            or receipt["source"] != source or manifest["sourceCommit"] != source
            or layer.pinned_revision(consumer) != source or manifest["files"] != receipt["files"]
            or manifest["toolchain"]["swiftcSHA256"] != receipt["swiftcSHA256"]):
        raise ValueError("downloaded candidate identities differ from the producing checkouts")

    directory = candidate / "evidence"
    paths = sorted(directory.glob("*.events.json"))
    snapshots = {p.name: layer.file_digest(p) for p in directory.iterdir()}
    expected = {path.name.removesuffix(".events.json") + suffix for path in paths
                for suffix in (".events.json", ".source.txt", ".diff", ".inputs.sha256")}
    if (set(snapshots) != expected or snapshots != receipt["snapshots"]
            or {p.name: snapshots[p.name] for p in paths} != receipt["events"]):
        raise ValueError("transferred evidence set or checksum differs")

    invocations = []
    for path in paths:
        stem = path.name.removesuffix(".events.json")
        source_lines = (directory / (stem + ".source.txt")).read_text().splitlines()
        if ([line for line in source_lines if line.startswith("head=")] != ["head=" + head]
                or (directory / (stem + ".diff")).stat().st_size != 0):
            raise ValueError("producer observed another or modified checkout")
        inputs = (directory / (stem + ".inputs.sha256")).read_text().splitlines()
        seen = set()
        for line in inputs:
            checksum, sep, name = line.partition("  ")
            relative = Path(name)
            if (not sep or not re.fullmatch("[0-9a-f]{64}", checksum)
                    or relative.is_absolute() or ".." in relative.parts or name in seen
                    or layer.file_digest(producer / relative) != checksum):
                raise ValueError("invocation input differs from the reviewed source")
            seen.add(name)
        if not {"MODULE.bazel", "MODULE.bazel.lock", "Package.resolved", ".bazelrc"} <= seen:
            raise ValueError("missing build inputs")
        with path.open() as stream:
            events = [json.loads(line) for line in stream]
        invocations.append(invocation(events))
    require_matrix(invocations)
    if sorted(invocations) != receipt["invocations"]:
        raise ValueError("transferred invocation inventory differs from producer receipt")
    return sha


if __name__ == "__main__":
    digest = verify(Path("candidate"), Path("producer").resolve(), Path("consumer").resolve())
    print(f"Verified transferred ArgumentParser archive: sha256:{digest}")
    with Path(os.environ["GITHUB_STEP_SUMMARY"]).open("a") as summary:
        summary.write(f"Verified candidate archive SHA-256: `{digest}`. Not a release.\n")
