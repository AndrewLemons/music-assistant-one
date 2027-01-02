"""Tests for the CI helpers: change detection, the Xcode driver's result parsing, and coverage."""
import contextlib
import importlib.util
import io
import json
from pathlib import Path
import plistlib
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

SCRIPTS = Path(__file__).resolve().parents[1]


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, SCRIPTS / path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


changes = load("changes", "ci/changes.py")
xcode = load("xcode", "xcode.py")
coverage = load("swiftpm_coverage", "ci/swiftpm-coverage.py")


class ChangeDetectionTests(unittest.TestCase):
    def test_documentation_only_runs_nothing(self):
        self.assertEqual(changes.classify(["README.md", "docs/RELEASING.md", ".github/workflows/release.yml"]),
                         {"app": False, "server": False})

    def test_app_sources_run_the_app_suites(self):
        self.assertEqual(changes.classify(["App/AppModel.swift"]), {"app": True, "server": False})

    def test_bundled_notices_count_as_app_changes(self):
        self.assertTrue(changes.classify(["THIRD_PARTY_NOTICES.md"])["app"])

    def test_unknown_paths_fail_open(self):
        self.assertTrue(changes.classify(["NewModule/Thing.swift"])["app"])
        self.assertTrue(changes.classify(["Config/Version.xcconfig"])["app"])

    def test_server_changes_build_only_the_image(self):
        self.assertEqual(changes.classify(["ServerCompanion/Dockerfile", "ServerCompanion/README.md"]),
                         {"app": False, "server": True})

    def test_pipeline_changes_run_everything(self):
        for path in ("Makefile", "mise.lock", ".github/workflows/ci.yml"):
            self.assertEqual(changes.classify([path]), {"app": True, "server": True})

    def test_no_files_runs_nothing(self):
        self.assertEqual(changes.classify([]), {"app": False, "server": False})


