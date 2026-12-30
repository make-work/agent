#!/usr/bin/env python3
"""Product-identity drift guard.

`MCPFilesystemIdentity` owns the names Swift code uses to select, create, launch, change or remove
product resources. `product_identity.py` repeats the few that scripts need, and a parity test ties the
two together. This guard reports a product name spelled anywhere else. Each hit is keyed by file, sink and literal and must match a row and count
in `minibrain_identity_exceptions.tsv`. Line numbers never matter, and a new use of an excepted
literal fails because its sink or its count differs.
"""

from __future__ import annotations

from collections import Counter
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parent.parent
MANIFEST = "Scripts/minibrain_identity_exceptions.tsv"
OWNERS = {
    "Sources/RepoPromptShared/MCP/MCPFilesystemIdentity.swift",
    "Sources/RepoPromptShared/MCP/MCPFilesystemIdentity+Product.swift",
}
SCRIPT_OWNER = "Scripts/product_identity.py"
TEMPLATE = re.compile(r"Sources/RepoPromptShared/Workflows/WorkflowPrompt(?:\+\w+|SharedFragments)\.swift")
TEMPLATE_RENDERER = "Sources/RepoPromptShared/Workflows/RepoPromptWorkflowPrompts.swift"
TEMPLATE_PROJECTION = '.replacingOccurrences(of: "rpce-cli", with: MCPFilesystemIdentity.current.documentedCLICommandName)'

# Why each kind of exception may name a product directly.
ROLES = {
    "trust": "Signing requirement, Keychain service or account, or a local record of them. SecureStorage owns these; a change abandons credentials.",
    "migration": "Reads or marks state written by an earlier release.",
    "legacy-link": "Recognizes links and wrappers installed by earlier releases.",
    "bundle": "A file, resource or Info.plist key inside the app's own bundle.",
    "wire": "Protocol, schema, tool or prompt vocabulary shared with other processes, not a resource name.",
    "transcript": "Parses tool names recorded by any earlier session.",
    "scratch": "A uniquely named temporary item, or its marker inside one, that no other process looks up.",
    "template": "Placeholder the workflow renderer replaces with the documented command.",
    "in-process": "Visible only inside this process, such as error domains and view identifiers.",
    "preference": "A key inside this product's own preferences domain.",
    "diagnostics": "Debug-only harness, benchmark or fixture.",
    "display": "Text or an export file name shown to people, never used to find a resource.",
    "tooling": "Builds, installs, launches or checks the CE development app or the upstream CE release.",
    "distribution": "The scripts' product table and the Make Work distribution owner, or a literal a parity test ties to them.",
}

BRAND = r"(?:RepoPrompt(?: CE)?|Minibrain(?: Agent)?)(?: Debug)?"
TERM = re.compile(r"repoprompt|agent-updates/|pvncher|rpce|minibrain|\b(?:claude-)?mba\b|\bmbd?-h-|\bb15\.|CustomStorageURL|\bMCP(?:Events|KillSignals)-|\brp-ce-cli|\brp-cli|claude-rp|\brp-(?:build|investigate|deep-plan|reminder|oracle-export"
                  r"|review|refactor|orchestrate|optimize|agent-|worktree-)|\brp/(?:agent|worktree)/", re.IGNORECASE)
