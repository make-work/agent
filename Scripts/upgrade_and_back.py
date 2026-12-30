#!/usr/bin/env python3
"""Opens one profile with the old and new builds in turn, twice.

Each version opens the folder through its own stores, makes a few edits, and summarizes what it saved
(`UpgradeAndBackTests`). This compares the summaries and lists what disappeared or changed without an edit.

Before building the frozen 87 verifier, check both clean checkouts against the signed 87 source and
candidate commit pins. Overlay just the test in the disposable old checkout, keeping 87's stores:

    test "$(git -C OLD rev-parse HEAD)" = "$OLD_SHA" && test -z "$(git -C OLD status --porcelain)" &&
    test "$(git -C NEW rev-parse HEAD)" = "$NEW_SHA" && test -z "$(git -C NEW status --porcelain)" &&
    file=Tests/RepoPromptTests/App/UpgradeAndBackTests.swift &&
    test "$(git -C OLD rev-parse HEAD:$file)" = efd86b205d661984632b25538664e346874f7949 &&
    cp "NEW/$file" "OLD/$file" && cmp "OLD/$file" "NEW/$file"

For historical build 73 only, use these three files instead:

    cp NEW/Tests/RepoPromptTests/Helpers/FullSizeProfile.swift OLD/Tests/RepoPromptTests/Helpers/
    cp NEW/Tests/RepoPromptTests/App/UpgradeAndBackTests.swift OLD/Tests/RepoPromptTests/App/
    cp NEW/Scripts/Fixtures/UpgradeAndBackStores73.swift OLD/Tests/RepoPromptTests/App/UpgradeAndBackStores.swift

Then run this in each worktree, which builds the tests and skips this one:

    ./conductor test --scratch upgrade --swiftc-flag=-DMINIBRAIN_AGENT --filter UpgradeAndBackTests

To use a copy of a real profile instead of a generated one, quit the app, copy its folder, export its
preferences into the copy as `Preferences.plist`, and pass `--profile COPY --copied-from ORIGINAL`.
"""

import argparse
import collections
import hashlib
import json
import os
import pwd
import re
import subprocess
import sys
from pathlib import Path
from urllib.parse import quote

from ci_app_test_runner import module_runtime_environment

HOME = Path(pwd.getpwuid(os.getuid()).pw_dir)  # not $HOME, which can name another folder
PROTECTED = [HOME / "Library/Application Support" / name for name in ("Minibrain Agent", "RepoPrompt CE")]
PREFERENCES_DOMAIN = "dev.minibrain.agent.upgrade-test"
TEST = "RepoPromptTests.UpgradeAndBackTests/testOpensProfile"


def digest(name):
    return hashlib.sha256(name.encode()).hexdigest()[:10]


def value_digest(value):
    """The digest a summary holds for one saved value."""
    return hashlib.sha256(json.dumps([value], separators=(",", ":")).encode()).hexdigest()[:16]


ACTIVE_RUN_STATES = {value_digest(s) for s in ("running", "waitingForUser", "waitingForQuestion", "waitingForApproval")}

# Changes that need no edit: summary key, whether these old and new values are expected, and why.
# Field names are digests in the summaries. A value that is missing on either side is never expected.
EXPECTED = [
    (f"settings/{digest('updatedAt')}", lambda old, new: True, "The time of the last settings save"),
    (
        f"chat/[^/]+/{digest('lastRunState')}",
        lambda old, new: old in ACTIVE_RUN_STATES and new == value_digest("idle"),
        "A chat that was running is saved as stopped once it is opened",
    ),
]


def fail(message):
    sys.exit(f"error: {message}")


def admit(path):
    """Refuses the profiles of installed apps, also through a symlink, and any folder that holds one."""
    folder = Path(os.path.realpath(path))
    for protected in PROTECTED:
        real = Path(os.path.realpath(protected))
        parts, protected_parts = [[part.lower() for part in p.parts] for p in (folder, real)]
        shorter = min(len(parts), len(protected_parts))
        if parts[:shorter] == protected_parts[:shorter]:
            fail("this folder is, contains or lies inside the profile of an installed app")
    return folder


def test_bundle(path):
    """The app test bundle of a worktree's `--scratch upgrade` build, and the worktree."""
    path = Path(path).resolve()
    build = path / ".build/measure/upgrade"
    bundles = {p.resolve() for p in build.glob("**/*.xctest") if p.stem.endswith("PackageTests") or p.stem == "RepoPromptTests"}
    if len(bundles) != 1:
        fail(f"expected one app test bundle below {build}, found {len(bundles)}")
    return bundles.pop(), path


def sandbox(xctest):
    def quoted(path):
        return json.dumps(os.path.realpath(path))

    closed = " ".join(f"(subpath {quoted(p)})" for p in [*PROTECTED, HOME / "Library/Keychains"])
    return (
        "(version 1)(allow default)(deny network*)"
        f"(deny file-read* file-write* {closed})"
        '(deny mach-lookup (global-name "com.apple.SecurityServer") (global-name "com.apple.securityd.xpc"))'
        f'(deny process-exec*)(allow process-exec (literal "/usr/bin/env") (literal {quoted(xctest)}))'
    )


