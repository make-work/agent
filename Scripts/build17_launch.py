"""Temporary. Opens one generated profile with build 73, the app under test, and build 73 again.

Each app starts in a separate home folder, runs for 90 seconds, answers its command-line helper and is asked
to quit. The windows, workspaces, chats, queued messages, prompt text and settings must stay as build 73 left them.
Two windows start minimised. The app under test opens one of them: first when macOS brings the windows back, and in
a fourth launch when macOS doesn't and the app does it from its own list.

Given a release run's files instead of our own unsigned package, it checks and starts the signed app unchanged, in the
machine's own home folder and /Applications, with its login keychain. Build 73 then comes from its disk image.
"""
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
import time
import uuid

if os.environ.get('GITHUB_ACTIONS') != 'true' or os.environ.get('RUNNER_ENVIRONMENT') != 'github-hosted':
    sys.exit('Runs only on a GitHub-hosted machine')

OLD_URL = 'https://github.com/make-work/agent/releases/download/v1.10.0-b73-5dd87d7c/MakeWork-signed.zip'
OLD_SHA256 = '0fc1d562b44d8e6ef8020173f33c6b3d5b258674c16649b8d9060bf64cacad49'
OLD_IMAGE_URL = OLD_URL.replace('MakeWork-signed.zip', 'MakeWork-Agent-arm64.dmg')
OLD_IMAGE_SHA256 = 'da8923227bf77b07ba5694aa90f557ca59ed1039fc1b85fa676a2291f9ce12ec'
FEED = 'https://raw.githubusercontent.com/make-work/agent-updates/minibrain-agent/stable/appcast.xml'
# Where an update would be downloaded from. The feed itself stays reachable, as it is for a user.
DOWNLOAD_HOSTS = ('github.com', 'release-assets.githubusercontent.com', 'objects.githubusercontent.com')
SIGNATURE = ('anchor apple generic and identifier "dev.minibrain.agent" and certificate leaf[subject.OU] = "USTGZADT6L" '
             'and certificate leaf[field.1.2.840.113635.100.6.1.13] exists')
BUNDLE = 'dev.minibrain.agent'
EXECUTABLE = 'MinibrainAgent'
SECONDS = 90
WORKSPACES, CHATS, OPEN_TABS = 6, 60, 10
# The first workspace is open in three windows.
WINDOWS = [0, 0, 0, 1, 2, 3, 4, 5]
# Workspaces whose only window starts minimised. Opening one takes it out.
minimised = {3, 5}
# What the app under test may change in a saved chat by opening and quitting.
MAY_CHANGE = {'savedAt', 'agentModel', 'pendingComposerQueueRecovery'}
SETTINGS = {'ui.show_tooltips': False, 'ui.appearance_mode': 'Dark'}

NEW, RESULTS = Path(sys.argv[1]), Path(sys.argv[2])
SIGNED = NEW.is_dir()
WORK = Path(os.environ['RUNNER_TEMP']) / f'launch-{uuid.uuid4().hex[:8]}'
HOME, TEMPORARY = (Path.home(), Path(tempfile.gettempdir())) if SIGNED else (WORK / 'home', WORK / 'tmp')
# An update replaces the app where it is, so each version runs from the same place.
INSTALLED = (Path('/') if SIGNED else WORK) / 'Applications/Minibrain Agent.app'
STATE = HOME / 'Library/Application Support/Minibrain Agent'
ENVIRONMENT = dict(PATH='/usr/bin:/bin:/usr/sbin:/sbin', HOME=str(HOME), TMPDIR=f'{TEMPORARY}/',
                   USER=os.environ['USER'], LOGNAME=os.environ['USER'], LANG='C', LC_ALL='C')
if not SIGNED:
    ENVIRONMENT['CFFIXED_USER_HOME'] = str(HOME)
REPORTS = [Path.home() / 'Library/Logs/DiagnosticReports', HOME / 'Library/Logs/DiagnosticReports', Path('/Library/Logs/DiagnosticReports')]
failures = []