TOKEN = re.compile(r"(?:(?:RepoPrompt (?:CLI|CE Debug Recovery|CE Debug|CE)|Minibrain Agent(?: Debug)?(?: CLI| Recovery)?)\b|[\w./:@~$%+-])+")
PROSE_BRAND = re.compile(rf"(?:{BRAND}|REPOPROMPT)(?:-[a-z]+)?[.:]*")
ENVIRONMENT_NAME = re.compile(r"_*[A-Z0-9_]*(?:REPOPROMPT|RPCE)_[A-Z0-9_]+")
WEBSITE = re.compile(r"https?://repoprompt\.(?:com|app)(?:/|$)")
# A brand inside a path is a directory or file name, never prose.
PATH_SINK = re.compile(r"(?:^|\.)(?:appendingPathComponent\(|appending\((?:path|component):|URL\((?:fileURLWithPath|filePath):)$")
# Diagnostics and names of in-process objects. No path, registration or lookup can depend on them.
PROCESS_LOCAL_SINK = re.compile(
    r"(?:^|\.)(?:(?:DispatchQueue|Logger|FileHandleChunkChannel)\(label|(?:Logger|OSLog|OSSignposter)\(subsystem|NSError\(domain):$"
    r"|(?:^|\.)(?:Notification\.Name|NSAttributedString\.Key|print|NSLog|diagnosticLog|ProcessDebugLogging\.log"
    r"|(?:log|logger)\.(?:debug|info|notice|warning|error))\($"
)
EXPLICIT_PRODUCT = re.compile(r"\b(?:repoPromptCE|minibrainAgent)\s*\(|\bproduct:\s*\.(?:repoPromptCE|minibrainAgent)\b|\bMCPFilesystemIdentity\s*\(")
PRODUCT_ARM = re.compile(r"case (?:\.(?:repoPromptCE|minibrainAgent)|\(\.(?:repoPromptCE|minibrainAgent), (?:_|\.debug|\.release)\)):$")

# Outside Swift, source layout, SwiftPM product and repository names are not runtime identities.
SCRIPT_TOKEN = re.compile(
    r"Application Support/RepoPrompt CE[\w /.-]*|RepoPrompt(?: CE)?(?: Debug)?\.app|com\.(?:pvncher\.)?repoprompt[\w.-]*"
    r"|dev\.minibrain[\w.-]*|Minibrain[\w-]*(?: Agent)?(?: Debug)?(?: CLI| Recovery| Apps)?(?:\.app)?|\.?(?<!test_)minibrain[\w.-]*|(?<![\w-])(?:claude-)?mba-[\w-]*|(?<![\w-])mbd?-h-|MCP(?:Events|KillSignals)-MBA[\w-]*|RepoPromptCE[\w.-]*|RepoPrompt CE Debug Recovery|RepoPrompt(?:-Debug)?-Backup"
    r"|MCP(?:Events|KillSignals)-CE[\w-]*|\.repoprompt-(?:worktrees|agents-projection|ce-)[\w.-]*|(?<!\brepoprompt/)(?<!\w)repoprompt-(?:ce|mutex)[\w.-]*"
    r"|repoprompt_(?:ce_)?cli\w*|rpce-(?:cli|h-|oracle-retention-)[\w-]*|rpce\.spotlight\.[\w.]*|claude-rp[\w-]*|(?<=['\"/-])RepoPrompt CE(?: Debug)?(?=['\"/}])"
    r"|agent-updates/main/[\w./-]*"
)


SWIFT_DELIMITER = re.compile(r'//[^\n]*|/\*.*?\*/|(?P<open>#*(?:"""|"))|[()\[\]{},\n]', re.DOTALL)
UNFINISHED_LINE = re.compile(r"(?:[=:?(\[,+]|\breturn)\s*$")


def literal_end(source: str, start: int, hashes: str, quote: str):
    """The literal's text with interpolations blanked, their code, and the index after the closing quote."""
    text, nested, index = [], [], start
    piece = re.compile(re.escape(quote + hashes) + r"|\\" + hashes + r"(?P<code>\()|\\" + hashes + ".", re.DOTALL)
    while True:
        match = piece.search(source, index)
        text.append(source[index:match.start()])
        index = match.end()
        if match[0] == quote + hashes:
            return "".join(text), nested, index
        if not match["code"]:
            text.append(" ")
            continue
        depth, begin = 1, index
        while depth:
            inner = SWIFT_DELIMITER.search(source, index)
            index = inner.end()
            if inner["open"]:
                index = literal_end(source, index, inner[0].rstrip('"'), inner[0].lstrip("#"))[2]
            depth += {"(": 1, ")": -1}.get(inner[0], 0)
        nested.append(source[begin:index - 1])
        text.append("\0")


