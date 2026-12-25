"""Temporary. Opens one generated profile with build 73, the app under test, and build 73 again.

Each app starts in a separate home folder, runs for 90 seconds, answers its command-line helper and is asked
to quit. The windows, workspaces, chats, queued messages, prompt text and settings must stay as build 73 left them.
"""
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import sys
import time
import uuid

if os.environ.get('GITHUB_ACTIONS') != 'true' or os.environ.get('RUNNER_ENVIRONMENT') != 'github-hosted':
    sys.exit('Runs only on a GitHub-hosted machine')

OLD_URL = 'https://github.com/make-work/agent/releases/download/v1.10.0-b73-5dd87d7c/MakeWork-signed.zip'
OLD_SHA256 = '0fc1d562b44d8e6ef8020173f33c6b3d5b258674c16649b8d9060bf64cacad49'
BUNDLE = 'dev.minibrain.agent'
EXECUTABLE = 'MinibrainAgent'
SECONDS = 90
WORKSPACES, CHATS, OPEN_TABS = 6, 60, 10
# The first workspace is open in three windows.
WINDOWS = [0, 0, 0, 1, 2, 3, 4, 5]
SETTINGS = {'ui.show_tooltips': False, 'ui.appearance_mode': 'Dark'}

NEW_ZIP, RESULTS = Path(sys.argv[1]), Path(sys.argv[2])
WORK = Path(os.environ['RUNNER_TEMP']) / f'launch-{uuid.uuid4().hex[:8]}'
HOME, TEMPORARY = WORK / 'home', WORK / 'tmp'
# An update replaces the app where it is, so each version runs from the same place.
INSTALLED = WORK / 'Applications/Minibrain Agent.app'
STATE = HOME / 'Library/Application Support/Minibrain Agent'
ENVIRONMENT = dict(PATH='/usr/bin:/bin:/usr/sbin:/sbin', HOME=str(HOME), CFFIXED_USER_HOME=str(HOME), TMPDIR=f'{TEMPORARY}/',
                   USER=os.environ['USER'], LOGNAME=os.environ['USER'], LANG='C', LC_ALL='C')
REPORTS = [Path.home() / 'Library/Logs/DiagnosticReports', HOME / 'Library/Logs/DiagnosticReports', Path('/Library/Logs/DiagnosticReports')]
failures = []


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

def prepare_old():
    archive = WORK / 'old.zip'
    run('curl', '-fsSL', '--retry', '3', '-o', archive, OLD_URL)
    digest = subprocess.check_output(['shasum', '-a', '256', str(archive)], text=True).split()[0]
    if digest != OLD_SHA256:
        sys.exit('Build 73 does not have the published checksum')
    run('ditto', '-x', '-k', archive, WORK / 'old')
    return next((WORK / 'old').glob('*.app'))


def prepare_new():
    """Gives the unsigned package the name and number a signed release would have."""
    run('ditto', '-x', '-k', NEW_ZIP, WORK / 'new')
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
    chats, index, prompts = {}, [], {}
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
                            frame=f'{{{{{20 * order}, {15 * order}}}, {{1100, 700}}}}'))
    write(STATE / 'windowSessions.json', dict(version=5, windows=entries))
    run('defaults', 'write', BUNDLE, 'startupRestorePolicy_v1', 'allSavedWindows', env=ENVIRONMENT)
    return chats, prompts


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
    found = dict(windows=[], workspaces={}, tabs={}, chats={}, unreadable=[])
    session = json.loads((STATE / 'windowSessions.json').read_text())
    for entry in session['windows']:
        found['windows'].append(f"{entry.get('workspaceName')} #{entry.get('workspaceInstanceNumber')}")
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
        kept = [line for line in chats.get(document['id'], {}).get('texts', []) if line in text]
        # Reopened queued messages become one draft, joined by line breaks, in both versions.
        queued = '\n'.join(draft['text'] for draft in document.get('pendingComposerQueueRecovery') or [])
        found['chats'][document['id']] = [document['name'], document.get('workspaceID'), document.get('composeTabID'), kept, queued]
    return found


def compare(label, before, after):
    for part in ('windows', 'workspaces', 'tabs', 'chats', 'unreadable'):
        old, new = before[part], after[part]
        if not check(old == new, f'{label}: saved {part} are as build 73 left them ({len(old)} before, {len(new)} after)'):
            if isinstance(old, dict):
                changed = [key for key in {**old, **new} if old.get(key) != new.get(key)]
                print(f'      {len(changed)} differ, for example:')
                for key in changed[:5]:
                    print(f'      {key}: {old.get(key)}\n      {" " * len(key)}  {new.get(key)}')
            else:
                print(f'      {old}\n      {new}')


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

    def quit(self):
        """Asks as the Dock does, and waits. Never signals the app unless it ignores the request."""
        if self.process.poll() is not None:
            return
        asked = time.monotonic()
        accepted = subprocess.run([str(WORK / 'ask-to-quit'), str(self.process.pid)], check=False).returncode == 0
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
    if reply is None:
        return None
    windows = {}
    for item in dictionaries(reply):
        if 'window_id' in item:
            name = re.search(r'Example \d+', json.dumps(item))
            if name:
                windows[item['window_id']] = name.group()
    return sorted(windows.values())


def visit(label, app, chats, changes_settings=False):
    expected = sorted(f'Example {number}' for number in WINDOWS)
    INSTALLED.parent.mkdir(exist_ok=True)
    app.rename(INSTALLED)
    launch = Launch(label, INSTALLED)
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
    log = (launch.output / 'app.log').read_text(errors='replace')
    check('ensure failed' not in log, f'{label}: accepts the command-line helper already installed')
    return saved_state(chats)


def main():
    RESULTS.mkdir(parents=True, exist_ok=True)
    for folder in (HOME / 'Library/Keychains', HOME / 'Library/Preferences', TEMPORARY):
        folder.mkdir(parents=True, mode=0o700)
    WORK.chmod(0o700)
    source = WORK / 'ask-to-quit.swift'
    source.write_text('import AppKit\nlet app = NSRunningApplication(processIdentifier: pid_t(CommandLine.arguments[1])!)\n'
                      'exit(app?.terminate() == true ? 0 : 1)\n')
    run('swiftc', '-o', WORK / 'ask-to-quit', source)
    old, new = prepare_old(), prepare_new()
    chats, prompts = write_profile()
    make_keychain()
    first = visit('1-build-73', old, chats, changes_settings=True)
    check(len(first['workspaces']) == WORKSPACES and len(first['chats']) == len(chats), '1-build-73: kept every generated workspace and chat')
    check(sum(len(chat[3]) for chat in first['chats'].values()) == sum(len(chat['texts']) for chat in chats.values()),
          '1-build-73: kept every generated message')
    check({tab: value[4] for tab, value in first['tabs'].items() if value[4]} == prompts, '1-build-73: kept every generated prompt')
    second = visit('2-new-app', new, chats)
    compare('2-new-app', first, second)
    third = visit('3-build-73-again', old, chats)
    compare('3-build-73-again', first, third)
    print(f'\n{len(failures)} failed')
    for text in failures:
        print(f'  {text}')
    if summary := os.environ.get('GITHUB_STEP_SUMMARY'):
        Path(summary).write_text('\n'.join(f'- FAIL {text}' for text in failures) or 'Every check passed.')
    sys.exit(1 if failures else 0)


main()
