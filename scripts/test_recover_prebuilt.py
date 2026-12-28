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


import os
from pathlib import Path
import subprocess
import tempfile
import textwrap
import unittest
from unittest.mock import patch

from scripts import recover_prebuilt as recovery

SHA = "b" * 40
WORKFLOW = (Path(__file__).resolve().parents[1] / recovery.WORKFLOW).read_text()


class RecoveryTests(unittest.TestCase):
    def setUp(self):
        repo = {"full_name": recovery.REPO}
        owner = {"login": "stephenlclarke"}
        self.run_info = dict(id=100, path=recovery.WORKFLOW, event="push", head_branch="main",
                             repository=repo, head_repository=repo, actor=owner, triggering_actor=owner,
                             status="completed", conclusion="failure", head_sha=SHA, head_commit={"id": SHA},
                             run_number=389)
        self.build = dict(name="build / Build and test the project", run_id=100, run_attempt=1,
                          runner_name="container-only-mbp", head_sha=SHA, conclusion="success",
                          steps=[dict(name=s, conclusion="success") for s in recovery.STEPS])
        self.archive = dict(id=200, name=f"tested-{SHA}-1", expired=False, size_in_bytes=12,
                            workflow_run=dict(id=100, head_sha=SHA), digest="sha256:" + "c" * 64)

    def select(self):
        return recovery.select(100, self.run_info, [self.build], [self.archive])

    def test_recovery_preserves_source_and_release_number(self):
        self.assertEqual(self.select(), dict(source=SHA, number=389, artifact=200, digest="c" * 64))
        body = WORKFLOW.split("id: lane", 1)[1].split("        run: |\n", 1)[1].split("\n      - name:", 1)[0]
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp) / "out"
            env = dict(PATH=os.environ["PATH"], GITHUB_REF_NAME="main", GITHUB_SHA="a" * 40,
                       GITHUB_RUN_NUMBER="390", GITHUB_OUTPUT=str(out), SOURCE_SHA=SHA, SOURCE_NUMBER="389")
            subprocess.run(["bash", "-c", textwrap.dedent(body)], env=env, check=True)
            self.assertIn("tag=homebrew-main-389-" + SHA[:12], out.read_text().splitlines())

    def test_reject_wrong_run_or_repository(self):
        for key, value in dict(id=101, path="another.yml", event="pull_request", head_branch="release",
                               head_sha="a"*40, head_repository={"full_name": "another/container"},
                               actor={"login": "other"}, conclusion="success").items():
            with self.subTest(key=key), patch.dict(self.run_info, {key: value}), self.assertRaises(ValueError):
                self.select()

    def test_reject_missing_or_invalid_evidence(self):
        for obj, changes in [(self.build, dict(conclusion="failure", steps=[], runner_name="unknown")),
                             (self.archive, dict(expired=True, digest="bad", size_in_bytes=0, name="tested-other",
                                                 workflow_run=dict(id=101, head_sha=SHA)))]:
            for key, value in changes.items():
                with self.subTest(key=key), patch.dict(obj, {key: value}), self.assertRaises(ValueError):
                    self.select()
        for extra in [self.archive, dict(name="signed-2")]:
            with self.assertRaises(ValueError):
                recovery.select(100, self.run_info, [self.build], [self.archive, extra])

    def test_reject_existing_tag_before_signing(self):
        results = [self.run_info, dict(total_count=1, jobs=[self.build]),
                   dict(total_count=1, artifacts=[self.archive]), [{"ref": "refs/tags/existing"}]]
        with patch.dict(os.environ, RECOVER_RUN="100", GITHUB_SHA="a"*40), \
             patch.object(recovery, "api", side_effect=results), patch.object(subprocess, "run") as git, \
             self.assertRaisesRegex(ValueError, "already exists"):
            recovery.main()
        git.assert_called_once_with(["git", "merge-base", "--is-ancestor", SHA, "a"*40], check=True)

    def test_signed_retry_requires_matching_run_and_receipt(self):
        record = dict(self.run_info, event="workflow_dispatch")
        jobs = [dict(self.build, id=123, name=name) for name in
                ("Sign tested products", "Attest verified digest", "Detect Relevant Changes")]
        archive = dict(self.archive, name="signed-1")
        tag = "homebrew-main-389-bbbbbbbbbbbb"
        result = self.select()
        receipt = f"2026-12-28T01:01:01Z Recovering {tag} from tested artefact 200 ({result['digest']})"
        with patch.object(recovery, "evidence", return_value=(record, jobs, [archive])), \
             patch.object(subprocess, "check_output", return_value=receipt.encode()):
            self.assertEqual(recovery.signed_retry("100", tag, result)["signed_id"], 200)
            with self.assertRaisesRegex(ValueError, "did not recover"):
                recovery.signed_retry("100", tag, dict(result, artifact=999))
            archive["expired"] = True
            with self.assertRaisesRegex(ValueError, "expired"):
                recovery.signed_retry("100", tag, result)
            jobs[1]["conclusion"] = "skipped"
            with self.assertRaisesRegex(ValueError, "Missing successful"):
                recovery.signed_retry("100", tag, result)

    def test_recovery_cannot_fall_back_to_build(self):
        self.assertIn("inputs.signed_run == '' && github.ref_type == 'branch'", WORKFLOW)
        self.assertIn("needs.changes.result == 'success' && inputs.signed_run == ''", WORKFLOW)
        self.assertIn('--source-digest "$CONTROLLER" --deny-self-hosted-runners', WORKFLOW)
        self.assertIn('.invocationId == $url', WORKFLOW)
        self.assertIn("if: inputs.recover_run == '' && needs.changes.outputs.heavy == 'true'", WORKFLOW)
        signer, rest = WORKFLOW.split("\n  package:\n", 1)[1].split("\n  attest:\n", 1)
        attester, publisher = rest.split("\n  publish:\n", 1)
        for job in (signer, publisher):
            self.assertIn("github.ref == 'refs/heads/main'", job)
            self.assertIn("github.ref_protected", job)
            self.assertIn('"container-only"', job)
        self.assertNotIn("contents: write", signer)
        self.assertNotIn("id-token: write", signer)
        self.assertIn("runs-on: ubuntu-24.04", attester)
        self.assertLess(signer.index('shasum -a 256 -c -'), signer.index('make check-tested'))
        self.assertLess(signer.index('make check-tested'), signer.index('security create-keychain'))
        self.assertIn('GITHUB_SHA="$SOURCE_SHA" make "$goal"', signer)
        self.assertIn('needs.package.outputs.digest', publisher)
