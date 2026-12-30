#!/usr/bin/env python3
"""Offline policy checks with disposable Sparkle keys, fake Apple services and local Git."""
import base64
from contextlib import contextmanager
import datetime
import hashlib
import io
import json
import os
from pathlib import Path
import plistlib
import re
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
import uuid
import zipfile

if __name__ == '__main__' and sys.flags.isolated:
    sys.path.insert(0, str(Path(__file__).resolve().parent))

import makework_artifact as mw
import makework_updates as up
import setup_makework_signing as setup
import write_app_artifact_manifest as manifest


TEMPLATE = plistlib.loads((mw.ROOT / 'AppBundle/Info.plist.template').read_bytes()
                          .replace(b'__UPDATE_NAME__', mw.PRODUCT.encode()).replace(b'__UPDATE_FEED__', mw.FEED.encode()))


def candidate_info(**changes):
    """The Info.plist packaging gives an unsigned release candidate."""
    fields = {**DistributionNameTests.FIELDS, **DistributionNameTests.AGENT}
    text = mw.render_info_plist(mw.ROOT / 'AppBundle/Info.plist.template', fields, 'minibrain-agent')
    return {**plistlib.loads(text.encode()), **changes}


class DistributionNameTests(unittest.TestCase):
    """Literal expectations for what the current distribution renders, independent of its constants."""

    FIELDS = {
        '__MARKETING_VERSION__': '1.10.0', '__BUILD_NUMBER__': '44', '__IDENTITY_MIGRATION_PHASE__': 'disabled',
        '__DEBUG_SECURE_STORAGE_BACKEND__': 'alternate-in-memory', '__SIGNING_MODE__': 'release-candidate-adhoc',
        '__LOCAL_SIGNING_CERTIFICATE_SHA256__': '', '__LOCAL_SECURE_STORAGE_GENERATION__': '',
    }
    RELEASE = {'__BUNDLE_NAME__': 'RepoPrompt CE', '__DISPLAY_NAME__': 'RepoPrompt CE', '__EXECUTABLE_NAME__': 'RepoPrompt',
               '__ICON_NAME__': 'AppIcon', '__BUNDLE_ID__': 'com.repoprompt.ce'}
    DEBUG = {'__BUNDLE_NAME__': 'RepoPromptDebug', '__DISPLAY_NAME__': 'RepoPrompt CE Debug', '__EXECUTABLE_NAME__': 'RepoPromptDebug',
             '__ICON_NAME__': 'AppIconDebug', '__BUNDLE_ID__': 'com.repoprompt.ce.debug'}

    AGENT = {'__BUNDLE_NAME__': 'minibrain Agent', '__DISPLAY_NAME__': 'minibrain Agent', '__EXECUTABLE_NAME__': 'MinibrainAgent',
             '__ICON_NAME__': 'AppIcon', '__BUNDLE_ID__': 'dev.minibrain.agent.candidate'}
    AGENT_DEBUG = {'__BUNDLE_NAME__': 'minibrain Agent Debug', '__DISPLAY_NAME__': 'minibrain Agent Debug', '__EXECUTABLE_NAME__': 'MinibrainAgentDebug',
                   '__ICON_NAME__': 'AppIconDebug', '__BUNDLE_ID__': 'dev.minibrain.agent.debug'}

    def test_rendered_minibrain_plists(self):
        template = mw.ROOT / 'AppBundle/Info.plist.template'
        for selected, configuration, scheme, bundle in ((self.AGENT, 'release', 'minibrain-agent', 'dev.minibrain.agent'),
                                                        (self.AGENT_DEBUG, 'debug', 'minibrain-agent-debug', 'dev.minibrain.agent.debug')):
            text = mw.render_info_plist(template, {**self.FIELDS, **selected}, 'minibrain-agent', configuration)
            info = plistlib.loads(text.encode())
            name = selected['__DISPLAY_NAME__']
            self.assertEqual((info['CFBundleName'], info['CFBundleDisplayName'], info['CFBundleExecutable'], info['CFBundleIdentifier']),
                             tuple(selected[key] for key in ('__BUNDLE_NAME__', '__DISPLAY_NAME__', '__EXECUTABLE_NAME__', '__BUNDLE_ID__')))
            self.assertEqual([(entry['CFBundleURLName'], entry['CFBundleURLSchemes']) for entry in info['CFBundleURLTypes']], [(bundle, [scheme])])
            self.assertEqual([(entry['UTTypeIdentifier'], entry['UTTypeDescription']) for entry in info['UTExportedTypeDeclarations']],
                             [(bundle + '.document', name + ' Document')])
            self.assertEqual(info['CFBundleDocumentTypes'][0]['LSItemContentTypes'], [bundle + '.document'])
            self.assertNotIn('NSBonjourServices', info)
            self.assertNotIn('MCP', info['NSLocalNetworkUsageDescription'])
            # RepoPrompt still names keys, never a value a person or Launch Services reads.
            values = json.dumps([value for key, value in info.items() if key != 'RepoPromptIdentityMigrationAnchorRelativePath'])
            self.assertNotRegex(values.replace('REPOPROMPT_LAUNCH_SOURCE', ''), r'(?i)repoprompt|pvncher')
            self.assertEqual(info['SUFeedURL'], 'https://raw.githubusercontent.com/make-work/agent-updates/minibrain-agent/stable/appcast.xml')
            self.assertEqual(info['SUBundleName'], name)
            for key in ('NSAppleEventsUsageDescription', 'NSLocalNetworkUsageDescription'):
                self.assertTrue(info[key].startswith('Agent uses '))
            mw.policy(info, configuration=configuration)

    def test_rendered_plists_are_unchanged(self):
        template = mw.ROOT / 'AppBundle/Info.plist.template'
        for selected in (self.RELEASE, self.DEBUG):
            text = mw.render_info_plist(template, {**self.FIELDS, **selected})
            info = plistlib.loads(text.encode())
            self.assertEqual((info['CFBundleName'], info['CFBundleDisplayName'], info['CFBundleExecutable'], info['CFBundleIdentifier']),
                             tuple(selected[key] for key in ('__BUNDLE_NAME__', '__DISPLAY_NAME__', '__EXECUTABLE_NAME__', '__BUNDLE_ID__')))
            self.assertEqual(info['CFBundleURLTypes'], [dict(
                CFBundleTypeRole='Viewer', CFBundleURLName='com.pvncher.repoprompt.ce', CFBundleURLSchemes=['repoprompt-ce'],
                CFBundleURLIconFile=selected['__ICON_NAME__'])])
            self.assertEqual(info['CFBundleDocumentTypes'], [dict(
                CFBundleTypeName='RepoPrompt CE Document', CFBundleTypeRole='Viewer', LSHandlerRank='Default',
                LSItemContentTypes=['com.pvncher.repoprompt.ce.document'])])
            self.assertEqual(info['UTExportedTypeDeclarations'], [dict(
                UTTypeIdentifier='com.pvncher.repoprompt.ce.document', UTTypeDescription='RepoPrompt CE Document',
                UTTypeConformsTo=['public.data'])])
            self.assertEqual(info['NSBonjourServices'], ['_preflight_check._tcp', '_mcp._tcp'])
            self.assertEqual(info['NSAppleEventsUsageDescription'],
                             'RepoPrompt CE uses Apple Events to connect to the Computer Use companion for actions you request.')
            self.assertEqual(info['NSLocalNetworkUsageDescription'],
                             'RepoPrompt CE needs local network access to enable MCP server functionality, '
                             'allowing external tools to connect and interact with your workspace.')
            self.assertEqual((info['RepoPromptSigningMode'], info['RepoPromptIdentityMigrationPhase']), ('release-candidate-adhoc', 'disabled'))
            self.assertEqual(info['SUBundleName'], 'Minibrain Agent')
            # Neither product may be offered the other's updates.
            self.assertEqual(info['SUFeedURL'], 'https://raw.githubusercontent.com/make-work/agent-updates/main/stable/appcast.xml')
            mw.policy(info, 'repoprompt-ce')
            with self.assertRaisesRegex(SystemExit, 'Sparkle policy'):
                mw.policy(info)
        with self.assertRaisesRegex(SystemExit, 'unresolved Info.plist fields.*__BUNDLE_ID__'):
            mw.render_info_plist(template, {k: v for k, v in {**self.FIELDS, **self.RELEASE}.items() if k != '__BUNDLE_ID__'})

    def test_packager_supplies_every_build_field(self):
        package = (mw.SCRIPTS / 'package_app.sh').read_text()
        supplied = set(re.findall(r'"(__[A-Z0-9_]+__)=\$', package))
        self.assertEqual(supplied, set(self.FIELDS) | set(self.RELEASE))

    def test_distribution_names(self):
        self.assertEqual((mw.STAGE, str(mw.APP), mw.MANIFEST),
                         ('RepoPrompt', '.build/release/RepoPrompt.app', 'RepoPrompt-artifact-manifest.json'))
        self.assertEqual((mw.EXECUTABLE, mw.HELPER), ('MinibrainAgent', 'minibrain-agent-mcp'))
        self.assertEqual(mw.CANDIDATE_BUNDLE, 'dev.minibrain.agent.candidate')
        self.assertIn('BUNDLE_ID="$BUNDLE_ID.candidate"', (mw.SCRIPTS / 'package_app.sh').read_text())
        self.assertIn('install_product_app_icon', (mw.SCRIPTS / 'package_app.sh').read_text())
        self.assertEqual(mw.product_identity.IDENTITIES[mw.product_identity.MINIBRAIN_AGENT, 'release'].icon_source,
                         'AppBundle/AppIconMinibrainAgent.icns')
        self.assertEqual(mw.product_identity.IDENTITIES[mw.product_identity.MINIBRAIN_AGENT, 'debug'].icon_source,
                         'AppBundle/AppIconMinibrainAgentDebug.icns')
        for icon in ('AppIconMinibrainAgent.icns', 'AppIconMinibrainAgentDebug.icns'):
            self.assertEqual((mw.ROOT / 'AppBundle' / icon).read_bytes()[:4], b'icns')
        self.assertIn('BUNDLE_ID="$IDENTITY_BUNDLE_ID.candidate"', (mw.SCRIPTS / 'validate_staged_release.sh').read_text())
        self.assertIn(f'APP_EXECUTABLE={mw.EXECUTABLE}\n', (mw.SCRIPTS / 'sign_staged_release.sh').read_text())
        self.assertEqual((mw.ZIP, mw.DMG, mw.DMG_ID), ('MakeWork-signed.zip', 'Minibrain-Agent-arm64.dmg', 'dev.minibrain.agent.dmg'))
        # The credentialed scripts keep literals so that signing starts no extra process.
        self.assertIn(f'app="$RUNNER_TEMP/{mw.FINAL}"\n', (mw.SCRIPTS / 'makework_ci.sh').read_text())
        workflow = (mw.ROOT / '.github/workflows/makework-qa.yml').read_text()
        self.assertEqual(set(re.findall(r'return/([\w-]*manifest\.json)', workflow)), {mw.MANIFEST})

    def test_product_selector_fails_closed(self):
        tool = [sys.executable, '-I', '-B', mw.SCRIPTS / 'product_identity.py', 'release']
        environment = {key: value for key, value in os.environ.items() if key != 'MAKEWORK_PRODUCT'}
        self.assertIn('IDENTITY_EXECUTABLE=RepoPrompt\n', subprocess.check_output(tool, env=environment, text=True))
        chosen = subprocess.check_output(tool, env={**environment, 'MAKEWORK_PRODUCT': 'minibrain-agent'}, text=True)
        self.assertIn('IDENTITY_EXECUTABLE=MinibrainAgent\n', chosen)
        for value in ('', 'minibrain', 'Minibrain-Agent', 'minibrain-agent '):
            for script in ('product_identity.py', 'ci_release_cache.py'):
                arguments = ['release'] if script == 'product_identity.py' else []
                with self.subTest(value=value, script=script):
                    result = subprocess.run([sys.executable, '-I', '-B', mw.SCRIPTS / script, *arguments],
                                            env={**environment, 'MAKEWORK_PRODUCT': value}, capture_output=True, text=True)
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn('MAKEWORK_PRODUCT must be one of', result.stderr)

    def test_display_name_changes_leave_app_file_and_cask_token_intact(self):
        self.assertEqual((mw.PRODUCT, mw.FINAL, mw.CASK), ('minibrain Agent', 'Minibrain Agent.app', 'minibrain-agent'))
        feed = up.body('v1.10.0-b67-abcdabcd', 67, 123, base64.b64encode(b's' * 64).decode(), '1.10.0', 'Tue, 22 Dec 2026 00:00:00 GMT').decode()
        self.assertIn('<channel><title>minibrain Agent</title><item>\n<title>minibrain Agent 1.10.0 (67)</title>\n', feed)
        self.assertIn('url="https://github.com/make-work/agent/releases/download/v1.10.0-b67-abcdabcd/MakeWork-signed.zip"', feed)
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / 'Minibrain-Agent-arm64.dmg').write_bytes(b'image')
            sha = hashlib.sha256(b'image').hexdigest()
            (root / 'receipt.json').write_text(json.dumps(dict(dmg=sha)))
            self.assertEqual(mw.render_cask(root, 'v1'), f"""cask "minibrain-agent" do
  version "v1"
  sha256 "{sha}"

  url "https://github.com/make-work/agent/releases/download/#{{version}}/Minibrain-Agent-arm64.dmg"
  name "minibrain Agent"
  desc "minibrain Agent for Apple Silicon"
  homepage "https://github.com/make-work/agent"

  auto_updates true
  conflicts_with cask: "make-work-agent"
  depends_on arch: :arm64

  app "Minibrain Agent.app"
end
""")