# What a person would do or see, without the app's help.
TOOL = '''
import AppKit
import Vision
let arguments = CommandLine.arguments
switch arguments[1] {
case "quit":
    exit(NSRunningApplication(processIdentifier: pid_t(arguments[2])!)?.terminate() == true ? 0 : 1)
case "open":
    let options = NSWorkspace.OpenConfiguration()
    options.activates = true
    NSWorkspace.shared.open([URL(string: arguments[3])!], withApplicationAt: URL(fileURLWithPath: arguments[2]), configuration: options) { app, error in
        if let error { FileHandle.standardError.write(Data("\\(error)".utf8)) }
        if let app { print(app.processIdentifier) }
        exit(app == nil ? 1 : 0)
    }
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 20))
    exit(1)
case "count":
    let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    print(windows.filter { window in
        let size = window[kCGWindowBounds as String] as? [String: Double] ?? [:]
        return window[kCGWindowOwnerPID as String] as? Int == Int(arguments[2]) && window[kCGWindowLayer as String] as? Int == 0
            && size["Width"] ?? 0 > 500 && size["Height"] ?? 0 > 400
    }.count)
case "owners":
    let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    print(Set(windows.compactMap { $0[kCGWindowOwnerName as String] as? String }).sorted().joined(separator: ", "))
default:
    let request = VNRecognizeTextRequest()
    request.usesLanguageCorrection = false
    try VNImageRequestHandler(url: URL(fileURLWithPath: arguments[2])).perform([request])
    for line in request.results ?? [] {
        print(line.topCandidates(1)[0].string.filter { !$0.isWhitespace }.replacingOccurrences(of: "\\u{D7}", with: "x")
            .replacingOccurrences(of: "O", with: "0"))
    }
}
'''


def check(ok, text):
    print(('ok    ' if ok else 'FAIL  ') + text, flush=True)
    if not ok:
        failures.append(text)
    return ok


def run(*args, **options):
    return subprocess.run([str(arg) for arg in args], check=True, **options)


def new_id():
    return str(uuid.uuid4()).upper()


# MARK: Apps

def signed_app(app):
    """Refuses an app that Make Work did not sign or Apple did not notarize."""
    run('codesign', '--verify', '--deep', '--strict', app)
    run('codesign', '--verify', '--strict', '-R=' + SIGNATURE, app)
    run('xcrun', 'stapler', 'validate', app)
    run('spctl', '-a', '-t', 'exec', '-vv', app)
    info = plistlib.loads((app / 'Contents/Info.plist').read_bytes())
    print(f"note  {app.parent.name}: version {info['CFBundleShortVersionString']} build {info['CFBundleVersion']}", flush=True)
    return app


def prepare_signed_old():
    """Installs build 73 as its users do, from the published disk image."""
    image, volume, app = WORK / 'old.dmg', WORK / 'volume', WORK / 'old/Minibrain Agent.app'
    run('curl', '-fsSL', '--retry', '3', '-o', image, OLD_IMAGE_URL)
    if sha256(image) != OLD_IMAGE_SHA256:
        sys.exit('Build 73 does not have the published checksum')
    run('hdiutil', 'attach', '-quiet', '-nobrowse', '-readonly', '-mountpoint', volume, image)
    try:
        run('ditto', volume / app.name, app)
    finally:
        run('hdiutil', 'detach', '-quiet', volume)
    return signed_app(app)


def prepare_signed_new():
    """Takes the archive that updates install, and changes nothing in it."""
    run('shasum', '-a', '256', '-c', 'SHA256SUMS', cwd=NEW)
    receipt = json.loads((NEW / 'receipt.json').read_text())
    if receipt['commit'] != os.environ['APP_COMMIT']:
        sys.exit(f"The release run built {receipt['commit']}, not {os.environ['APP_COMMIT']}")
    if receipt['archive'] != sha256(NEW / 'MakeWork-signed.zip'):
        sys.exit("The archive is not the one in the release run's receipt")
    print(f"note  the release run built commit {receipt['commit']}; archive {receipt['archive']}")
    run('ditto', '-x', '-k', NEW / 'MakeWork-signed.zip', WORK / 'new')
    app = signed_app(WORK / 'new/Minibrain Agent.app')
    run(sys.executable, '-B', Path(__file__).with_name('write_app_artifact_manifest.py'), 'verify', '--app', app,
        '--manifest', NEW / 'RepoPrompt-artifact-manifest.json', '--expected-architectures', 'arm64')
    return app


def check_updates(moment):
    """An update cannot be offered while the feed has nothing newer than build 73."""
    feed = subprocess.check_output(['curl', '-fsSL', '--retry', '3', FEED], text=True)
    builds = [int(build) for build in re.findall(r'<sparkle:version>(\d+)</sparkle:version>', feed)]
    check(builds and max(builds) <= 73, f'{moment}: the update feed offers nothing newer than build 73 (offers {builds})')


