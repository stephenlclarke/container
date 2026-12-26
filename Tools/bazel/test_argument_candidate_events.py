"""Regression tests for hosted ArgumentParser evidence."""

import unittest

from argument_candidate_events import REQUIRED, invocation, require_matrix


class ArgumentEvidenceTests(unittest.TestCase):
    def setUp(self) -> None:
        self.label = "@@+dependencies+swiftpkg_swift_argument_parser//:ArgumentParserUnitTests.rspm"
        self.events = [
            {"started": {"command": "test"}},
            {"optionsParsed": {"cmdLine": ["--compilation_mode=dbg", "--compilation_mode=opt"]}},
            {"id": {"testSummary": {"label": self.label}}, "testSummary": {"overallStatus": "PASSED"}},
            {"finished": {"overallSuccess": True, "exitCode": {"name": "SUCCESS"}}},
        ]

    def test_release_override_is_not_debug_evidence(self) -> None:
        self.assertEqual(invocation(self.events), "opt:ArgumentParserUnitTests.rspm")
        self.events[1]["optionsParsed"]["cmdLine"].pop()
        self.assertEqual(invocation(self.events), "dbg:ArgumentParserUnitTests.rspm")

    def test_same_named_suite_from_another_package_is_not_evidence(self) -> None:
        self.events[2]["id"]["testSummary"]["label"] = self.label.replace("swiftpkg_", "other_")
        with self.assertRaisesRegex(ValueError, "label"):
            invocation(self.events)

    def test_test_failure_is_not_a_passed_invocation(self) -> None:
        self.events[2]["testSummary"]["overallStatus"] = "FAILED"
        with self.assertRaisesRegex(ValueError, "unsuccessful test"):
            invocation(self.events)

    def test_duplicate_mode_cannot_replace_a_missing_suite(self) -> None:
        require_matrix(list(reversed(REQUIRED)))
        with self.assertRaisesRegex(ValueError, "duplicate"):
            require_matrix([*REQUIRED[:-1], REQUIRED[1]])
