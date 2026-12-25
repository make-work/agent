#!/usr/bin/env python3
"""Unit tests for core-module purity guardrails."""

from __future__ import annotations

import contextlib
import io
import json
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

import core_module_purity_guardrails as purity  # noqa: E402

HOP_OWNER = "Sources/RepoPrompt/Features/Owner.swift"


def write(root: Path, relative: str, text: str) -> None:
    path = root / relative
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text, encoding="utf-8")


def make_fixture(root: Path) -> None:
    catalog = {
        "modules": {
            "RepoPromptCoreClean": {
                "source_root": "Sources/RepoPromptCoreClean",
                "app_free_tests": True,
            },
            "RepoPromptCoreLegacy": {
                "source_root": "Sources/RepoPromptCoreLegacy",
                "app_free_tests": True,
            },
            "RepoPromptShared": {
                "source_root": "Sources/RepoPromptShared",
                "app_free_tests": False,
            },
            "RepoPromptDesignSystem": {
                "source_root": "Sources/RepoPromptDesignSystem",
                "app_free_tests": True,
            },
            "RepoPromptApp": {
                "source_root": "Sources/RepoPrompt",
                "app_free_tests": False,
            },
        }
    }
    write(root, "Scripts/modularization/modules.json", json.dumps(catalog))
    write(
        root,
        "Sources/RepoPromptCoreClean/Clean.swift",
        'import Foundation\n// import Combine\nlet text = "UserDefaults.standard @MainActor DispatchSemaphore"\n',
    )
    write(
        root,
        "Sources/RepoPromptCoreLegacy/Legacy.swift",
        "import Foundation\nimport Combine\n@MainActor struct Legacy { let d = UserDefaults.standard }\n",
    )
    write(root, "Sources/RepoPromptShared/Shared.swift", "import Foundation\nlet s = Bundle.main.bundlePath\n")
    write(root, "Sources/RepoPromptDesignSystem/UI.swift", "import SwiftUI\nimport AppKit\n")
    write(root, "Sources/RepoPrompt/App.swift", "import SwiftUI\nlet x = UserDefaults.standard\n")