def block_downloads():
    """The app only downloads an update when someone clicks. This machine could not fetch one even then."""
    lines = ''.join(f'127.0.0.1 {host}\n::1 {host}\n' for host in DOWNLOAD_HOSTS)
    run('sudo', '-n', 'tee', '-a', '/etc/hosts', input=lines, text=True, stdout=subprocess.DEVNULL)
    run('sudo', '-n', 'dscacheutil', '-flushcache')
    reached = subprocess.run(['curl', '-fsSLI', '--max-time', '10', OLD_URL], capture_output=True, check=False).returncode == 0
    check(not reached, 'before: this machine cannot download an update')


def keychain_items():
    """Names of the app's saved secrets. Reads no secret, so macOS asks nothing."""
    listing = subprocess.run(['security', 'dump-keychain'], text=True, capture_output=True, check=False).stdout
    return sorted({name for name in re.findall(r'"svce"<blob>="([^"]*)"', listing) if re.search('minibrain|repoprompt', name, re.I)})


def sha256(path):
    return subprocess.check_output(['shasum', '-a', '256', str(path)], text=True).split()[0]


def prepare_old():
    archive = WORK / 'old.zip'
    run('curl', '-fsSL', '--retry', '3', '-o', archive, OLD_URL)
    if sha256(archive) != OLD_SHA256:
        sys.exit('Build 73 does not have the published checksum')
    run('ditto', '-x', '-k', archive, WORK / 'old')
    return next((WORK / 'old').glob('*.app'))


def prepare_new():
    """Gives the unsigned package the name and number a signed release would have."""
    run('ditto', '-x', '-k', NEW, WORK / 'new')
    app = WORK / 'new/Minibrain Agent.app'
    next((WORK / 'new').glob('*.app')).rename(app)
    path = app / 'Contents/Info.plist'
    info = plistlib.loads(path.read_bytes())
    info.update(CFBundleIdentifier=BUNDLE, CFBundleVersion='74')
    path.write_bytes(plistlib.dumps(info))
    run('codesign', '--force', '--sign', '-', '--timestamp=none', app)
    run('codesign', '--verify', '--deep', '--strict', app)
    return app


# MARK: Profile

def seconds(age=0):
    """Swift's default date format counts from 2001."""
    return time.time() - 978307200 - age


def write(path, value):
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    path.write_text(json.dumps(value))