def run_step(step, version, folder, output):
    bundle, worktree = version
    find = subprocess.run(["xcrun", "--find", "xctest"], check=True, capture_output=True, text=True)
    xctest = os.path.realpath(find.stdout.strip())
    environment = module_runtime_environment(bundle, {}, worktree)
    environment |= {"UPGRADE_PROFILE": str(folder), "UPGRADE_OUTPUT": str(output), "UPGRADE_STEP": str(step)}
    # The stores look for the installed apps' profiles in the home folder and stop if the sandbox refuses that.
    home = output / "home"
    home.mkdir(exist_ok=True)
    environment["CFFIXED_USER_HOME"] = str(home)
    # `sandbox-exec` drops the library paths, so `env` sets them inside the sandbox.
    variables = [f"{name}={value}" for name, value in environment.items()]
    log = output / f"{step}.log"
    with log.open("w") as stream:
        subprocess.run(
            ["/usr/bin/sandbox-exec", "-p", sandbox(xctest), "/usr/bin/env", *variables, xctest, "-XCTest", TEST, str(bundle)],
            stdout=stream, stderr=subprocess.STDOUT, check=False,
        )
    subprocess.run(["defaults", "delete", PREFERENCES_DOMAIN], capture_output=True, check=False)
    text = log.read_text(errors="replace")
    if "Executed 1 test, with 0 failures" not in text or not (output / f"{step}-after.json").exists():
        fail(f"step {step} did not pass; see {log}")


def relocate(folder, original):
    """The workspace store saves full document paths. Without this the copy would name the original's."""
    def forms(path):
        plain = "file://" + quote(str(path).rstrip("/")) + "/"
        return [plain.encode(), plain.replace("/", "\\/").encode()]

    pairs = list(zip(forms(original), forms(folder)))
    for file in (folder / "DomainRuntime").rglob("*.json"):
        data = file.read_bytes()
        changed = data
        for old, new in pairs:
            changed = changed.replace(old, new)
        if changed != data:
            file.write_bytes(changed)


def other_files(folder):
    """Files that no summary covers. Neither version has a reason to touch them here."""
    covered = re.compile(
        r"(DomainRuntime|Events|Overseer|Settings)/|Preferences\.plist$|windowSessions\.json$"
        r"|Workspaces/([^/]+/(workspace\.json|UnsentText\.json|AgentSessions/.*)|[^/]+\.json)$|.*\.lock$|.*\.DS_Store$"
    )
    files = {}
    for file in folder.rglob("*"):
        relative = str(file.relative_to(folder))
        if file.is_file() and not file.is_symlink() and not covered.match(relative):
            files["file/" + digest(relative)] = hashlib.sha256(file.read_bytes()).hexdigest()[:16]
    return files


def known_names(worktree):
    """Names saved fields, but only those that are words of the app's own source."""
    source = subprocess.run(
        ["git", "grep", "-hoIE", r"[A-Za-z_][A-Za-z0-9_.]+", "--", "Sources"],
        cwd=worktree, capture_output=True, text=True, check=False,
    ).stdout
    words = set(source.split())
    return {digest(prefix + word): prefix + word for word in words for prefix in ("", "b15.")}


def compare(before, after, edits, ignored):
    """Returns (unexplained, expected) changes, each as (key, what happened, reason)."""
    unexplained, expected, shown = [], [], set()

    def edit_for(key):
        for edit in edits:
            if key == edit["key"] or (edit["key"].endswith("/") and key.startswith(edit["key"])):
                return edit
        return None

    for key in sorted(before.keys() | after.keys()):
        if before.get(key) == after.get(key) or key.startswith(ignored):
            continue
        what = "disappeared" if key not in after else "appeared" if key not in before else "changed"
        edit = edit_for(key)
        if edit and '/turn/' in key and (key != edit['key'] or what != 'appeared'):
            unexplained.append((key, what, 'only an exact new turn may be appended'))
            continue
        if edit:
            shown.add(edit["key"])
            reason = edit["why"]
        elif what == "changed":
            reason = next(
                (why for rule, fits, why in EXPECTED if re.fullmatch(rule, key) and fits(before[key], after[key])), None
            )
        else:
            reason = None
        # An edit that removes explains only a missing item, and any other edit never does.
        if reason is None or (edit and (what == "disappeared") != edit["removes"]):
            unexplained.append((key, what, reason or "no edit and no known reason"))
        else:
            expected.append((key, what, reason))
    for edit in edits:
        if edit["mustShow"] and edit["key"] not in shown:
            unexplained.append((edit["key"], "was not saved", edit["why"]))
    return unexplained, expected


