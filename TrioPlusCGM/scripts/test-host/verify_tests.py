#!/usr/bin/env python3
"""Check native-only cases by exact XCTest names, not an aggregate suite count."""
import argparse
import json
from pathlib import Path
import re

TEST_SOURCE = Path(__file__).resolve().parents[2] / "Tests/LifetimeExperimentTests/Vendor/GS1IntegrationTests.swift"


def verify(log):
    declaration = re.search(r"let nativeDependent:\s*Set<String>\s*=\s*(\[.*?\])", TEST_SOURCE.read_text(), re.S)
    if not declaration:
        raise SystemExit("Cannot find GS1IntegrationTests.nativeDependent")
    required = set(json.loads(declaration.group(1)))
    if len(required) != 39:
        raise SystemExit(f"Expected 39 native-dependent test names, found {len(required)}")
    if "** TEST SUCCEEDED **" not in log or not re.search(r"Executed [1-9]\d* tests?, with 0 failures?", log):
        raise SystemExit("Missing successful XCTest summary")
    if re.search(r"Test Case .* (?:skipped|failed)|Test skipped|[1-9]\d* (?:tests? )?skipped|with [1-9]\d* failures?", log, re.I):
        raise SystemExit("Skipped or failed XCTest case")
    if not re.search(r"^\s*GS1 engine: GS1Native\s*$", log, re.M):
        raise SystemExit("Missing runtime GS1 engine marker")
    passed = {match.groups() for match in re.finditer(
        r"Test [Cc]ase [^\n]*?\b(GS1IntegrationTests|GS1NativePresenceTests)[ ./](test\w+)[^\n]*? passed\b",
        log, re.M
    )}
    if ("GS1NativePresenceTests", "testBuildUsesTheExpectedGS1Engine") not in passed:
        raise SystemExit("GS1NativePresenceTests did not pass")
    missing = required - {name for suite, name in passed if suite == "GS1IntegrationTests"}
    if missing:
        raise SystemExit("No passing GS1IntegrationTests result for " + ", ".join(sorted(missing)))
    print("GS1 engine: GS1Native")
    print("GS1IntegrationTests: 39/39 native-dependent tests passed")
    print("Skipped tests: 0")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("log", type=Path)
    verify(parser.parse_args().log.read_text(errors="replace"))