def write_profile():
    """Build 73's file formats. Returns what each chat must keep."""
    STATE.mkdir(parents=True, mode=0o700)
    write(STATE / 'profile.json', dict(version=1, transactionID=new_id(), kind='fresh', phase='ready', domain=BUNDLE,
                                       createdAt=time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime())))
    chats, index, prompts, places = {}, [], {}, []
    for number in range(WORKSPACES):
        name, identifier = f'Example {number}', new_id()
        repository = HOME / f'projects/example-{number}'
        for file in range(20):
            source = repository / f'Sources/File{file}.swift'
            source.parent.mkdir(parents=True, exist_ok=True)
            source.write_text(f'struct Example{number}File{file} {{\n    let value = {file}\n}}\n')
        folder = STATE / f'Workspaces/Workspace-{name}-{identifier}'
        tabs = []
        for position in range(CHATS):
            chat, tab, label = new_id(), new_id(), f'{number}x{position}'
            age = 3600 * (position + 1)
            messages = [(kind, f'{word} {label}x{turn} end') for turn in range(3)
                        for kind, word in (('user', 'Question'), ('assistant', 'Answer'))]
            queued = [f'Queued {label}x{item} end' for item in range(2)] if position % 10 == 0 else []
            document = dict(
                id=chat, serializationVersion=9, workspaceID=identifier, composeTabID=tab, name=f'Chat {label} end', savedAt=seconds(age),
                items=[dict(id=new_id(), timestamp=seconds(age + 600 - 10 * order), kind=kind, text=text, sequenceIndex=order)
                       for order, (kind, text) in enumerate(messages)],
                itemCount=len(messages), lastUserMessageAt=seconds(age + 560), agentKind='claudeCode' if position % 2 else 'codexExec',
                lastRunState='completed', autoEditEnabled=False, autoEditSettled=True, autoWakeOnOversightUpdates=False)
            if queued:
                document['pendingComposerQueueRecovery'] = [dict(text=text, attachments=[], tags=[]) for text in queued]
            write(folder / f'AgentSessions/AgentSession-{chat}.json', document)
            places.append((chat, identifier))
            chats[chat] = dict(name=f'Chat {label} end', texts=[text for _, text in messages] + queued)
            prompt = f'Prompt {label} end' if position % 5 == 0 else ''
            if prompt:
                prompts[tab] = prompt
            tabs.append(dict(id=tab, name=f'Chat {label} end', lastModified=seconds(age), isPinned=position == 1,
                             activeAgentSessionID=chat, expandedFolders=[], promptText=prompt, selectedMetaPromptIDs=[]))
        write(folder / 'workspace.json', dict(
            id=identifier, schemaVersion=1, dateModified=seconds(), isSystemWorkspace=False, isHiddenInMenus=False, isSavedWorkspace=True,
            name=name, repoPaths=[str(repository)], presets=[], lastUsed=seconds(number), selectedMetaPromptIDs=[],
            composeTabs=tabs[:OPEN_TABS], activeComposeTabID=tabs[0]['id'],
            stashedTabs=[dict(id=new_id(), tab=tab, stashedAt=seconds()) for tab in tabs[OPEN_TABS:]]))
        index.append(dict(id=identifier, name=name, isSystemWorkspace=False, isHiddenInMenus=False))
    write(STATE / 'Workspaces/workspacesIndex.json', index)
    counts = {}
    entries = []
    for order, number in enumerate(WINDOWS):
        counts[number] = counts.get(number, 0) + 1
        entries.append(dict(windowKind='standard', workspaceID=index[number]['id'], workspaceName=index[number]['name'],
                            isSystemWorkspace=False, isEphemeral=False, primaryRepoPath=str(HOME / f'projects/example-{number}'),
                            lastFocused=order == 0, workspaceInstanceNumber=counts[number],
                            isMiniaturized=number in minimised,
                            frame='{{0, 0}, {1100, 700}}' if number in minimised else f'{{{{{20 * order}, {15 * order}}}, {{1100, 700}}}}'))
    write(STATE / 'windowSessions.json', dict(version=5, windows=entries))
    run('defaults', 'write', BUNDLE, 'startupRestorePolicy_v1', 'allSavedWindows', env=ENVIRONMENT)
    return chats, prompts, places


def add_unsent_texts(chats, tab_chat, state):
    """Leaves unsent text, in the file newer versions use, for the open chat of each minimised window.

    Build 73 has no such file. A newer version moves the text below the chat's queued messages, but only once that
    chat has loaded. So the chat's own file shows from outside whether it loaded."""
    for number, (workspace, chat) in tab_chat.items():
        unsent, saved = f'Unsent {number}x0 end', state['chats'][chat]
        folder = next((STATE / 'Workspaces').glob(f'Workspace-*-{workspace}'))
        write(folder / 'UnsentText.json', {saved[2]: [dict(text=unsent, attachments=[], tags=[])]})
        chats[chat]['texts'].append(unsent)
        saved[3].append(unsent)
        saved[4] += '\n' + unsent


def make_keychain():
    """Build 73 keeps secrets in the Keychain, and a new home folder has none."""
    path = HOME / 'Library/Keychains/launch.keychain-db'
    password = uuid.uuid4().hex
    for arguments in (('create-keychain', '-p', password, path), ('set-keychain-settings', '-lut', '7200', path),
                      ('unlock-keychain', '-p', password, path), ('list-keychains', '-d', 'user', '-s', path),
                      ('default-keychain', '-d', 'user', '-s', path)):
        run('security', *arguments, env=ENVIRONMENT)


# MARK: Reading a profile

