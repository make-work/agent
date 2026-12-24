#!/usr/bin/env python3
"""Guardrails for non-UI core SwiftPM modules.

Enforces three invariants. The first two cover every non-UI app-free core module (plus
RepoPromptShared) declared in Scripts/modularization/modules.json:
1. Hard zero ban on `import AppKit` and `import SwiftUI`.
2. Per-module ceiling ratchets (defaulting to 0 for any unlisted module or rule) for
   Apple-UI/platform/global-state/blocking leaks:
   - `import Combine`
   - `import CoreGraphics`
   - `import UniformTypeIdentifiers`
   - `import Security`
   - `UserDefaults.standard`
   - `Bundle.main`
   - `DispatchSemaphore`
   - `@MainActor`
3. Per-file main-actor ceilings for those modules plus the app target, except its `Views/`
   folders and `Infrastructure/UI/`. An unlisted file has a ceiling of 0, so a moved or
   renamed file fails until its entry in the baseline is edited by hand and reviewed.
   `update` only lowers or removes entries; `--allow-regression` does not apply to them.

The per-file rules are a text scan. They cannot see inherited isolation, or code added inside a
type that is already marked.

Usage:
  core_module_purity_guardrails.py report [--root DIR] [--details]
  core_module_purity_guardrails.py check  [--root DIR] [--baseline FILE]
  core_module_purity_guardrails.py update [--root DIR] [--baseline FILE] [--allow-regression]
                                      [--seed-file-ceilings]
"""

from __future__ import annotations

import argparse
import json
import re
import sys
from pathlib import Path
from typing import Dict, Iterator, List, Mapping, Optional, Sequence, Tuple

from modularization_metrics import swift_files
from swift_imports import SwiftImportScanError, UI_MODULES, mask_non_code, scan_imports, strip_bom

SCRIPT_DIR = Path(__file__).resolve().parent
DEFAULT_ROOT = SCRIPT_DIR.parent
DEFAULT_MODULES = Path("Scripts/modularization/modules.json")
DEFAULT_BASELINE = Path("docs/migrations/build-modularization/core-purity-ratchets.json")

UI_ALLOWED_MODULES = frozenset({"RepoPromptDesignSystem", "RepoPromptSettingsUI"})
ALWAYS_AUDITED_MODULES = frozenset({"RepoPromptShared"})

IMPORT_RULES: Mapping[str, str] = {
    "import_combine": "Combine",
    "import_core_graphics": "CoreGraphics",
    "import_uniform_type_identifiers": "UniformTypeIdentifiers",
    "import_security": "Security",
}

PATTERN_RULES: Mapping[str, re.Pattern[str]] = {
    "userdefaults_standard": re.compile(r"\bUserDefaults`?\s*\.\s*`?standard\b"),
    "bundle_main": re.compile(r"\bBundle`?\s*\.\s*`?main\b"),
    "dispatch_semaphore": re.compile(r"\bDispatchSemaphore\b"),
    "main_actor": re.compile(r"@\s*`?MainActor\b"),
}

ALL_RULES: Tuple[str, ...] = tuple(IMPORT_RULES.keys()) + tuple(PATTERN_RULES.keys())

APP_SOURCE_ROOT = Path("Sources/RepoPrompt")
APP_UI_ROOT = APP_SOURCE_ROOT / "Infrastructure/UI"

FILE_RULES: Mapping[str, re.Pattern[str]] = {
    "main_actor": PATTERN_RULES["main_actor"],
    "main_actor_run": re.compile(r"\bMainActor`?\s*\.\s*`?run\b"),
    "main_actor_assume_isolated": re.compile(r"\bMainActor`?\s*\.\s*`?assumeIsolated\b"),
    # Also counts the implicit form, as in `receive(on: .main)` and `queue: .main`.
    "main_queue": re.compile(
        r"\b(?:DispatchQueue|RunLoop|OperationQueue)`?\s*\.\s*`?main\b|\b(?:on|queue|to)\s*:\s*\.\s*main\b"
    ),
}