def swift_literals(source: str):
    """Yield (sink, line) for every string literal, ignoring comments and scanning interpolations as code."""
    stack: list[str] = []  # What precedes each open bracket.
    code = [""]  # Code since the last statement or argument boundary, per open bracket.

    def sink() -> str:
        for callee, text in zip(reversed([""] + stack), reversed(code)):
            if callee == "[":
                continue
            text = re.sub(r'(?:""[\s,]*)+', "", " ".join(text.split())).strip()
            label = re.match(r"\w+:", text)
            return callee + (label[0] if label else "") if callee else text
        return ""

    def in_pattern() -> bool:
        return any(text.lstrip().startswith("case") for text in code[-2:])

    index = 0
    while match := SWIFT_DELIMITER.search(source, index):
        code[-1] += source[index:match.start()]
        index, char = match.end(), match[0]
        if match["open"]:
            text, nested, index = literal_end(source, index, char.rstrip('"'), char.lstrip("#"))
            where = sink()
            for line in text.split("\n"):
                yield where, line
            for expression in nested:
                yield from swift_literals(expression)
            code[-1] += '""'
        elif char in "([{":
            callee = re.search(r"([\w.]+)\s*$", code[-1]) if char == "(" else None
            code[-1] += char if char == "(" and code[-1].lstrip().startswith("case") else ""
            stack.append(callee[1] + "(" if callee else "" if char == "{" else "[")
            code.append("")
        elif char in ")]}":
            inner = code.pop() if stack else ""
            if stack:
                stack.pop()
            code[-1] += (inner if in_pattern() else "") + char
        elif char == ",":
            code[-1] = code[-1] + char if in_pattern() else ""
        elif char == "\n":
            code[-1] = code[-1] + " " if UNFINISHED_LINE.search(code[-1]) else ""


def swift_tokens(sink: str, text: str):
    """The product names in one line of a literal that could select a resource."""
    if PROCESS_LOCAL_SINK.search(sink):
        return
    whole = text.strip()
    for match in TOKEN.finditer(text):
        token = match[0]
        if not TERM.search(token) or ENVIRONMENT_NAME.fullmatch(token) or WEBSITE.match(token):
            continue
        if token != whole and PROSE_BRAND.fullmatch(token) and not PATH_SINK.search(sink):
            continue
        yield re.sub(r"(mcp__\w+?__|^RepoPrompt__)\w+", r"\1*", token)


def scan_swift(path: str, source: str):
    hits: Counter = Counter()
    if not TERM.search(source):
        return hits
    for sink, text in swift_literals(source):
        for token in swift_tokens(sink, text):
            if path in OWNERS and PRODUCT_ARM.search(sink):
                continue
            if TEMPLATE.fullmatch(path) and token == "rpce-cli":
                continue  # Only reachable through the projecting renderer.
            hits[path, sink, token] += 1
    if path not in OWNERS:
        for match in EXPLICIT_PRODUCT.finditer(re.sub(r"//.*", "", source)):
            hits[path, "explicit product", re.sub(r"\s+", "", match[0])] += 1
    else:
        # Either form would let a new product inherit CE's names.
        for match in re.finditer(r"\bdefault:|\bswitch buildFlavor\b", source):
            hits[path, "owner switch", match[0]] += 1
    return hits


def scan_text(path: str, source: str):
    hits: Counter = Counter()
    for line in source.split("\n"):
        code = line.strip()
        if code.startswith("#") or code.startswith("<!--"):
            continue
        assigned = re.match(r"(?:(?:export|local|readonly|declare)\s+)?([A-Za-z_]\w*)\s*[:=]", code)
        sink = assigned[1] + "=" if assigned else re.split(r"[\s('\"]", code, maxsplit=1)[0]
        for match in SCRIPT_TOKEN.finditer(line):
            hits[path, sink, match[0].strip()] += 1
    return hits


def scan(root: Path, paths):
    hits: Counter = Counter()
    for path in paths:
        name = Path(path).name
        if path.endswith(".swift"):
            if path.startswith(("Sources/", "Packages/")) and "/Tests/" not in path and name != "Package.swift":
                hits.update(scan_swift(path, (root / path).read_text(encoding="utf-8")))
        elif path != SCRIPT_OWNER and not name.startswith("test_") and (
            (path.startswith("Scripts/") and path.endswith((".py", ".sh")))
            or path.startswith((".github/workflows/", "AppBundle/")) and path.endswith((".yml", ".template", ".plist"))
            or path == "version.env"
        ):
            hits.update(scan_text(path, (root / path).read_text(encoding="utf-8")))
    return hits