def saved_state(chats):
    """What the app left on disk, by ID, without fields that a version may add."""
    found = dict(windows=[], workspaces={}, tabs={}, chats={}, unreadable=[], documents={})
    session = json.loads((STATE / 'windowSessions.json').read_text())
    for entry in session['windows']:
        found['windows'].append(f"{entry.get('workspaceName')} #{entry.get('workspaceInstanceNumber')}"
                                + (' minimised' if entry.get('isMiniaturized') else ''))
    found['windows'].sort()
    for path in sorted((STATE / 'Workspaces').glob('Workspace-*/workspace.json')):
        document = json.loads(path.read_text())
        if document.get('isSystemWorkspace'):
            continue
        found['workspaces'][document['id']] = [document['name'], document['repoPaths']]
        for place, tabs in (('open', document['composeTabs']), ('stashed', [entry['tab'] for entry in document['stashedTabs']])):
            for tab in tabs:
                found['tabs'][tab['id']] = [document['id'], place, tab['name'], tab.get('activeAgentSessionID'), tab.get('promptText', '')]
    for path in sorted((STATE / 'Workspaces').glob('Workspace-*/AgentSessions/AgentSession-*.json')):
        try:
            text = path.read_text()
            document = json.loads(text)
        except (UnicodeDecodeError, ValueError):
            found['unreadable'].append(path.name)
            continue
        found['documents'][document['id']] = document
        kept = [line for line in chats.get(document['id'], {}).get('texts', []) if line in text]
        # Reopened queued messages become one draft, joined by line breaks, in both versions.
        queued = '\n'.join(draft['text'] for draft in document.get('pendingComposerQueueRecovery') or [])
        found['chats'][document['id']] = [document['name'], document.get('workspaceID'), document.get('composeTabID'), kept, queued]
    return found


def compare(label, before, after):
    changed = {key for chat, old in before['documents'].items() for key in {**old, **after['documents'].get(chat, {})}
               if old.get(key) != after['documents'].get(chat, {}).get(key)}
    check(changed <= MAY_CHANGE, f'{label}: changed nothing else in the saved chats (changed {sorted(changed)})')
    for part in ('workspaces', 'tabs', 'chats', 'unreadable'):
        old, new = before[part], after[part]
        if not check(old == new, f'{label}: saved {part} are as build 73 left them ({len(old)} before, {len(new)} after)'):
            if isinstance(old, dict):
                changed = [key for key in {**old, **new} if old.get(key) != new.get(key)]
                print(f'      {len(changed)} differ, for example:')
                for key in changed[:5]:
                    print(f'      {key}: {old.get(key)}\n      {" " * len(key)}  {new.get(key)}')
            else:
                print(f'      {old}\n      {new}')


def check_saved(label, state, chats):
    counts = {}
    for number in WINDOWS:
        counts[number] = counts.get(number, 0) + 1
    expected = sorted(f'Example {number} #{count + 1}' + (' minimised' if number in minimised else '')
                      for number, total in counts.items() for count in range(total))
    if not check(state['windows'] == expected, f'{label}: saved {len(expected)} windows, {len(minimised)} minimised'):
        print(f'      expected {expected}\n      saved    {state["windows"]}')
    everything = '\n'.join(path.read_text(errors='replace') for path in STATE.rglob('*.json'))
    queued = [text for chat in chats.values() for text in chat['texts'] if text.startswith(('Queued', 'Unsent'))]
    wrong = {text: everything.count(text) for text in queued if everything.count(text) != 1}
    check(not wrong, f'{label}: saved each of the {len(queued)} queued messages and unsent texts once')
    if wrong:
        print(f'      {wrong}')


# MARK: Running an app