def audited_modules(root: Path, modules_file: Path = DEFAULT_MODULES) -> Dict[str, Path]:
    catalog = json.loads((root / modules_file).read_text(encoding="utf-8"))
    modules = catalog["modules"]
    result: Dict[str, Path] = {}
    for name, entry in sorted(modules.items()):
        source_root = entry.get("source_root", "")
        if not source_root.startswith("Sources/"):
            continue
        if name in UI_ALLOWED_MODULES:
            continue
        if entry.get("app_free_tests") or name in ALWAYS_AUDITED_MODULES:
            result[name] = root / source_root
    if not result:
        raise SwiftImportScanError("no core modules selected for audit")
    return result


def collect(
    root: Path,
    modules_file: Path = DEFAULT_MODULES,
) -> Tuple[List[str], Dict[str, Dict[str, int]], Dict[str, Dict[str, List[str]]]]:
    """Scan all audited core modules.

    Returns (ui_import_violations, non_zero_counts_by_module, hit_files_by_module_rule).
    """
    ui_violations: List[str] = []
    counts: Dict[str, Dict[str, int]] = {}
    details: Dict[str, Dict[str, List[str]]] = {}

    for module_name, module_dir in audited_modules(root, modules_file).items():
        module_counts: Dict[str, int] = {rule: 0 for rule in ALL_RULES}
        module_details: Dict[str, List[str]] = {rule: [] for rule in ALL_RULES}

        files = swift_files(module_dir)
        if not files:
            raise SwiftImportScanError(f"{module_name}: no Swift sources found in {module_dir}")
        for path in files:
            rel = path.relative_to(root).as_posix()
            raw = path.read_text(encoding="utf-8")
            stripped = strip_bom(raw)
            try:
                imports = scan_imports(stripped)
                masked = mask_non_code(stripped, preserve_interpolations=True)
            except SwiftImportScanError as error:
                raise SwiftImportScanError(f"{rel}: {error}") from error

            lines = stripped.splitlines()
            for line_no, imported in imports:
                if imported in UI_MODULES:
                    ui_violations.append(f"{module_name}: {rel}:{line_no}: {lines[line_no - 1].strip()}")
                for rule, target_module in IMPORT_RULES.items():
                    if imported == target_module:
                        module_counts[rule] += 1
                        module_details[rule].append(f"{rel}:{line_no}")

            for rule, pattern in PATTERN_RULES.items():
                matches = list(pattern.finditer(masked))
                if matches:
                    module_counts[rule] += len(matches)
                    for match in matches:
                        line_no = stripped.count("\n", 0, match.start()) + 1
                        module_details[rule].append(f"{rel}:{line_no}")

        non_zero = {rule: count for rule, count in module_counts.items() if count > 0}
        if non_zero:
            counts[module_name] = dict(sorted(non_zero.items()))
            details[module_name] = {
                rule: hits for rule, hits in sorted(module_details.items()) if hits
            }

    return ui_violations, dict(sorted(counts.items())), dict(sorted(details.items()))


def file_ceiling_sources(root: Path, modules_file: Path = DEFAULT_MODULES) -> Iterator[Path]:
    for module_dir in audited_modules(root, modules_file).values():
        yield from swift_files(module_dir)
    app_files = swift_files(root / APP_SOURCE_ROOT)
    if not app_files:
        raise SwiftImportScanError(f"no Swift sources found in {root / APP_SOURCE_ROOT}")
    for path in app_files:
        relative = path.relative_to(root)
        if "Views" not in relative.parent.parts and APP_UI_ROOT not in relative.parents:
            yield path


def collect_file_counts(root: Path, modules_file: Path = DEFAULT_MODULES) -> Dict[str, Dict[str, int]]:
    counts: Dict[str, Dict[str, int]] = {}
    for path in file_ceiling_sources(root, modules_file):
        rel = path.relative_to(root).as_posix()
        try:
            masked = mask_non_code(strip_bom(path.read_text(encoding="utf-8")), preserve_interpolations=True)
        except SwiftImportScanError as error:
            raise SwiftImportScanError(f"{rel}: {error}") from error
        hits = {rule: len(pattern.findall(masked)) for rule, pattern in FILE_RULES.items()}
        if any(hits.values()):
            counts[rel] = {rule: count for rule, count in hits.items() if count}
    return dict(sorted(counts.items()))