@patch.dict(os.environ, GITHUB_ACTIONS='false')
class SigningTests(unittest.TestCase):
    def test_compiled_policy_parity(self):
        policy = (mw.ROOT / 'Sources/RepoPromptSecureStorage/RuntimeCodeSigningPolicy.swift').read_text()
        source = policy.split('static let makeWorkRequirement =')[1].strip().splitlines()[0][1:-1]
        for name in ('makeWorkBundleIdentifier', 'makeWorkTeamIdentifier'):
            value = re.search(f'static let {name} = "(.*?)"', policy)[1]
            source = source.replace('\\(' + name + ')', value)
        self.assertEqual(source.replace('\\"', '"'), mw.REQUIREMENT)
        script = (mw.SCRIPTS / 'sign_staged_release.sh').read_text()
        self.assertIn("EXPECTED_SIGN_IDENTITY='" + mw.LABEL + "'", script)
        self.assertLess(script.index('validate_staged_release.sh'), script.index("BUNDLE_ID='dev.minibrain.agent'"))
        self.assertLess(script.index('validate_stable_release_context'), script.index('IDENTITY_MIGRATION_TARGET_REQUIREMENT='))

    def test_identity_uniqueness_and_profile(self):
        cert = b'synthetic certificate'
        sha = hashlib.sha1(cert).hexdigest().upper()
        line = f'  1) {sha} "{mw.LABEL}"\n'
        self.assertEqual(mw.identity(line), sha)
        for invalid in (line * 2, line.replace('Ltd', 'LLC'), ''):
            with self.assertRaises(SystemExit):
                mw.identity(invalid)
        claims = {'com.apple.application-identifier': mw.TEAM + '.' + mw.BUNDLE,
                  'com.apple.developer.team-identifier': mw.TEAM}
        profile = dict(Entitlements=claims, TeamIdentifier=[mw.TEAM], ApplicationIdentifierPrefix=[mw.TEAM],
                       ProvisionsAllDevices=True, ExpirationDate=datetime.datetime(2099, 1, 1), DeveloperCertificates=[cert])
        mw.profile_check(profile, sha)
        for bad in [dict(TeamIdentifier=['other']), dict(ApplicationIdentifierPrefix=['other']),
                    dict(ExpirationDate=datetime.datetime(2001, 1, 1)), dict(DeveloperCertificates=[b'other']),
                    dict(ProvisionsAllDevices=False), dict(ProvisionedDevices=['x']),
                    *(dict(Entitlements={**claims, k: '*'}) for k in claims)]:
            with self.assertRaises(SystemExit):
                mw.profile_check({**profile, **bad}, sha)

    def test_context_refuses_overrides(self):
        with tempfile.TemporaryDirectory() as tmp:
            profile = Path(tmp).resolve() / 'fixture'
            profile.touch()
            env = dict(SIGN_IDENTITY=mw.LABEL, REPOPROMPT_PROVISIONING_PROFILE=str(profile))
            mw.context(env)
            for key in ('REPOPROMPT_CODEX_ARCH', 'REPOPROMPT_RELEASE_ARCHS', 'REPOPROMPT_EXPECTED_ARCHITECTURES',
                        'REPOPROMPT_GENERATE_DSYMS', 'LOCAL_SELF_SIGNED_RELEASE', 'REPOPROMPT_IDENTITY_MIGRATION_PHASE',
                        'REPOPROMPT_TIP_ARCHIVE_CONTRACT', 'REPOPROMPT_STABLE_RELEASE_CONTEXT', 'SIGN_IDENTITY',
                        'REPOPROMPT_RELEASE_BUILD_NUMBER_OVERRIDE', 'EXPECTED_SIGN_IDENTITY', 'BUNDLE_ID', 'MAKEWORK_PRODUCT'):
                with self.assertRaises(SystemExit):
                    mw.context({**env, key: 'bad'})

    def test_degenerate_trust_pins(self):
        for byte in (0, 0x5a):
            pin = base64.b64encode(bytes([byte]) * 32).decode()
            with patch.object(mw, 'PUBLIC_KEY', pin), self.assertRaisesRegex(SystemExit, 'degenerate'):
                mw.policy(dict(TEMPLATE, SUPublicEDKey=pin))

    def test_update_dialog_name_is_not_the_bundle_filename(self):
        self.assertEqual(TEMPLATE['SUBundleName'], 'minibrain Agent')
        mw.policy(TEMPLATE)
        for bad in ('Minibrain Agent', 'RepoPrompt CE.app', 'RepoPrompt CE', 'Make Work Agent', 'Minibrain Agent.app', '', None):
            with self.subTest(name=bad), self.assertRaisesRegex(SystemExit, 'Sparkle policy'):
                mw.policy({**TEMPLATE, 'SUBundleName': bad})
        with self.assertRaisesRegex(SystemExit, 'Sparkle policy'):
            mw.policy({key: value for key, value in TEMPLATE.items() if key != 'SUBundleName'})

    def test_signer_rejects_malformed_release_before_plist_insert(self):
        script = (mw.SCRIPTS / 'sign_staged_release.sh').read_text()
        start = script.index('if [[ -n ${MAKEWORK_RELEASE:-} ]]')
        block = script[start:script.index('\n        fi', start)] + '\nfi'
        harness = 'fail() { exit 1; }\nplutil() { echo "$@"; }\n' + block
        for value in ('', '89', '9999', '0', '089', '90.1', '+89', '89\n', '10000'):
            with self.subTest(value=value):
                result = subprocess.run(['/bin/bash', '-eu', '-c', harness], text=True, capture_output=True,
                                        env=dict(MAKEWORK_RELEASE=value, APP_BUNDLE='fixture'))
                self.assertEqual(result.returncode, 0 if value in ('', '89', '9999') else 1, result.stderr)
                expected = f'-insert MakeWorkRelease -string {value} fixture/Contents/Info.plist\n'
                self.assertEqual(result.stdout, expected if value in ('89', '9999') else '')

    def test_build_and_plist_delta(self):
        for number in ('89', '9999'):
            with patch.dict(os.environ, MAKEWORK_BUILD=number): self.assertEqual(mw.build_number(), number)
        for bad in ('', '0', '088', '88', '89\n', '９０', '10000', '-89', '+89', '89.1'):
            with patch.dict(os.environ, MAKEWORK_BUILD=bad), self.assertRaises(SystemExit): mw.build_number()
        rp = json.loads((mw.SCRIPTS/'apple_identity_policy.json').read_bytes())['sparkle']
        for key, val in [('SUPublicEDKey','REPLACE_ME'), ('SUPublicEDKey',rp['sparklePublicEdDSAValue']), ('SUFeedURL',rp['stableFeedURL']),
                         ('LSMinimumSystemVersion',14), ('SUSignedFeedFailureExpirationInterval',False), ('SURequireSignedFeed',1)]:
            with self.assertRaises(SystemExit): mw.policy({**TEMPLATE,key:val})
        with tempfile.TemporaryDirectory() as tmp, patch.dict(os.environ, GITHUB_ACTIONS='true', MAKEWORK_BUILD='90'):
            stage = Path(tmp)/'input'
            stage.write_bytes(b'stage')
            def fake(tool, *args, **kwargs):
                if tool == 'python3' and args[0] == mw.SCRIPTS/'extract_staged_release.py':
                    info = args[2]/mw.APP/'Contents/Info.plist'
                    info.parent.mkdir(parents=True)
                    info.write_bytes(plistlib.dumps(dict(TEMPLATE, CFBundleVersion='44')))
                elif str(tool).endswith('sign_staged_release.sh'):
                    env = kwargs['env']
                    self.assertEqual((env['GITHUB_ACTIONS'], env['MAKEWORK_BUILD']), ('true', '90'))
                    info = Path(env['REPOPROMPT_RELEASE_SOURCE_ROOT'])/mw.APP/'Contents/Info.plist'
                    self.assertEqual(plistlib.loads(info.read_bytes())['CFBundleVersion'], '44')
                    info.write_bytes(plistlib.dumps(dict(TEMPLATE, CFBundleIdentifier=mw.BUNDLE, CFBundleVersion=mw.build_number(),
                        RepoPromptSigningMode='makework-developer-id', RepoPromptDebugSecureStorageBackend='keychain', **extra)))
            with patch.object(mw,'reviewed'), patch.object(mw,'context'), patch.object(mw,'run',fake):
                extra = {}
                mw.process(stage,'sha',mw.digest(stage),Path(tmp)/'out')
                with patch.dict(os.environ, MAKEWORK_RELEASE='89', MAKEWORK_ATTEMPT='2'):
                    for extra in ({}, {'MakeWorkRelease': 89}, {'MakeWorkRelease': '90'}):
                        with self.assertRaisesRegex(SystemExit, 'unexpected plist'):
                            mw.process(stage,'sha',mw.digest(stage),Path(tmp)/'out')
                    extra = {'MakeWorkRelease': '89'}
                    mw.process(stage,'sha',mw.digest(stage),Path(tmp)/'out')
                extra['Unexpected'] = True
                with self.assertRaisesRegex(SystemExit,'unexpected plist'): mw.process(stage,'sha',mw.digest(stage),Path(tmp)/'out')

    def test_unsigned_metadata_and_extra_code(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(mw, 'run'), patch.object(mw, 'output', return_value=b'arm64'), \
                patch.object(subprocess, 'check_output', return_value=b'Signature=adhoc\n'):
            app = self.distribution_app(tmp)
            info = app / 'Contents/Info.plist'
            info.write_bytes(plistlib.dumps(candidate_info()))
            mw.candidate(app)
            for change, reason in [(dict(RepoPromptSigningMode='makework-developer-id'), 'candidate markers'),
                                   (dict(RepoPromptIdentityMigrationPhase='legacy-preparer'), 'candidate markers'),
                                   (dict(CFBundleIdentifier=mw.BUNDLE), 'product names'), (dict(CFBundleIdentifier='com.repoprompt.ce'), 'product names'),
                                   (dict(CFBundleExecutable='RepoPrompt'), 'product names'), (dict(CFBundleDisplayName='RepoPrompt CE'), 'product names'),
                                   (dict(CFBundleURLTypes=TEMPLATE['CFBundleURLTypes']), 'product registrations'),
                                   (dict(CFBundleURLTypes=[dict(CFBundleURLSchemes=['minibrain-agent', 'repoprompt-ce'])]), 'product registrations'),
                                   (dict(UTExportedTypeDeclarations=TEMPLATE['UTExportedTypeDeclarations']), 'product registrations'),
                                   (dict(NSBonjourServices=['_mcp._tcp']), 'product registrations'),
                                   (dict(SUFeedURL=mw.FEED.replace('/minibrain-agent/', '/main/')), 'Sparkle policy')]:
                info.write_bytes(plistlib.dumps(candidate_info(**change)))
                with self.subTest(change=change), self.assertRaisesRegex(SystemExit, reason):
                    mw.candidate(app)
            info.write_bytes(plistlib.dumps(candidate_info()))
            stale = app / 'Contents/MacOS/RepoPrompt'
            stale.touch()
            with self.assertRaisesRegex(SystemExit, 'executable inventory'):
                mw.candidate(app)
            stale.unlink()
            with patch.object(subprocess, 'check_output', side_effect=[b'Signature=adhoc', b'Authority=other']):
                with self.assertRaisesRegex(SystemExit, 'ad-hoc candidate'):
                    mw.candidate(app)
            for name in ('hidden', 'embedded.provisionprofile', 'RepoPromptIdentityAnchor'):
                path = app / 'Contents' / name
                path.write_bytes(bytes.fromhex('cffaedfe') if name == 'hidden' else b'')
                with self.assertRaises(SystemExit):
                    mw.candidate(app)
                path.unlink()

    def distribution_app(self, tmp):
        app = Path(tmp) / mw.FINAL
        binaries = app / 'Contents/MacOS'
        binaries.mkdir(parents=True)
        for path in (app, app / 'Contents', binaries):
            path.chmod(0o755)
        for name in ('MinibrainAgent', 'minibrain-agent-mcp'):
            (binaries / name).touch()
            (binaries / name).chmod(0o755)
        for path, target in {
            'MacOS/repoprompt-mcp': 'minibrain-agent-mcp',
            'Resources/repoprompt-mcp': '../MacOS/minibrain-agent-mcp',
            'Resources/bin/repoprompt-mcp': '../../MacOS/minibrain-agent-mcp',
        }.items():
            link = app / 'Contents' / path
            link.parent.mkdir(parents=True, exist_ok=True)
            link.parent.chmod(0o755)
            link.symlink_to(target)
        return app

    def test_exact_helper_links(self):
        with tempfile.TemporaryDirectory() as tmp:
            app = self.distribution_app(tmp)
            validate = lambda: mw.product_metadata(app, candidate_info(), mw.CANDIDATE_BUNDLE)
            validate()
            link = app / 'Contents/MacOS/repoprompt-mcp'
            link.unlink()
            with self.assertRaisesRegex(SystemExit, 'inventory'):
                validate()
            for target in ('./minibrain-agent-mcp', '../Resources/repoprompt-mcp', '../../escape',
                           'missing', str(link.with_name(mw.HELPER))):
                link.symlink_to(target)
                with self.subTest(target=target), self.assertRaisesRegex(SystemExit, 'helper link'):
                    validate()
                link.unlink()
            link.touch()
            with self.assertRaisesRegex(SystemExit, 'helper link'):
                validate()

    def test_distribution_requires_world_traversal(self):
        with tempfile.TemporaryDirectory() as tmp:
            app = self.distribution_app(tmp)
            mw.distribution_modes(app)
            (app / 'Contents/MacOS').chmod(0o700)
            with self.assertRaises(SystemExit):
                mw.distribution_modes(app)

    def test_reject_escaping_stage_before_signer(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(mw, 'reviewed'):
            archive = Path(tmp) / 'fake.zip'
            with zipfile.ZipFile(archive, 'w') as z:
                z.writestr('../escape', b'bad')
            with self.assertRaises(SystemExit):
                mw.process(archive, 'a' * 40, '0' * 64)
            with self.assertRaises(subprocess.CalledProcessError):
                mw.process(archive, 'a' * 40, mw.digest(archive))

    def test_manifest_needs_leaf_and_entitlements(self):
        with tempfile.TemporaryDirectory() as tmp:
            app = Path(tmp)
            (app / 'Contents').mkdir()
            (app / 'Contents/Info.plist').write_bytes(plistlib.dumps(dict(
                CFBundleExecutable='RepoPrompt', RepoPromptSigningMode='makework-developer-id')))
            with patch.object(manifest, 'executable_entry', return_value={'architectures': ['arm64']}), \
                    patch.object(manifest, 'signing_details', return_value={'entitlements_sha256': None}) as details:
                with self.assertRaises(SystemExit):
                    manifest.collect_manifest(app, None)
                self.assertTrue(details.call_args.kwargs['require_leaf_certificate'])

    def test_notary_and_return_fail_closed(self):
        uid = str(uuid.uuid4())
        self.assertEqual(mw.submission(dict(status='Accepted', id=uid)), uid)
        for state in ('Invalid', 'In Progress', 'Timed Out', None):
            with self.assertRaises(SystemExit):
                mw.submission(dict(status=state, id=uid))
        with self.assertRaises(ValueError):
            mw.submission(dict(status='Accepted', id='bad'))
        with tempfile.TemporaryDirectory() as tmp, patch.object(mw, 'reviewed'), patch.object(mw, 'run') as tools:
            root = Path(tmp)
            for name in (mw.ZIP, mw.DMG, mw.MANIFEST):
                (root / name).write_bytes(b'fixture')
            (root / 'SHA256SUMS').write_bytes(mw.checksums(mw.digest(root / mw.ZIP), mw.digest(root / mw.MANIFEST), mw.digest(root / mw.DMG)))
            receipt = root / 'receipt.json'
            receipt.write_text(json.dumps(dict(commit='approved', stage='hash', archive=mw.digest(root / mw.ZIP),
                                               dmg=mw.digest(root / mw.DMG), dmg_notary=str(uuid.uuid4()),
                                               manifest=mw.digest(root / mw.MANIFEST), notary=uid)))
            with self.assertRaisesRegex(SystemExit, 'return receipt'):
                mw.qualify(root, 'other', 'hash', mw.digest(receipt))
            with self.assertRaisesRegex(SystemExit, 'return receipt'):
                mw.qualify(root, 'approved', 'different-stage', mw.digest(receipt))
            with self.assertRaisesRegex(SystemExit, 'return digest'):
                mw.qualify(root, 'approved', 'hash', '0' * 64)
            (root / mw.MANIFEST).write_bytes(b'changed')
            (root / 'SHA256SUMS').write_bytes(mw.checksums(mw.digest(root / mw.ZIP), mw.digest(root / mw.MANIFEST), mw.digest(root / mw.DMG)))
            with self.assertRaises(SystemExit):
                mw.qualify(root, 'approved', 'hash', mw.digest(receipt))
            tools.assert_not_called()

    def test_finish_refuses_linked_or_nonregular_ticket_before_validation(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(mw, 'run') as run:
            app = self.distribution_app(tmp)
            target = Path(tmp) / 'private'
            target.touch()
            target.chmod(0o600)
            ticket = app / 'Contents/CodeResources'
            for create in (lambda: ticket.symlink_to(target), lambda: os.link(target, ticket), ticket.mkdir):
                create()
                with self.assertRaisesRegex(SystemExit, 'CodeResources'):
                    mw.finish(app, Path(tmp) / 'return', dict(status='Accepted', id=str(uuid.uuid4())))
                run.assert_called_once_with('xcrun', 'stapler', 'staple', app, umask=0o022)
                run.reset_mock()
                self.assertEqual(target.stat().st_mode & 0o777, 0o600)
                if ticket.is_dir():
                    ticket.rmdir()
                else:
                    ticket.unlink()
            (app / 'Contents').rename(app / 'original')
            (app / 'Contents').symlink_to(app / 'original')
            with self.assertRaisesRegex(SystemExit, 'Contents directories'):
                mw.finish(app, Path(tmp) / 'return', dict(status='Accepted', id=str(uuid.uuid4())))
            run.assert_not_called()

    def test_finish_rejects_other_private_files_before_archiving(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(mw, 'run') as run:
            app = self.distribution_app(tmp)
            (app / 'Contents/CodeResources').touch()
            (app / 'Contents/MacOS').chmod(0o700)
            with self.assertRaisesRegex(SystemExit, 'distribution permissions'):
                mw.finish(app, Path(tmp) / 'return', dict(status='Accepted', id=str(uuid.uuid4())))
            self.assertEqual(run.call_count, 2)
            self.assertFalse((Path(tmp) / 'return').exists())

    def test_signed_handoff_normalizes_private_ticket_before_validation_and_smokes_only_in_qualification(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(mw, 'reviewed'), patch.object(mw, 'signed'):
            root = Path(tmp) / 'return'
            app = self.distribution_app(tmp)
            ticket = app / 'Contents/CodeResources'
            smoke, validated = [], []

            def run(tool, *args, umask=None, env=None):
                if tool == 'xcrun' and args[-1] == root / mw.DMG:
                    if args[1] == 'staple':
                        args[-1].write_bytes(b'stapled image')
                elif tool == 'xcrun' and args[:2] == ('stapler', 'staple'):
                    ticket.write_bytes(b'synthetic ticket')
                    ticket.chmod(0o600)
                    self.assertEqual(umask, 0o022)
                elif tool == 'xcrun' and args == ('stapler', 'validate', app):
                    validated.append(ticket.stat().st_mode & 0o777)
                elif tool == 'ditto' and '-c' in args:
                    self.assertEqual(validated, [0o644])
                    self.assertEqual(umask, 0o022)
                    args[-1].write_bytes(b'synthetic ZIP')
                    args[-1].chmod(0o666 & ~umask)
                elif tool == 'ditto':
                    (Path(args[-1]) / mw.FINAL).mkdir()
                elif tool == 'hdiutil' and args[0] == 'attach':
                    (args[-2] / 'Applications').symlink_to('/Applications')
                    (args[-2] / mw.FINAL).mkdir()
                elif tool == mw.SCRIPTS / 'write_app_artifact_manifest.py' and args[0] == 'write':
                    self.assertEqual(umask, 0o022)
                    output = args[args.index('--output') + 1]
                    bundle = dict(identifier=mw.BUNDLE, build_number='90', marketing_version=mw.marketing(), signing_mode='makework-developer-id',
                                  architecture_policy='host-native', architectures=['arm64'])
                    output.write_text(json.dumps(dict(bundle=bundle)))
                    output.chmod(0o666 & ~umask)
                elif tool == mw.SCRIPTS / 'smoke_packaged_mcp_roundtrip.sh':
                    self.assertEqual(env['REPOPROMPT_EXPECTED_ARCHITECTURES'], 'arm64')
                    self.assertEqual(args[-1], 'minibrain-agent')
                    self.assertEqual(json.loads(args[-2].read_bytes())['bundle']['build_number'], '90')
                    smoke.append(args[-2])
            with patch.object(mw, 'run', run), patch.dict(os.environ, GITHUB_ACTIONS='true', MAKEWORK_BUILD='90'):
                previous = os.umask(0o077)
                try:
                    mw.finish(app, root, dict(status='Accepted', id=str(uuid.uuid4())))
                    (root / mw.DMG).write_bytes(b'unstapled image')
                    mw.finish_dmg(root, 'approved', 'stage', dict(status='Accepted', id=str(uuid.uuid4())))
                finally:
                    restored = os.umask(previous)
                self.assertEqual(restored, 0o077)
                self.assertEqual(Path(tmp).stat().st_mode & 0o777, 0o700)
                self.assertEqual(root.stat().st_mode & 0o777, 0o755)
                self.assertEqual({p.stat().st_mode & 0o777 for p in root.iterdir()}, {0o644})
                self.assertEqual(ticket.read_bytes(), b'synthetic ticket')
                mw.distribution_modes(app)
                receipt = mw.digest(root / 'receipt.json')
                mw.verify_return(root, 'approved', 'stage', receipt)
                with patch.dict(os.environ, MAKEWORK_BUILD='91'), self.assertRaisesRegex(SystemExit, 'signed manifest'):
                    mw.verify_return(root, 'approved', 'stage', receipt)
                manifest_path = root / mw.MANIFEST
                original = manifest_path.read_bytes()
                bundle = json.loads(original)['bundle']
                for key in bundle:
                    with self.subTest(key=key), self.assertRaisesRegex(SystemExit, 'signed manifest'):
                        manifest_path.write_text(json.dumps(dict(bundle={**bundle, key: None})))
                        mw.verify_return(root, 'approved', 'stage', receipt)
                manifest_path.write_bytes(original)
                extra = root / 'unexpected.log'
                extra.touch()
                with self.assertRaisesRegex(SystemExit, 'unexpected files'):
                    mw.verify_return(root, 'approved', 'stage', receipt)
                extra.unlink()
                self.assertEqual(smoke, [])
                mw.qualify(root, 'approved', 'stage', receipt)
                self.assertEqual(smoke, [root / mw.MANIFEST])

    def test_post_smoke_changes_rejected_even_with_rewritten_checksums(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(mw, 'reviewed'), patch.object(mw, 'signed'):
            root = Path(tmp)
            for name in (mw.ZIP, mw.DMG, mw.MANIFEST):
                (root / name).write_bytes(b'fixture')
            receipt = root / 'receipt.json'
            receipt.write_text(json.dumps(dict(commit='approved', stage='hash', archive=mw.digest(root / mw.ZIP),
                                               dmg=mw.digest(root / mw.DMG), dmg_notary=str(uuid.uuid4()),
                                               manifest=mw.digest(root / mw.MANIFEST), notary=str(uuid.uuid4()))))
            expected = mw.digest(receipt)
            def run(tool, *args, env=None):
                if tool == 'ditto':
                    (Path(args[-1]) / mw.FINAL).mkdir()
                if str(tool).endswith('smoke_packaged_mcp_roundtrip.sh'):
                    (root / target).write_bytes(b'mutated')
                    (root / 'SHA256SUMS').write_bytes(mw.checksums(mw.digest(root / mw.ZIP), mw.digest(root / mw.MANIFEST), mw.digest(root / mw.DMG)))
            for target in ('hidden', mw.ZIP, mw.DMG, mw.MANIFEST):
                (root / 'SHA256SUMS').write_bytes(mw.checksums(mw.digest(root / mw.ZIP), mw.digest(root / mw.MANIFEST), mw.digest(root / mw.DMG)))
                mw.verify_return(root, 'approved', 'hash', expected)
                with patch.object(mw, 'run', run), patch.object(mw, 'verify_dmg'), self.assertRaises(SystemExit):
                    mw.qualify(root, 'approved', 'hash', expected)
                if target == 'hidden':
                    (root / target).unlink()
                else:
                    (root / target).write_bytes(b'fixture')
            (root / 'SHA256SUMS').unlink()
            (root / 'SHA256SUMS').symlink_to(receipt)
            with self.assertRaisesRegex(SystemExit, 'unexpected files'):
                mw.verify_return(root, 'approved', 'hash', expected)

    def test_dmg_payload_and_signing_identity(self):
        fingerprint = 'A' * 40
        listing = f' 1) {fingerprint} "{mw.LABEL}"'.encode()
        calls = []
        def run(tool, *args, **kwargs):
            calls.append((tool, *args))
            if tool == 'ditto':
                self.assertEqual(args[0], Path(mw.FINAL))
                args[1].mkdir()
            if tool == 'hdiutil':
                self.assertEqual(args[args.index('-volname') + 1], 'minibrain Agent')
                payload = args[args.index('-srcfolder') + 1]
                self.assertEqual({p.name for p in payload.iterdir()}, {'Minibrain Agent.app', 'Applications'})
                self.assertEqual(os.readlink(payload / 'Applications'), '/Applications')
                self.assertEqual(payload.stat().st_mode & 0o777, 0o755)
                self.assertEqual(args[:5], ('create', '-fs', 'HFS+', '-format', 'UDZO'))
        with patch.object(mw, 'output', return_value=listing), patch.object(mw, 'signed') as signed, patch.object(mw, 'run', run):
            mw.sign_dmg(Path(mw.FINAL), Path('.'))
        signed.assert_called_once_with(Path(mw.FINAL), fingerprint)
        self.assertEqual(calls[2], ('codesign', '--sign', fingerprint, '--timestamp', '--identifier', mw.DMG_ID, Path(mw.DMG)))
        self.assertIn('-R=' + mw.requirement(mw.DMG_ID), calls[3])

    def test_dmg_detaches_on_bad_link_or_manifest_mismatch(self):
        for target in ('/Applications', '/tmp'):
            calls = []
            def run(tool, *args):
                calls.append((tool, *args))
                if tool == 'hdiutil' and args[0] == 'attach':
                    (args[-2] / 'Applications').symlink_to(target)
                    (args[-2] / mw.FINAL).mkdir()
                if tool == mw.SCRIPTS / 'write_app_artifact_manifest.py':
                    self.assertEqual(args, ('verify', '--app', calls[3][-2] / mw.FINAL, '--manifest',
                                            Path(mw.MANIFEST), '--expected-architectures', 'arm64'))
                    raise SystemExit('manifest mismatch')
            error = 'manifest mismatch' if target == '/Applications' else 'Applications link'
            with patch.object(mw, 'run', run), patch.object(mw, 'signed'), self.assertRaisesRegex(SystemExit, error):
                mw.verify_dmg(Path('.'))
            self.assertIn('-R=' + mw.requirement(mw.DMG_ID), calls[0])
            self.assertEqual(calls[1], ('xcrun', 'stapler', 'validate', Path(mw.DMG)))
            self.assertIn('context:primary-signature', calls[2])
            self.assertIn('-readonly', calls[3])
            self.assertEqual(calls[-1], ('hdiutil', 'detach', calls[3][-2]))

    def test_cask_and_release_tag(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / mw.MANIFEST).write_text(json.dumps(dict(bundle=dict(marketing_version='1.2.3', build_number='42'))))
            (root / mw.DMG).write_bytes(b'image')
            sha = mw.digest(root / mw.DMG)
            (root / 'receipt.json').write_text(json.dumps(dict(commit='abcd' * 10, dmg=sha)))
            self.assertEqual(mw.release_tag(root, ''), 'v1.2.3-b42-abcdabcd')
            for invalid in ('TiP-1', 'HEAD', 'deadbeef', 'FETCH_HEAD', '-bad', 'a/b', 'a..b', 'a.lock', 'a.', 'a' * 65, 'a\n', 'a$(id)', 'a"'):
                with self.assertRaisesRegex(SystemExit, 'invalid release tag'):
                    mw.render_cask(root, invalid)
            cask = mw.render_cask(root, 'v1.0_test-1')
            self.assertEqual(cask, mw.render_cask(root, 'v1.0_test-1'))
            for line in ('auto_updates true', 'version "v1.0_test-1"', f'sha256 "{sha}"', 'depends_on arch: :arm64',
                         'https://github.com/make-work/agent/releases/download/#{version}/Minibrain-Agent-arm64.dmg',
                         'name "minibrain Agent"', 'app "Minibrain Agent.app"'):
                self.assertIn(line, cask)
            # Uninstalling must never remove user data or anything RepoPrompt CE owns.
            self.assertNotRegex(cask, r'zap|uninstall|preflight|postflight|RepoPrompt')
            (root / mw.DMG).write_bytes(b'changed')
            with self.assertRaisesRegex(SystemExit, 'image digest'):
                mw.render_cask(root, 'v1')
            (root / 'receipt.json').unlink()
            with self.assertRaisesRegex(SystemExit, 'image digest'):
                mw.render_cask(root, 'v1', sha)
            (root / mw.DMG).write_bytes(b'image')
            self.assertEqual(mw.render_cask(root, 'v1.0_test-1', sha), cask)

    def test_helper_architecture_and_identity_before_profile_checks(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(mw, 'distribution_modes'), \
                patch.object(mw, 'run') as run, patch.object(mw, 'output') as output:
            root = Path(tmp)
            helper = root / 'Contents/MacOS/minibrain-agent-mcp'
            helper.parent.mkdir(parents=True)
            helper.touch()
            for wrong in (b'x86_64', b'x86_64 arm64'):
                for pair, name in [([wrong, b'arm64'], 'MinibrainAgent'), ([b'arm64', wrong], 'minibrain-agent-mcp')]:
                    for verify in (mw.candidate, mw.signed):
                        output.side_effect = pair
                        with self.assertRaisesRegex(SystemExit, name + ' architectures'):
                            verify(root)
            output.side_effect = None
            output.return_value = b'arm64'
            run.side_effect = [None, None, subprocess.CalledProcessError(1, 'dummy')]
            with self.assertRaises(subprocess.CalledProcessError):
                mw.signed(root)
            self.assertEqual(run.call_args.args, ('codesign', '--verify', '--strict', '--all-architectures',
                                                 '-R=' + mw.requirement('repoprompt-mcp'), helper))

    def test_helper_rejects_signed_claims_and_different_certificate_on_each_slice(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(mw, 'run') as check, patch.object(mw, 'output') as claims:
            for arch in ('arm64', 'x86_64'):
                prefix = Path(tmp) / arch
                Path(str(prefix) + '0').write_bytes(b'cert')
                claims.return_value = b''
                mw.helper_check('helper', arch, b'cert', prefix)
                self.assertIn(arch, check.call_args.args)
                self.assertIn(arch, claims.call_args.args)
                with self.assertRaises(SystemExit):
                    mw.helper_check('helper', arch, b'other', prefix)
                claims.return_value = plistlib.dumps({'com.apple.security.cs.allow-jit': True})
                with self.assertRaises(SystemExit):
                    mw.helper_check('helper', arch, b'cert', prefix)

    def test_ci_failure_restores_search_and_removes_private_files(self):
        with tempfile.TemporaryDirectory() as tmp:
            # No system search path. No signing, credential or network tools can resolve.
            root = Path(tmp)
            for name in ('mktemp', 'rm'):
                (root / name).symlink_to('/usr/bin/mktemp' if name == 'mktemp' else '/bin/rm')
            stubs = {
                'base64': 'printf synthetic', 'openssl': 'printf ephemeral',
                'security': '''case "$1" in
list-keychains)
    if [[ $# == 3 ]]; then printf '    "/fixture with space"\\n'
    elif [[ $5 == '/fixture with space' ]]; then echo restored >> "$RUNNER_TEMP/events"; fi ;;
create-keychain) : > "$4" ;;
delete-keychain) echo deleted >> "$RUNNER_TEMP/events" ;;
esac''',
                'python3': 'if [[ $3 == sign-dmg && -z ${DEVELOPER_ID_APPLICATION_P12_PASSWORD:-} ]]; then exit 44; fi\n'
                           '[[ -f $REPOPROMPT_PROVISIONING_PROFILE && -z ${DEVELOPER_ID_APPLICATION_P12_PASSWORD:-} ]] || exit 2\nexit 42',
                'ditto': ':', 'xcrun': 'exit 43',
            }
            for name, body in stubs.items():
                (root / name).write_text('#!/bin/bash\n' + body + '\n')
                (root / name).chmod(0o755)
            env = dict(PATH=tmp, RUNNER_TEMP=tmp, GITHUB_ACTIONS='true', RUNNER_ENVIRONMENT='github-hosted',
                       GITHUB_REPOSITORY='make-work/agent', GITHUB_REF='refs/heads/main', GITHUB_REF_PROTECTED='true',
                       GITHUB_EVENT_NAME='workflow_dispatch', GITHUB_SHA='a' * 40, STAGE_SHA256='b' * 64)
            for action, code, names in [('sign', 42, setup.NAMES[:3]), ('sign-dmg', 44, setup.NAMES[:2]),
                                        ('notarize', 43, setup.NAMES[3:])]:
                result = subprocess.run(['/bin/bash', mw.SCRIPTS / 'makework_ci.sh', action],
                                        env={**env, **dict.fromkeys(names, 'synthetic')}, capture_output=True)
                self.assertEqual(result.returncode, code, result.stderr)
                self.assertNotIn(b'synthetic', result.stdout + result.stderr)
                self.assertFalse(list(root.glob('makework.*')))
            self.assertEqual((root / 'events').read_text().splitlines(), ['restored', 'deleted'] * 2)

    def test_release_custody(self):
        workflows = mw.ROOT / '.github/workflows'
        self.assertEqual([p.name for p in workflows.iterdir()], ['makework-qa.yml'])
        workflow = (workflows / 'makework-qa.yml').read_text()
        self.assertNotIn('prerelease', workflow.lower())
        build, rest = workflow.split('\n  sign:\n')
        sign, rest = rest.split('\n  sign_updates:\n')
        updates, rest = rest.split('\n  qualify:\n')
        qualify, publish = rest.split('\n  publish:\n')
        self.assertIn('on:\n  workflow_dispatch:\n    inputs:\n      clean_cache:', build)
        self.assertIn('permissions:\n  contents: read', build)
        for job in (build, sign, updates, publish):
            for gate in ("github.event_name == 'workflow_dispatch'", "github.repository == 'make-work/agent'", "github.ref == 'refs/heads/main'", 'github.ref_protected'):
                self.assertIn(gate, job.split('runs-on:')[0])
        status = sign.split('Diagnose a client timeout')[1].split('- id: receipt')[0]
        self.assertIn('failure() && !cancelled()', status)
        self.assertIn('timeout-minutes: 15', status)
        self.assertIn('makework_ci.sh notary-status', status)
        self.assertEqual(set(re.findall(r'secrets\.(\w+)', status)), set(setup.NAMES[3:]))
        for step in ('app_notary', 'dmg_notary'):
            self.assertIn('steps.' + step + '.outputs.timeout_submission_id', status)
        self.assertIn('needs: build', sign)
        self.assertIn('timeout-minutes: 220\n', sign)
        self.assertIn('needs: [build, sign]', updates)
        self.assertIn("inputs.promote_alpha == '' && github.event_name", build)
        for job in (updates, publish):
            gate = job.split('runs-on:')[0]
            self.assertIn('!cancelled()', gate)
            self.assertIn("!inputs.publish_release && inputs.promote_alpha != '' && inputs.release_tag == '' && !inputs.clean_cache", gate)
            self.assertIn("needs.build.result == 'skipped' && needs.sign.result == 'skipped'", gate)
            self.assertIn("needs.build.result == 'success' && needs.sign.result == 'success'", gate)
        self.assertIn("inputs.promote_alpha == '' && inputs.publish_release", updates)
        self.assertIn("needs.qualify.result == 'success' && needs.qualify.outputs.artifact != ''", publish)
        self.assertIn("needs.qualify.result == 'skipped'", publish)
        self.assertIn("needs.sign_updates.result == 'success'", publish)
        self.assertIn('PREDECESSOR: ${{ needs.sign_updates.outputs.predecessor }}', publish)
        self.assertIn('needs: [build, sign, sign_updates]', qualify)
        self.assertIn("!cancelled() && needs.build.result == 'success' && needs.sign.result == 'success'", qualify)
        self.assertIn("!inputs.publish_release && needs.sign_updates.result == 'skipped'", qualify)
        self.assertIn("needs.sign_updates.result == 'success'", qualify)
        for output in ('artifact', 'digest'):
            self.assertIn(f"needs.sign_updates.outputs.{output} != ''", qualify)
        self.assertNotIn('always()', workflow)
        self.assertNotIn('continue-on-error', workflow)
        self.assertNotIn('overwrite:', workflow)
        self.assertIn('artifact-ids: ${{ needs.build.outputs.artifact }}', sign)
        self.assertIn('artifact-ids: ${{ needs.sign.outputs.artifact }}', updates)
        self.assertIn('- *transfer', qualify)
        self.assertIn('artifact-ids: ${{ needs.sign_updates.outputs.artifact }}', qualify)
        self.assertIn('- *xml', publish)
        self.assertIn('artifact: ${{ steps.upload.outputs.artifact-id }}', sign)
        self.assertIn('receipt: ${{ steps.receipt.outputs.hash }}', sign)
        self.assertIn('hash=$(shasum -a 256 "$RUNNER_TEMP/return/receipt.json"', sign)
        self.assertIn('echo "hash=$hash" >> "$GITHUB_OUTPUT"', sign)
        self.assertLess(sign.index('makework_ci.sh notarize'), sign.index('artifact.py verify-return'))
        self.assertLess(sign.index('artifact.py verify-return'), sign.index('upload-artifact'))
        self.assertNotIn('artifact.py qualify', sign)
        self.assertIn('STAGE_SHA256: ${{ needs.build.outputs.digest }}', sign)
        self.assertEqual(qualify.count('STAGE_SHA256: ${{ needs.build.outputs.digest }}'), 2)
        self.assertEqual(qualify.count('RECEIPT_SHA256: ${{ needs.sign.outputs.receipt }}'), 2)
        self.assertLess(qualify.index('updates.py verify'), qualify.index('artifact.py qualify'))
        self.assertLess(qualify.index('artifact.py qualify'), qualify.index('updates.py recheck'))
        self.assertLess(qualify.index('updates.py recheck'), qualify.index('upload-artifact'))
        self.assertEqual(workflow.count('environment:'), 3)
        for job, name, secret in [(updates, 'sparkle-signing', 'SPARKLE_SEED'), (publish, 'updates-publish', 'UPDATES_TOKEN')]:
            self.assertIn('environment: makework-' + name, job)
            self.assertIn('runs-on: macos-26', job)
            self.assertEqual(set(re.findall(r'secrets\.(\w+)', job)), {'MAKEWORK_' + secret})
            self.assertNotRegex(job, r'smoke|hdiutil|stapler|artifact.py (check|qualify)')
        self.assertIn('environment: makework-signing', sign)
        self.assertNotIn('secrets.', build + qualify)
        self.assertEqual(set(re.findall(r'secrets\.(\w+)', sign)), set(setup.NAMES))
        self.assertLess(sign.index('makework_artifact.py check'), sign.index('secrets.'))
        self.assertNotIn('setup_makework_signing.py', workflow)
        self.assertNotIn(': write', build + sign + updates + qualify)
        self.assertIn('needs: [build, sign, sign_updates, qualify]', publish)
        self.assertIn('inputs.publish_release &&', publish)
        self.assertIn('cancel-in-progress: false', publish)
        self.assertIn('artifact-ids: ${{ needs.qualify.outputs.artifact }}', publish)
        self.assertIn('STAGE_SHA256: ${{ needs.build.outputs.digest }}', publish)
        self.assertIn('RECEIPT_SHA256: ${{ needs.sign.outputs.receipt }}', publish)
        self.assertEqual(re.findall(r'updates.py (\w+)', publish), ['inspect','reserve','release','advance'])
        for job in (updates, publish):
            for step in job.split('\n      - '):
                self.assertFalse('github.token' in step and 'secrets.' in step)
        self.assertLess(updates.index('updates.py prepare'), updates.index('secrets.'))
        self.assertIn("if: steps.prepare.outputs.digest == ''", updates)
        self.assertIn('steps.sign.outputs.digest || steps.prepare.outputs.digest', updates)
        self.assertIn('contents: write', publish)
        self.assertIn('artifact.py render-cask', publish)
        self.assertLess(sign.index('ci.sh sign-dmg'), sign.index('ci.sh notarize-dmg'))
        self.assertLess(sign.index('ci.sh notarize-dmg'), sign.index('artifact.py verify-return'))
        self.assertNotRegex(workflow, r'release\.sh|pull_request|CI_KEYCHAIN_PASSWORD')
        for ref in re.findall(r'uses: (.*)', workflow):
            self.assertRegex(ref, r'^actions/[\w-]+(?:/(?:restore|save))?@[a-f0-9]{40}$')


    def workflow(self):
        path = mw.ROOT / '.github/workflows/makework-qa.yml'
        # macOS ships Ruby's YAML parser. YAML 1.1 reads the key 'on' as true.
        return json.loads(subprocess.check_output([
            '/usr/bin/ruby', '-ryaml', '-rjson', '-e', 'puts JSON.generate(YAML.safe_load(File.read(ARGV[0]), aliases: true))', path]))

    def test_promotion_workflow_routes(self):
        workflow = self.workflow()
        trigger = workflow.get('on', workflow.get('true'))
        self.assertEqual(set(trigger), {'workflow_dispatch'})
        inputs = trigger['workflow_dispatch']['inputs']
        self.assertIs(inputs['publish_release']['default'], False)
        self.assertEqual(set(inputs), {'publish_release', 'clean_cache', 'release_tag', 'promote_alpha'})
        for field in ('release_tag', 'promote_alpha'):
            self.assertEqual((inputs[field]['type'], inputs[field]['default']), ('string', ''))
        clean = inputs['clean_cache']
        self.assertEqual(clean['type'], 'boolean')
        self.assertIs(clean['default'], False)
        jobs = workflow['jobs']
        self.assertEqual(set(jobs), {'build', 'sign', 'sign_updates', 'qualify', 'publish'})
        self.assertEqual(workflow['permissions'], {'contents': 'read'})
        self.assertEqual({k: v['permissions'] for k, v in jobs.items() if 'permissions' in v}, {'publish': {'contents': 'write'}})
        self.assertEqual(jobs['publish']['concurrency'], {'group': 'makework-updates-publish', 'cancel-in-progress': False})
        for field in ('build', 'release', 'attempt'):
            self.assertEqual(jobs['build']['outputs'][field], '${{ steps.preflight.outputs.' + field + ' }}')
            for job in ('sign', 'sign_updates', 'qualify', 'publish'):
                self.assertEqual(jobs[job]['env']['MAKEWORK_' + field.upper()], '${{ needs.build.outputs.' + field + ' }}')
        signing = jobs['sign']['steps']
        first_secret = next(i for i, step in enumerate(signing) if 'secrets.' in str(step))
        precheck = signing[first_secret - 1]
        self.assertEqual(precheck['env'], {'PREDECESSOR': '${{ needs.build.outputs.predecessor }}'})
        self.assertNotIn('if', precheck)
        self.assertTrue(precheck['run'].strip().endswith('python3 -I -B Scripts/makework_updates.py check-numbering'))
        self.assertEqual(signing[first_secret]['run'], 'bash Scripts/makework_ci.sh sign')
        self.assertNotIn('if', signing[first_secret])
        self.assertEqual(jobs['qualify']['env']['PREDECESSOR'], "${{ inputs.publish_release && needs.build.outputs.predecessor || '' }}")
        # Resolve YAML aliases too: promotion downloads signed default XML, never QA or the Apple transfer.
        def downloads(job):
            return [(s['with']['artifact-ids'], s.get('if')) for s in jobs[job]['steps'] if s.get('uses', '').startswith('actions/download-artifact@')]
        transfer = ('${{ needs.sign.outputs.artifact }}', "inputs.promote_alpha == ''")
        xml = ('${{ needs.sign_updates.outputs.artifact }}', "inputs.publish_release || inputs.promote_alpha != ''")
        self.assertEqual(downloads('sign_updates'), [transfer])
        self.assertEqual(downloads('qualify'), [transfer, xml])
        self.assertEqual(downloads('publish'), [('${{ needs.qualify.outputs.artifact }}', 'inputs.publish_release'), xml])
        publish = jobs['publish']['steps']
        casks = [s for s in publish if 'render-cask' in s.get('run', '') or 'MakeWork-Cask-' in s.get('with', {}).get('name', '')]
        self.assertEqual([s.get('if') for s in casks], ["inputs.promote_alpha != ''"] * 2)
        self.assertEqual(casks[0]['env'], {'REQUESTED_TAG': '${{ inputs.promote_alpha }}', 'DMG_SHA256': '${{ steps.advance.outputs.dmg_sha256 }}'})
        self.assertLess(next(i for i, s in enumerate(publish) if s.get('id') == 'advance'), publish.index(casks[0]))

    def test_cache_is_confined_to_the_credential_free_build(self):
        path = mw.ROOT / '.github/workflows/makework-qa.yml'
        jobs = self.workflow()['jobs']
        steps = jobs['build']['steps']
        self.assertTrue(steps[0].get('uses', '').startswith('actions/checkout@'))
        self.assertNotIn('Block releases until app activation', path.read_text())
        caches = [(job, step) for job, config in jobs.items() for step in config['steps']
                  if step.get('uses', '').lower().startswith('actions/cache')]
        pin = '55cc8345863c7cc4c66a329aec7e433d2d1c52a9'
        self.assertEqual([(job, step['uses']) for job, step in caches],
                         [('build', f'actions/cache/{op}@{pin}') for op in ('restore', 'save')])
        restore, save = [step for _, step in caches]
        prefix = 'minibrain-agent-arm64-${{ steps.compatibility.outputs.key }}-'
        scratch = '.build/public-release-swiftpm'
        self.assertEqual(restore['with'], {'path': scratch, 'key': prefix + '${{ github.sha }}', 'restore-keys': prefix})
        self.assertEqual(save['with'], {'path': scratch, 'key': '${{ steps.swiftpm.outputs.cache-primary-key }}'})
        self.assertEqual(restore['id'], 'swiftpm')
        self.assertEqual(restore['if'], '${{ !inputs.clean_cache }}')
        self.assertEqual(save['if'], "${{ !inputs.clean_cache && steps.swiftpm.outputs.cache-hit != 'true' }}")
        key = next(step for step in steps if step.get('id') == 'compatibility')
        self.assertIn('Scripts/ci_release_cache.py)', key['run'])
        self.assertEqual(key['if'], restore['if'])
        build = next(step for step in steps if './conductor release artifact' in step.get('run', ''))
        self.assertEqual(build['env']['REPOPROMPT_RELEASE_ARCHS'], 'arm64')
        # The build job alone chooses a product. Signing and publishing take it from the reviewed checkout.
        self.assertEqual({job: config['env']['MAKEWORK_PRODUCT'] for job, config in jobs.items() if 'MAKEWORK_PRODUCT' in config.get('env', {})},
                         {'build': 'minibrain-agent'})
        self.assertEqual(path.read_text().count('MAKEWORK_PRODUCT'), 1)
        self.assertEqual(build['env']['REPOPROMPT_CLEAN_PUBLIC_SWIFTPM_BUILDS'], "${{ inputs.clean_cache && '1' || '0' }}")
        stage = next(step for step in steps if step.get('id') == 'stage')
        self.assertTrue(steps.index(key) < steps.index(restore) < steps.index(build) < steps.index(stage) < steps.index(save))

    def test_codex_inventory_and_signing_plan_exclude_intel(self):
        tool = [sys.executable, '-I', '-B', mw.SCRIPTS / 'codex_runtime_artifact.py']
        plan = subprocess.check_output([*tool, 'list-bundle-signing-plan', '--arch', mw.ARCHS], text=True).splitlines()
        self.assertTrue(plan)
        self.assertEqual({line.split('/')[0] for line in plan}, {'aarch64-apple-darwin'})
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            root.chmod(0o755)
            for arch in ('aarch64', 'x86_64'):
                (root / (arch + '-apple-darwin')).mkdir()
            result = subprocess.run([*tool, 'verify-bundle', '--arch', mw.ARCHS, '--bundle', root],
                                    capture_output=True, text=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("extra=['x86_64-apple-darwin']", result.stderr)

    def test_public_transfers_have_fixed_files_names_and_retention(self):
        workflow = (mw.ROOT / '.github/workflows/makework-qa.yml').read_text()
        build, rest = workflow.split('\n  sign:\n')
        sign, rest = rest.split('\n  sign_updates:\n')
        updates, rest = rest.split('\n  qualify:\n')
        qualify, publish = rest.split('\n  publish:\n')
        self.assertEqual(workflow.count('actions/upload-artifact@'), 6)
        self.assertIn('path: ${{ runner.temp }}/xml/appcast.xml\n          if-no-files-found: error\n          retention-days: 7', updates)
        self.assertIn('path: ${{ runner.temp }}/stage.zip', build)
        self.assertIn(f'name: MakeWork-dSYMs-${{{{ github.run_id }}}}-${{{{ github.run_attempt }}}}\n'
                      f'          path: ${{{{ runner.temp }}}}/{mw.DSYMS}\n'
                      '          if-no-files-found: error\n'
                      '          compression-level: 0\n'
                      '          retention-days: 90', build)
        self.assertEqual(mw.ZIP, 'MakeWork-signed.zip')
        self.assertEqual(mw.MANIFEST, 'RepoPrompt-artifact-manifest.json')
        for job, label, days in [(sign, 'UNVERIFIED', 1), (qualify, 'QA', 7)]:
            with self.subTest(label=label):
                upload = job.split('actions/upload-artifact@', 1)[1]
                self.assertIn('name: MakeWork-' + label + '-${{ github.run_id }}-${{ github.run_attempt }}\n', upload)
                self.assertEqual(re.findall(r'retention-days: (.*)', upload), [str(days)])
                self.assertIn('if-no-files-found: error', upload)
                paths = upload.split('path: |\n', 1)[1].split('          if-no-files-found:', 1)[0]
                self.assertEqual([line.strip() for line in paths.splitlines()], [
                    '${{ runner.temp }}/return/' + name for name in (mw.ZIP, mw.DMG, mw.MANIFEST, 'SHA256SUMS', 'receipt.json')
                ])
        self.assertNotIn('MakeWork-QA-', sign)

    def test_archive_dsyms_verifies_uuids_and_writes_archive(self):
        calls = []
        with tempfile.TemporaryDirectory() as tmp:
            destination = Path(tmp) / mw.DSYMS
            def fake_run(*args, **kwargs):
                calls.append(args)
                if args[0] == 'ditto':
                    args[-1].write_bytes(b'synthetic-dsym-zip')
            with patch.object(mw, 'reviewed'), patch.object(mw, 'run', fake_run):
                mw.archive_dsyms(destination, 'a' * 40)
            self.assertEqual(len(calls), 2)
            self.assertEqual(calls[0][0], 'bash')
            self.assertIn('verify_release_dsym_uuids_before_signing', calls[0][2])
            self.assertEqual(calls[0][5], mw.EXECUTABLE)
            self.assertEqual(calls[1], ('ditto', '-c', '-k', '--norsrc', mw.ROOT / mw.DEBUG_SYMBOLS, destination))
            with patch.object(mw, 'reviewed'), self.assertRaisesRegex(SystemExit, 'existing debug symbols archive'):
                mw.archive_dsyms(destination, 'a' * 40)


class UpdateTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.record = dict(build=87, tag='v1', runId='1', qaId='2', xmlId='3', commit='a'*40, predecessor='c'*40,
            stageSha256='b'*64, receiptSha256='d'*64, assets={n:dict(size=1, sha256=hashlib.sha256(b'x').hexdigest()) for n in up.FILES})

    def framed(self, prefix):
        signature = base64.b64encode(b'f' * 64).decode()
        return prefix + f'<!-- sparkle-signatures:\nedSignature: {signature}\nlength: {len(prefix)}\n-->\n'.encode()

    def fixture_release(self, build, parent, *, alpha=True, numbers=None):
        tag = mw.alpha_tag('1.0', self.record['commit'], numbers, '') if numbers else f'v1.0-b{build}-aaaaaaaa'
        bundle = dict(identifier=mw.BUNDLE, build_number=str(build), marketing_version='1.0',
                      signing_mode='makework-developer-id', architecture_policy='host-native', architectures=['arm64'])
        files = {mw.ZIP: f'archive {build}'.encode(), mw.DMG: f'image {build}'.encode(),
                 mw.MANIFEST: json.dumps(dict(bundle=bundle)).encode()}
        files['SHA256SUMS'] = mw.checksums(*(hashlib.sha256(files[k]).hexdigest() for k in (mw.ZIP, mw.MANIFEST, mw.DMG)))
        files[up.XML] = self.framed(up.body(tag, build, len(files[mw.ZIP]), base64.b64encode(b'z' * 64).decode(),
                                           '1.0', 'Thu, 01 Jan 1970 00:00:00 GMT', alpha=alpha,
                                           release=numbers['release'] if numbers else None))
        assets = {k: dict(size=len(v), sha256=hashlib.sha256(v).hexdigest()) for k, v in files.items()}
        return dict(self.record, tag=tag, build=build, predecessor=parent, assets=assets, runId=str(build)) | (numbers or {}), files

    def test_dispatch_and_recheck(self):
        state = dict(schema=3, stable=dict(build=90, release=89), stableHighWater=90, alphaHighWater=90, pending=None)
        event = self.root/'event'
        with patch.dict(os.environ, GITHUB_ACTIONS='true', GITHUB_REPOSITORY=up.SOURCE, GITHUB_REF='refs/heads/main', GITHUB_REF_PROTECTED='true',
                GITHUB_EVENT_NAME='workflow_dispatch', MAKEWORK_BUILD='91', MAKEWORK_RELEASE='90', MAKEWORK_ATTEMPT='1', GITHUB_SHA='a'*40, GITHUB_EVENT_PATH=str(event), RUNNER_TEMP=str(self.root),
                PREDECESSOR='c'*40, STAGE_SHA256='s', RECEIPT_SHA256='r', XML_SHA256='0'*64), patch.object(up,'api',return_value=None), \
                patch.object(up,'branch_head',return_value='a'*40), patch.object(up,'snapshot',return_value=('c'*40,state,'preview')), patch.object(up,'emit') as emit:
            for pub in (False,'false',True,'true'):
                event.write_text(json.dumps(dict(inputs=dict(publish_release=pub, clean_cache=pub, release_tag='v1'))))
                os.environ['GH_TOKEN'] = 'fixture'
                emit.reset_mock()
                with patch.dict(os.environ, GITHUB_RUN_NUMBER=str(100 + len(str(pub)))):
                    up.main('preflight')
                outputs = dict(c.args for c in emit.call_args_list)
                self.assertEqual(outputs, dict(predecessor='c'*40, build=91, release=90, attempt=1)
                                 if pub in (True,'true') else dict(predecessor='c'*40, build=91))
                if pub in (False, 'false'):
                    with self.assertRaisesRegex(SystemExit, 'invalid QA preview'):
                        up.main('check-numbering')
                    with patch.dict(os.environ, MAKEWORK_RELEASE='', MAKEWORK_ATTEMPT=''):
                        up.main('check-numbering')
                        with patch.dict(os.environ, MAKEWORK_BUILD='92'), self.assertRaisesRegex(SystemExit, 'invalid QA preview'):
                            up.main('check-numbering')
            xml = self.root/'xml'/up.XML
            xml.parent.mkdir()
            xml.write_bytes(b'changed')
            with patch.object(mw,'verify_return') as receipt, patch.object(mw,'output',return_value=b'1'), self.assertRaisesRegex(SystemExit,'XML transfer'):
                up.main('recheck')
            receipt.assert_called_once()
            for bad in [{}, dict(publish_release=False, prerelease=False), dict(publish_release=False, release_tag=1),
                        dict(publish_release=False, promote_alpha=True),
                        *(dict(publish_release=v) for v in (0,1,None,'TRUE',''))]:
                event.write_text(json.dumps(dict(inputs=bad)))
                with self.assertRaisesRegex(SystemExit,'dispatch inputs'): up.main('preflight')
            event.write_text('{"inputs":{"publish_release":true,"publish_release":false}}')
            with self.assertRaisesRegex(SystemExit,'duplicate'): up.main('preflight')
            for override in (dict(publish_release='true'), dict(clean_cache=True), dict(release_tag='v1')):
                inputs = dict(publish_release=False, promote_alpha='v1')
                inputs.update(override)
                event.write_text(json.dumps(dict(inputs=inputs)))
                with self.assertRaisesRegex(SystemExit, 'promotion is separate'):
                    up.main('prepare')
            event.write_text(json.dumps(dict(inputs=dict(publish_release=False, promote_alpha='../bad'))))
            with self.assertRaisesRegex(SystemExit, 'invalid release tag'):
                up.main('prepare')
            event.write_text(json.dumps(dict(inputs=dict(publish_release='false', promote_alpha='v1'))))
            with patch.object(up, 'promote') as promote:
                for key, value in [('GITHUB_REF_PROTECTED', 'false'), ('GITHUB_EVENT_NAME', 'push'), ('GITHUB_REF', 'refs/tags/v1')]:
                    with patch.dict(os.environ, {key: value}), self.assertRaisesRegex(SystemExit, 'workflow context'):
                        up.main('prepare')
                promote.assert_not_called()
                up.main('prepare')
                promote.assert_called_once_with('prepare', 'v1')

    @contextmanager
    def release_inputs(self):
        event = self.root / 'event'
        event.write_text(json.dumps(dict(inputs=dict(publish_release=True, release_tag='v1'))))
        for name in up.FILES:
            path = self.root / ('xml' if name == up.XML else 'return') / name
            path.parent.mkdir(exist_ok=True)
            path.write_bytes(b'x')
        r = dict(self.record, release=89, attempt=2, build=90)
        with patch.dict(os.environ, GITHUB_ACTIONS='true', GITHUB_REPOSITORY=up.SOURCE, GITHUB_REF='refs/heads/main', GITHUB_REF_PROTECTED='true',
                GITHUB_EVENT_NAME='workflow_dispatch', MAKEWORK_BUILD='90', MAKEWORK_RELEASE='89', MAKEWORK_ATTEMPT='2', GITHUB_SHA=r['commit'], GITHUB_EVENT_PATH=str(event), RUNNER_TEMP=str(self.root),
                PREDECESSOR=r['predecessor'], STAGE_SHA256=r['stageSha256'], RECEIPT_SHA256=r['receiptSha256'], XML_SHA256=r['assets'][up.XML]['sha256'],
                GITHUB_RUN_ID=r['runId'], QA_ID=r['qaId'], XML_ID=r['xmlId']), patch.object(mw, 'verify_return'), patch.object(up, 'verify'), \
                patch.object(subprocess, 'check_output', return_value=b'1') as output, patch.object(up,'snapshot') as snapshot:
            yield output, snapshot

    def test_signing_precheck_rejects_competing_promotion_with_same_wire_build(self):
        with self.release_inputs() as (_, snapshot), patch.object(up, 'api', return_value=None), \
                patch.object(up, 'branch_head', return_value=os.environ['GITHUB_SHA']), patch.object(up, 'emit') as emit:
            head = os.environ['PREDECESSOR']
            alpha = dict(self.record, release=89, attempt=1, build=89)
            state = dict(schema=3, stable=dict(build=88), alpha=alpha, pending=None, stableHighWater=88, alphaHighWater=89)
            snapshot.return_value = (head, state, 'preview')
            os.environ['GH_TOKEN'] = 'fixture'
            up.main('preflight')
            self.assertEqual(dict(c.args for c in emit.call_args_list), dict(predecessor=head, release=89, attempt=2, build=90))
            up.main('check-numbering')
            for change in (dict(MAKEWORK_BUILD='91'), dict(MAKEWORK_ATTEMPT='1'), dict(MAKEWORK_RELEASE='')):
                with patch.dict(os.environ, change), self.assertRaises(SystemExit):
                    up.main('check-numbering')

            promoted = up.advancement(up.reservation(state, dict(alpha, promotion=dict(predecessor=head)), head))
            snapshot.return_value = ('f'*40, promoted, 'preview')
            self.assertEqual(up.next_alpha(promoted), dict(release=90, attempt=1, build=90))
            with self.assertRaisesRegex(SystemExit, 'stale signing predecessor'):
                up.main('check-numbering')
            with patch.dict(os.environ, PREDECESSOR='f'*40), self.assertRaisesRegex(SystemExit, 'stale signing numbers'):
                up.main('check-numbering')

    def test_appcast_titles(self):
        feed = up.body('v1', 51, 1, base64.b64encode(bytes(64)).decode(), '1.0', 'Thu, 01 Jan 1970 00:00:00 GMT')
        channel = up.ElementTree.fromstring(feed).find('channel')
        self.assertEqual((channel.findtext('title'), channel.findtext('item/title')), ('minibrain Agent', 'minibrain Agent 1.0 (51)'))

    def test_only_a_single_direct_lowercase_alpha_marker_is_valid(self):
        record, files = self.fixture_release(87, 'a' * 40)
        args = (record['tag'], 87, len(files[mw.ZIP]))
        prefix = files[up.XML].split(b'<!--')[0]
        marker = b'<sparkle:channel>alpha</sparkle:channel>'
        item = up.ElementTree.fromstring(prefix).find('channel/item')
        self.assertEqual(item.findtext('{' + up.SPARKLE + '}version'), '87')
        self.assertEqual(item.find('enclosure').get('url'), f"https://github.com/make-work/agent/releases/download/{record['tag']}/MakeWork-signed.zip")
        with patch.object(mw, 'run'):
            up.verify(files[up.XML], *args, alpha=True)
            with self.assertRaisesRegex(SystemExit, 'default channel'):
                up.verify(files[up.XML], *args)
            for bad in (b'', marker + marker, marker.replace(b'alpha', b'Alpha'), marker.replace(b'alpha', b' alpha '),
                        b'<nested>' + marker + b'</nested>', marker + b'<nested>' + marker + b'</nested>',
                        marker.replace(b'alpha', b'alpha<other/>'), marker.replace(b'channel>', b'channel a="1">', 1)):
                with self.subTest(marker=bad), self.assertRaisesRegex(SystemExit, 'alpha channel'):
                    up.verify(self.framed(prefix.replace(marker, bad)), *args, alpha=True)

    def test_publish_steps(self):
        with self.release_inputs() as (_, snapshot), patch.object(up, 'source') as source, patch.object(up, 'metadata') as metadata:
            with patch.object(up, 'verify') as verify:
                up.main('verify')
                verify.assert_called_once()
                self.assertIs(verify.call_args.kwargs['alpha'], True)
                source.assert_not_called()
                metadata.assert_not_called()
            def invoke(action, mode, head='head'):
                snapshot.return_value = ('head', {'stable': {'tag': 'v86'}}, mode)
                with patch.dict(os.environ, GH_TOKEN='source', MAKEWORK_UPDATES_TOKEN='metadata', EXPECTED_HEAD=head):
                    up.main(action)
            for action in ('inspect', 'reserve', 'release', 'advance'):
                with self.subTest(action=action):
                    target, other = (source, metadata) if action in ('inspect','release') else (metadata, source)
                    source.reset_mock()
                    metadata.reset_mock()
                    if action != 'inspect':
                        with self.assertRaisesRegex(SystemExit, 'publication head'): invoke(action, 'resume', 'stale')
                    if action in ('release','advance'):
                        with self.assertRaisesRegex(SystemExit, 'publication head'): invoke(action, 'new')
                    invoke(action, 'new' if action in ('inspect','reserve') else 'resume')
                    self.assertEqual((up.repo, up.token), (up.SOURCE,'source') if target is source else (up.META,'metadata'))
                    snapshot.assert_called_with(90, self.record['predecessor'], dict(self.record, release=89, attempt=2, build=90))
                    other.assert_not_called()
                    target.assert_called_once()
                    self.assertIs(target.call_args.args[-1], action in ('release','advance'))

    def test_seed_lifetime(self):
        name = 'MAKEWORK_SPARKLE_SEED'
        with self.release_inputs() as (output, snapshot), patch.object(subprocess,'run') as vendor, patch.object(up,'sign') as signer:
            os.environ[name] = 'fixture'
            snapshot.side_effect = OSError()
            with self.assertRaises(OSError): up.main('sign')
            self.assertIn(name, os.environ)
            vendor.assert_not_called()
            snapshot.side_effect = None
            vendor.side_effect = OSError()
            with self.assertRaises(OSError): up.main('sign')
            self.assertIn(name, os.environ)
            signer.assert_not_called()
            vendor.side_effect = None
            up.main('sign')
            for call in output.call_args_list + vendor.call_args_list:
                self.assertNotIn(name, call.kwargs['env'])
            self.assertNotIn(name, os.environ)
            self.assertEqual(signer.call_args.args[0], b'fixture')
            self.assertIs(signer.call_args.kwargs['alpha'], True)

    def test_diagnostics(self):
        error = up.HTTPError('https://user:secret@example.org/repos/foo?token=secret',403,'secret',{'secret':'secret'},None)
        for action, expected in [('sign','signing failed'), ('advance',"HTTPError 403 '/repos/foo'")]:
            with patch.object(up,'main',side_effect=error), self.assertRaises(SystemExit) as stopped:
                up.cli(action)
            self.assertIn(expected, str(stopped.exception))
            self.assertNotIn('secret', str(stopped.exception))
            if action == 'sign': self.assertNotIn('HTTPError', str(stopped.exception))

    @unittest.skipUnless(sys.platform == 'darwin', 'CryptoKit')
    def test_disposable_signatures(self):
        helper = ['xcrun','swift',mw.SCRIPTS/'derive_sparkle_public_key.swift']
        for args, data in [([],b'canary'), (['-','canary'],b''), ([self.root/'canary'],b''), (['-'],b'canary!'),
                           (['-'],b'canaryAA'), (['-'],b'canary'+b'A'*36+b'B='), (['-'],b'canary'+b' '*1024)]:
            p = subprocess.run(helper+args, input=data, capture_output=True)
            self.assertEqual((p.returncode,p.stdout),(1,b''))
            self.assertNotIn(b'canary',p.stderr)
        seed = base64.b64encode(os.urandom(32))
        archive, xml = self.root/mw.ZIP, self.root/'xml'/up.XML
        with zipfile.ZipFile(archive,'w') as z: z.writestr('fixture','abc')
        key = subprocess.check_output(helper+['-'],input=seed).decode().strip()
        args = ('v1',51,archive.stat().st_size,archive,'1.0-rc_1','Thu, 01 Jan 1970 00:00:00 GMT')
        with patch.object(mw,'PUBLIC_KEY',key), patch.object(up,'emit'):
            alpha = self.root/'alpha'/up.XML
            up.sign(seed, archive, alpha, *args[:2], *args[4:], alpha=True)
            signature = up.verify(alpha.read_bytes(), *args, alpha=True)
            with patch.object(subprocess, 'run', wraps=subprocess.run) as calls:
                up.sign(seed, archive, xml, *args[:2], *args[4:], alpha=False, signature=signature)
            vendor = [c.args[0] for c in calls.call_args_list if Path(c.args[0][0]).name == 'sign_update']
            self.assertEqual([cmd[1:] for cmd in vendor], [('--ed-key-file', '-', '--disable-signing-warning', xml)])
            data = xml.read_bytes()
            self.assertEqual(up.verify(data, *args), signature)
            pin = dict(signature=up.split_feed(data)[1], xmlSha256=mw.digest(xml))
            self.assertEqual(up.promoted_feed(alpha.read_bytes(), pin), data)
            up.verify(data,*args[:3])
            historical = self.root/'older'/up.XML
            with patch.object(mw, 'MIN_OS', '13.0'):
                up.sign(seed, archive, historical, *args[:2], *args[4:], alpha=False, signature=signature)
            up.verify(historical.read_bytes(), *args[:3])
            with self.assertRaisesRegex(SystemExit, 'unexpected appcast'):
                up.verify(historical.read_bytes(), *args)
            prefix = data.split(b'<!--')[0]
            for bad in (data+b'x',data+data,data.replace(b'length: ',b'length: 0'),b'x'*up.LIMIT+data):
                with self.assertRaisesRegex(SystemExit,'framing'): up.verify(bad,*args)
            for old, new in [(b'github.com',b'evil.test'),(b'<item>',b'<item/><item>'),(b'<item>',b'<item><sparkle:channel>tip</sparkle:channel>'),
                             (b'<item>',b'<channel/><item>'),(b'<item>',b'<item><channel/>'),
                             (b'<rss',b'<!DOCTYPE rss [<!ENTITY x "x">]><rss'),(b'sparkle:version',b'other'),(b'edSignature',b'other'),
                             (b'>51<',b'>52<'),(b'application/octet-stream',b'text/plain'),(b'="application"',b'="package"'),
                             (b'length="',b'length="0'),(b'<enclosure ',b'<enclosure/><enclosure ')]:
                xml.write_bytes(prefix.replace(old,new))
                subprocess.run([mw.ROOT/'Vendor/Sparkle/bin/sign_update','--ed-key-file','-','--disable-signing-warning',xml],input=seed,capture_output=True,check=True)
                with self.assertRaises(SystemExit): up.verify(xml.read_bytes(),*args[:3])
            with patch.object(mw,'run',lambda *cmd: subprocess.run(cmd,check=True,capture_output=True)):
                with patch.object(mw,'PUBLIC_KEY',base64.b64encode(os.urandom(32)).decode()), self.assertRaises(subprocess.CalledProcessError): up.verify(data,*args)
                with self.assertRaises(subprocess.CalledProcessError): up.verify(data.replace(b'github',b'githux'),*args)
                archive.write_bytes(b'changed')
                with self.assertRaises(subprocess.CalledProcessError): up.verify(data,*args)

    @contextmanager
    def metadata_repo(self, *, bridge=True):
        run, record = subprocess.check_output, self.record
        def git(*args):
            return run(['git','-c','core.hooksPath=/dev/null','-c','user.name=fixture','-c','user.email=test@example.invalid',*args],cwd=self.root).decode().strip()
        def local(cmd, **kw):
            return run([self.root.as_uri() if str(a).startswith('https://') else a for a in cmd],stderr=subprocess.DEVNULL,**kw)
        git('init','-q','-b','minibrain-agent')
        git('config','--local','uploadpack.allowFilter','true')
        state = dict(schema=1,highWater=44,stable=None,pending=None)
        def save():
            (self.root/'state.json').write_text(json.dumps(state))
            git('add','.')
            git('commit','-qm','metadata')
            return git('rev-parse','HEAD')
        genesis = save()
        # The anchor is the last release `main` serves. Builds after it exist only on the new branch.
        feed = self.root / up.STABLE
        def legacy(build, parent):
            release, files = self.fixture_release(build, parent, alpha=False)
            if build < 80:
                release['assets']['MakeWork-Agent-arm64.dmg'] = release['assets'].pop(mw.DMG)
            state.update(highWater=build, pending=release)
            save()
            state.update(stable=release, pending=None)
            feed.write_bytes(files[up.XML])
            return save()
        feed.parent.mkdir()
        self.anchor = legacy(67, genesis)
        anchor_hash = mw.digest(feed)
        git('branch', 'main', self.anchor)
        start = record['predecessor'] = legacy(86, self.anchor) if bridge else self.anchor
        self.git = git
        # Replay real local git, framing, signed fields and history; only the external signature verifier is stubbed.
        with patch.object(subprocess, 'check_output', local), patch.object(mw, 'run'), \
                patch.multiple(up, GENESIS=genesis, ANCHOR=self.anchor, ANCHOR_XML_SHA256=anchor_hash):
            yield start, state, save

    def test_historical_dmg_replays_while_new_releases_require_current_dmg(self):
        historical = dict(self.record, assets={k: dict(size=1, sha256=hashlib.sha256(b'x').hexdigest()) for k in up.HISTORICAL_FILES})
        up.validate(historical, allow_historical=True)
        with self.assertRaisesRegex(SystemExit, 'release record'):
            up.validate(historical)
        up.validate(self.record)
        with self.metadata_repo():
            _, state, mode = up.snapshot(87)
            self.assertEqual((mode, state['stableHighWater'], state['alphaHighWater'], state['alpha']), ('new', 86, 86, None))
            with self.assertRaisesRegex(SystemExit, 'stale build'):
                up.snapshot(86)

    def test_alpha_requires_the_completed_stable_bridge(self):
        with self.metadata_repo(bridge=False) as (head, state, save):
            with self.assertRaisesRegex(SystemExit, 'completed B86'):
                up.snapshot(87)
            state.update(highWater=86, pending=dict(self.record, build=86, predecessor=head))
            save()
            with self.assertRaisesRegex(SystemExit, 'completed B86'):
                up.snapshot(87)
            state.update(pending=None)
            save()
            with self.assertRaisesRegex(SystemExit, 'completed B86'):
                up.snapshot(87)

    def test_lowered_floor_cannot_be_reused(self):
        with self.metadata_repo() as (_, state, save):
            state.update(highWater=90, pending=dict(self.record, build=90))
            save()
            state.update(highWater=45, pending=None)
            lowered = save()
            with self.assertRaisesRegex(SystemExit, 'highWater decreased'):
                up.snapshot(91)
            state.update(highWater=87, pending=dict(self.record, build=87, predecessor=lowered))
            save()
            state.update(pending=None)
            save()
            with self.assertRaisesRegex(SystemExit, 'highWater decreased'):
                up.snapshot(91)

    def test_numbered_metadata_rejects_malformed_slots(self):
        tree = b'100644 blob ' + b'a' * 40 + b'\tstate.json\0'
        state = dict(schema=3, stableHighWater=88, alphaHighWater=89, stable=None, alpha=None, pending=None)
        for slot in ('stable', 'alpha', 'pending'):
            for malformed in (42, [], {}, {'build': '89'}):
                with self.subTest(slot=slot, record=malformed), patch.object(up, 'read_blob',
                        return_value=json.dumps({**state, slot: malformed})), self.assertRaisesRegex(SystemExit, 'release record'):
                    up.read_state(lambda *args: tree, 'head')

    def test_invalid_history(self):
        with self.metadata_repo() as (start, state, save):
            state.update(highWater=87, pending=dict(self.record, predecessor='f'*40))
            save()
            state.update(pending=None)
            save()
            with self.assertRaisesRegex(SystemExit, 'invalid reservation'):
                up.snapshot(88)
            with patch.object(up, 'read_blob', return_value=b'{"schema":1,"schema":1}'):
                with self.assertRaisesRegex(SystemExit, 'duplicate JSON keys'): up.snapshot(88)
            with patch.object(up, 'read_blob', return_value=json.dumps(state)):
                with self.assertRaisesRegex(SystemExit, 'metadata genesis'): up.snapshot(88)
            with patch.object(up, 'read_state', return_value=(dict(schema=1, highWater=44, stable=None, pending=None), None)):
                with self.assertRaisesRegex(SystemExit, 'nonlinear'):
                    up.history(lambda *args: f'head {start} other'.encode(), 'head')
        for label, mutate, error in [
            ('abandonment raises highWater', lambda s, f: s.update(highWater=9999, pending=None), 'invalid abandonment'),
            ('advancement raises highWater', lambda s, f: (f.write_bytes(b'x'), s.update(highWater=88, stable=s['pending'], pending=None)), 'invalid advancement'),
            ('advancement xml hash mismatch', lambda s, f: (f.write_bytes(b'y'), s.update(stable=s['pending'], pending=None)), 'release feed'),
            ('schema 1 cannot serve alpha', lambda s, f: ((self.root/up.ALPHA).parent.mkdir(), (self.root/up.ALPHA).write_bytes(b'x')), 'state schema'),
        ]:
            with self.subTest(case=label), tempfile.TemporaryDirectory() as sub_tmp:
                saved_root = self.root
                self.root = Path(sub_tmp)
                try:
                    with self.metadata_repo() as (_, state, save):
                        state.update(highWater=87, pending=self.record)
                        save()
                        mutate(state, self.root / up.STABLE)
                        save()
                        with self.assertRaisesRegex(SystemExit, error):
                            up.snapshot(89)
                finally:
                    self.root = saved_root

    def test_reservation_history(self):
        record, feed = self.record, self.root/up.ALPHA
        with self.metadata_repo() as (start, state, save):
            head, initial, _ = up.snapshot(87)
            self.assertEqual(head, start)
            state.clear()
            state.update(initial)
            with patch.object(up,'GENESIS','0'*40), self.assertRaises(subprocess.CalledProcessError): up.snapshot(87)
            with self.assertRaises(SystemExit): up.snapshot(87,'f'*40)
            with patch.object(up,'api',return_value=dict(full_name=up.META,id=123)), self.assertRaises(SystemExit): up.metadata(start,state,'new',record,feed,False)
            with patch.multiple(up,token='expired',repo=up.META,create=True), patch.object(up.http,'open',side_effect=up.HTTPError('',403,'denied',{},None)), self.assertRaises(up.HTTPError):
                up.metadata(start,state,'new',record,feed,False)
            replies = [dict(full_name=up.META,id=1504312782),dict(object=dict(sha=start)),dict(tree=dict(sha='base')),dict(sha='tree'),dict(sha='child'),OSError()]
            with patch.object(up,'api',side_effect=replies) as api, self.assertRaises(OSError): up.metadata(start,state,'new',record,feed,False)
            self.assertEqual(api.call_args.args,('/git/refs/heads/minibrain-agent','PATCH',dict(sha='child',force=False)))
            # Lost response: apply exactly the state sent to the server and resume only that reservation.
            tree = api.call_args_list[3].args[2]['tree']
            self.assertEqual([item['path'] for item in tree], ['state.json'])
            state.update(json.loads(tree[0]['content']))
            self.assertEqual((state['alphaHighWater'], state['stableHighWater']), (87, 86))
            save()
            self.assertEqual(up.snapshot(87,start,record)[2],'resume')
            with self.assertRaises(SystemExit): up.snapshot(87,start,dict(record,qaId='4'))
            with self.assertRaisesRegex(SystemExit, 'foreign reservation'): up.snapshot(88)
            state.update(pending=None)
            parent = save()
            self.assertEqual(up.snapshot(88)[2],'new')
            for n in (45,67,86,87):
                with self.assertRaises(SystemExit): up.snapshot(n)
            record, files = self.fixture_release(88, parent)
            state.update(alphaHighWater=88, pending=record)
            reservation = save()
            reserved = state.copy()
            feed.parent.mkdir()
            feed.write_bytes(files[up.XML])
            state.update(alpha=record, pending=None)
            done = state.copy()
            head = save()
            calls = [replies[0], dict(object=dict(sha=reservation)), replies[2], replies[3], dict(sha=head), {}, dict(object=dict(sha=head))]
            with patch.object(up,'api',side_effect=calls) as api, patch.object(up.http,'open',return_value=feed.open('rb')) as raw:
                up.metadata(reservation, reserved, 'resume', record, feed, True)
                tree, commit, ref = [c.args for c in api.call_args_list[3:6]]
                self.assertEqual(tree[:2], ('/git/trees','POST'))
                self.assertEqual(tree[2]['base_tree'], 'base')
                self.assertEqual({f['path']:f['content'] for f in tree[2]['tree']}, {up.ALPHA:files[up.XML].decode(), 'state.json':json.dumps(done, sort_keys=True)+'\n'})
                self.assertEqual(commit, ('/git/commits','POST',dict(message='Release ' + record['tag'], tree='tree', parents=[reservation])))
                self.assertEqual(ref, ('/git/refs/heads/minibrain-agent','PATCH',dict(sha=head,force=False)))
                raw.assert_called_once_with(up.ALPHA_FEED, timeout=30)
            head, done, mode = up.snapshot(88,parent,record)
            self.assertEqual(mode,'completed')
            with patch.object(up,'api',side_effect=[replies[0],dict(object=dict(sha=head))]) as api, patch.object(up.http,'open',return_value=feed.open('rb')):
                up.metadata(head,done,mode,record,feed,True)
                self.assertEqual([call.args for call in api.call_args_list], [(),('/git/ref/heads/minibrain-agent',)])
            feed.unlink()
            state.update(alpha=None)
            save()
            with self.assertRaisesRegex(SystemExit,'invalid reservation'): up.snapshot(89)

    def test_channel_replay_rejects_cross_feed_writes_and_forged_provenance(self):
        stable, _ = self.fixture_release(86, 'a'*40, alpha=False)
        alpha, files = self.fixture_release(87, 'b'*40)
        state = dict(schema=2, stable=stable, alpha=alpha, pending=None, alphaHighWater=87, stableHighWater=86)
        feeds = {up.STABLE: 'old', up.ALPHA: 'candidate'}
        parent = 'c'*40
        later, _ = self.fixture_release(88, parent)
        pending = up.reservation(state, later, parent)
        with patch.object(up, 'read_blob', return_value=files[up.XML]), self.assertRaisesRegex(SystemExit, 'changed stable'):
            up.replay_channels(None, parent, pending, feeds, up.advancement(pending), {up.STABLE: 'changed', up.ALPHA: 'next'})
        with self.assertRaisesRegex(SystemExit, 'invalid abandonment'):
            up.replay_channels(None, parent, pending, feeds, state, feeds)  # cannot lower a burnt floor
        pin = dict(predecessor=parent, xmlSha256='0'*64, signature=base64.b64encode(b'f'*64).decode())
        promotion = dict(alpha, promotion=pin)
        with self.assertRaisesRegex(SystemExit, 'invalid promotion'):
            up.reservation(dict(pending, pending=None), promotion, parent)  # newer alpha reservation was abandoned
        with self.assertRaisesRegex(SystemExit, 'invalid promotion'):
            up.reservation(state, dict(promotion, qaId='999'), parent)
        reserved = up.reservation(state, promotion, parent)
        with patch.object(up, 'read_blob', return_value=files[up.XML]):
            with self.assertRaisesRegex(SystemExit, 'promotion feed mismatch'):
                up.replay_channels(None, parent, state, feeds, reserved, feeds)
            with self.assertRaisesRegex(SystemExit, 'promotion feeds'):
                up.replay_channels(None, parent, reserved, feeds, up.advancement(reserved), feeds)

    def test_alpha_numbering_is_derived_and_abandonment_preserves_floors(self):
        parent = 'c' * 40
        alpha = dict(self.record, build=88)
        state = dict(schema=2, stable=dict(alpha, promotion={}), alpha=alpha, pending=None,
                     stableHighWater=88, alphaHighWater=88)
        first = dict(self.record, release=89, attempt=1, build=89)
        for changes in (dict(release=90), dict(attempt=2), dict(build=90), dict(build=88)):
            with self.assertRaises(SystemExit):
                up.reservation(state, dict(first, **changes), parent)
        for changes in (dict(attempt=True), dict(release='89'), dict(attempt=1.0), dict(extra=1)):
            with self.assertRaises(SystemExit):
                up.validate(dict(first, **changes), numbered=True)
        for changes in (dict(alpha=None), dict(alphaHighWater=89), dict(stable=alpha), dict(pending=first)):
            with self.assertRaises(SystemExit):
                up.next_alpha(dict(state, **changes))
        pending = up.reservation(state, first, parent)
        abandoned = dict(pending, pending=None)
        self.assertEqual(up.next_alpha(abandoned), dict(build=90, release=89, attempt=2))
        with self.assertRaises(SystemExit):
            up.reservation(abandoned, first, parent)
        promoted = up.reservation(up.advancement(pending), dict(first, promotion=dict(predecessor=parent)), parent)
        self.assertEqual(up.next_alpha(dict(promoted, pending=None)), dict(build=90, release=89, attempt=2))
        self.assertEqual(up.next_alpha(dict(abandoned, alphaHighWater=97)), dict(build=98, release=89, attempt=10))
        with self.assertRaisesRegex(SystemExit, 'capacity'):
            up.next_alpha(dict(abandoned, alphaHighWater=9999))

    def test_two_alphas_promote_exact_release_after_lost_patch_response_then_next_alpha(self):
        with self.metadata_repo() as (head, state, save), tempfile.TemporaryDirectory() as work:
            stable, alpha = self.root/up.STABLE, self.root/up.ALPHA
            original = stable.read_bytes()
            def add_alpha(build):
                nonlocal head
                numbers = up.next_alpha(state) if build > 88 else None
                record, files = self.fixture_release(build, head, numbers=numbers)
                pending = up.reservation(up.channels(state), record, head)
                state.clear()
                state.update(pending)
                save()
                state.update(alpha=record, pending=None)
                alpha.parent.mkdir(exist_ok=True)
                alpha.write_bytes(files[up.XML])
                head = save()
                return record, files

            add_alpha(87)
            legacy, files = add_alpha(88)
            original = self.framed(up.split_feed(files[up.XML])[0].replace(up.CHANNEL.encode(), b''))
            pin = dict(predecessor=head, signature=up.split_feed(original)[1], xmlSha256=hashlib.sha256(original).hexdigest())
            state.update(up.reservation(state, dict(legacy, promotion=pin), head))
            save()
            state.update(up.advancement(state))
            stable.write_bytes(original)
            alpha.write_bytes(original)
            head = save()
            self.assertEqual(up.next_alpha(up.snapshot()[1]), dict(build=89, release=89, attempt=1))
            with self.assertRaisesRegex(SystemExit, 'stale alpha numbering'):
                up.snapshot(89, head, numbers=dict(build=89, release=90, attempt=1))
            first, _ = add_alpha(89)
            with self.assertRaisesRegex(SystemExit, 'stale build or predecessor'):
                up.snapshot(90, first['predecessor'], numbers=dict(build=90, release=89, attempt=2))
            self.assertEqual((state['schema'], state['stable']['build'], first['tag']), (3, 88, 'v1.0-b89.1-aaaaaaaa'))
            record, files = add_alpha(90)
            tag = record['tag']
            self.assertEqual(tag, 'v1.0-b89.2-aaaaaaaa')
            self.assertIn(b'<title>minibrain Agent 89 (build 90)</title>', files[up.XML])
            self.assertIn(b'<sparkle:version>90</sparkle:version>', files[up.XML])
            self.assertEqual(up.snapshot(90, record['predecessor'], record)[2], 'completed')
            with self.assertRaisesRegex(SystemExit, 'high-water alpha'):
                up.snapshot(promote=first['tag'])
            with self.assertRaisesRegex(SystemExit, 'high-water alpha'):
                up.snapshot(promote=tag.upper())
            self.assertEqual((stable.read_bytes(), alpha.read_bytes()), (original, files[up.XML]))
            self.assertEqual((state['stableHighWater'], state['alphaHighWater']), (88, 90))
            old_latest = dict(id=86, tag_name=state['stable']['tag'], prerelease=False, draft=False, immutable=True)
            release = dict(id=88, tag_name=tag, name='minibrain Agent 89-alpha.2', body='Human-edited notes',
                           prerelease=True, draft=False, immutable=True, assets=[
                               dict(name=k, state='uploaded', size=v['size'], digest='sha256:' + v['sha256'])
                               for k, v in record['assets'].items()])
            main = dict(sha=record['commit'])
            target = dict(type='commit', sha=record['commit'])
            source = {'/git/ref/heads/main': dict(object=main), '/git/ref/heads/' + tag: None,
                      '/git/ref/tags/' + tag: dict(object=target), '/releases/tags/' + tag: release, '/releases/latest': old_latest}
            trees, patches = [], []
            def api(path='', method='GET', data=None, **kwargs):
                nonlocal head
                if up.repo == up.SOURCE:
                    self.assertEqual(up.token, 'source')
                    if method == 'GET':
                        return source[path]
                    self.assertEqual((method, path), ('PATCH', '/releases/88'))
                    self.assertEqual(data, dict(prerelease=False, make_latest='true', name='minibrain Agent 89'))
                    patches.append(data)
                    release.update(data)
                    source['/releases/latest'] = release
                    raise OSError('lost PATCH response')
                self.assertEqual((up.repo, up.token), (up.META, 'metadata'))
                if method == 'GET':
                    return {'': dict(full_name=up.META, id=1504312782), '/git/ref/heads/minibrain-agent': dict(object=dict(sha=head)),
                            '/git/commits/' + head: dict(tree=dict(sha='base'))}[path]
                if (method, path) == ('POST', '/git/trees'):
                    self.assertEqual(data['base_tree'], 'base')
                    trees.append({f['path']: f['content'] for f in data['tree']})
                    return dict(sha='tree')
                if (method, path) == ('POST', '/git/commits'):
                    self.assertEqual((data['parents'], data['tree']), ([head], 'tree'))
                    state.clear()
                    state.update(json.loads(trees[-1]['state.json']))
                    for name in (up.ALPHA, up.STABLE):
                        if name in trees[-1]:
                            (self.root/name).write_bytes(trees[-1][name].encode())
                    head = save()
                    return dict(sha=head)
                self.assertEqual((method, path, data), ('PATCH', '/git/refs/heads/minibrain-agent', dict(sha=head, force=False)))

            def fetch(url, timeout):
                if url in (mw.FEED, up.ALPHA_FEED):
                    return io.BytesIO((stable if url == mw.FEED else alpha).read_bytes())
                self.assertTrue(url.startswith(up.DOWNLOAD + tag + '/'))
                return io.BytesIO(files[url.rsplit('/', 1)[1]])

            # Run the real signer dispatch, substituting only its private subprocess calls.
            sign = up.sign
            def signer(*args, **kwargs):
                def private(cmd, **opts):
                    self.assertEqual(opts['input'], b'fixture')
                    if cmd[0] == 'xcrun':
                        return subprocess.CompletedProcess(cmd, 0, mw.PUBLIC_KEY.encode())
                    self.assertEqual(cmd[1:-1], ('--ed-key-file', '-', '--disable-signing-warning'))
                    self.assertEqual(cmd[-1].name, up.XML)
                    cmd[-1].write_bytes(self.framed(cmd[-1].read_bytes()))
                    return subprocess.CompletedProcess(cmd, 0, b'')
                with patch.object(subprocess, 'run', private):
                    sign(*args, **kwargs)

            event = Path(work)/'event'
            event.write_text(json.dumps(dict(inputs=dict(publish_release='false', promote_alpha=tag))))
            def invoke(job, action, **extra):
                runner = Path(work)/job
                runner.mkdir(exist_ok=True)
                env = dict(PATH=os.environ['PATH'], HOME=work, RUNNER_TEMP=str(runner), GITHUB_ACTIONS='true', GITHUB_REPOSITORY=up.SOURCE,
                           GITHUB_REF='refs/heads/main', GITHUB_REF_PROTECTED='true', GITHUB_EVENT_NAME='workflow_dispatch',
                           GITHUB_SHA=record['commit'], GITHUB_RUN_NUMBER='45', GITHUB_EVENT_PATH=str(event))
                if action in ('prepare', 'inspect', 'release'):
                    env['GH_TOKEN'] = 'source'
                elif action == 'sign':
                    env['MAKEWORK_SPARKLE_SEED'] = 'fixture'
                else:
                    env['MAKEWORK_UPDATES_TOKEN'] = 'metadata'
                outputs = {}
                with patch.dict(os.environ, {**env, **extra}, clear=True), patch.object(up, 'emit', side_effect=outputs.__setitem__):
                    up.main(action)
                return outputs

            def publish(job, signed):
                xml = Path(work)/job/'xml'/up.XML
                xml.parent.mkdir(parents=True)
                xml.write_bytes(signed)
                env = dict(PREDECESSOR=parent, XML_SHA256=digest)
                env['EXPECTED_HEAD'] = invoke(job, 'inspect', **env)['head']
                env['EXPECTED_HEAD'] = invoke(job, 'reserve', **env)['head']
                invoke(job, 'release', **env)
                return invoke(job, 'advance', **env)

            with patch.object(up, 'api', api), patch.object(up.http, 'open', fetch), patch.object(up, 'sign', side_effect=signer) as signed, \
                    patch.object(mw, 'reviewed'), patch.object(mw, 'output', return_value=b'0'), patch.object(mw, 'marketing', return_value='1.0'), \
                    patch.object(mw, 'build_number', side_effect=AssertionError('must reuse B90')), \
                    patch.object(mw, 'verify_return', side_effect=AssertionError('must not require QA artifact')):
                with self.assertRaisesRegex(SystemExit, 'approved candidate SHA'):
                    invoke('bad', 'prepare', GITHUB_SHA='c'*40)
                for obj, bad, reason in [(main, dict(sha='b'*40), 'main moved'), (target, dict(sha='b'*40), 'tag target'),
                                         (release, dict(immutable=False), 'asset inventory'), (release['assets'][0], dict(digest=None), 'asset mismatch'),
                                         (release, dict(prerelease=False), 'promotion status')]:
                    with patch.dict(obj, bad), self.assertRaisesRegex(SystemExit, reason):
                        invoke('bad', 'prepare')
                with patch.dict(files, {mw.DMG: b'bad'}), self.assertRaisesRegex(SystemExit, 'public asset'):
                    invoke('tampered', 'prepare')
                parent = invoke('signer', 'prepare')['predecessor']
                self.assertEqual(parent, head)
                local = Path(work)/'signer'/'alpha'/mw.ZIP
                local.write_bytes(b'changed')
                with self.assertRaisesRegex(SystemExit, 'public file changed'):
                    invoke('signer', 'sign', PREDECESSOR=parent)
                signed.assert_not_called()
                local.write_bytes(files[mw.ZIP])
                digest = invoke('signer', 'sign', PREDECESSOR=parent)['digest']
                xml = (Path(work)/'signer'/'xml'/up.XML).read_bytes()
                self.assertEqual(up.split_feed(xml)[0], up.split_feed(files[up.XML])[0].replace(b'<sparkle:channel>alpha</sparkle:channel>\n', b''))
                with self.assertRaisesRegex(SystemExit, 'XML transfer'):
                    publish('wrong-xml', files[up.XML])
                self.assertEqual((patches, trees), ([], []))
                with self.assertRaisesRegex(OSError, 'lost PATCH'):
                    publish('publisher', xml)
                self.assertEqual((stable.read_bytes(), alpha.read_bytes()), (original, files[up.XML]))
                self.assertEqual((state['stableHighWater'], state['alphaHighWater']), (90, 90))
                self.assertEqual(state['pending']['assets'], record['assets'])
                with self.assertRaisesRegex(SystemExit, 'foreign reservation'):
                    up.snapshot(90)
                main['sha'] = 'f' * 40
                with patch.dict(source, {'/releases/latest': old_latest}), self.assertRaisesRegex(SystemExit, 'Latest release'):
                    invoke('not-latest', 'prepare')
                for retry in ('resume', 'completed'):
                    self.assertEqual(invoke(retry, 'prepare'), dict(predecessor=parent, digest=digest))
                    recovered = (Path(work)/retry/'xml'/up.XML).read_bytes()
                    self.assertEqual(recovered, xml)
                    self.assertEqual(publish(retry + '-publisher', recovered), dict(dmg_sha256=record['assets'][mw.DMG]['sha256']))
                    self.assertEqual((len(patches), len(trees)), (1, 2))
                signed.assert_called_once()
                self.assertEqual(release['body'], 'Human-edited notes')
                self.assertEqual([set(tree) for tree in trees], [{'state.json'}, {'state.json', up.STABLE, up.ALPHA}])
                self.assertEqual((stable.read_bytes(), alpha.read_bytes()), (xml, xml))
                self.assertIsNone(state['pending'])
                self.assertEqual(state['stable'], dict(record, promotion=state['stable']['promotion']))
                self.assertEqual(up.snapshot(record=state['stable'])[2], 'completed')
                self.assertEqual(mw.digest(Path(work)/'resume'/'alpha'/up.XML), record['assets'][up.XML]['sha256'])
                self.assertEqual(up.next_alpha(state), dict(release=90, attempt=1, build=91))
                next_record, later = add_alpha(91)
                self.assertEqual(next_record['tag'], 'v1.0-b90.1-aaaaaaaa')
                _, current, mode = up.snapshot(promote=next_record['tag'])
                self.assertEqual((mode, current['alphaHighWater'], current['stableHighWater']), ('new', 91, 90))
                self.assertEqual((stable.read_bytes(), alpha.read_bytes()), (xml, later[up.XML]))
                with self.assertRaisesRegex(SystemExit, 'high-water alpha'):
                    up.snapshot(promote=tag)

    def test_anchor_is_the_last_release_that_shared_an_identity(self):
        self.assertEqual((up.ANCHOR, up.ANCHOR_BUILD, up.ANCHOR_XML_SHA256), (
            '23751510c69178c946a8550e730da09e8ac0b6e6', 67, 'cdc6ed6c81283db6483011c647ab8d859f10aa04591bea4e2fb1e7d3700d3afe'))
        self.assertEqual((up.SOURCE_BRANCH, up.META_BRANCH, up.FROZEN_BRANCH), ('main', 'minibrain-agent', 'main'))
        self.assertEqual(mw.FEED, 'https://raw.githubusercontent.com/make-work/agent-updates/minibrain-agent/stable/appcast.xml')
        self.assertEqual(up.ALPHA_FEED, 'https://raw.githubusercontent.com/make-work/agent-updates/minibrain-agent/alpha/appcast.xml')
        channel = (mw.ROOT / 'Sources/RepoPrompt/App/Sparkle/UpdateChannel.swift').read_text()
        self.assertIn(f'lastSharedIdentityBuild = {up.ANCHOR_BUILD}\n', channel)
        alpha_literal = f'"{up.ALPHA_FEED}"'
        self.assertEqual(channel.count(alpha_literal), 1)
        self.assertNotIn('agent-updates/', channel.replace(alpha_literal, '', 1), 'UpdateChannel.swift')
        for path in ('Scripts/release.sh', 'AppBundle/Info.plist.template'):
            self.assertNotIn('agent-updates/', (mw.ROOT / path).read_text(), path)

    def test_missing_metadata_branch_never_falls_back(self):
        with self.metadata_repo() as (start, state, save), patch.object(up, 'api') as api, patch.object(up.http, 'open') as network:
            self.git('checkout', '-q', 'main')
            self.git('branch', '-q', '-D', 'minibrain-agent')
            for arguments in ((87,), (87, start), (87, start, self.record)):
                with self.assertRaises(subprocess.CalledProcessError):
                    up.snapshot(*arguments)
            event = self.root / 'event'
            event.write_text(json.dumps(dict(inputs=dict(publish_release=True))))
            with patch.dict(os.environ, GITHUB_ACTIONS='true', GITHUB_REPOSITORY=up.SOURCE, GITHUB_REF='refs/heads/main', GITHUB_REF_PROTECTED='true',
                            GITHUB_EVENT_NAME='workflow_dispatch', GITHUB_RUN_NUMBER='43', GITHUB_SHA='a'*40, GITHUB_EVENT_PATH=str(event), GH_TOKEN='fixture'), \
                    patch.object(up, 'branch_head', return_value='a'*40), patch.object(up, 'emit') as emit, self.assertRaises(subprocess.CalledProcessError):
                api.return_value = None
                up.main('preflight')
            emit.assert_not_called()
            network.assert_not_called()
            self.assertFalse([call for call in api.call_args_list if len(call.args) > 1])

    def test_metadata_must_descend_from_the_anchor_and_leave_main_alone(self):
        with self.metadata_repo() as (start, state, save):
            self.assertEqual(up.snapshot(87)[0], start)
            for build in (45, 67, 86):
                with self.assertRaisesRegex(SystemExit, 'stale build'):
                    up.snapshot(build)
            for wrong in (dict(ANCHOR_BUILD=49), dict(ANCHOR_XML_SHA256='0'*64)):
                with self.subTest(wrong=wrong), patch.multiple(up, **wrong), self.assertRaisesRegex(SystemExit, 'anchor release'):
                    up.snapshot(87)
            parent = self.git('rev-parse', self.anchor + '^')
            self.git('update-ref', 'refs/heads/minibrain-agent', parent)
            with self.assertRaisesRegex(SystemExit, 'without the anchor'):
                up.snapshot(87)
            self.git('update-ref', 'refs/heads/minibrain-agent', start)
            for moved in (parent, None):
                if moved is None:
                    reserved = up.reservation(up.channels(state), self.record, start)
                    state.clear()
                    state.update(reserved)
                    moved = save()
                self.git('update-ref', 'refs/heads/main', moved)
                with self.subTest(main=moved), self.assertRaisesRegex(SystemExit, 'frozen metadata branch moved'):
                    up.snapshot(87, start, self.record)
            self.git('update-ref', 'refs/heads/main', self.anchor)
            self.assertEqual(up.snapshot(87, start, self.record)[2], 'resume')

    def test_source_and_metadata_heads_are_never_confused(self):
        record, paths = self.record, {name: self.root/name for name in up.FILES}
        def api(path='', *args, **kwargs):
            if path == '/releases/latest': return dict(tag_name='v86', draft=False, prerelease=False, immutable=True)
            if path == '/git/ref/heads/main': return dict(object=dict(sha='f'*40))
            if path.startswith('/git/ref/'): return None
            return [] if '?per_page' in path else dict(full_name=up.META, id=1504312782)
        with patch.object(up, 'api', side_effect=api) as calls:
            with self.assertRaisesRegex(SystemExit, 'source main moved'):
                up.source('head', 'new', record, paths, False, stable_tag='v86')
            self.assertNotIn('/git/ref/heads/minibrain-agent', [call.args[0] for call in calls.call_args_list])
            calls.reset_mock()
            with self.assertRaises(TypeError):  # The new branch is absent and `main` is not consulted for it.
                up.metadata('f'*40, {}, 'new', record, paths[up.XML], False)
            self.assertEqual([call.args for call in calls.call_args_list], [(), ('/git/ref/heads/minibrain-agent',)])

    def test_release_recovery(self):
        record, paths, drafts, writes = self.record, {n:self.root/n for n in up.FILES}, [], []
        tag = dict(object=dict(type='commit',sha=record['commit']))
        for path in paths.values(): path.write_bytes(b'x')
        def api(path, method='GET', data=None, **kwargs):
            nonlocal tag
            if method != 'GET': writes.append(path)
            if path == '/releases/latest': return dict(tag_name='v86', draft=False, prerelease=False, immutable=True)
            if path.startswith('/git/ref/heads/'): return None
            if path.startswith('/git/ref/tags/'): return tag
            if path == '/git/refs':
                self.assertEqual((method, data), ('POST', dict(ref='refs/tags/v1', sha=record['commit'])))
                tag = dict(object=dict(type='commit',sha=data['sha']))
                return tag
            if '?per_page' in path: return [dict(tag_name='old',body='')]*100 if path.endswith('=1') else drafts
            if path == '/releases':
                self.assertIs(data['prerelease'], True)
                self.assertEqual(data['make_latest'], 'false')
                drafts.append(dict(data,id=1,assets=[],immutable=False))
            if '?name=' in path:
                if len(drafts[0]['assets']) == 1 and interrupt: raise OSError()
                drafts[0]['assets'].append(dict(name=data.name,size=1,digest='sha256:'+mw.digest(data),state='uploaded'))
            if method == 'PATCH':
                self.assertEqual(data, dict(draft=False, prerelease=True, make_latest='false'))
                drafts[0].update(data,immutable=True)
            return drafts[0]
        publish = lambda mode: up.source('head',mode,record,paths,True,stable_tag='v86')
        with patch.object(up,'api',api), patch.object(up,'branch_head',return_value=record['commit']), patch.object(up,'snapshot',return_value=('head',)), patch.object(up,'download') as get:
            with patch.object(up,'branch_head',return_value='stale'), self.assertRaises(SystemExit): publish('resume')
            interrupt = True
            with self.assertRaises(OSError): publish('resume')
            interrupt, draft = False, drafts[0]
            self.assertEqual(draft['name'], 'minibrain Agent 87-alpha')
            drafts.append(draft)
            with self.assertRaises(SystemExit): publish('resume')
            drafts.pop()
            for wrong in (dict(body='foreign'), dict(prerelease=False), dict(name='other'), dict(tag_name='foreign')):
                with patch.dict(draft, wrong), self.assertRaises(SystemExit): publish('resume')
            for bad in [dict(state='starter'),dict(digest=None),dict(size=2),dict(name='receipt.json')]:
                with patch.dict(draft['assets'][0],bad), self.assertRaises(SystemExit): publish('resume')
            publish('resume')
            self.assertEqual((len(writes), len(draft['assets'])), (8,5))
            writes.clear()
            draft['body'] = 'Edited public notes'
            for mode in ('resume','completed'): publish(mode)
            self.assertEqual((writes,get.call_count,draft['prerelease']),([],15,True))
            for moved in (True, False):
                tag = None
                drafts.clear()
                writes.clear()
                if moved:
                    with patch.object(up,'snapshot',return_value=('other',)), self.assertRaisesRegex(SystemExit,'reservation changed'):
                        publish('resume')
                    self.assertTrue(drafts[0]['draft'])
                else:
                    publish('resume')
                    self.assertFalse(drafts[0]['draft'])
                expected = ['/git/refs', '/releases'] + ['/releases/1/assets?name=' + n for n in sorted(paths)]
                self.assertEqual(writes, expected if moved else expected + ['/releases/1'])

class NotaryTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.uuid = str(uuid.uuid4())
        self.events = self.root / 'events'
        for tool, path in [('rm', '/bin/rm'), ('mktemp', '/usr/bin/mktemp')]:
            (self.root / tool).symlink_to(path)
        # Only JSON parsing reaches Python. Submission, key decoding and finish are fixtures.
        stubs = {
            'base64': 'echo decode >> "$RUNNER_TEMP/events"; printf fixture',
            'ditto': ':',
            'python3': '''if [[ $2 == Scripts/makework_artifact.py ]]; then
    [[ $3 == finish || $3 == finish-dmg ]] || exit 70
    if compgen -G "$RUNNER_TEMP/makework.*/key.p8" >/dev/null; then exit 77; fi
    echo "$3" >> "$RUNNER_TEMP/events"
    exit 0
fi
exec "$INTERPRETER" "$@"''',
            'xcrun': '''[[ $1 == notarytool && -z ${NOTARYTOOL_PRIVATE_KEY_BASE64:-} ]] || exit 71
[[ $* == *"--key-id synthetic --issuer synthetic"* ]] || exit 72
[[ -z ${NOTARYTOOL_KEY_ID:-} && -z ${NOTARYTOOL_ISSUER_ID:-} ]] || exit 78
compgen -G "$RUNNER_TEMP/makework.*/key.p8" >/dev/null || exit 79
case "$2" in
    info|log) [[ $3 == "$EXPECTED_ID" ]] || exit 73 ;;
    submit) [[ $* == *"--wait --timeout 90m"* ]] || exit 74
        if [[ $DMG_TEST == true ]]; then [[ $3 == "$RUNNER_TEMP/return/Minibrain-Agent-arm64.dmg" ]] || exit 76; fi ;;
    *) exit 75 ;;
esac
echo "$2" >> "$RUNNER_TEMP/events"
echo "synthetic private $2 diagnostic" >&2
if [[ $2 == log ]]; then printf '%s' "$REPORT"; exit 0; fi
[[ $* == *"--output-format json"* ]] || exit 76
printf '%s' "$RESPONSE"
exit "$RESULT"''',
        }
        for name, script in stubs.items():
            path = self.root / name
            path.write_text('#!/bin/bash\n' + script + '\n')
            path.chmod(0o755)

    def invoke(self, status, *, submit=False, code=0, raw=None, **overrides):
        env = dict(PATH=str(self.root), RUNNER_TEMP=str(self.root), GITHUB_ACTIONS='true', RUNNER_ENVIRONMENT='github-hosted',
                   GITHUB_REPOSITORY='make-work/agent', GITHUB_REF='refs/heads/main', GITHUB_REF_PROTECTED='true',
                   GITHUB_EVENT_NAME='workflow_dispatch', GITHUB_SHA='a' * 40, INTERPRETER=sys.executable,
                   RESULT=str(code), RESPONSE=json.dumps(dict(id=self.uuid, status=status, message='synthetic result',
                                                              extra='synthetic')) if raw is None else raw,
                   REPORT=json.dumps(dict(jobId=self.uuid.upper(), status=status, statusCode=4000,
                                          statusSummary='synthetic summary', ticketContents='synthetic ticket',
                                          issues=[dict(severity='error', message='synthetic issue', path='synthetic path',
                                                       details=dict(extra='synthetic nested'))])),
                   **dict.fromkeys(setup.NAMES[3:], 'synthetic'))
        if submit:
            env['STAGE_SHA256'] = 'b' * 64
        else:
            env['SUBMISSION_ID'] = self.uuid
        env.update(overrides)
        env['EXPECTED_ID'] = env.get('SUBMISSION_ID', self.uuid)
        self.events.write_text('')
        output = self.root / 'output'
        output.write_text('')
        env['GITHUB_OUTPUT'] = str(output)
        result = subprocess.run(['/bin/bash', mw.SCRIPTS / 'makework_ci.sh', ('notarize-dmg' if overrides.get('DMG_TEST') else 'notarize') if submit else 'notary-status'],
                                env=env, capture_output=True, text=True, timeout=10)
        timeout = submit and code == 124 and result.stdout
        self.assertEqual(output.read_text(), 'timeout_submission_id=' + json.loads(result.stdout)['id'] + '\n' if timeout else '')
        self.assertNotIn('synthetic', result.stdout + result.stderr)
        self.assertFalse(list(self.root.glob('makework.*')))
        return result, self.events.read_text().splitlines()

    def test_rejects_untrusted_inputs_before_key_decode(self):
        for value in ('', 'bad', self.uuid + '\n', self.uuid + '; id', self.uuid.replace('-', ''), '-' + self.uuid[1:]):
            result, events = self.invoke('Accepted', SUBMISSION_ID=value)
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(events, [])
        for overrides in (dict(GITHUB_REF_PROTECTED='false'), dict(GITHUB_REF='refs/tags/main'),
                          dict(GITHUB_SHA='bad'), dict(RUNNER_ENVIRONMENT='self-hosted'), dict(GITHUB_ACTIONS='false'),
                          dict(GITHUB_EVENT_NAME='push'), dict(GITHUB_REPOSITORY='wrong/repo'), dict(submit=True, STAGE_SHA256='')):
            result, events = self.invoke('Accepted', **overrides)
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(events, [])

    def test_status_without_stage_and_terminal_issue_report(self):
        for status in ('Accepted', 'In Progress', 'Rejected', 'Invalid'):
            result, events = self.invoke(status, SUBMISSION_ID=self.uuid.upper())
            self.assertEqual(result.returncode, 0, result.stderr)
            needs_log = status not in ('Accepted', 'In Progress')
            self.assertEqual(events, ['decode', 'info'] + (['log'] if needs_log else []))
            info, end = json.JSONDecoder().raw_decode(result.stdout)
            self.assertEqual(info, dict(id=self.uuid, status=status))
            self.assertEqual(result.stderr, '')
            if needs_log:
                self.assertEqual(json.loads(result.stdout[end:]), dict(jobId=self.uuid, status=status, statusCode=4000,
                                                                       issue_count=1, severity_counts={'error': 1}))
            else:
                self.assertEqual(result.stdout[end:].strip(), '')

    def test_untrusted_response_never_selects_another_log(self):
        for raw in ('invalid JSON', '{}', json.dumps(dict(id=str(uuid.uuid4()), status='Rejected')),
                    json.dumps(dict(id=self.uuid, status='synthetic status')), json.dumps(dict(id=self.uuid, status='Timeout'))):
            result, events = self.invoke(None, raw=raw)
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(events, ['decode', 'info'])

    def test_missing_status_timeout_retains_only_canonical_submission_id(self):
        identifier = '60ee44e4-152a-49c0-a0ad-b73421d965d6'
        for supplied in (identifier, identifier.upper()):
            response = dict(id=supplied, message='Timeout of 1800 second(s) was reached before processing completed.')
            result, events = self.invoke(None, submit=True, code=124, raw=json.dumps(response))
            self.assertEqual(result.returncode, 124)
            self.assertEqual(events, ['decode', 'submit'])
            self.assertEqual(json.loads(result.stdout), dict(id=identifier, status='Timeout'))
            self.assertEqual(result.stderr, '')
        for invalid in ('synthetic invalid id', identifier.replace('-', '')):
            result, events = self.invoke(None, submit=True, code=124, raw=json.dumps(dict(id=invalid)))
            self.assertEqual(result.returncode, 124)
            self.assertEqual(result.stdout, '')
            self.assertEqual(events, ['decode', 'submit'])

    def test_rejection_summary_rejects_mismatched_or_untrusted_fields(self):
        report = dict(jobId=self.uuid, status='Invalid', issues=[])
        for change in (dict(jobId=str(uuid.uuid4())), dict(jobId=None), dict(status='synthetic status'),
                       dict(status='Accepted'), dict(statusCode=True), dict(issues=['synthetic issue'])):
            result, events = self.invoke('Invalid', REPORT=json.dumps({**report, **change}))
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(events, ['decode', 'info', 'log'])
            self.assertNotIn('jobId', result.stdout)

    def test_issue_summary_size_is_independent_of_message_volume(self):
        report = dict(jobId=self.uuid, status='Rejected', issues=[dict(severity='synthetic', message='synthetic')] * 100)
        result, _ = self.invoke('Rejected', REPORT=json.dumps(report))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(result.stdout.splitlines()[1]), dict(jobId=self.uuid, status='Rejected',
                                                                       issue_count=100, severity_counts={'other': 100}))

    def test_dmg_notarization_requires_success_and_acceptance(self):
        for status, code, expected in [('Accepted', 0, 0), ('Accepted', 1, 1), ('Invalid', 0, 1), (None, 124, 124)]:
            result, events = self.invoke(status, submit=True, code=code, DMG_TEST='true')
            self.assertEqual(result.returncode, expected, result.stderr)
            self.assertEqual('finish-dmg' in events, expected == 0)

    def test_submit_logs_rejections_and_only_finishes_after_success(self):
        for status, code, expected, last in [('Invalid', 1, 1, 'log'), ('Rejected', 0, 1, 'log'),
                                             ('In Progress', 124, 124, None), ('Accepted', 1, 1, None),
                                             ('Accepted', 0, 0, 'finish')]:
            result, events = self.invoke(status, submit=True, code=code)
            self.assertEqual(result.returncode, expected, result.stderr)
            self.assertEqual(events, ['decode', 'submit'] + ([last] if last else []))
            self.assertEqual('issue_count' in result.stdout, last == 'log')
        result, events = self.invoke(None, submit=True, code=124, raw='')
        self.assertEqual(result.returncode, 124)
        self.assertEqual(events, ['decode', 'submit'])


class SetupTests(unittest.TestCase):
    def setUp(self):
        self.repo = dict(id=1, full_name=setup.REPO, default_branch='main', archived=False, visibility='public', private=False)
        self.admins = [dict(login='crstdr')]
        self.bypass = dict(users=[], teams=[], apps=[])
        self.protection = dict(enforce_admins=dict(enabled=True), allow_force_pushes=dict(enabled=False),
                               allow_deletions=dict(enabled=False), restrictions=dict(users=self.admins, teams=[], apps=[]),
                               required_pull_request_reviews=dict(required_approving_review_count=0, require_last_push_approval=False,
                                                                  bypass_pull_request_allowances=self.bypass))
        self.branch = dict(name='main', protected=True, commit=dict(sha='a' * 40))
        self.env = dict(name=setup.ENV, id=2, can_admins_bypass=False, protection_rules=[dict(type='branch_policy')],
                        deployment_branch_policy=dict(protected_branches=False, custom_branch_policies=True))
        self.policy = dict(type='branch', name='main')
        self.names = []

    def api(self, path):
        return {'repos/' + setup.REPO: self.repo, 'repos/' + setup.REPO + '/branches/main': self.branch,
                'repos/' + setup.REPO + '/branches/main/protection': self.protection,
                'repos/' + setup.REPO + '/collaborators?permission=admin&per_page=100': self.admins,
                setup.BASE: self.env, setup.BASE + '/deployment-branch-policies': dict(total_count=1, branch_policies=[self.policy]),
                setup.BASE + '/secrets': dict(total_count=len(self.names), secrets=[dict(name=n) for n in self.names])}[path]

    def test_updates_inventory(self):
        self.names = list(setup.NAMES)
        extra = {}
        pairs = [('makework-sparkle-signing','MAKEWORK_SPARKLE_SEED'), ('makework-updates-publish','MAKEWORK_UPDATES_TOKEN')]
        for i, (name, secret) in enumerate(pairs, 3):
            base = f'repos/{setup.REPO}/environments/{name}'
            extra[base] = dict(self.env, id=i, name=name)
            extra[base + '/deployment-branch-policies'] = self.api(setup.BASE + '/deployment-branch-policies')
            extra[base + '/secrets'] = dict(total_count=1, secrets=[dict(name=secret)])
        check = lambda: setup.main(['--check-updates', 'a'*40])
        with patch.object(setup, 'api', lambda p: extra[p] if p in extra else self.api(p)), patch.object(setup, 'gh') as gh:
            check()
            for index, (name, secret) in enumerate(pairs):
                base = f'repos/{setup.REPO}/environments/{name}'
                for bad in [dict(id=i) for i in (0, True, 2, 4-index)] + [dict(name=setup.ENV), dict(can_admins_bypass=True),
                            dict(protection_rules=[dict(type='required_reviewers', reviewers=[1])]), dict(deployment_branch_policy={})]:
                    with self.subTest(env=name, invalid=bad), patch.dict(extra[base], bad), self.assertRaises(SystemExit): check()
                for policy in [dict(type='tag', name='main'), dict(type='branch', name='other')]:
                    with patch.dict(extra[base+'/deployment-branch-policies'], branch_policies=[policy]), self.assertRaises(SystemExit): check()
                for names in ([], [secret,secret], [secret,'EXTRA'], [pairs[1-index][1]]):
                    inventory = dict(total_count=len(names), secrets=[dict(name=n) for n in names])
                    with self.subTest(env=name, names=names), patch.dict(extra[base+'/secrets'], inventory), self.assertRaises(SystemExit): check()
            self.names.clear()
            with self.assertRaises(SystemExit): check()
            gh.assert_not_called()

    def test_write_cli_requires_local_interactive_terminal_and_full_revision(self):
        sha = 'a' * 40
        with patch.object(setup, 'provision') as provision, patch.object(setup.os, 'environ', {}), \
                patch.object(setup.sys, 'stdin') as stdin, patch.object(setup.sys, 'stderr') as stderr, patch('builtins.print'):
            for args in ([], ['main'], ['--check'], ['--write', sha]):
                with self.assertRaisesRegex(SystemExit, 'Usage'):
                    setup.main(args)
            for interactive_in, interactive_err, env in [(False, True, {}), (True, False, {}), (True, True, {'CI': 'true'})]:
                stdin.isatty.return_value, stderr.isatty.return_value = interactive_in, interactive_err
                with patch.object(setup.os, 'environ', env), self.assertRaisesRegex(SystemExit, 'local interactive'):
                    setup.main([sha])
            provision.assert_not_called()
            setup.main([sha])
            provision.assert_called_once_with(sha)

    def test_read_only_cli_never_prompts_or_writes_and_redacts_failures(self):
        def read(*args):
            self.assertEqual(args[:3], ('api', '--hostname', 'github.com'))
            self.assertEqual(len(args), 4)
            return json.dumps(self.api(args[-1]))
        with patch.object(setup, 'gh', read), patch.object(setup, 'inputs') as prompt, \
                patch.object(setup, 'provision') as provision, patch('builtins.print') as message:
            setup.main(['--check', 'a' * 40])
            message.assert_called_once()
            with patch.object(setup, 'api', side_effect=[self.repo, subprocess.CalledProcessError(1, 'PRIVATE-DIAGNOSTIC')]):
                with self.assertRaises(SystemExit) as failure:
                    setup.main(['--check', 'a' * 40])
                self.assertIn('protected main branch', str(failure.exception))
                self.assertNotIn('PRIVATE-DIAGNOSTIC', str(failure.exception))
            prompt.assert_not_called()
            provision.assert_not_called()

    def test_read_only_allows_exact_installed_inventory_but_never_overwrites(self):
        with patch.object(setup, 'api', self.api), patch.object(setup, 'inputs') as prompt, \
                patch.object(setup, 'gh') as gh, patch('builtins.print'):
            self.names = list(setup.NAMES)
            setup.main(['--check', 'a' * 40])
            with self.assertRaisesRegex(setup.CheckFailure, 'inventory'):
                setup.provision('a' * 40)
            for names in (setup.NAMES[:-1], (*setup.NAMES, 'OTHER'), (*setup.NAMES, setup.NAMES[0])):
                self.names = names
                with self.assertRaisesRegex(SystemExit, 'inventory'):
                    setup.main(['--check', 'a' * 40])
            prompt.assert_not_called()
            gh.assert_not_called()

    def test_solo_review_fields_are_required_in_rest(self):
        reviews = self.protection['required_pull_request_reviews']
        with patch.object(setup, 'api', self.api), patch.object(setup, 'gh') as graphql:
            for field, invalid in [('required_approving_review_count', (1, False, '0', None)),
                                   ('require_last_push_approval', (True, 0, 'false', None)),
                                   ('bypass_pull_request_allowances', (None, {}, {'apps': []}))]:
                for value in invalid:
                    with patch.dict(reviews, {field: value}), self.assertRaises(setup.CheckFailure):
                        setup.preflight(set(), None, 'a' * 40)
                if field != 'bypass_pull_request_allowances':
                    with patch.dict(reviews, {}), self.assertRaises(setup.CheckFailure):
                        del reviews[field]
                        setup.preflight(set(), None, 'a' * 40)
            graphql.assert_not_called()

    def test_graphql_fallback_requires_exact_ref_oid_rule_and_zero_allowances(self):
        del self.protection['required_pull_request_reviews']['bypass_pull_request_allowances']
        counts = dict(totalCount=0)
        ref = dict(name='main', target=dict(oid='a' * 40), branchProtectionRule=dict(bypassPullRequestAllowances=counts))
        repo = dict(nameWithOwner=setup.REPO, defaultBranchRef=ref)
        response = dict(data=dict(repository=repo))
        with patch.object(setup, 'api', self.api), patch.object(setup, 'gh', side_effect=lambda *args: json.dumps(response)) as gh:
            self.assertEqual(setup.preflight(set(), None, 'a' * 40), (1, 2, 'a' * 40))
            self.assertEqual(gh.call_args.args[:-1], ('api', '--hostname', 'github.com', 'graphql', '-f'))
            query = gh.call_args.args[-1]
            self.assertIn('defaultBranchRef', query)
            self.assertIn('bypassPullRequestAllowances(first: 1)', query)
            self.assertNotIn('requiresLastPushApproval', query)
            for target, key, wrong in [(response, 'errors', [{'message': 'private'}]), (repo, 'nameWithOwner', 'other'),
                                       (repo, 'defaultBranchRef', None), (ref, 'name', 'other'), (ref, 'target', dict(oid='b' * 40)),
                                       (ref, 'branchProtectionRule', None), (ref, 'branchProtectionRule', {}),
                                       (counts, 'totalCount', 1), (counts, 'totalCount', False), (counts, 'totalCount', None)]:
                with patch.dict(target, {key: wrong}), self.assertRaisesRegex(setup.CheckFailure, 'GraphQL'):
                    setup.preflight(set(), None, 'a' * 40)

    def test_no_reviewer_policy_accepts_absent_or_empty_rule_and_requires_evidence(self):
        empty = dict(type='required_reviewers', reviewers=[])
        with patch.object(setup, 'api', self.api):
            for rules in ([], [dict(type='branch_policy')], [empty]):
                with patch.dict(self.env, protection_rules=rules):
                    self.assertEqual(setup.preflight(set(), None, 'a' * 40), (1, 2, 'a' * 40))
            for rules in (None, {}, [empty, empty], [dict(type='required_reviewers')],
                          [dict(type='required_reviewers', reviewers=[dict(type='User', reviewer=dict(login='crstdr'))])]):
                with patch.dict(self.env, protection_rules=rules), self.assertRaises(setup.CheckFailure):
                    setup.preflight(set(), None, 'a' * 40)

    def test_unsafe_target_never_prompts_or_writes(self):
        for target, key, value in [(self.repo, 'full_name', 'other'), (self.env, 'can_admins_bypass', True),
                                   (self.env, 'protection_rules', [dict(type='required_reviewers', reviewers=[{}])]),
                                   (self.policy, 'type', 'tag'), (self.policy, 'name', '*'),
                                   (self.branch, 'protected', False), (self.branch, 'commit', dict(sha='b' * 40)),
                                   (self.repo, 'visibility', 'internal'), (self.repo, 'private', True),
                                   (self.protection, 'enforce_admins', dict(enabled=False)),
                                   (self.protection, 'allow_force_pushes', dict(enabled=True)),
                                   (self.protection, 'allow_deletions', dict(enabled=True)),
                                   (self.protection, 'required_pull_request_reviews', {}),
                                   (self.bypass, 'apps', [dict(id=2)]),
                                   (self.protection['restrictions'], 'teams', [dict(id=3)])]:
            with patch.dict(target, {key: value}), patch.object(setup, 'api', self.api), \
                    patch.object(setup, 'inputs') as prompt, patch.object(setup, 'gh') as gh:
                with self.assertRaises(setup.CheckFailure):
                    setup.preflight(set(), None, 'a' * 40)
                prompt.assert_not_called()
                gh.assert_not_called()
        self.names.append(setup.NAMES[0])
        with patch.object(setup, 'api', self.api), patch.object(setup, 'inputs') as prompt:
            with self.assertRaisesRegex(setup.CheckFailure, 'inventory'):
                setup.preflight(set(), None, 'a' * 40)
            prompt.assert_not_called()

    def test_short_sha_and_missing_evidence_block_input(self):
        with patch.object(setup, 'inputs') as prompt, patch.object(setup, 'api', self.api):
            for sha in ('a' * 7, '0' * 40, 'main'):
                with self.assertRaises(ValueError):
                    setup.preflight(set(), None, sha)
            del self.protection['enforce_admins']
            with self.assertRaisesRegex(setup.CheckFailure, 'classic main protection'):
                setup.preflight(set(), None, 'a' * 40)
            prompt.assert_not_called()

    def test_protection_and_reviewed_sha_rechecked_before_every_write(self):
        for target, key, changed in [(self.repo, 'visibility', 'private'), (self.branch, 'commit', dict(sha='f' * 40)),
                                     (self.protection, 'allow_deletions', dict(enabled=True))]:
            self.names.clear()
            def write(*args, data):
                self.names.append(args[2])
                target[key] = changed
            with patch.dict(target, {}), patch.object(setup, 'api', self.api), patch.object(setup, 'gh', write), \
                    patch.object(setup, 'inputs', return_value=[b'synthetic'] * 6):
                with self.assertRaises(ValueError):
                    setup.provision('a' * 40)
                self.assertEqual(self.names, [setup.NAMES[0]])

    def test_external_paths_reject_checkout_links_and_untrusted_writes(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            fixture = root / 'dummy.p12'
            fixture.write_bytes(b'fixture')
            fixture.chmod(0o600)
            self.assertEqual(setup.external_file(fixture, '.p12'), b'fixture')
            alias = root / 'alias.p12'
            alias.symlink_to(fixture)
            with self.assertRaises(ValueError):
                setup.external_file(alias, '.p12')
            with patch.object(mw, 'ROOT', root), self.assertRaises(ValueError):
                setup.external_file(fixture, '.p12')
            fixture.chmod(0o666)
            with self.assertRaises(ValueError):
                setup.external_file(fixture, '.p12')

    def test_export_requires_authenticated_encrypted_key_and_private_pipe(self):
        def fixture_block(label):
            return b'-----BEGIN ' + label + b'-----\n' + base64.b64encode(b'fixture ' + label) + b'\n-----END ' + label + b'-----'

        payload = fixture_block(b'CERTIFICATE') + b'\n' + fixture_block(b'PRIVATE KEY')

        def inspect(command, data, descriptors):
            self.assertNotIn('fixture-password', repr(command))
            self.assertEqual(data, b'fixture')
            self.assertEqual(setup.os.read(descriptors[0], 64), b'fixture-password\n')
            return subprocess.CompletedProcess(command, 0, payload, diagnostic)
        with patch.object(setup, 'inspect_bytes', inspect):
            for diagnostic in (b'MAC verified OK\nKey bag', b'Shrouded Keybag: cipher', b'MAC verified OK'):
                with self.assertRaises(ValueError):
                    setup.encrypted_export(b'fixture', b'fixture-password')
            diagnostic = b'MAC verified OK\nShrouded Keybag: cipher'
            cert, key = setup.encrypted_export(b'fixture', b'fixture-password')
            self.assertIn(b'CERTIFICATE', cert)
            self.assertIn(b'PRIVATE KEY', key)

    def test_profile_and_key_match_before_transfer(self):
        profile = dict(DeveloperCertificates=[b'der'], TeamIdentifier=[mw.TEAM], ApplicationIdentifierPrefix=[mw.TEAM],
                       ProvisionsAllDevices=True, ExpirationDate=datetime.datetime(2099, 1, 1),
                       Entitlements={'com.apple.application-identifier': mw.TEAM + '.' + mw.BUNDLE,
                                     'com.apple.developer.team-identifier': mw.TEAM})
        def inspect(command, data):
            if command[1] == 'cms':
                value = plistlib.dumps(profile)
            elif '-subject' in command:
                value = f'subject=CN={mw.LABEL},OU={mw.TEAM}'.encode()
            elif '-text' in command:
                value = b'1.2.840.113635.100.6.1.13:'
            elif 'DER' in command:
                value = b'der'
            else:
                value = private_public if data == b'private' else b'public'
            return subprocess.CompletedProcess(command, 0, value)
        with patch.object(setup, 'encrypted_export', return_value=(b'cert', b'private')), patch.object(setup, 'inspect_bytes', inspect):
            args = (b'fixture', b'pass', b'profile', b'-----BEGIN PRIVATE KEY-----dummy')
            private_public = b'wrong'
            with self.assertRaises(ValueError):
                setup.validate_inputs(*args)
            private_public = b'public'
            setup.validate_inputs(*args)
            profile['TeamIdentifier'] = ['wrong']
            with self.assertRaises(SystemExit):
                setup.validate_inputs(*args)

    def test_exact_environment_stdin_only(self):
        def fake(argv, **kwargs):
            self.assertEqual(argv, ['gh', 'secret', 'set', setup.NAMES[len(self.names)], '-R', 'github.com/make-work/agent', '-e', 'makework-signing'])
            self.assertEqual(kwargs['input'], b'synthetic')
            self.assertNotIn('synthetic', str(kwargs['env']))
            self.names.append(argv[3])
            return subprocess.CompletedProcess(argv, 0, b'')
        with patch.object(setup, 'api', self.api), patch.object(setup, 'inputs', return_value=[b'synthetic'] * 6), \
                patch.object(subprocess, 'run', fake):
            setup.provision('a' * 40)
        self.assertEqual(tuple(self.names), setup.NAMES)


if __name__ == '__main__':
    unittest.main()
