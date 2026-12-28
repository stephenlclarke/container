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


"""Admit only a failed protected-main publication with a successful sealed build."""

import json
import os
from pathlib import Path
import re
import subprocess

REPO = "stephenlclarke/container"
WORKFLOW = ".github/workflows/prebuilt-binaries.yml"
STEPS = {
    "Verify pinned build inputs",
    "Compile once and test the release binaries",
    "Seal tested products for signing",
    "Retain tested products for signing retries",
}


def api(path):
    return json.loads(subprocess.check_output(["gh", "api", f"repos/{REPO}/{path}"], timeout=60))


def select(run_id, run, jobs, artifacts):
    sha = run["head_sha"]
    if not (
        run["id"] == run_id and run["path"] == WORKFLOW
        and run["event"] in ("push", "workflow_dispatch") and run["head_branch"] == "main"
        and run["repository"]["full_name"] == run["head_repository"]["full_name"] == REPO
        and run["actor"]["login"] == run["triggering_actor"]["login"] == REPO.split("/")[0]
        and run["status"] == "completed" and run["conclusion"] in ("failure", "cancelled")
        and re.fullmatch("[0-9a-f]{40}", sha) and run["head_commit"]["id"] == sha
        and isinstance(run["run_number"], int) and run["run_number"] > 0
    ):
        raise ValueError("Expected a failed main publication from the repository owner")

    builds = [j for j in jobs if j["name"] == "build / Build and test the project"]
    if len(builds) != 1:
        raise ValueError("Expected one original build")
    build = builds[0]
    if not (
        build["run_id"] == run_id and build["head_sha"] == sha and build["conclusion"] == "success"
        and build["runner_name"] == "container-only-mbp"
        and STEPS <= {s["name"] for s in build["steps"] if s["conclusion"] == "success"}
    ):
        raise ValueError("Missing successful tested build on the dedicated Mac")
    if any(a["name"].startswith("signed-") for a in artifacts):
        raise ValueError("Signed products already exist. Retry the publisher on the original run")
    tested = [a for a in artifacts if a["name"].startswith("tested-")]
    if len(tested) != 1:
        raise ValueError("Expected one retained tested archive")
    item = tested[0]
    if not (
        item["name"] == f"tested-{sha}-{build['run_attempt']}" and not item["expired"]
        and item["workflow_run"]["id"] == run_id and item["workflow_run"]["head_sha"] == sha
        and item["size_in_bytes"] > 0 and re.fullmatch("sha256:[0-9a-f]{64}", item["digest"])
        and isinstance(item["id"], int) and item["id"] > 0
    ):
        raise ValueError("Invalid or expired tested archive")
    return dict(source=sha, number=run["run_number"], artifact=item["id"], digest=item["digest"][7:])


def main():
    value = os.environ["RECOVER_RUN"]
    if not re.fullmatch("[1-9][0-9]{0,18}", value):
        raise ValueError("Expected a numeric Actions run ID")
    prefix = f"actions/runs/{value}"
    run = api(prefix)
    jobs = api(f"{prefix}/attempts/1/jobs?per_page=100")
    artifacts = api(f"{prefix}/artifacts?per_page=100")
    if jobs["total_count"] != len(jobs["jobs"]) or artifacts["total_count"] != len(artifacts["artifacts"]):
        raise ValueError("Incomplete run evidence")
    result = select(int(value), run, jobs["jobs"], artifacts["artifacts"])
    sha = result["source"]
    subprocess.run(["git", "merge-base", "--is-ancestor", sha, os.environ["GITHUB_SHA"]], check=True)
    tag = f"homebrew-main-{result['number']}-{sha[:12]}"
    if api(f"git/matching-refs/tags/{tag}"):
        raise ValueError(f"Tag {tag} already exists. Verify the existing release instead")
    with Path(os.environ["GITHUB_OUTPUT"]).open("a") as output:
        for key, val in result.items():
            print(f"{key}={val}", file=output)
    print(f"Recovering {tag} from tested artefact {result['artifact']} ({result['digest']})")


if __name__ == "__main__":
    main()