def parse_ceilings(raw_ceilings: object, known_rules: Sequence[str], key: str) -> Dict[str, Dict[str, int]]:
    if not isinstance(raw_ceilings, dict):
        raise ValueError(f"core purity baseline '{key}' must be an object")
    ceilings: Dict[str, Dict[str, int]] = {}
    for name, rules in raw_ceilings.items():
        if not isinstance(rules, dict):
            raise ValueError(f"core purity baseline {key} for {name} must be an object")
        parsed: Dict[str, int] = {}
        for rule, value in rules.items():
            if rule not in known_rules:
                raise ValueError(f"unknown core purity rule '{rule}' for '{name}' in '{key}'")
            if isinstance(value, bool) or not isinstance(value, int) or value < 0:
                raise ValueError(f"invalid ceiling for {name}.{rule}: {value!r}")
            if value > 0:
                parsed[rule] = value
        if parsed:
            ceilings[name] = dict(sorted(parsed.items()))
    return dict(sorted(ceilings.items()))


def load_baseline(path: Path) -> Dict[str, Dict[str, int]]:
    document = json.loads(path.read_text(encoding="utf-8"))
    return parse_ceilings(document["ceilings"], ALL_RULES, "ceilings")


def load_file_ceilings(path: Path) -> Optional[Dict[str, Dict[str, int]]]:
    """Return the per-file map, or None when the baseline or its map is missing."""
    if not path.is_file():
        return None
    document = json.loads(path.read_text(encoding="utf-8"))
    if "file_ceilings" not in document:
        return None
    return parse_ceilings(document["file_ceilings"], tuple(FILE_RULES), "file_ceilings")


def write_baseline(
    path: Path,
    ceilings: Mapping[str, Mapping[str, int]],
    file_ceilings: Mapping[str, Mapping[str, int]],
) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)

    def normalize(raw: Mapping[str, Mapping[str, int]]) -> Dict[str, Dict[str, int]]:
        normalized = {
            name: {rule: int(count) for rule, count in sorted(rules.items()) if int(count) > 0}
            for name, rules in sorted(raw.items())
        }
        return {name: rules for name, rules in normalized.items() if rules}

    document = {
        "description": (
            "Per-module purity ceilings for non-UI core SwiftPM targets. "
            "Unlisted modules and rules have an implicit ceiling of 0. "
            "AppKit/SwiftUI imports are unconditionally banned. "
            "file_ceilings holds per-file main-actor ceilings; an unlisted file is 0, and raising "
            "or adding an entry is a reviewed hand edit. "
            "Tighten after cleanup with `python3 Scripts/core_module_purity_guardrails.py update`."
        ),
        "rules": list(ALL_RULES),
        "ceilings": normalize(ceilings),
        "file_rules": list(FILE_RULES),
        "file_ceilings": normalize(file_ceilings),
    }
    path.write_text(json.dumps(document, indent=2) + "\n", encoding="utf-8")


def regressions(
    current: Mapping[str, Mapping[str, int]],
    baseline: Mapping[str, Mapping[str, int]],
    rules: Sequence[str] = ALL_RULES,
) -> List[str]:
    problems: List[str] = []
    for name in sorted(set(current) | set(baseline)):
        cur_rules = current.get(name, {})
        base_rules = baseline.get(name, {})
        for rule in rules:
            actual = cur_rules.get(rule, 0)
            allowed = base_rules.get(rule, 0)
            if actual > allowed:
                problems.append(f"{name}.{rule}: {actual} > ceiling {allowed}")
    return problems


