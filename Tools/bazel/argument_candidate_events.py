"""Classify Bazel evidence from the hosted ArgumentParser build."""

from collections import Counter


SUITES = ("ArgumentParserToolInfoTests.rspm", "ArgumentParserUnitTests.rspm")
REQUIRED = ["build:opt", *(f"{mode}:{suite}" for mode in ("dbg", "opt") for suite in SUITES)]


def invocation(events: list[dict]) -> str:
    """Read the effective mode and test outcome, not the event filename."""
    finished = [e["finished"] for e in events if "finished" in e]
    commands = [e["started"]["command"] for e in events if "started" in e]
    options = [e["optionsParsed"]["cmdLine"] for e in events if "optionsParsed" in e]
    if (len(finished) != 1 or finished[0].get("exitCode", {}).get("name") != "SUCCESS"
            or finished[0].get("overallSuccess") is not True or len(options) != 1):
        raise ValueError("missing successful Bazel invocation")
    modes = [arg.removeprefix("--compilation_mode=") for arg in options[0]
             if arg.startswith("--compilation_mode=")]
    if not modes or modes[-1] not in {"opt", "dbg"}:
        raise ValueError("missing effective compilation mode")
    summaries = [e for e in events if "testSummary" in e]
    if commands == ["build"] and modes[-1] == "opt" and not summaries:
        return "build:opt"
    if (commands != ["test"] or len(summaries) != 1
            or summaries[0]["testSummary"].get("overallStatus") != "PASSED"):
        raise ValueError("unexpected build or unsuccessful test")
    label = summaries[0]["id"]["testSummary"]["label"]
    repo, separator, suite = label.partition("//:")
    if (not separator or repo.lstrip("@").split("+")[-1] != "swiftpkg_swift_argument_parser"
            or suite not in SUITES):
        raise ValueError(f"unexpected ArgumentParser test label: {label}")
    return f"{modes[-1]}:{suite}"


def require_matrix(observed: list[str]) -> None:
    """Require each suite once in each mode and one release build."""
    if Counter(observed) != Counter(REQUIRED):
        raise ValueError(f"incomplete or duplicate ArgumentParser evidence: {sorted(observed)}")