class Launch:
    def __init__(self, label, app):
        self.label, self.app = label, app
        self.output = RESULTS / label
        self.output.mkdir(parents=True)
        self.helper = app / 'Contents/MacOS/repoprompt-mcp'
        self.log = (self.output / 'app.log').open('wb')
        self.reports = self.crash_reports()
        self.started = time.monotonic()
        print(f'\n== {label}', flush=True)
        self.process = subprocess.Popen([str(app / 'Contents/MacOS' / EXECUTABLE)], env=ENVIRONMENT, cwd=HOME,
                                        stdin=subprocess.DEVNULL, stdout=self.log, stderr=subprocess.STDOUT)

    @staticmethod
    def crash_reports():
        return {path for folder in REPORTS if folder.is_dir() for path in folder.rglob('*')
                if path.suffix in ('.ips', '.crash', '.hang', '.spin') and path.name.startswith((EXECUTABLE, 'repoprompt-mcp', 'Minibrain'))}

    def elapsed(self):
        return time.monotonic() - self.started

    def ask(self, name, command, timeout=40):
        """Sends one command through the app's own helper. Returns its text, or nothing if it failed."""
        try:
            reply = subprocess.run([str(self.helper), '--backend', 'app', '--raw-json', '-e', command], env=ENVIRONMENT, cwd=HOME,
                                   text=True, capture_output=True, timeout=timeout)
            status, text, errors = reply.returncode, reply.stdout, reply.stderr
        except subprocess.TimeoutExpired as error:
            status, text, errors = 'timeout', str(error.stdout or ''), str(error.stderr or '')
        (self.output / f'{name}.txt').write_text(f'$ {command}\nexit {status} at {self.elapsed():.0f}s\n{text}\n{errors}')
        return text if status == 0 else None

    def windows(self):
        self.reply = self.ask('windows', 'windows')
        return shown_windows(self.reply)

    def settle(self, expected):
        """Waits for the windows to come back, for as long as the app has to stay up."""
        shown, first = None, None
        while self.process.poll() is None and self.elapsed() < SECONDS - 25:
            shown = self.windows()
            if shown is not None and first is None:
                first = self.elapsed()
            if shown == expected:
                break
            time.sleep(3)
        check(first is not None, f'{self.label}: the helper answered' + (f' after {first:.0f}s' if first else ''))
        check(shown == expected, f'{self.label}: shows the {len(expected)} expected windows (at {self.elapsed():.0f}s)')
        if shown != expected:
            print(f'      expected {expected}\n      shown    {shown}')

    def picture(self, name):
        subprocess.run(['screencapture', '-x', str(self.output / f'{name}.png')], check=False)

    def tool(self, *arguments):
        reply = subprocess.run([str(WORK / 'app-tool'), *map(str, arguments)], text=True, capture_output=True, check=False)
        return reply.stdout.strip() if reply.returncode == 0 else reply.stderr.strip()

    def check_on_screen(self):
        asked, shown = time.monotonic(), None
        while shown != str(len(WINDOWS) - len(minimised)) and time.monotonic() - asked < 10:
            shown = self.tool('count', self.process.pid)
            time.sleep(0.5)
        check(shown == str(len(WINDOWS) - len(minimised)),
              f'{self.label}: macOS shows {len(WINDOWS) - len(minimised)} windows and keeps {len(minimised)} minimised (shows {shown})')

    def open_window(self, number, chats, tab_chat):
        """Follows a link to the chat in a minimised window, then reads the screen."""
        workspace, chat = tab_chat[number]
        texts = [text.replace(' ', '') for text in chats[chat]['texts']]
        link = f'minibrain-agent://agent/session?workspace_id={workspace}&session_id={chat}'
        opened = self.tool('open', self.app, link)
        check(opened == str(self.process.pid), f'{self.label}: the link reached the running app ({opened})')
        minimised.discard(number)
        asked, screen = time.monotonic(), ''
        while time.monotonic() - asked < 25 and not all(text in screen for text in texts[5:]):
            time.sleep(1)
            self.picture('opened-window')
            screen = self.tool('read', self.output / 'opened-window.png')
        (self.output / 'opened-window.txt').write_text(screen)
        check(texts[5] in screen, f'{self.label}: the opened window shows its chat (after {time.monotonic() - asked:.0f}s)')
        times = [screen.count(text) for text in texts[6:]]
        check(times == [1] * len(times), f'{self.label}: its queued messages and unsent text appear once each (appear {times})')

    def check_loaded(self, chats, tab_chat):
        """Chats in minimised windows load by themselves and keep their unsent text."""
        for number in sorted(minimised):
            workspace, chat = tab_chat[number]
            file = next((STATE / 'Workspaces').glob(f'Workspace-*-{workspace}/AgentSessions/AgentSession-{chat}.json'))
            wanted, asked, saved = '\n'.join(chats[chat]['texts'][6:]), time.monotonic(), None
            while saved != wanted and time.monotonic() - asked < 20:
                saved = '\n'.join(draft['text'] for draft in json.loads(file.read_text()).get('pendingComposerQueueRecovery') or [])
                time.sleep(0.5)
            if not check(saved == wanted, f'{self.label}: the chat in minimised window {number} loaded and its file has its unsent text'):
                print(f'      expected {wanted!r}\n      saved    {saved!r}')

    def check_undrawn(self, moment):
        """The latest line for a window says whether its contents still wait for it to be shown."""
        waiting = {}
        for line in self.startup_lines():
            fields = dict(part.split('=', 1) for part in line.split() if '=' in part)
            waiting[int(fields['window'])] = fields.get('deferred') == '1'
        waiting = sorted(window for window, waits in waiting.items() if waits)
        expected = sorted(int(window) for window, name in window_names(self.reply).items() if int(name.split()[1]) in minimised)
        check(waiting == expected and len(expected) == len(minimised), f'{self.label}: {moment}, only the {len(minimised)} minimised windows are undrawn '
                                   f'(deferred=1 for {waiting}, minimised {expected})')

    def startup_lines(self):
        """The app's own record of whether macOS already called each window minimised when it arrived."""
        reply = subprocess.run(['log', 'show', '--style', 'compact', '--last', '5m', '--predicate',
                                f'processID == {self.process.pid} AND category == "Startup"'], text=True, capture_output=True, check=False)
        (self.output / 'startup.txt').write_text(reply.stdout + reply.stderr)
        return [line[line.index('phase='):] for line in reply.stdout.splitlines() if 'phase=windowPresentation' in line]

    def quit(self):
        """Asks as the Dock does, and waits. Never signals the app unless it ignores the request."""
        if self.process.poll() is not None:
            return
        asked = time.monotonic()
        accepted = subprocess.run([str(WORK / 'app-tool'), 'quit', str(self.process.pid)], check=False).returncode == 0
        check(accepted, f'{self.label}: received the request to quit')
        try:
            status = self.process.wait(timeout=45)
            check(status == 0, f'{self.label}: quit by itself after {time.monotonic() - asked:.1f}s (status {status})')
        except subprocess.TimeoutExpired:
            check(False, f'{self.label}: quit by itself')
            self.picture('did-not-quit')
            subprocess.run(['sample', str(self.process.pid), '3', '-file', str(self.output / 'did-not-quit.sample.txt')],
                           check=False, stdout=subprocess.DEVNULL)
            self.process.kill()
            self.process.wait()

    def finish(self):
        time.sleep(5)
        new = self.crash_reports() - self.reports
        check(not new, f'{self.label}: left no crash report')
        for path in new:
            shutil.copy(path, self.output)
        self.log.close()
        run('tar', '-czf', self.output / 'profile.tgz', '-C', STATE.parent, STATE.name)


