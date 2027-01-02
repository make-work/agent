"""Offline macOS rollback checks. Never execute the repository script directly."""

import json
import os
from pathlib import Path
import plistlib
import re
import select
import subprocess
import sys
import tempfile
import unittest


NAME = 'Minibrain Agent.app'
DOMAIN = 'dev.minibrain.agent'
RECEIPT = dict(version=1, transactionID='00000000-0000-4000-8000-000000000086', kind='imported',
               createdAt='2026-12-28T12:00:00Z', domain=DOMAIN, phase='ready')
SETTINGS = dict(schemaVersion=15, schemaLineage='repoprompt-ce.global-settings', updatedAt=RECEIPT['createdAt'],
                copySettingsByWorkspaceID={}, chatSettingsByWorkspaceID={}, globalDefaults={},
                scalarPreferences={'subscriptionProfileCatalog': {'version': 1, 'profiles': [], 'defaults': {}}})


def make_app(app, version, **changes):
    info = dict(CFBundleVersion=version, CFBundleExecutable='MinibrainAgent', CFBundleIdentifier=DOMAIN,
                CFBundleName='minibrain Agent', CFBundleDisplayName='minibrain Agent',
                RepoPromptSigningMode='makework-developer-id', RepoPromptIdentityMigrationPhase='disabled',
                RepoPromptDebugSecureStorageBackend='keychain')
    mac = app / 'Contents/MacOS'
    mac.mkdir(parents=True, exist_ok=True)
    (mac.parent / 'Info.plist').write_bytes(plistlib.dumps({**info, **changes}))
    for name in ('MinibrainAgent', 'repoprompt-mcp'):
        (mac / name).write_text(version)
        (mac / name).chmod(0o755)