class CoreModulePurityTests(unittest.TestCase):
    def run_main(self, *args: str) -> tuple[int, str, str]:
        stdout = io.StringIO()
        stderr = io.StringIO()
        with contextlib.redirect_stdout(stdout), contextlib.redirect_stderr(stderr):
            code = purity.main(list(args))
        return code, stdout.getvalue(), stderr.getvalue()

    def test_missing_or_empty_module_cannot_clear_the_baseline(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            make_fixture(root)
            baseline = root / purity.DEFAULT_BASELINE
            self.assertEqual(self.run_main("update", "--seed-file-ceilings", "--root", tmp)[0], 0)
            original = baseline.read_bytes()
            directory = root / "Sources/RepoPromptCoreLegacy"
            (directory / "Legacy.swift").unlink()
            for missing in (False, True):
                if missing:
                    directory.rmdir()
                for command in ("check", "update"):
                    code, _, error = self.run_main(command, "--root", tmp)
                    self.assertEqual(code, 2)
                    self.assertIn("RepoPromptCoreLegacy", error)
                    self.assertEqual(baseline.read_bytes(), original)

    def test_checkout_in_build_directory_retains_executable_interpolations(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / ".build/checkouts/repo"
            make_fixture(root)
            write(root, "Sources/RepoPromptCoreClean/.build/Generated.swift", "import SwiftUI\n")
            write(root, "Sources/RepoPromptCoreClean/More.swift",
                  'let a = UserDefaults /* comment */\n    .standard\n'
                  'let b = #"literal Bundle.main \\\\#(notCode)"#\n'
                  'let c = #"\\#(Bundle.main)"#\n'
                  'let d = "\\(f("Bundle.main", "\\(UserDefaults.standard)", /* Bundle.main */ 1))"\n'
                  'let e = #/UserDefaults.standard/#\n'
                  'let f = "literal \\\\(DispatchSemaphore())"\n')
            violations, counts, details = purity.collect(root)
            self.assertEqual(violations, [])
            self.assertEqual(counts["RepoPromptCoreClean"], {"bundle_main": 1, "userdefaults_standard": 2})
            self.assertEqual(details["RepoPromptCoreClean"]["bundle_main"], ["Sources/RepoPromptCoreClean/More.swift:4"])

    def test_collect_ignores_comments_strings_and_ui_modules(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            make_fixture(root)
            ui_violations, counts, _ = purity.collect(root)
        self.assertEqual(ui_violations, [])
        self.assertNotIn("RepoPromptCoreClean", counts)
        self.assertNotIn("RepoPromptDesignSystem", counts)
        self.assertNotIn("RepoPromptApp", counts)
        self.assertEqual(
            counts["RepoPromptCoreLegacy"],
            {"import_combine": 1, "main_actor": 1, "userdefaults_standard": 1},
        )
        self.assertEqual(counts["RepoPromptShared"], {"bundle_main": 1})

    def test_hard_ban_on_appkit_and_swiftui_in_core_modules(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            make_fixture(root)
            baseline = root / "core-purity-ratchets.json"
            code, _, _ = self.run_main("update", "--seed-file-ceilings", "--root", tmp, "--baseline", str(baseline))
            self.assertEqual(code, 0)

            write(root, "Sources/RepoPromptCoreClean/Leak.swift", "import AppKit\n")
            code, _, err = self.run_main("check", "--root", tmp, "--baseline", str(baseline))
            self.assertEqual(code, 1)
            self.assertIn("forbidden UI imports", err)
            self.assertIn("RepoPromptCoreClean", err)

            # Even --allow-regression cannot bypass the hard AppKit/SwiftUI ban.
            code, _, err = self.run_main(
                "update", "--root", tmp, "--baseline", str(baseline), "--allow-regression"
            )
            self.assertEqual(code, 1)
            self.assertIn("forbidden UI imports", err)

    def test_unlisted_clean_module_defaults_to_zero_ceiling(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            make_fixture(root)
            baseline = root / "core-purity-ratchets.json"
            code, _, _ = self.run_main("update", "--seed-file-ceilings", "--root", tmp, "--baseline", str(baseline))
            self.assertEqual(code, 0)
            code, out, _ = self.run_main("check", "--root", tmp, "--baseline", str(baseline))
            self.assertEqual(code, 0)
            self.assertIn("core module purity guardrails: ok", out)

            write(
                root,
                "Sources/RepoPromptCoreClean/SemaphoreLeak.swift",
                "import Dispatch\nlet sem = DispatchSemaphore(value: 0)\n",
            )
            code, _, err = self.run_main("check", "--root", tmp, "--baseline", str(baseline))
            self.assertEqual(code, 1)
            self.assertIn("RepoPromptCoreClean.dispatch_semaphore: 1 > ceiling 0", err)

            code, _, err = self.run_main("update", "--root", tmp, "--baseline", str(baseline))
            self.assertEqual(code, 1)
            self.assertIn("refusing to raise core purity ceilings", err)

    def test_improvement_reports_and_tightens_ceiling(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            make_fixture(root)
            baseline = root / "core-purity-ratchets.json"
            self.assertEqual(self.run_main("update", "--seed-file-ceilings", "--root", tmp, "--baseline", str(baseline))[0], 0)

            write(root, "Sources/RepoPromptShared/Shared.swift", "import Foundation\n")
            code, out, _ = self.run_main("check", "--root", tmp, "--baseline", str(baseline))
            self.assertEqual(code, 0)
            self.assertIn("RepoPromptShared.bundle_main: 1 -> 0", out)

            self.assertEqual(self.run_main("update", "--root", tmp, "--baseline", str(baseline))[0], 0)
            updated = json.loads(baseline.read_text(encoding="utf-8"))["ceilings"]
            self.assertNotIn("RepoPromptShared", updated)

    def test_fails_closed_on_unterminated_string_literal(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            make_fixture(root)
            baseline = root / "core-purity-ratchets.json"
            self.assertEqual(self.run_main("update", "--seed-file-ceilings", "--root", tmp, "--baseline", str(baseline))[0], 0)
            write(root, "Sources/RepoPromptCoreClean/Broken.swift", 'let broken = "unterminated\n')
            code, _, err = self.run_main("check", "--root", tmp, "--baseline", str(baseline))
            self.assertEqual(code, 2)
            self.assertIn("failed closed", err)

    def seeded_fixture(self, root: Path) -> Path:
        make_fixture(root)
        write(root, HOP_OWNER, "@MainActor func a() {}\nfunc b() async { await MainActor.run {} }\n")
        self.assertEqual(self.run_main("update", "--seed-file-ceilings", "--root", str(root))[0], 0)
        self.assertEqual(self.run_main("check", "--root", str(root))[0], 0)
        return root / purity.DEFAULT_BASELINE

    def assert_file_regression(self, root: Path, problem: str) -> None:
        baseline = root / purity.DEFAULT_BASELINE
        original = baseline.read_bytes()
        for command in (("check",), ("update",), ("update", "--allow-regression")):
            code, _, err = self.run_main(*command, "--root", str(root))
            self.assertEqual(code, 1, command)
            self.assertIn(problem, err)
            self.assertEqual(baseline.read_bytes(), original)

    def test_hop_moved_into_a_new_file_fails_while_the_total_falls(self) -> None:
        moved = "Sources/RepoPrompt/Features/New.swift"
        for hop, rule in (
            ("@MainActor func c() {}", "main_actor"),
            ("func c() async { await MainActor.run {} }", "main_actor_run"),
            ("func c() { MainActor.assumeIsolated {} }", "main_actor_assume_isolated"),
            ("func c() { DispatchQueue.main.async {} }", "main_queue"),
            ("let c = RunLoop.main", "main_queue"),
            ("let c = OperationQueue\n    .main", "main_queue"),
            ("let c = subject.receive(on: .main)", "main_queue"),
        ):
            with self.subTest(hop=hop), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                self.seeded_fixture(root)
                write(root, HOP_OWNER, "func a() {}\n")
                write(root, moved, hop + "\n")
                self.assert_file_regression(root, f"{moved}.{rule}: 1 > ceiling 0")

    def test_renamed_file_fails_until_its_entry_is_edited(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            baseline = self.seeded_fixture(root)
            renamed = "Sources/RepoPrompt/Features/Renamed.swift"
            (root / HOP_OWNER).rename(root / renamed)
            self.assert_file_regression(root, f"{renamed}.main_actor: 1 > ceiling 0")

            document = json.loads(baseline.read_text(encoding="utf-8"))
            document["file_ceilings"][renamed] = document["file_ceilings"].pop(HOP_OWNER)
            baseline.write_text(json.dumps(document), encoding="utf-8")
            self.assertEqual(self.run_main("check", "--root", tmp)[0], 0)

    def test_file_scan_counts_interpolations_but_not_comments_strings_or_views(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            make_fixture(root)
            write(root, HOP_OWNER,
                  '// @MainActor\n/* DispatchQueue.main */\nlet a = "MainActor.run RunLoop.main"\n'
                  'let b = "\\(DispatchQueue.main.label)"\n')
            for excluded in ("Features/Chat/Views/Row.swift", "Infrastructure/UI/Panel.swift"):
                write(root, f"Sources/RepoPrompt/{excluded}", "@MainActor func a() {}\n")
            self.assertEqual(purity.collect_file_counts(root), {
                HOP_OWNER: {"main_queue": 1},
                "Sources/RepoPromptCoreLegacy/Legacy.swift": {"main_actor": 1},
            })

    def test_file_improvement_lowers_a_ceiling_that_update_cannot_raise_again(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            baseline = self.seeded_fixture(root)
            before = (root / HOP_OWNER).read_text(encoding="utf-8")
            write(root, HOP_OWNER, "@MainActor func a() {}\n")
            self.assertEqual(self.run_main("update", "--root", tmp)[0], 0)
            ceilings = json.loads(baseline.read_text(encoding="utf-8"))["file_ceilings"]
            self.assertEqual(ceilings[HOP_OWNER], {"main_actor": 1})

            write(root, HOP_OWNER, before)
            self.assert_file_regression(root, f"{HOP_OWNER}.main_actor_run: 1 > ceiling 0")

    def test_missing_file_map_fails_until_seeded_once(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            baseline = self.seeded_fixture(root)
            document = json.loads(baseline.read_text(encoding="utf-8"))
            seeded = document.pop("file_ceilings")
            baseline.write_text(json.dumps(document), encoding="utf-8")
            for command in (("check",), ("update",), ("update", "--allow-regression")):
                code, _, err = self.run_main(*command, "--root", tmp)
                self.assertEqual(code, 1, command)
                self.assertIn("no per-file ceilings", err)

            self.assertEqual(self.run_main("update", "--seed-file-ceilings", "--root", tmp)[0], 0)
            self.assertEqual(self.run_main("update", "--root", tmp)[0], 0)
            self.assertEqual(json.loads(baseline.read_text(encoding="utf-8"))["file_ceilings"], seeded)
            code, _, err = self.run_main("update", "--seed-file-ceilings", "--root", tmp)
            self.assertEqual(code, 1)
            self.assertIn("refusing to reseed", err)


if __name__ == "__main__":
    unittest.main()