def readable(key, names):
    return "/".join(names.get(part, part) for part in key.split("/"))


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--old", required=True, help="the older version's worktree")
    parser.add_argument("--new", required=True, help="the newer version's worktree")
    parser.add_argument("--output", required=True, help="a new folder for the generated profile and the report")
    parser.add_argument("--profile", help="a copy of a real profile; it is changed")
    parser.add_argument("--copied-from", help="where the copy was made from")
    options = parser.parse_args()
    if bool(options.profile) != bool(options.copied_from):
        parser.error("--profile and --copied-from go together")

    output = admit(options.output)
    folder = admit(options.profile) if options.profile else output / "profile"
    bundles = {"old": test_bundle(options.old), "new": test_bundle(options.new)}
    output.mkdir(parents=True)
    if options.profile:
        relocate(folder, options.copied_from)
    else:
        folder.mkdir()
        print("Writing the profile with the old build", flush=True)
        run_step(0, bundles["old"], folder, output)

    def load(name):
        return json.loads((output / f"{name}.json").read_text())

    names = known_names(options.new)
    previous = None if options.profile else load("0-after")
    if previous is not None:
        turns = collections.Counter(k.split('/')[1] for k in previous['items'] if k.startswith('chat/') and '/turn/' in k)
        if len(turns) != 4000 or set(turns.values()) != {3}:
            fail('the generated profile must start with three turns in each of 4,000 chats')
    previous_version = "old"
    unsent = {}
    problems, report = 0, []
    files = other_files(folder)

    def say(line=""):
        report.append(line)

    def add_section(title, before, after, edits=(), ignored=("unsent/",)):
        nonlocal problems
        unexplained, expected = compare(before, after, edits, ignored)
        problems += len(unexplained)
        say(f"\n## {title}")
        say(f"Disappeared or changed without an edit: {len(unexplained)}")
        for key, what, reason in unexplained:
            say(f"  {readable(key, names)}: {what} ({reason})")
        reasons = collections.Counter(reason for _, _, reason in expected)
        say(f"Expected changes: {len(expected)}")
        for reason, count in sorted(reasons.items()):
            say(f"  {count} × {reason}")

    counts = []
    for step, version in enumerate(["old", "new", "old", "new"], start=1):
        print(f"Step {step}: opening and editing with {version}", flush=True)
        run_step(step, bundles[version], folder, output)
        before, after = load(f"{step}-before"), load(f"{step}-after")
        if previous:
            if previous["product"] != before["product"]:
                fail("the two versions were built for different products; build both with the same flags")
            add_section(f"Step {step}: opened by {version} after {previous_version}", previous["items"], before["items"])
        ignored = ("unsent/",)
        if before["savesUnsentText"]:
            ignored = ()
            saved = {k: v for k, v in before["items"].items() if k.startswith("unsent/")}
            add_section(f"Step {step}: unsent text since {version} last ran", unsent, saved, ignored=())
            unsent = {k: v for k, v in after["items"].items() if k.startswith("unsent/")}
        appended = [edit['key'] for edit in after['edits'] if '/turn/' in edit['key']]
        if len(appended) != 1 or not re.fullmatch(r'chat/[^/]+/turn/[^/]+', appended[0]):
            fail(f'step {step} must declare one exact new turn. Check the test overlay on both builds')
        turn = appended[0]
        messages = turn.split('/turn/')[0] + '/messages'
        if turn in before['items'] or turn not in after['items'] or int(after['items'][messages]) != int(before['items'][messages]) + 1:
            fail(f'step {step} must append one turn and one message to the same chat')
        add_section(f"Step {step}: edited by {version}", before["items"], after["items"], after["edits"], ignored)
        now = other_files(folder)
        add_section(f"Step {step}: other files", files, now)
        files = now
        previous, previous_version = after, version
        kinds = {(key.split("/")[0], key.split("/")[1]) for key in after["items"] if "/" in key}
        counts.append((version, collections.Counter(kind for kind, _ in kinds)))
        messages = sum(int(v) for k, v in after["items"].items() if k.startswith("chat/") and k.endswith("/messages"))
        counts[-1][1]["message"] = messages
        counts[-1][1]["queued"] = sum(k.startswith("queued/") for k in after["items"])
        unreadable = [k for k in after["items"] if k.endswith(("/unreadable", "/unavailable", "/readOnly"))]
        problems += len(unreadable)
        for key in unreadable:
            say(f"  {key}")

    say("\n## Counts after each step")
    for step, (version, counter) in enumerate(counts, start=1):
        say(f"  {step} {version}: " + ", ".join(f"{kind} {counter[kind]}" for kind in sorted(counter)))
    say(f"\n{'PASSED: nothing was lost' if problems == 0 else f'FAILED: {problems} problems'}")
    path = output / "report.txt"
    path.write_text("\n".join(report).lstrip() + "\n")
    print("\n".join(report[-8:]) + f"\nFull report: {path}")
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