def dictionaries(value):
    """Every object in a reply, including JSON carried inside its text."""
    if isinstance(value, str) and value.lstrip()[:1] in ('{', '['):
        try:
            value = json.loads(value)
        except ValueError:
            return
    if isinstance(value, dict):
        yield value
        value = list(value.values())
    if isinstance(value, list):
        for item in value:
            yield from dictionaries(item)


def shown_windows(reply):
    """The workspace name of each window, sorted. Nothing when the app did not answer."""
    return None if reply is None else sorted(window_names(reply).values())


def window_names(reply):
    windows = {}
    for item in dictionaries(reply or ''):
        if 'window_id' in item:
            name = re.search(r'Example \d+', json.dumps(item))
            if name:
                windows[item['window_id']] = name.group()
    return windows


def visit(label, app, chats, changes_settings=False, macos_restores=True, opens=None, tab_chat=None, waits=False):
    run('defaults', 'write', BUNDLE, 'NSQuitAlwaysKeepsWindows', '-bool', str(macos_restores).lower(), env=ENVIRONMENT)
    remembered = [path for home in {HOME, Path.home()} if (path := home / f'Library/Saved Application State/{BUNDLE}.savedState').exists()]
    if not macos_restores:
        for path in remembered:
            shutil.rmtree(path)
    expected = sorted(f'Example {number}' for number in WINDOWS)
    INSTALLED.parent.mkdir(exist_ok=True)
    app.rename(INSTALLED)
    launch = Launch(label, INSTALLED)
    starts_minimised = len(minimised)
    print(f'note  {label}: macOS {"had" if remembered else "had not"} saved its windows{"" if macos_restores else ", now cleared"}')
    try:
        launch.settle(expected)
        if launch.process.poll() is None:
            if changes_settings:
                for key, value in SETTINGS.items():
                    launch.ask(f'set-{key}', 'call app_settings ' + json.dumps(dict(op='set', key=key, value=value)))
            for key, value in SETTINGS.items():
                reply = launch.ask(f'get-{key}', 'call app_settings ' + json.dumps(dict(op='get', key=key)))
                kept = any(key in item and item[key] == value for item in dictionaries(reply or ''))
                check(kept, f'{label}: {key} is {value}')
            names = {item['name'] for item in dictionaries(launch.reply or '') if 'context_id' in item}
            expected_names = {f'Chat {number}x{position} end' for number in range(WORKSPACES) for position in range(OPEN_TABS)}
            check(names == expected_names, f'{label}: lists the {len(expected_names)} open chats (listed {len(names)})')
            launch.ask('workspaces', 'call manage_workspaces ' + json.dumps(dict(action='list')))
            launch.picture('screen')
            launch.check_on_screen()
            owners = launch.tool('owners')
            check('SecurityAgent' not in owners and 'CoreServicesUIAgent' not in owners,
                  f'{label}: macOS asks for no password or permission to open it (on screen: {owners})')
            if waits:
                launch.check_loaded(chats, tab_chat)
                launch.check_undrawn('before opening one')
            if opens is not None:
                launch.open_window(opens, chats, tab_chat)
                launch.check_on_screen()
            if waits:
                launch.check_undrawn('after opening one')
        while launch.process.poll() is None and launch.elapsed() < SECONDS:
            time.sleep(1)
        check(launch.process.poll() is None, f'{label}: still running after {SECONDS} seconds (status {launch.process.poll()})')
        launch.picture('screen-at-90s')
        launch.quit()
    finally:
        if launch.process.poll() is None:
            launch.process.kill()
            launch.process.wait()
        launch.finish()
        INSTALLED.rename(app)
    if SIGNED:
        print(f'note  {label}: keychain items {keychain_items()}')
    lines = launch.startup_lines()
    first = {}
    for line in lines:
        fields = dict(part.split('=', 1) for part in line.split() if '=' in part)
        first.setdefault(fields.get('window'), fields)
    if lines:
        early = [fields for fields in first.values() if fields.get('mini') == '1']
        waited = [fields for fields in early if fields.get('deferred') == '1']
        print(f'note  {label}: {starts_minimised} windows start minimised; {len(early)} reported in time (mini=1), '
              f'{len(waited)} left undrawn (deferred=1)')
        for line in lines:
            print(f'      {line}')
    else:
        print(f'note  {label}: no windowPresentation lines')
    log = (launch.output / 'app.log').read_text(errors='replace')
    check('ensure failed' not in log, f'{label}: accepts the command-line helper already installed')
    return saved_state(chats)


