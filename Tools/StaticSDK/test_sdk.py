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

"""Check invalidation and the transfer from testing to signing without a compiler."""

import json
import subprocess
from pathlib import Path
import sys
import tarfile
import tempfile
import unittest
from unittest.mock import patch

import components
import produce
import products
import sdk


class StaticInputsTests(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name)
        self.lock = json.loads(sdk.LOCK.read_text())

    def test_stale_inputs_stop_before_download(self):
        sdk.validate(self.lock, sdk.ROOT, self.lock["toolchain"])
        with self.assertRaisesRegex(ValueError, "compiler"):
            sdk.validate(self.lock, sdk.ROOT, {})
        for key in ("resolved", "declarations"):
            with self.subTest(key=key), self.assertRaisesRegex(ValueError, "pins"):
                sdk.validate(dict(self.lock, **{key: "stale"}), sdk.ROOT, self.lock["toolchain"])
        self.lock["layers"]["containerization"]["target"] = "0" * 40
        with self.assertRaisesRegex(ValueError, "stale SDK"):
            sdk.validate(self.lock, sdk.ROOT, self.lock["toolchain"])

    def test_unchanged_producer_skips_swift(self):
        args = ["produce", "--scratch", str(self.root / "scratch"), "--output", str(self.root)]
        with patch.object(sys, "argv", args), patch.object(produce, "toolchain", return_value=self.lock["toolchain"]), \
                patch("subprocess.run") as command:
            produce.main()
            command.assert_not_called()
        self.assertEqual((self.root / sdk.LOCK.name).read_bytes(), sdk.LOCK.read_bytes())

    def test_layer_invalidation(self):
        modules = {"Engine": "container-engine-api", "VM": "containerization", "Shared": "swift-nio"}
        plan = {"targetDependencyMap": {"VM": ["Shared"], "Engine": ["Shared"]}}
        pins = dict.fromkeys(modules.values(), "first")
        first = produce.inputs(plan, modules, pins, {})
        pins["containerization"] = "second"
        second = produce.inputs(plan, modules, pins, {})
        self.assertEqual([name for name in first if first[name] != second[name]], ["containerization"])
        pins["swift-nio"] = "third"
        third = produce.inputs(plan, modules, pins, {})
        self.assertTrue(all(second[name] != third[name] for name in first))

    def test_known_components(self):
        lock = json.loads(components.LOCK.read_text())
        self.assertEqual(set(lock), set(components.COMPONENTS))
        for name in lock:
            with self.subTest(name=name):
                self.assertEqual(lock[name]["inputs"], components.inputs(name))

    def test_cache_rechecked_and_invalid_download_rejected(self):
        key = "1" * 64
        directory = self.root / key
        directory.mkdir()
        lib = directory / "lib.a"
        lib.write_bytes(b"tested")
        entry = dict(sha256=key, inventory=sdk.inventory(directory))
        with patch.object(sdk, "download") as download:
            self.assertEqual(sdk.restore(sdk.BASE, entry, self.root), directory)
            download.assert_not_called()
            lib.write_bytes(b"modified")
            download.side_effect = lambda name, entry, archive, repo: archive.write_bytes(b"bad")
            with self.assertRaisesRegex(ValueError, "checksum"):
                sdk.restore(sdk.BASE, entry, self.root)
            download.assert_called_once()

    def test_unsafe_archive(self):
        for name, kind in (("../escape", tarfile.REGTYPE), ("link", tarfile.SYMTYPE)):
            archive = self.root / "layer.tar.gz"
            with tarfile.open(archive, "w:gz") as tar:
                member = tarfile.TarInfo(name)
                member.type = kind
                tar.addfile(member)
            with self.assertRaisesRegex(ValueError, "unsafe"):
                sdk.unpack(archive, self.root / "output")

    def test_matching_pr_runs_one_instrumented_build(self):
        workflow = (sdk.ROOT / ".github/workflows/common.yml").read_text()
        selection = workflow.split("id: profile", 1)[1].split("- name: Check packaging", 1)[0]
        self.assertIn("inputs.sonar_pr_coverage && !inputs.publish", selection)
        self.assertIn("HEAD^{tree}", selection)
        self.assertIn("$PR_HEAD^{tree}", selection)
        self.assertIn("run: make test-packaging", workflow)
        release = workflow.split("Compile once and test the release binaries", 1)[1].split("- name:", 1)[0]
        self.assertIn("if: steps.profile.outputs.coverage_only != 'true'", release)
        self.assertIn("make test-release", release)
        self.assertLess(workflow.index("make static-coverage"), workflow.index("Archive test logs"))

    def test_reuse_keeps_release_tests_and_input_checks(self):
        workflows = sdk.ROOT / ".github/workflows"
        publication = (workflows / "prebuilt-binaries.yml").read_text()
        spec = json.JSONDecoder().raw_decode(publication.split("spec: |", 1)[1].lstrip())[0]
        self.assertTrue(spec["head"])
        self.assertEqual(spec["prefix"], "sonar-pr-coverage-")
        self.assertIn("Check packaging scripts on the PR", spec["checks"]["test"]["steps"])
        self.assertIn("Check protobuf", spec["checks"]["style"]["steps"])
        self.assertIn("needs.changes.outputs.protobuf_checked != 'true'", publication)
        common = (workflows / "common.yml").read_text()
        for name in ("Verify pinned build inputs", "Compile once and test the release binaries"):
            step = common.split("- name: " + name, 1)[1].split("- name:", 1)[0]
            self.assertNotIn("inputs.source_checked", step.split("env:", 1)[0])
        for checked in ("true", "false", ""):
            plan = subprocess.check_output(
                ["make", "-n", "test-built", "BUILD_CONFIGURATION=release", f"PACKAGING_TESTED={checked}"],
                cwd=sdk.ROOT, text=True)
            self.assertIn("test --skip-build -c release", plan)
            self.assertEqual("TestBuildArtifactDirectory.sh" in plan, checked != "true")

    def test_publisher_seals_the_selected_tested_directory(self):
        workflow = (sdk.ROOT / ".github/workflows/common.yml").read_text()
        tested = '${BUILD_SCRATCH:-$RUNNER_TEMP}/tested'
        self.assertIn(f'TESTED_DIR="{tested}"', workflow)
        seal = workflow.split("id: bundle", 1)[1].split("- name:", 1)[0]
        self.assertIn(f'tested="{tested}"', seal)
        self.assertLess(seal.index('make check-tested TESTED_DIR="$tested"'),
                        seal.index('tar cf "$RUNNER_TEMP/tested.tar" -C "$tested" .'))

    def test_signer_rejects_different_bytes_or_checkout(self):
        binary = self.root / "container"
        binary.write_bytes(b"tested")
        names = [binary.name]
        receipt = self.root / products.RECEIPT
        receipt.write_text(json.dumps(products.receipt(self.root, names)))
        products.check(self.root, names)
        with patch.dict("os.environ", GITHUB_SHA="0" * 40), self.assertRaisesRegex(ValueError, "checkout"):
            products.check(self.root, names)
        binary.write_bytes(b"substitute")
        with self.assertRaisesRegex(ValueError, "changed"):
            products.check(self.root, names)


if __name__ == "__main__":
    unittest.main()
