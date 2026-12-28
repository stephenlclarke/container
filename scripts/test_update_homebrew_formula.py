from __future__ import annotations

import hashlib
import os
import subprocess
import sys
import tempfile
import textwrap
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "update-homebrew-formula.py"
TEMPLATE = ROOT / "Formula" / "container.rb"
WORKFLOW = ROOT / ".github" / "workflows" / "homebrew.yml"
PREBUILT_WORKFLOW = ROOT / ".github" / "workflows" / "prebuilt-binaries.yml"


class UpdateHomebrewFormulaTests(unittest.TestCase):
    def test_prebuilt_publication_preserves_bytes_across_retries(self) -> None:
        workflow = PREBUILT_WORKFLOW.read_text(encoding="utf-8")
        section = workflow.split("- name: Publish branch release assets", 1)[1].split("\n      - name:", 1)[0]
        publish = textwrap.dedent(section.split("        run: |\n", 1)[1])
        # Exercise the job body with a file-backed release and no GitHub access.
        commands = r"""
git() { test "$1" = ls-remote && printf '%s\trefs/tags/%s\n' "${TAG_SHA:-$SOURCE_SHA}" "$RELEASE_TAG"; }
gh() {
    case "$1 $2" in
        'api repos/stephenlclarke/container/releases/generate-notes') echo notes ;;
        'release view')
            test -d published || return 1
            echo '{"isDraft": false, "isPrerelease": true}' ;;
        'release create')
            test "$4" = --verify-tag || return 1
            mkdir published || return 1
            cp "${@: -2:1}" "${@: -1}" published/ ;;
        'release download')
            test "$4" = --dir || return 1
            cp published/* "$5/" ;;
        *) return 2 ;;
    esac
}
"""
        with tempfile.TemporaryDirectory() as directory:
            stage = Path(directory)
            asset = stage / "runtime.tar.gz"
            payload = b"signed package"
            asset.write_bytes(payload)
            sidecar = stage / (asset.name + ".sha256")
            sidecar.write_text(f"{hashlib.sha256(payload).hexdigest()}  {asset.name}\n")
            env = {
                "PATH": os.environ["PATH"], "TMPDIR": directory, "RUNNER_TEMP": directory,
                "GITHUB_SHA": "a" * 40, "SOURCE_SHA": "b" * 40, "ORIGINAL_RUN": "100", "GITHUB_REF_NAME": "main",
                "GITHUB_REPOSITORY": "stephenlclarke/container", "RELEASE_TAG": "fixture",
                "RELEASE_NAME": "fixture", "CONFIGURATION": "release", "ASSET": asset.name,
            }

            def attempt() -> int:
                return subprocess.run(
                    ["bash", "-c", commands + publish], cwd=stage, env=env, capture_output=True,
                ).returncode

            env["TAG_SHA"] = "c" * 40
            self.assertNotEqual(attempt(), 0)
            self.assertFalse((stage / "published").exists())
            del env["TAG_SHA"]
            self.assertEqual(attempt(), 0)
            self.assertEqual(attempt(), 0)
            asset.write_bytes(b"new signing timestamp")
            self.assertNotEqual(attempt(), 0)
            self.assertEqual((stage / "published" / asset.name).read_bytes(), payload)
            asset.write_bytes(payload)
            (stage / "published" / sidecar.name).unlink()
            self.assertNotEqual(attempt(), 0)

    def test_main_prebuilt_does_not_replace_the_matched_stable_formula(self) -> None:
        workflow = PREBUILT_WORKFLOW.read_text(encoding="utf-8")
        main_lane = workflow.split("            main)", 1)[1].split(
            "            release)",
            1,
        )[0]
        release_lane = workflow.split("            release)", 1)[1].split(
            "            release-*)",
            1,
        )[0]

        self.assertIn("promote_to_tap=false", main_lane)
        self.assertIn("promote_to_tap=true", release_lane)
        self.assertIn(
            "if: needs.package.outputs.promote_to_tap == 'true'\n"
            "        id: tap-token",
            workflow,
        )

    def test_workflow_tolerates_a_retired_template_archive(self) -> None:
        workflow = WORKFLOW.read_text(encoding="utf-8")

        self.assertNotIn(
            "brew audit --formula --strict --online",
            workflow,
        )
        self.assertIn(
            "id: template_archive",
            workflow,
        )
        self.assertEqual(
            workflow.count("if: steps.template_archive.outputs.available == 'true'"),
            1,
        )

    def test_homebrew_does_not_repeat_common_ci_or_force_a_second_download(self) -> None:
        workflow = WORKFLOW.read_text(encoding="utf-8")
        self.assertNotIn("brew fetch", workflow)
        self.assertIn("brew install --formula", workflow)
        self.assertIn("if: steps.scope.outputs.heavy != 'true'", workflow)
        self.assertNotIn('      - ".github/workflows/prebuilt-binaries.yml"', workflow)
        self.assertIn("scripts/test_update_homebrew_formula.py",
                      (ROOT / ".github/workflows/common.yml").read_text(encoding="utf-8"))

    def test_formula_smoke_test_is_service_state_independent(self) -> None:
        template = TEMPLATE.read_text(encoding="utf-8")

        self.assertIn(
            'shell_output("#{bin}/container list --help")',
            template,
        )
        self.assertNotIn(
            'shell_output("#{bin}/container list 2>&1", 1)',
            template,
        )

    def test_formula_installs_every_required_runtime_asset(self) -> None:
        template = TEMPLATE.read_text(encoding="utf-8")

        self.assertIn('bin.install "bin/container-engine"', template)
        self.assertIn('libexec.install "libexec/container"', template)
        self.assertNotIn(
            '(libexec/"container").install "libexec/container/plugins"',
            template,
        )
        for relative_path in (
            "container/helpers/container-semantic-helper",
            "container/services/journald/container-journald-service.oci.tar",
            "container/services/gelf/container-gelf-service.oci.tar",
        ):
            self.assertIn(relative_path, template)

    def test_existing_formula_is_rebuilt_from_the_maintained_template(self) -> None:
        stale_formula = TEMPLATE.read_text(encoding="utf-8").replace(
            "    working_dir var\n",
            "    keep_alive true\n    working_dir var\n",
            1,
        )

        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory) / "container.rb"
            output.write_text(stale_formula, encoding="utf-8")
            subprocess.run(
                [
                    sys.executable,
                    str(SCRIPT),
                    "--formula",
                    str(output),
                    "--template",
                    str(TEMPLATE),
                    "--formula-class",
                    "Container",
                    "--url",
                    "https://github.com/stephenlclarke/container/releases/download/homebrew-main-100-0123456789ab/container-homebrew-main-release-arm64.tar.gz",
                    "--sha256",
                    "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
                    "--version",
                    "main-release.100.0123456789ab",
                    "--label",
                    "main lane",
                    "--asset",
                    "container-homebrew-main-release-arm64.tar.gz",
                ],
                check=True,
            )

            generated = output.read_text(encoding="utf-8")

        self.assertNotIn("keep_alive true", generated)
        self.assertIn("homebrew-main-100-0123456789ab", generated)
        self.assertIn('version "main-release.100.0123456789ab"', generated)


if __name__ == "__main__":
    unittest.main()