@unittest.skipUnless(sys.platform == 'darwin' and os.getuid() != 0, 'Requires non-root macOS stock tools')
class RollbackTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.script = self.root / 'Rollback Kit/rollback-agent.sh'
        self.source = self.script.parent / '.rollback-86.noindex' / NAME
        self.target = self.root / 'installed' / NAME
        make_app(self.source, '86')
        make_app(self.target, '87')
        self.old = self.target.stat().st_ino
        state = self.root / 'home/Library/Application Support/Minibrain Agent'
        self.receipt = state / 'profile.json'
        self.settings = state / 'Settings/globalSettings.json'
        self.settings.parent.mkdir(parents=True)
        self.receipt.write_text(json.dumps(RECEIPT, indent=2))
        self.settings.write_text(json.dumps(SETTINGS, indent=2))
        for directory in (state.parents[2], state.parents[1], state.parent, state, self.settings.parent):
            directory.chmod(0o700)
        for metadata in (self.receipt, self.settings):
            metadata.chmod(0o600)
        self.rows = self.root / 'rows'
        self.rows.write_text('   0 kernel_task\n'
                             f'  11 {self.root}/RepoPrompt CE.app/Contents/MacOS/repoprompt-mcp\n'
                             f'  12 {self.root}/Minibrain Agent Debug.app/Contents/MacOS/MinibrainAgentDebug\n')
        self.isolate()

    def isolate(self):
        # Fail before execution on drift. No inherited tool search path or real home lookup.
        text = Path(__file__).with_name('rollback-agent.sh').read_text()
        for original, replacement, count in [
            ('PATH=/usr/bin:/bin', 'PATH=$PWD/no-search', 1),
            ('/Applications', '$PWD/installed', 2),
            ("home=$(/usr/bin/env -i /bin/bash -p -c 'printf \"%s\" ~')", 'home=$PWD/home', 1),
            ('/bin/ps ', './listing ', 1), ('/usr/bin/codesign ', './signature ', 3), ('/bin/mv ', './move ', 1),
        ]:
            self.assertEqual(text.count(original), count, original)
            text = text.replace(original, replacement)
        self.assertIn('\napps=$PWD/installed\n', text)
        self.assertNotRegex(text, r'/Applications|/Users/|\bpgrep\b|\$HOME|\bHOME=|~/')
        self.assertEqual(set(re.findall(r'(?:/usr)?/bin/[\w-]+', text)), {
            '/bin/bash', '/bin/cat', '/bin/date', '/bin/mkdir', '/usr/bin/awk', '/usr/bin/dirname',
            '/usr/bin/ditto', '/usr/bin/plutil', '/usr/bin/readlink', '/usr/bin/sort', '/usr/bin/stat', '/usr/bin/uuidgen'})
        self.script.write_text(text)
        self.fake('listing', '''
[[ "$*" == '-A -ww -o pid=,comm=' ]] || exit 2
/bin/cat rows
if [[ -e fail-after-backup && -e moves ]]; then : > query-error; fi
[[ ! -e query-error ]]
''')
        self.fake('move', '''
[[ $# == 3 && $1 == -n && $2 == "$PWD/installed/"* && $3 == "$PWD/installed/"* && $3 == */ ]] || exit 2
echo "$2" >> moves
if [[ -e fail-install && $2 == */new/* ]]; then exit 1; fi
exec /bin/mv "$@"
''')
        self.fake('signature', r'''
id=dev.minibrain.agent
[[ ${!#} != */repoprompt-mcp && ${!#} != */minibrain-agent-mcp ]] || id=repoprompt-mcp
if [[ $1 == -d ]]; then
    team=USTGZADT6L
    [[ ! -e wrong-team ]] || team=OTHER
    printf 'TeamIdentifier=%s\nCDHash=%040d\n' "$team" 1 >&2
    exit 0
fi
[[ $1 == --verify && $* == *--strict* && $* == *--all-architectures* ]] || exit 1
if [[ $* == *--deep* ]]; then [[ ! -e bad-deep ]]; exit; fi
[[ $* == *"anchor apple generic and identifier \"$id\""* && $* == *'subject.OU] = "USTGZADT6L"'* &&
   $* == *'1.2.840.113635.100.6.1.13'* && $* == *'Developer ID Application: Make Work Ltd'* && ! -e bad-"$id" ]]
''')

    def fake(self, name, body):
        tool = self.root / name
        tool.write_text('#!/bin/bash -p\nset -eu\n' + body)
        tool.chmod(0o700)

    def invoke(self, *args, reply='ROLLBACK 87 TO 86', error=None):
        # A private terminal exercises the real confirmation gate, including its prompt.
        master, slave = os.openpty()
        try:
            if '--apply' in args:
                os.write(master, (reply + '\n').encode())
            # Drain while running. Long recovery paths can fill the terminal before the script exits.
            output = bytearray()
            with subprocess.Popen(['/bin/bash', '-p', self.script, *args], cwd=self.root,
                                  env={'HOME': str(self.root / 'home'), 'TMPDIR': str(self.root)},
                                  stdin=slave, stdout=slave, stderr=slave) as result:
                while result.poll() is None or select.select([master], [], [], 0)[0]:
                    if select.select([master], [], [], 0.1)[0]:
                        output.extend(os.read(master, 4096))
        finally:
            os.close(slave)
            os.close(master)
        flow = output.decode()
        self.assertNotIn(RECEIPT['transactionID'], flow)
        self.assertNotIn('awk:', flow)
        if error:
            self.assertEqual(result.returncode, 1, flow)
            self.assertRegex(flow, r'Rollback stopped: [^\r\n]*' + re.escape(error))
            self.assertEqual(self.target.stat().st_ino, self.old)
        else:
            self.assertEqual(result.returncode, 0, flow)
        return flow

    def test_preview_and_cancel_leave_both_originals(self):
        self.assertIn('Preview only', self.invoke())
        self.invoke('--apply', reply='no', error='Not confirmed')
        self.assertEqual(list(self.target.parent.iterdir()), [self.target])
        self.assertTrue(self.source.is_dir())

    def test_confirmed_copy_and_backup(self):
        source_id = self.source.stat().st_ino
        files = {p: p.read_bytes() for p in (self.receipt, self.settings)}
        flow = self.invoke('--apply')
        self.assertLess(flow.index('Existing grants'), flow.index('Type ROLLBACK'))
        self.assertIn('Build 86 installed', flow)
        backup, = self.target.parent.glob('.rollback-87-*.noindex')
        self.assertEqual((backup / NAME).stat().st_ino, self.old)
        self.assertEqual(self.source.stat().st_ino, source_id)
        self.assertNotEqual(self.target.stat().st_ino, source_id)
        self.assertEqual((self.target / 'Contents/MacOS/MinibrainAgent').read_text(), '86')
        self.assertEqual(files, {p: p.read_bytes() for p in files})

    def test_adjacent_backups_and_typed_pair(self):
        staged = self.script.parent / '.rollback-87.noindex' / NAME
        make_app(staged, '87')
        self.assertIn(str(self.source), self.invoke())
        make_app(self.target, '88')
        self.assertIn(str(staged), self.invoke())
        self.invoke('--apply', error='Not confirmed')  # The old pair's confirmation cannot authorize this one.
        self.invoke('--apply', str(self.source), reply='ROLLBACK 88 TO 87', error='Expected signed')
        self.assertFalse((self.root / 'moves').exists())
        files = {p: p.read_bytes() for p in (self.receipt, self.settings)}
        sources = {p: p.stat().st_ino for p in (self.source, staged)}
        flow = self.invoke('--apply', reply='ROLLBACK 88 TO 87')
        for warning in ('even if switched off', 'all off', 'revoked consent', 'grants no permissions', 'Map permission'):
            self.assertLess(flow.index(warning), flow.index('Type ROLLBACK 88 TO 87'))
        self.assertIn('Build 87 installed', flow)
        backup, = self.target.parent.glob('.rollback-88-*.noindex')
        self.assertEqual((backup / NAME).stat().st_ino, self.old)
        self.assertEqual((self.target / 'Contents/MacOS/MinibrainAgent').read_text(), '87')
        self.assertNotIn(self.target.stat().st_ino, sources.values())
        self.assertEqual(sources, {p: p.stat().st_ino for p in sources})
        self.assertEqual(files, {p: p.read_bytes() for p in files})

    def test_88_refuses_wrong_or_missing_sibling_and_restores_original(self):
        make_app(self.target, '88')
        self.invoke(error='exactly one')
        staged = self.script.parent / '.rollback-87.noindex' / NAME
        make_app(staged, '86')
        self.invoke(error='Expected signed')
        make_app(staged, '87')
        make_app(self.source, '87')
        self.invoke(error='exactly one')
        make_app(self.source, '86')
        (self.root / 'fail-install').touch()
        flow = self.invoke('--apply', reply='ROLLBACK 88 TO 87', error='Move or final verification failed')
        self.assertIn('Build 88 is in place', flow)
        self.assertEqual((self.target / 'Contents/MacOS/MinibrainAgent').read_text(), '88')

    def test_release_89_uses_signed_release_instead_of_previous_wire_build(self):
        staged = self.script.parent / '.rollback-88.noindex' / NAME
        make_app(staged, '88')
        make_app(self.script.parent / '.rollback-87.noindex' / NAME, '87')
        self.receipt.write_text(json.dumps(dict(RECEIPT, kind='fresh', requiresOverseerOptIn=True)))
        self.settings.write_text(json.dumps(dict(SETTINGS, schemaVersion=16)))
        for build in ('89', '90', '100'):
            make_app(self.target, build, MakeWorkRelease='89')
            self.assertIn(str(staged), self.invoke())
        for build, release in [('90', '089'), ('89', 89), ('89', '89\n'), ('89.1', '89'), ('10000', '89')]:
            make_app(self.target, build, MakeWorkRelease=release)
            self.invoke(error='Expected signed')
        make_app(self.target, '90', MakeWorkRelease='89')
        legacy = self.target / 'Contents/MacOS/repoprompt-mcp'
        canonical = legacy.with_name('minibrain-agent-mcp')
        legacy.rename(canonical)
        self.invoke(error='Expected signed')
        legacy.symlink_to(canonical.name)
        self.settings.write_text(json.dumps(dict(SETTINGS, schemaVersion=17)))
        self.invoke(error='production profile/settings')
        self.settings.write_text(json.dumps(dict(SETTINGS, schemaVersion=16)))
        self.invoke('--apply', reply='ROLLBACK 90 TO 89', error='Not confirmed')
        # A kit that also holds release 89 still takes release 89 to build 88, with the same messages.
        make_app(self.script.parent / '.rollback-90.noindex' / NAME, '90', MakeWorkRelease='89')
        flow = self.invoke('--apply', reply='ROLLBACK 90 TO 88')
        self.assertIn(f'Replace {self.target} (90) with a verified copy of {staged} (88).', flow)
        self.assertIn('Build 88 installed, not launched. Build 90 retained at', flow)
        self.assertNotIn('release 90', flow.lower())

    def stage_release_91_for_92(self):
        staged = self.script.parent / '.rollback-92.noindex' / NAME
        make_app(staged, '92', MakeWorkRelease='91')
        make_app(self.script.parent / '.rollback-91.noindex' / NAME, '91', MakeWorkRelease='90')
        make_app(self.target, '93', MakeWorkRelease='92')
        self.receipt.write_text(json.dumps(dict(RECEIPT, kind='fresh', requiresOverseerOptIn=True)))
        self.settings.write_text(json.dumps(dict(SETTINGS, schemaVersion=16)))
        return staged

    def test_release_92_returns_to_release_91(self):
        staged = self.stage_release_91_for_92()
        files = {p: p.read_bytes() for p in (self.receipt, self.settings)}
        self.assertIn('Preview only', self.invoke())
        for reply in ('ROLLBACK 93 TO 92', 'ROLLBACK 92 TO 91', 'ROLLBACK RELEASE 91 TO RELEASE 90'):
            self.invoke('--apply', reply=reply, error='Not confirmed')
        confirmation = 'ROLLBACK RELEASE 92 TO RELEASE 91'
        flow = self.invoke('--apply', reply=confirmation)
        self.assertIn(f'Replace {self.target} (release 92, build 93) with a verified copy of {staged} (release 91, build 92).', flow)
        self.assertLess(flow.index('Chats saved in release 91 lose'), flow.index(f'Type {confirmation}'))
        self.assertNotIn('8192 tokens', flow)
        self.assertNotIn('most recent turns', flow)
        self.assertIn('Release 91 installed, not launched. Release 92 retained at', flow)
        backup, = self.target.parent.glob('.rollback-93-*.noindex')
        self.assertEqual((backup / NAME).stat().st_ino, self.old)
        self.assertEqual((self.target / 'Contents/MacOS/MinibrainAgent').read_text(), '92')
        self.assertEqual(files, {p: p.read_bytes() for p in files})

    def test_release_92_failure_restores_release_92(self):
        self.stage_release_91_for_92()
        (self.root / 'fail-install').touch()
        flow = self.invoke('--apply', reply='ROLLBACK RELEASE 92 TO RELEASE 91', error='Move or final verification failed')
        self.assertIn('Release 92 is in place', flow)

    def test_release_92_refuses_wrong_release_or_build(self):
        staged = self.stage_release_91_for_92()
        self.invoke()
        for build, release in [('92', '92'), ('91', '92'), ('94', '93'), ('93', '092'), ('93', 92), ('93', '92\n')]:
            with self.subTest(installed=(build, release)):
                make_app(self.target, build, MakeWorkRelease=release)
                self.invoke(error='Expected signed')
        make_app(self.target, '93', MakeWorkRelease='92')
        for build, changes in [('92', dict(MakeWorkRelease='92')), ('92', {}), ('92', dict(MakeWorkRelease='90')),
                               ('91', dict(MakeWorkRelease='90')), ('93', dict(MakeWorkRelease='91')), ('88', {})]:
            with self.subTest(staged=(build, changes)):
                make_app(staged, build, **changes)
                self.invoke(error='Expected signed Make Work release 91 staged.')

    def test_release_91_profile_and_settings_limits(self):
        self.stage_release_91_for_92()
        for version in (15, 16):
            self.settings.write_text(json.dumps(dict(SETTINGS, schemaVersion=version)))
            self.invoke()
        for version in (6, 17):
            with self.subTest(version=version):
                self.settings.write_text(json.dumps(dict(SETTINGS, schemaVersion=version)))
                self.invoke(error='production profile/settings for release 91.')

    def test_kit_holding_release_91_still_takes_older_releases_back_one_step(self):
        self.stage_release_91_for_92()
        make_app(self.script.parent / '.rollback-90.noindex' / NAME, '90', MakeWorkRelease='89')
        make_app(self.script.parent / '.rollback-88.noindex' / NAME, '88')
        for installed, release, previous in [('92', '91', '91'), ('91', '90', '90'), ('90', '89', '88')]:
            with self.subTest(installed=installed):
                make_app(self.target, installed, MakeWorkRelease=release)
                flow = self.invoke()
                self.assertIn(str(self.script.parent / f'.rollback-{previous}.noindex' / NAME), flow)
                self.assertNotIn('release 92', flow.lower())
        # A wrong app in the release 91 slot stops the step instead of being ignored.
        make_app(self.script.parent / '.rollback-92.noindex' / NAME, '92', MakeWorkRelease='90')
        self.invoke(error='exactly one')

    def stage_release_90(self):
        staged = self.script.parent / '.rollback-91.noindex' / NAME
        make_app(staged, '91', MakeWorkRelease='90')
        make_app(self.script.parent / '.rollback-90.noindex' / NAME, '90', MakeWorkRelease='89')
        make_app(self.target, '92', MakeWorkRelease='91')
        self.receipt.write_text(json.dumps(dict(RECEIPT, kind='fresh', requiresOverseerOptIn=True)))
        self.settings.write_text(json.dumps(dict(SETTINGS, schemaVersion=16)))
        return staged

    def test_release_91_returns_to_release_90(self):
        staged = self.stage_release_90()
        files = {p: p.read_bytes() for p in (self.receipt, self.settings)}
        self.assertIn('Preview only', self.invoke())
        for reply in ('ROLLBACK 92 TO 91', 'ROLLBACK 91 TO 90', 'ROLLBACK RELEASE 90 TO RELEASE 89'):
            self.invoke('--apply', reply=reply, error='Not confirmed')
        confirmation = 'ROLLBACK RELEASE 91 TO RELEASE 90'
        flow = self.invoke('--apply', reply=confirmation)
        self.assertIn(f'Replace {self.target} (release 91, build 92) with a verified copy of {staged} (release 90, build 91).', flow)
        self.assertLess(flow.index('8192 tokens'), flow.index(f'Type {confirmation}'))
        self.assertNotIn('most recent turns', flow)
        self.assertIn('Release 90 installed, not launched. Release 91 retained at', flow)
        backup, = self.target.parent.glob('.rollback-92-*.noindex')
        self.assertEqual((backup / NAME).stat().st_ino, self.old)
        self.assertEqual((self.target / 'Contents/MacOS/MinibrainAgent').read_text(), '91')
        self.assertEqual(files, {p: p.read_bytes() for p in files})

    def test_release_91_warns_about_kept_messages_from_build_93(self):
        staged = self.stage_release_90()
        lost = ('Release 90 keeps only the final message of a shortened turn. Chats saved in release 90 lose '
                'the other messages this version kept there, and they do not come back.')
        for build in ('92', '93', '94'):
            with self.subTest(build=build):
                make_app(self.target, build, MakeWorkRelease='91')
                flow = self.invoke()
                self.assertIn(f'(release 91, build {build}) with a verified copy of {staged} (release 90, build 91).', flow)
                self.assertIn('8192 tokens', flow)
                self.assertEqual(lost in flow, build != '92')

    def test_release_91_failure_restores_release_91(self):
        self.stage_release_90()
        (self.root / 'fail-install').touch()
        flow = self.invoke('--apply', reply='ROLLBACK RELEASE 91 TO RELEASE 90', error='Move or final verification failed')
        self.assertIn('Release 91 is in place', flow)

    def test_release_91_refuses_wrong_release_or_build(self):
        staged = self.stage_release_90()
        self.invoke()
        for build, release in [('91', '91'), ('90', '91'), ('94', '93'), ('92', '091'), ('92', 91), ('92', '91\n')]:
            with self.subTest(installed=(build, release)):
                make_app(self.target, build, MakeWorkRelease=release)
                self.invoke(error='Expected signed')
        make_app(self.target, '92', MakeWorkRelease='91')
        for build, changes in [('91', dict(MakeWorkRelease='91')), ('91', {}), ('91', dict(MakeWorkRelease='89')),
                               ('90', dict(MakeWorkRelease='89')), ('92', dict(MakeWorkRelease='90')), ('88', {})]:
            with self.subTest(staged=(build, changes)):
                make_app(staged, build, **changes)
                self.invoke(error='Expected signed Make Work release 90 staged.')

    def test_release_90_profile_and_settings_limits(self):
        self.stage_release_90()
        for version in (15, 16):
            self.settings.write_text(json.dumps(dict(SETTINGS, schemaVersion=version)))
            self.invoke()
        for version in (6, 17):
            with self.subTest(version=version):
                self.settings.write_text(json.dumps(dict(SETTINGS, schemaVersion=version)))
                self.invoke(error='production profile/settings for release 90.')

    def test_kit_holding_release_90_still_takes_older_releases_back_one_step(self):
        self.stage_release_90()
        for build in ('88', '87'):
            make_app(self.script.parent / f'.rollback-{build}.noindex' / NAME, build)
        for installed, release, previous in [('91', '90', '90'), ('90', '89', '88'), ('88', None, '87')]:
            with self.subTest(installed=installed):
                make_app(self.target, installed, **({'MakeWorkRelease': release} if release else {}))
                flow = self.invoke()
                self.assertIn(str(self.script.parent / f'.rollback-{previous}.noindex' / NAME), flow)
                self.assertNotIn('release 91', flow.lower())
        # A wrong app in the release 90 slot stops the step instead of being ignored.
        make_app(self.script.parent / '.rollback-91.noindex' / NAME, '91', MakeWorkRelease='89')
        self.invoke(error='exactly one')

    def stage_release_89(self):
        staged = self.script.parent / '.rollback-90.noindex' / NAME
        make_app(staged, '90', MakeWorkRelease='89')
        make_app(self.script.parent / '.rollback-88.noindex' / NAME, '88')
        make_app(self.target, '91', MakeWorkRelease='90')
        self.receipt.write_text(json.dumps(dict(RECEIPT, kind='fresh', requiresOverseerOptIn=True)))
        self.settings.write_text(json.dumps(dict(SETTINGS, schemaVersion=16)))
        return staged

    def test_release_90_returns_to_release_89(self):
        staged = self.stage_release_89()
        files = {p: p.read_bytes() for p in (self.receipt, self.settings)}
        self.assertIn('Preview only', self.invoke())
        for reply in ('ROLLBACK 91 TO 90', 'ROLLBACK 90 TO 89'):
            self.invoke('--apply', reply=reply, error='Not confirmed')
        confirmation = 'ROLLBACK RELEASE 90 TO RELEASE 89'
        flow = self.invoke('--apply', reply=confirmation)
        self.assertIn(f'Replace {self.target} (release 90, build 91) with a verified copy of {staged} (release 89, build 90).', flow)
        self.assertLess(flow.index('most recent turns'), flow.index(f'Type {confirmation}'))
        self.assertIn('Release 89 installed, not launched. Release 90 retained at', flow)
        backup, = self.target.parent.glob('.rollback-91-*.noindex')
        self.assertEqual((backup / NAME).stat().st_ino, self.old)
        self.assertEqual((self.target / 'Contents/MacOS/MinibrainAgent').read_text(), '90')
        self.assertEqual(files, {p: p.read_bytes() for p in files})

    def test_release_90_failure_restores_release_90(self):
        self.stage_release_89()
        (self.root / 'fail-install').touch()
        flow = self.invoke('--apply', reply='ROLLBACK RELEASE 90 TO RELEASE 89', error='Move or final verification failed')
        self.assertIn('Release 90 is in place', flow)

    def test_release_90_refuses_wrong_release_or_build(self):
        staged = self.stage_release_89()
        self.invoke()
        for build, release in [('90', '90'), ('89', '90'), ('91', '91'), ('91', '090'), ('91', 90), ('91', '90\n')]:
            with self.subTest(installed=(build, release)):
                make_app(self.target, build, MakeWorkRelease=release)
                self.invoke(error='Expected signed')
        make_app(self.target, '91', MakeWorkRelease='90')
        for build, changes in [('90', dict(MakeWorkRelease='90')), ('90', {}), ('89', dict(MakeWorkRelease='89')),
                               ('91', dict(MakeWorkRelease='89')), ('91', dict(MakeWorkRelease='90')), ('88', {})]:
            with self.subTest(staged=(build, changes)):
                make_app(staged, build, **changes)
                self.invoke(error='Expected signed Make Work release 89 staged.')

    def test_release_89_profile_and_settings_limits(self):
        self.stage_release_89()
        fresh = json.loads(self.receipt.read_text())
        for version in (15, 16):
            self.settings.write_text(json.dumps(dict(SETTINGS, schemaVersion=version)))
            self.invoke()
        for version in (6, 17):
            with self.subTest(version=version):
                self.settings.write_text(json.dumps(dict(SETTINGS, schemaVersion=version)))
                self.invoke(error='production profile/settings for release 89.')
        self.settings.write_text(json.dumps(dict(SETTINGS, schemaVersion=16)))
        for change in (dict(version=2), dict(future=True)):
            with self.subTest(change=change):
                self.receipt.write_text(json.dumps({**fresh, **change}))
                self.invoke(error='production profile/settings for release 89.')

    def test_87_accepts_settled_opt_in_and_schema_16(self):
        make_app(self.target, '88')
        make_app(self.script.parent / '.rollback-87.noindex' / NAME, '87')
        fresh = dict(RECEIPT, kind='fresh', requiresOverseerOptIn=True)
        self.receipt.write_text(json.dumps(fresh))
        self.settings.write_text(json.dumps(dict(SETTINGS, schemaVersion=16)))
        self.invoke()
        for change in (dict(setupPending=True), dict(kind='imported'), dict(requiresOverseerOptIn=False),
                       dict(requiresOverseerOptIn='true'), dict(future=True)):
            with self.subTest(change=change):
                self.receipt.write_text(json.dumps({**fresh, **change}))
                self.invoke(error='production profile/settings')
        self.receipt.write_text(json.dumps(fresh))
        for version in (6, 17, '16'):
            with self.subTest(version=version):
                self.settings.write_text(json.dumps(dict(SETTINGS, schemaVersion=version)))
                self.invoke(error='production profile/settings')

    def test_second_move_failure_restores_87(self):
        (self.root / 'fail-install').touch()
        flow = self.invoke('--apply', error='Move or final verification failed')
        self.assertIn('Build 87 is in place', flow)
        self.assertEqual(len((self.root / 'moves').read_text().splitlines()), 3)
        self.assertTrue(self.source.is_dir())

    def test_query_failure_after_backup_restores_only_87(self):
        (self.root / 'fail-after-backup').touch()
        flow = self.invoke('--apply', error='Move or final verification failed')
        self.assertTrue((self.root / 'query-error').exists())
        self.assertIn('Build 87 is in place', flow)
        backup, = self.target.parent.glob('.rollback-87-*.noindex')
        self.assertEqual((self.root / 'moves').read_text().splitlines(), [str(self.target), str(backup / NAME)])
        self.assertTrue((backup / 'new' / NAME).is_dir())

    def test_process_paths_and_unknown_state(self):
        idle = self.rows.read_text()
        self.invoke()  # CE and debug helpers are not the installed production executables.
        running = [idle + f'  99 {self.target}/Contents/MacOS/{exe}\n' for exe in ('MinibrainAgent', 'repoprompt-mcp', 'minibrain-agent-mcp')]
        running += [idle + f'  99 {self.source}/Contents/MacOS/MinibrainAgent\n',
                    idle + f'  99 {self.root}/Renamed Copy.app/contents/MacOS/MINIBRAINagent\n',
                    idle + f'  99 {self.root}/MINIBRAIN agent.APP/Contents/MacOS/repoprompt-mcp\n']
        for row in ('', 'unusable', ' 42 unknown', idle + ' 42 unknown\n', *running):
            with self.subTest(row=row):
                self.rows.write_text(row)
                self.invoke(error='process state unknown')
        self.rows.write_text(idle)
        (self.root / 'query-error').touch()  # even plausible partial stdout is not success
        self.invoke(error='process state unknown')

    def test_source_selection_and_symlink(self):
        other = self.script.parent / '.rollback-123.noindex' / NAME
        make_app(other, '86')
        self.invoke(error='exactly one')
        self.invoke(str(self.source))
        link = self.root / NAME
        link.symlink_to(self.source)
        self.invoke(str(link), error='non-symlinked')

    def test_helper_layout_preserves_signing_identifier(self):
        old = self.target / 'Contents/MacOS/repoprompt-mcp'
        canonical = old.with_name('minibrain-agent-mcp')
        old.rename(canonical)
        self.invoke(error='Expected signed')
        old.symlink_to(canonical.name)
        self.invoke()
        old.unlink()
        old.symlink_to(canonical)
        self.invoke(error='Expected signed')
        old.unlink()
        old.write_bytes(canonical.read_bytes())
        old.chmod(0o755)
        self.invoke(error='Expected signed')

    def test_pins_and_signatures(self):
        self.invoke()
        for marker in ('wrong-team', 'bad-deep', 'bad-' + DOMAIN, 'bad-repoprompt-mcp'):
            with self.subTest(marker=marker):
                flag = self.root / marker
                flag.touch()
                self.invoke(error='Expected signed')
                flag.unlink()
        for app, version, changes in [(self.target, '89', {}), (self.source, '85', {}),
                                      (self.source, '86', {'CFBundleIdentifier': DOMAIN + '.debug'})]:
            make_app(app, version, **changes)
            self.invoke(error='Expected signed')
            make_app(app, '87' if app == self.target else '86')

    def test_headers(self):
        self.receipt.write_text(json.dumps(dict(RECEIPT, kind='fresh')))
        self.invoke()
        for change in (dict(kind='fresh', requiresOverseerOptIn=True), dict(kind='fresh', setupPending=True),
                       dict(chooserPending=True), dict(phase='pendingPreferences', pendingPreferences={}, chooserPending=True),
                       dict(domain='wrong'), dict(domain=DOMAIN + '\n'), dict(transactionID='invalid'), dict(version=2)):
            with self.subTest(change=change):
                self.receipt.write_text(json.dumps({**RECEIPT, **change}))
                self.invoke(error='production profile/settings')
        self.receipt.write_text(json.dumps(RECEIPT))
        self.invoke()  # settled import, before changing only the settings header
        for change in (dict(schemaVersion=16, scalarPreferences={'modelSelection': {'modelGuidance': 'fixture'}}),
                       dict(schemaVersion=6), dict(schemaVersion='15'), dict(schemaLineage='foreign'),
                       dict(schemaLineage=SETTINGS['schemaLineage'] + '\n')):
            with self.subTest(change=change):
                self.settings.write_text(json.dumps({**SETTINGS, **change}))
                self.invoke(error='production profile/settings')

    def test_unsafe_or_missing_metadata(self):
        self.receipt.chmod(0o666)
        self.invoke(error='production profile/settings')
        self.receipt.chmod(0o600)
        saved = self.settings.rename(self.root / 'saved')
        self.invoke(error='production profile/settings')
        self.settings.symlink_to(saved)
        self.invoke(error='production profile/settings')


if __name__ == '__main__':
    unittest.main()