def improvements(
    current: Mapping[str, Mapping[str, int]],
    baseline: Mapping[str, Mapping[str, int]],
    rules: Sequence[str] = ALL_RULES,
) -> List[str]:
    better: List[str] = []
    for name in sorted(set(current) | set(baseline)):
        cur_rules = current.get(name, {})
        base_rules = baseline.get(name, {})
        for rule in rules:
            actual = cur_rules.get(rule, 0)
            allowed = base_rules.get(rule, 0)
            if actual < allowed:
                better.append(f"{name}.{rule}: {allowed} -> {actual}")
    return better


def main(argv: Optional[Sequence[str]] = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("command", choices=("report", "check", "update"))
    parser.add_argument("--root", type=Path, default=DEFAULT_ROOT)
    parser.add_argument("--baseline", type=Path, default=None)
    parser.add_argument("--modules", type=Path, default=DEFAULT_MODULES)
    parser.add_argument("--details", action="store_true", help="report: include file:line hits")
    parser.add_argument("--allow-regression", action="store_true", help="update: accept higher module ceilings")
    parser.add_argument(
        "--seed-file-ceilings", action="store_true", help="update: create a missing per-file map, once"
    )
    args = parser.parse_args(argv)

    root = args.root.resolve()
    baseline_path = args.baseline or (root / DEFAULT_BASELINE)

    try:
        ui_violations, current, details = collect(root, args.modules)
        file_counts = collect_file_counts(root, args.modules)
    except (OSError, ValueError, KeyError) as error:
        print(f"core module purity scan failed closed: {error}", file=sys.stderr)
        return 2

    if args.command == "report":
        output: Dict[str, object] = {
            "ui_import_violations": ui_violations,
            "ceilings": current,
        }
        if args.details:
            output["details"] = details
            output["file_ceilings"] = file_counts
        print(json.dumps(output, indent=2))
        return 0

    if ui_violations:
        print("core module purity failed: forbidden UI imports in non-UI core modules:", file=sys.stderr)
        for violation in ui_violations:
            print(f"  - {violation}", file=sys.stderr)
        return 1

    file_baseline = load_file_ceilings(baseline_path)

    if args.command == "check":
        if not baseline_path.is_file():
            print(f"core module purity: missing baseline {baseline_path}", file=sys.stderr)
            return 1
        if file_baseline is None:
            print(f"core module purity: {baseline_path} has no per-file ceilings; restore them", file=sys.stderr)
            return 1
        baseline = load_baseline(baseline_path)
        problems = regressions(current, baseline) + regressions(file_counts, file_baseline, tuple(FILE_RULES))
        if problems:
            print("core module purity ceilings regressed:", file=sys.stderr)
            for problem in problems:
                print(f"  - {problem}", file=sys.stderr)
            return 1
        better = improvements(current, baseline) + improvements(file_counts, file_baseline, tuple(FILE_RULES))
        suffix = f" (improved; run update: {'; '.join(better)})" if better else ""
        print(f"core module purity guardrails: ok{suffix}")
        return 0

    if args.seed_file_ceilings and file_baseline is not None:
        print("refusing to reseed per-file ceilings: they already exist", file=sys.stderr)
        return 1
    if not args.seed_file_ceilings and file_baseline is None:
        print(
            f"{baseline_path} has no per-file ceilings; restore them, or create them once with --seed-file-ceilings",
            file=sys.stderr,
        )
        return 1

    problems = []
    if baseline_path.is_file() and not args.allow_regression:
        problems = regressions(current, load_baseline(baseline_path))
        if problems:
            print("refusing to raise core purity ceilings (use --allow-regression with justification):", file=sys.stderr)
    if file_baseline is not None:
        file_problems = regressions(file_counts, file_baseline, tuple(FILE_RULES))
        if file_problems:
            print("refusing to raise per-file ceilings (a reviewed move is a hand edit):", file=sys.stderr)
        problems += file_problems
    if problems:
        for problem in problems:
            print(f"  - {problem}", file=sys.stderr)
        return 1

    write_baseline(baseline_path, current, file_counts)
    print(f"wrote {baseline_path}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