def main():
    RESULTS.mkdir(parents=True, exist_ok=True)
    if SIGNED:
        for path in (STATE, INSTALLED):
            if path.exists():
                sys.exit(f'{path} already exists')
        WORK.mkdir(mode=0o700)
    else:
        for folder in (HOME / 'Library/Keychains', HOME / 'Library/Preferences', TEMPORARY):
            folder.mkdir(parents=True, mode=0o700)
        WORK.chmod(0o700)
    source = WORK / 'app-tool.swift'
    source.write_text(TOOL)
    run('swiftc', '-o', WORK / 'app-tool', source)
    if SIGNED:
        old, new = prepare_signed_old(), prepare_signed_new()
        check_updates('before')
        block_downloads()
        subprocess.run(['security', 'default-keychain'], check=False)
    else:
        old, new = prepare_old(), prepare_new()
    chats, prompts, places = write_profile()
    if not SIGNED:
        make_keychain()
    tab_chat = {number: next((workspace, chat) for chat, workspace in places if chats[chat]['name'] == f'Chat {number}x0 end')
                for number in minimised}
    first = visit('1-build-73', old, chats, changes_settings=True)
    check_saved('1-build-73', first, chats)
    check(len(first['workspaces']) == WORKSPACES and len(first['chats']) == len(chats), '1-build-73: kept every generated workspace and chat')
    check(sum(len(chat[3]) for chat in first['chats'].values()) == sum(len(chat['texts']) for chat in chats.values()),
          '1-build-73: kept every generated message')
    check({tab: value[4] for tab, value in first['tabs'].items() if value[4]} == prompts, '1-build-73: kept every generated prompt')
    # The rehearsal has build 73 on both sides, which draws every window and has no file for unsent text.
    newer = int(plistlib.loads((new / 'Contents/Info.plist').read_bytes())['CFBundleVersion']) > 73
    if newer:
        add_unsent_texts(chats, tab_chat, first)
    for label, app, options in (('2-new-app', new, dict(opens=5, waits=newer)), ('3-build-73-again', old, {}),
                                ('4-new-app-reopens-windows-itself', new, dict(macos_restores=False, opens=3))):
        state = visit(label, app, chats, tab_chat=tab_chat, **options)
        check_saved(label, state, chats)
        compare(label, first, state)
    if SIGNED:
        check_updates('after')
    print(f'\n{len(failures)} failed')
    for text in failures:
        print(f'  {text}')
    if summary := os.environ.get('GITHUB_STEP_SUMMARY'):
        Path(summary).write_text('\n'.join(f'- FAIL {text}' for text in failures) or 'Every check passed.')
    sys.exit(1 if failures else 0)


main()