class XcodeDriverTests(unittest.TestCase):
    def test_flaky_detection_needs_a_failed_repetition_and_a_final_pass(self):
        def case(name, result, *repetitions):
            return {"nodeType": "Test Case", "name": name, "result": result,
                    "children": [{"nodeType": "Repetition", "result": r} for r in repetitions]}
        nodes = [{"nodeType": "Test Plan", "name": "Plan", "children": [
            {"nodeType": "Unit test bundle", "name": "PlaybackTests", "children": [
                case("flaky()", "Passed", "Failed", "Passed"),
                case("broken()", "Failed", "Failed", "Failed"),
                case("steady()", "Passed"),
            ]}]}]
        self.assertEqual(xcode.flaky_tests(nodes), ["PlaybackTests › flaky()"])

    def test_simulator_choice_prefers_a_standard_pro_iphone(self):
        def device(name, udid):
            return {"name": name, "udid": udid}
        listing = {"devices": {
            "com.apple.CoreSimulator.SimRuntime.iOS-26-4": [device("iPhone 19 Pro", "old-runtime")],
            "com.apple.CoreSimulator.SimRuntime.iOS-27-0": [device("iPhone 18", "plain"), device("iPhone 18 Pro", "pro"),
                                                            device("iPhone 18 Pro Max", "max"), device("iPad Air", "ipad")],
            # The newest runtime offers only an unusual model.
            "com.apple.CoreSimulator.SimRuntime.iOS-27-1": [device("iPhone Duo", "duo")],
        }}
        self.assertEqual(xcode.choose_simulator(listing), ((27, 0), "iPhone 18 Pro", "pro"))
        listing["devices"]["com.apple.CoreSimulator.SimRuntime.iOS-27-1"].append(device("iPhone 19", "new"))
        self.assertEqual(xcode.choose_simulator(listing)[2], "new")
        self.assertEqual(xcode.choose_simulator({"devices": {
            "com.apple.CoreSimulator.SimRuntime.iOS-27-1": [device("iPhone Duo", "duo")]}})[2], "duo")
        with self.assertRaises(SystemExit):
            xcode.choose_simulator({"devices": {"com.apple.CoreSimulator.SimRuntime.iOS-26-0": [device("iPhone 17", "x")]}})

    def test_timing_summary_takes_the_last_summary(self):
        log = ("Build Timing Summary\n\nSwiftCompile (1 task) | 1.0 seconds\n** BUILD SUCCEEDED **\n"
               "Build Timing Summary\n\nSwiftCompile (98 tasks) | 98.916 seconds\n\nLd (22 tasks) | 1.977 seconds\n")
        self.assertEqual(xcode.timing_summary(log),
                         ["SwiftCompile (98 tasks) | 98.916 seconds", "Ld (22 tasks) | 1.977 seconds"])
        self.assertEqual(xcode.timing_summary("no summary"), [])

    def test_infrastructure_failures_are_recognized(self):
        for line in ("OrchestrionUITests-Runner (27600) encountered an error (The test runner failed to "
                     "initialize for UI testing. (Underlying Error: Timed out waiting for AX loaded notification))",
                     "Test runner exited before starting test execution."):
            self.assertTrue(xcode.INFRASTRUCTURE.search(line), line)
        self.assertIsNone(xcode.INFRASTRUCTURE.search("XCTAssertTrue failed"))

    def test_archive_retries_once_when_xcode_replaces_a_profile(self):
        missing = ("error: Build input file cannot be found: '/Users/runner/Library/Developer/Xcode/UserData/"
                   "Provisioning Profiles/bca9d742.mobileprovision'. Did you forget to declare this file")
        options = SimpleNamespace(team="T", platform="ios", path="unused", version="0.2.0", build="29", profile=None)
        with tempfile.TemporaryDirectory() as directory:
            log = Path(directory, "archive.log")
            for text, results, calls, expected in [
                (missing, [65, 0], 2, 0),
                (missing, [65, 65], 2, 65),
                ("error: cannot find 'x' in scope", [65], 1, 65),
            ]:
                log.write_text(text)
                with patch.object(xcode, "xcodebuild", side_effect=[(status, log) for status in results]) as run, \
                        patch.object(xcode, "authentication", return_value=[]), \
                        patch.object(xcode, "bundle_versions", return_value=[("Orchestrion.app", "0.2.0", "29")]), \
                        contextlib.redirect_stdout(io.StringIO()):
                    self.assertEqual(xcode.archive(options), expected)
                self.assertEqual(run.call_count, calls)

    def test_archive_versions_cover_the_app_and_extensions_but_not_frameworks(self):
        with tempfile.TemporaryDirectory() as directory:
            app = Path(directory, "Products/Applications/Orchestrion.app")
            for path, version in [(app, "1"), (app / "Extensions/RemoteMedia.appex", "1"),
                                  (app / "Frameworks/FLAC.framework", "999")]:
                path.mkdir(parents=True)
                (path / "Info.plist").write_bytes(plistlib.dumps(
                    {"CFBundleShortVersionString": "0.2.0", "CFBundleVersion": version}))
            self.assertEqual(xcode.bundle_versions(directory), [
                ("Orchestrion.app", "0.2.0", "1"), ("RemoteMedia.appex", "0.2.0", "1")])

    def test_mac_bundle_versions_are_read_from_contents(self):
        with tempfile.TemporaryDirectory() as directory:
            contents = Path(directory, "Products/Applications/Orchestrion.app/Contents")
            contents.mkdir(parents=True)
            (contents / "Info.plist").write_bytes(plistlib.dumps(
                {"CFBundleShortVersionString": "0.2.0", "CFBundleVersion": "12"}))
            self.assertEqual(xcode.bundle_versions(directory), [("Orchestrion.app", "0.2.0", "12")])


class CoverageTests(unittest.TestCase):
    def test_report_counts_only_package_sources(self):
        sources = Path("/repo/Core/Sources")
        export = {"data": [{"files": [
            {"filename": "/repo/Core/Sources/A.swift", "summary": {"lines": {"count": 10, "covered": 9, "percent": 90}}},
            {"filename": "/repo/Core/Sources/B.swift", "summary": {"lines": {"count": 10, "covered": 1, "percent": 10}}},
            {"filename": "/repo/Core/Tests/T.swift", "summary": {"lines": {"count": 50, "covered": 50, "percent": 100}}},
        ]}]}
        markdown = coverage.report(export, sources)
        self.assertIn("Core coverage: 50.0% of lines (10/20)", markdown)
        self.assertNotIn("T.swift", markdown)
        self.assertLess(markdown.index("B.swift"), markdown.index("A.swift"))  # Least covered first.


if __name__ == "__main__":
    unittest.main()