def read_manifest(text: str):
    allowed = {}
    for number, line in enumerate(text.splitlines(), 1):
        if not line or line.startswith("#"):
            continue
        role, path, count, sink, token = line.split("\t")
        key = path, sink, token
        if role not in ROLES or key in allowed or not int(count) > 0:
            raise ValueError(f"{MANIFEST}:{number}: unknown role, duplicate row or invalid count")
        allowed[key] = int(count)
    return allowed


def drift(hits, allowed):
    """Unclassified or multiplied names, then exceptions that no longer match anything."""
    problems = []
    for key in sorted(hits.keys() | allowed.keys()):
        found, expected = hits.get(key, 0), allowed.get(key, 0)
        if found != expected:
            path, sink, token = key
            problems.append(f"{path}: {token!r} in {sink!r}: found {found}, classified {expected}")
    return problems


def tracked_files(root: Path):
    listing = subprocess.check_output(["git", "-C", str(root), "ls-files", "-co", "--exclude-standard", "-z"], text=True)
    return sorted(path for path in listing.split("\0") if path and (root / path).is_file())


class GuardTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.allowed = read_manifest((ROOT / MANIFEST).read_text(encoding="utf-8"))

    def source(self, path: str) -> str:
        return (ROOT / path).read_text(encoding="utf-8")

    def mutated(self, path: str, old: str, new: str):
        """Drift in one file after replacing text that must exist."""
        source = self.source(path)
        self.assertIn(old, source)
        scanner = scan_swift if path.endswith(".swift") else scan_text
        return drift(scanner(path, source.replace(old, new, 1)), {key: count for key, count in self.allowed.items() if key[0] == path})

    def assert_reported(self, problems, *fragments):
        self.assertEqual(len(problems), 1, problems)
        for fragment in fragments:
            self.assertIn(fragment, problems[0])

    def test_repository_has_no_unclassified_product_names(self):
        problems = drift(scan(ROOT, tracked_files(ROOT)), self.allowed)
        self.assertEqual(problems, [], "\nRoute each name through its owner, or classify it in " + MANIFEST + ":\n" + "\n".join(problems))

    def test_every_role_is_used(self):
        used = {line.split("\t")[0] for line in self.source(MANIFEST).splitlines() if not line.startswith("#")}
        self.assertEqual(used, set(ROLES))

    def test_bypassing_the_current_identity_fails(self):
        path = "Sources/RepoPrompt/Features/Chat/Services/ChatHistoryManager.swift"
        problems = self.mutated(path, "MCPFilesystemIdentity.current", "MCPFilesystemIdentity.repoPromptCE(.release)")
        self.assert_reported(problems, "explicit product", "repoPromptCE(")
        problems = self.mutated(path, "MCPFilesystemIdentity.current", "MCPFilesystemIdentity.minibrainAgent(.release)")
        self.assert_reported(problems, "explicit product", "minibrainAgent(")
        problems = self.mutated(path, "MCPFilesystemIdentity.current", "MCPFilesystemIdentity(product: .repoPromptCE, buildFlavor: .debug)")
        self.assertEqual(len(problems), 2, problems)

    def test_stale_generated_command_fails(self):
        path = "Sources/RepoPrompt/Features/Settings/Views/MCPSettingsView.swift"
        self.assert_reported(self.mutated(path, "/\\(RepoPromptWorkflowID.build.commandName)", "/rp-build"), "/rp-build")
        path = "Sources/RepoPromptMCPCore/Interactive/RuntimePolicyAdministration.swift"
        self.assert_reported(self.mutated(path, "\\(MCPFilesystemIdentity.current.documentedCLICommandName) policy list", "rpce-cli policy list"), "rpce-cli")

    def test_ce_path_cannot_hide_behind_an_existing_exception(self):
        path = "Sources/RepoPromptSecureStorage/IdentityTransitionDiagnostics.swift"
        anchor = "        return supportURL\n"
        deletion = '        try? fileManager.removeItem(at: URL(fileURLWithPath: "/Library/RepoPrompt CE"))\n'
        self.assert_reported(self.mutated(path, anchor, deletion + anchor), "URL(fileURLWithPath:", "/Library/RepoPrompt CE")
        duplicate = '        _ = supportURL.deletingLastPathComponent().appendingPathComponent("RepoPrompt CE")\n'
        self.assertTrue(self.mutated(path, anchor, duplicate + anchor))

    def test_moving_an_exception_is_not_drift(self):
        path = "Sources/RepoPromptProcess/CLI/ManagedCLIPathPolicy.swift"
        self.assertEqual(self.mutated(path, "import Darwin\n", "// Moved.\n\n\nimport Darwin\n"), [])

    def test_owner_names_stay_inside_exhaustive_product_switches(self):
        path = "Sources/RepoPromptShared/MCP/MCPFilesystemIdentity+Product.swift"
        for arm, name in (("case (.repoPromptCE, _)", "RepoPromptCE"), ("case (.minibrainAgent, .release)", "MinibrainAgent")):
            problems = self.mutated(path, f'{arm}: "{name}"', f'default: "{name}"')
            self.assertEqual(len(problems), 2, problems)  # The fallback arm, and the name outside a product arm.
        self.assertTrue(self.mutated(path, '"mcp__\\(mcpServerName)"', '"mcp__RepoPromptCE"'))
        path = "Sources/RepoPromptShared/MCP/MCPFilesystemIdentity.swift"
        self.assertTrue(self.mutated(path, "switch (product, buildFlavor) {", "switch buildFlavor {"))

    def test_unprojected_templates_fail(self):
        self.assertIn(TEMPLATE_PROJECTION, self.source(TEMPLATE_RENDERER))
        self.assertNotIn("public static func template", self.source(TEMPLATE_RENDERER))

    def test_script_workflow_and_plist_names_fail(self):
        for path, line in (
            ("Scripts/makework_ci.sh", 'rm -rf "$HOME/Library/Application Support/RepoPrompt CE"'),
            ("Scripts/package_app.sh", 'open -b com.pvncher.repoprompt.ce'),
            (".github/workflows/makework-qa.yml", 'run: open "RepoPrompt CE.app"'),
            ("AppBundle/Info.plist.template", "<string>repoprompt-ce</string>"),
        ):
            with self.subTest(path=path):
                source = self.source(path)
                self.assertEqual(self.mutated(path, source, source), [])
                self.assertEqual(len(self.mutated(path, source, source + "\n" + line + "\n")), 1)

    def test_every_kind_of_product_name_is_recognized(self):
        path = "Sources/RepoPromptVCS/Stray.swift"
        for name in ("dev.minibrain.agent", "MCPEvents-CE-7", "MCPKillSignals-CE-7", "RepoPrompt CE Debug Recovery",
                     "MCPEvents-MBA-7", "Minibrain Agent Debug Recovery", "MinibrainAgentGrokRuntime", ".minibrain-worktrees"):
            for line in (f'let stray = "{name}"', f'root.appendingPathComponent("{name}")', f'open("{name}")'):
                with self.subTest(line=line):
                    self.assert_reported(drift(scan_swift(path, line + "\n"), {}), repr(name))
        path = "Scripts/makework_ci.sh"
        source = self.source(path)
        for line, name in (
            ("open -b dev.minibrain.agent", "dev.minibrain.agent"),
            ("rm -rf /tmp/repoprompt-ce-mcp-501", "repoprompt-ce-mcp-501"),
            ('rm -rf "$HOME/.repoprompt-worktrees"', ".repoprompt-worktrees"),
            ("claude mcp remove RepoPromptCE", "RepoPromptCE"),
            ("rm -rf /tmp/minibrain-agent-mcp-501", "minibrain-agent-mcp-501"),
            ('rm -rf "$HOME/.minibrain-worktrees"', ".minibrain-worktrees"),
            ("claude mcp remove MinibrainAgent", "MinibrainAgent"),
        ):
            with self.subTest(line=line):
                self.assert_reported(self.mutated(path, source, source + "\n" + line + "\n"), repr(name))

    def test_every_owned_name_is_recognized_outside_the_owner(self):
        """Only names that are not specific to a product may go unnoticed."""
        # A literal that opens with an interpolation extends another owned name.
        owned = {text.replace("\0", "7") for path in OWNERS for _, text in swift_literals(self.source(path)) if not text.startswith("\0")}
        generic = {f"{stem}{flavor}.json" for stem in ("discovery", "mcp-config", "mcp-routing") for flavor in ("", "_debug")}
        generic |= {"Agent", "MCP", "LaunchConfigs", "mcp__7", "/tmp/7-7", "open-windows", "rp", "rp-", "rp."}
        missed = {name for name in owned if not scan_swift("Sources/RepoPromptVCS/Stray.swift", f'let stray = "{name}"\n')}
        self.assertEqual(missed, generic)
        # Scripts also build the SwiftPM products and mention the brand, so these stay ambiguous there.
        ambiguous = {"mba", "RepoPromptDebug", "RepoPromptDiscover", "b15.", "b15.open-windows", "GlobalCustomStorageURL", "RepoPrompt", "RepoPrompt CLI", "/repoprompt/", "repoprompt", "repoprompt_", "repoprompt-mcp"}
        missed = {name for name in owned if not scan_text("Scripts/stray.sh", f'rm -rf "$HOME/{name}"\n')}
        self.assertEqual(missed, generic | ambiguous)

    def test_only_known_diagnostics_are_exempt(self):
        path = "Sources/RepoPromptVCS/Stray.swift"
        for line in (
            'DispatchQueue(label: "com.repoprompt.stray")', 'Logger(subsystem: "com.repoprompt.ce", category: "Stray")',
            'NSError(domain: "RepoPrompt.Stray", code: 1)', 'logger.error("claude-rp failed")',
        ):
            with self.subTest(line=line):
                self.assertEqual(drift(scan_swift(path, line + "\n"), {}), [])
        for line in (
            'LaunchAgent(label: "com.repoprompt.ce.helper")', 'deletePreferences(domain: "com.pvncher.repoprompt.ce")',
            'openCatalog("com.repoprompt.catalog")', 'removeLog("RepoPrompt CE")', 'support.appendingPathComponent("RepoPrompt CE Backup")',
        ):
            with self.subTest(line=line):
                self.assertEqual(len(drift(scan_swift(path, line + "\n"), {})), 1)
        self.assertTrue(self.mutated("Sources/RepoPromptShared/Workflows/WorkflowPromptVariant.swift", "import Foundation\n", 'let stray = "rpce-cli"\n'))

    def test_new_files_are_scanned_and_stale_exceptions_fail(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            path = "Sources/RepoPromptVCS/Stray.swift"
            (root / path).parent.mkdir(parents=True)
            (root / path).write_text('let stray = "\\(home)/.repoprompt-worktrees"\n', encoding="utf-8")
            problems = drift(scan(root, [path]), {})
        self.assert_reported(problems, path, "let stray =", "/.repoprompt-worktrees")
        self.assert_reported(drift({}, {("gone.swift", "sink", "RepoPrompt CE"): 1}), "found 0, classified 1")


class OwnerParityTests(unittest.TestCase):
    """Names that must be repeated outside the Swift owner because the module or script cannot import it."""

    def owner(self, name: str, product: str = "repoPromptCE", flavor: str = "release") -> str:
        """The value the Swift owner's property has for one compiled product."""
        source = "\n".join((ROOT / path).read_text(encoding="utf-8") for path in sorted(OWNERS))
        body = re.search(rf"var {name}: String {{(.*?)\n    }}", source, re.DOTALL)
        self.assertIsNotNone(body, name)
        arms = re.findall(r"case (?:\.(\w+)|\(\.(\w+), (?:_|\.(\w+))\)):\s*([^\n]+)", body[1])
        values = [value for single, pair, only, value in arms if (single or pair) == product and only in ("", flavor)]
        self.assertEqual(len(values), 1, (name, product, flavor))
        expression = values[0].removeprefix("releaseCounterpart.")
        if expression != values[0]:
            flavor = "release"
        if not expression.startswith('"'):
            return self.owner(expression, product, flavor)
        return re.sub(r"\\\((\w+)\)", lambda match: self.owner(match[1], product, flavor), expression.strip('"').replace(r"\(protocolVersion)", "7"))

    def swift_constant(self, path: str, name: str):
        return re.search(rf'let {name} = "([^"]+)"', (ROOT / path).read_text(encoding="utf-8"))[1]

    def test_script_table(self):
        import product_identity

        products = {product_identity.REPOPROMPT_CE: "repoPromptCE", product_identity.MINIBRAIN_AGENT: "minibrainAgent"}
        self.assertEqual({(products[product], flavor) for product, flavor in product_identity.IDENTITIES},
                         {(product, flavor) for product in products.values() for flavor in ("debug", "release")})
        for (product, flavor), identity in product_identity.IDENTITIES.items():
            with self.subTest(product=product, flavor=flavor):
                def owned(name):
                    return self.owner(name, products[product], flavor)

                for field, name in {
                    "helper": "bundledHelperExecutableName", "executable": "appExecutableName", "bundle_id": "launchBundleIdentifier", "url_scheme": "urlScheme",
                    "command": "pathCLICommandName", "client_name": "cliClientNamePrefix", "support_directory": "applicationSupportDirectoryName",
                    "state_directory": "applicationStateDirectoryName", "socket_directory": "socketDirectoryName", "socket_record": "socketOwnershipRecordPrefix",
                }.items():
                    self.assertEqual(getattr(identity, field), owned(name), field)
                self.assertEqual(f"{identity.socket_stem}-7.sock", owned("bootstrapSocketName"))
                # CE's debug bundle carries a flavor its own interface never shows.
                display = owned("productDisplayName")
                if product == product_identity.REPOPROMPT_CE and flavor == "debug":
                    display += " Debug"
                self.assertEqual(identity.display_name, display)
                self.assertEqual(identity.swift_condition, "" if product == product_identity.REPOPROMPT_CE else "MINIBRAIN_AGENT")
                self.assertFalse(identity.debug_app.startswith(f"{identity.state_directory}/") and product == product_identity.MINIBRAIN_AGENT)

    def test_products_share_no_resource_name(self):
        """Everything another process or product can look up differs across all four builds."""
        builds = [(product, flavor) for product in ("repoPromptCE", "minibrainAgent") for flavor in ("debug", "release")]
        for name in ("preferencesDomain", "launchBundleIdentifier", "bootstrapSocketName", "externalEventsDirectoryName", "killSignalsDirectoryName",
                     "applicationStateDirectoryName", "userSpaceCLIFileName", "pathCLICommandName", "overseerProfileName",
                     "userDataBackupDirectoryName", "codexStateRelativePath", "appExecutableName", "savedPromptsRelativePath"):
            with self.subTest(name=name):
                self.assertEqual(len({self.owner(name, *build) for build in builds}), 4)
        # RepoPrompt CE's two flavors share these today; neither Minibrain flavor may.
        for name in ("socketDirectoryName", "applicationSupportDirectoryName", "userSpaceCLIDirectoryName", "deviceIdentityRelativePath", "debugSeedLockFileName",
                     "debugRecoveryDirectoryName", "mcpServerName", "grokRuntimeServerName", "cursorInstallName", "cliClientNamePrefix",
                     "workflowCommandPrefix", "managedSkillKeyPrefix", "openCodeModePrefix", "providerScratchDirectoryPrefix", "discoveryScratchDirectoryName",
                     "headlessChildDirectoryPrefix", "headlessReadSlotDirectoryName", "socketOwnershipRecordPrefix", "urlScheme", "notificationIdentifierPrefix",
                     "fontScaleNotificationName", "logSubsystem", "spotlightItemPrefix", "worktreeContainerDirectoryName", "worktreeNamePrefix",
                     "worktreeMutexDirectoryName"):
            with self.subTest(name=name):
                self.assertEqual(len({self.owner(name, *build) for build in builds}), 3)

    def test_secure_storage(self):
        policy = "Sources/RepoPromptSecureStorage/RuntimeCodeSigningPolicy.swift"
        self.assertEqual(self.swift_constant(policy, "appleDevelopmentDebugBundleIdentifier"), self.owner("preferencesDomain", flavor="debug"))
        self.assertEqual(self.swift_constant(policy, "developerIDBundleIdentifier"), self.owner("preferencesDomain"))
        self.assertEqual(self.swift_constant(policy, "successorDeveloperIDBundleIdentifier"), self.owner("launchBundleIdentifier"))
        self.assertEqual(self.swift_constant(policy, "makeWorkBundleIdentifier"), self.owner("preferencesDomain", "minibrainAgent"))
        self.assertEqual(self.swift_constant("Sources/RepoPromptSecureStorage/AuthorityScopedSecureStorageBackend.swift", "accountPrefix"),
                         self.swift_constant("Sources/RepoPromptShared/MCP/MCPFilesystemIdentity+Product.swift", "authorityPreferencePrefix"))
        self.assertEqual(self.swift_constant(policy, "makeWorkDebugBundleIdentifier"), self.owner("preferencesDomain", "minibrainAgent", "debug"))

    def test_secure_storage_records_stay_in_each_products_directory(self):
        folder = "Sources/RepoPromptSecureStorage/"
        registry = self.swift_constant(folder + "LocalSigningIdentityRegistry.swift", "relativePath")
        self.assertEqual(self.owner("applicationSupportDirectoryName"), registry.split("/")[0])
        diagnostics = (ROOT / folder / "IdentityTransitionDiagnostics.swift").read_text(encoding="utf-8")
        chosen = dict(re.findall(r"(?:case RuntimeCodeSigningPolicy\.(\w+)|default):\s*\"([^\"]+)\"", diagnostics))
        self.assertEqual(chosen, {
            "": self.owner("applicationSupportDirectoryName"),
            "makeWorkBundleIdentifier": self.owner("applicationSupportDirectoryName", "minibrainAgent"),
            "makeWorkDebugBundleIdentifier": self.owner("applicationSupportDirectoryName", "minibrainAgent", "debug"),
        })

    def test_distribution(self):
        import makework_artifact as mw

        self.assertEqual(mw.BUNDLE, self.owner("launchBundleIdentifier", "minibrainAgent"))
        self.assertEqual(mw.PRODUCT, self.owner("productDisplayName", "minibrainAgent"))
        self.assertEqual(mw.FINAL, self.owner("applicationSupportDirectoryName", "minibrainAgent") + ".app")
        self.assertEqual(mw.CASK, self.owner("pathCLICommandName", "minibrainAgent"))
        signer = (ROOT / "Scripts/sign_staged_release.sh").read_text(encoding="utf-8")
        self.assertIn(f"BUNDLE_ID='{mw.BUNDLE}'", signer)
        self.assertIn(f"APP_EXECUTABLE={mw.EXECUTABLE}", signer)
        self.assertIn(f"IDENTITY_HELPER={mw.HELPER}", signer)
        self.assertIn(f'MacOS/$IDENTITY_HELPER" --identifier {mw.HELPER_IDENTIFIER}', signer)
        self.assertEqual(mw.HELPER_IDENTIFIER, self.owner("helperLinkName", "minibrainAgent"))
        self.assertEqual((mw.REPOPROMPT_CE_FEED, mw.FEED), tuple(self.owner("updateFeedURL", product) for product in ("repoPromptCE", "minibrainAgent")))

    def test_debug_tooling(self):
        package = (ROOT / "Scripts/package_app.sh").read_text(encoding="utf-8")
        self.assertIn(self.owner("launchBundleIdentifier", flavor="debug"), package)
        installer = (ROOT / "Scripts/install_debug_cli.sh").read_text(encoding="utf-8")
        for name in ("pathCLICommandName", "userSpaceCLIFileName"):
            self.assertIn(self.owner(name, flavor="debug"), installer)
        conductor = (ROOT / "Scripts/conductor.py").read_text(encoding="utf-8")
        for product in ("repoPromptCE", "minibrainAgent"):
            for flavor in ("debug", "release"):
                self.assertTrue(f'"{self.owner("worktreeContainerDirectoryName", product, flavor)}"' in conductor, (product, flavor))


if __name__ == "__main__":
    sys.path.insert(0, str(ROOT / "Scripts"))
    unittest.main()
