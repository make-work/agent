#!/usr/bin/env python3
"""Offline policy and boundary checks. All security, CLI and network interfaces are fake."""
import base64
import datetime
import hashlib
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
import setup_makework_signing as setup
import write_app_artifact_manifest as manifest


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
                        'SENTRY_DSN', 'LOCAL_SELF_SIGNED_RELEASE', 'REPOPROMPT_IDENTITY_MIGRATION_PHASE',
                        'REPOPROMPT_TIP_ARCHIVE_CONTRACT', 'REPOPROMPT_STABLE_RELEASE_CONTEXT', 'SIGN_IDENTITY',
                        'REPOPROMPT_RELEASE_BUILD_NUMBER_OVERRIDE', 'EXPECTED_SIGN_IDENTITY', 'BUNDLE_ID'):
                with self.assertRaises(SystemExit):
                    mw.context({**env, key: 'bad'})

    def test_unsigned_metadata_and_extra_code(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(mw, 'run'), patch.object(mw, 'output', return_value=b'arm64'), \
                patch.object(subprocess, 'check_output', return_value=b'Signature=adhoc\n'):
            app = Path(tmp)
            (app / 'Contents').mkdir()
            info = app / 'Contents/Info.plist'
            info.write_bytes(plistlib.dumps(dict(RepoPromptSigningMode='release-candidate-adhoc',
                                                 RepoPromptIdentityMigrationPhase='disabled', RepoPromptSentryDSN='')))
            mw.candidate(app)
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
        for name in ('RepoPrompt', 'repoprompt-mcp'):
            (binaries / name).touch()
            (binaries / name).chmod(0o755)
        return app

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
                    output.write_bytes(b'synthetic manifest')
                    output.chmod(0o666 & ~umask)
                elif tool == mw.SCRIPTS / 'smoke_packaged_mcp_roundtrip.sh':
                    self.assertEqual(env['REPOPROMPT_EXPECTED_ARCHITECTURES'], 'arm64')
                    smoke.append(args[-1])
            with patch.object(mw, 'run', run):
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
                payload = args[args.index('-srcfolder') + 1]
                self.assertEqual({p.name for p in payload.iterdir()}, {mw.FINAL, 'Applications'})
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
            for invalid in ('-bad', 'a/b', 'a..b', 'a.lock', 'a.', 'a' * 65, 'a\n', 'a$(id)', 'a"'):
                with self.assertRaisesRegex(SystemExit, 'invalid release tag'):
                    mw.render_cask(root, invalid)
            cask = mw.render_cask(root, 'v1.0_test-1')
            self.assertEqual(cask, mw.render_cask(root, 'v1.0_test-1'))
            for line in ('version "v1.0_test-1"', f'sha256 "{sha}"', 'depends_on arch: :arm64',
                         'https://github.com/make-work/agent/releases/download/#{version}/MakeWork-Agent-arm64.dmg',
                         'app "RepoPrompt CE.app"'):
                self.assertIn(line, cask)
            (root / mw.DMG).write_bytes(b'changed')
            with self.assertRaisesRegex(SystemExit, 'image digest'):
                mw.render_cask(root, 'v1')

    def test_helper_architecture_and_identity_before_profile_checks(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(mw, 'distribution_modes'), \
                patch.object(mw, 'run') as run, patch.object(mw, 'output') as output:
            root = Path(tmp)
            helper = root / 'Contents/MacOS/repoprompt-mcp'
            helper.parent.mkdir(parents=True)
            helper.touch()
            for wrong in (b'x86_64', b'x86_64 arm64'):
                for pair, name in [([wrong, b'arm64'], 'RepoPrompt'), ([b'arm64', wrong], 'repoprompt-mcp')]:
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

    def test_only_two_manual_workflows_and_status_uses_only_notary_secrets(self):
        workflows = mw.ROOT / '.github/workflows'
        self.assertEqual(sorted(p.name for p in workflows.iterdir()), ['makework-notary-status.yml', 'makework-qa.yml'])
        status = (workflows / 'makework-notary-status.yml').read_text()
        self.assertIn('on:\n  workflow_dispatch:\n    inputs:\n      submission_id:', status)
        self.assertIn('        required: true\n        type: string\n\npermissions:\n  contents: read', status)
        self.assertIn("if: github.event_name == 'workflow_dispatch' && github.repository == 'make-work/agent' && "
                      "github.ref == 'refs/heads/main' && github.ref_protected", status)
        self.assertIn('runs-on: macos-26\n    timeout-minutes: 15\n    environment: makework-signing', status)
        self.assertIn('actions/checkout@de0fac2e4500dabe0009e67214ff5f5447ce83dd', status)
        self.assertIn('ref: ${{ github.sha }}\n          persist-credentials: false', status)
        self.assertEqual(status.count('uses:'), 1)
        self.assertEqual(status.count('run:'), 1)
        self.assertIn('run: bash Scripts/makework_ci.sh notary-status', status)
        self.assertEqual(status.count('inputs.'), 1)
        self.assertIn('SUBMISSION_ID: ${{ inputs.submission_id }}', status)
        self.assertEqual(set(re.findall(r'secrets\.(\w+)', status)), set(setup.NAMES[3:]))
        self.assertNotRegex(status, r'(?i)p12|provision|developer_id|stage_sha|upload-artifact|: write|pull_request|push:')

    def test_qa_workflow_has_one_protected_job(self):
        workflows = mw.ROOT / '.github/workflows'
        workflow = (workflows / 'makework-qa.yml').read_text()
        build, rest = workflow.split('\n  sign:\n')
        sign, rest = rest.split('\n  qualify:\n')
        qualify, publish = rest.split('\n  publish:\n')
        self.assertIn('on:\n  workflow_dispatch:\n    inputs:\n      clean_cache:', build)
        self.assertIn('permissions:\n  contents: read', build)
        for gate in ("github.repository == 'make-work/agent'", "github.ref == 'refs/heads/main'", 'github.ref_protected'):
            self.assertIn(gate, build)
            self.assertIn(gate, sign)
        self.assertIn('needs: build', sign)
        self.assertIn('timeout-minutes: 220\n', sign)
        self.assertIn('needs: [build, sign]', qualify)
        self.assertIn('if: success() && needs.build.outputs.artifact != \'\'', sign)
        self.assertIn('if: success() && needs.sign.outputs.artifact != \'\'', qualify)
        self.assertNotIn('always()', workflow)
        self.assertNotIn('continue-on-error', workflow)
        self.assertNotIn('overwrite:', workflow)
        self.assertIn('artifact-ids: ${{ needs.build.outputs.artifact }}', sign)
        self.assertIn('artifact-ids: ${{ needs.sign.outputs.artifact }}', qualify)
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
        self.assertEqual(qualify.count('"$GITHUB_SHA" "$STAGE_SHA256" "$RECEIPT_SHA256"'), 2)
        self.assertLess(qualify.index('artifact.py qualify'), qualify.index('artifact.py verify-return'))
        self.assertLess(qualify.index('artifact.py verify-return'), qualify.index('upload-artifact'))
        self.assertEqual(workflow.count('environment:'), 1)
        self.assertIn('environment: makework-signing', sign)
        self.assertNotIn('secrets.', build + qualify)
        self.assertEqual(set(re.findall(r'secrets\.(\w+)', sign)), set(setup.NAMES))
        self.assertLess(sign.index('makework_artifact.py check'), sign.index('secrets.'))
        self.assertNotIn('setup_makework_signing.py', workflow)
        self.assertNotIn(': write', build + sign + qualify)
        self.assertNotIn('secrets.', publish)
        self.assertIn('needs: [build, sign, qualify]', publish)
        self.assertIn("if: success() && github.ref == 'refs/heads/main' && inputs.publish_release == true", publish)
        self.assertIn('artifact-ids: ${{ needs.qualify.outputs.artifact }}', publish)
        self.assertIn('STAGE_SHA256: ${{ needs.build.outputs.digest }}', publish)
        self.assertIn('RECEIPT_SHA256: ${{ needs.sign.outputs.receipt }}', publish)
        self.assertLess(publish.index('artifact.py verify-return'), publish.index('gh api'))
        self.assertLess(publish.index('gh api'), publish.index('gh release create'))
        self.assertIn('--verify-tag', publish)
        self.assertIn('contents: write', publish)
        self.assertIn('artifact.py render-cask', publish)
        self.assertLess(sign.index('ci.sh sign-dmg'), sign.index('ci.sh notarize-dmg'))
        self.assertLess(sign.index('ci.sh notarize-dmg'), sign.index('artifact.py verify-return'))
        self.assertNotRegex(workflow, r'release\.sh|pull_request|CI_KEYCHAIN_PASSWORD')
        for ref in re.findall(r'uses: (.*)', workflow):
            self.assertRegex(ref, r'^actions/[\w-]+(?:/(?:restore|save))?@[a-f0-9]{40}$')


    def test_publish_refuses_existing_tags_and_only_uploads_qualified_assets(self):
        workflow = (mw.ROOT / '.github/workflows/makework-qa.yml').read_text()
        script = workflow.split('  publish:\n', 1)[1].split('        run: |\n')[-1].split('      - uses:', 1)[0]
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / 'return').mkdir()
            (root / 'make-work-agent.rb').write_text('fixture')
            gh = root / 'gh'
            gh.write_text('#!/bin/bash\necho "$@" >> "$RUNNER_TEMP/events"\nif [[ $1 == api ]]; then exit "$RESULT"; fi\n')
            gh.chmod(0o755)
            for code in (1, 0):
                events = root / 'events'
                events.write_text('')
                result = subprocess.run(['/bin/bash', '-c', script], capture_output=True,
                                        env=dict(PATH=tmp + ':/bin', RUNNER_TEMP=tmp, GITHUB_SHA='b' * 40,
                                                 GITHUB_STEP_SUMMARY=str(root / 'summary'), TAG='v1',
                                                 PRERELEASE='true', RESULT=str(code)))
                self.assertEqual(result.returncode, code, result.stderr)
                calls = events.read_text().splitlines()
                self.assertIn('ref=refs/tags/v1 -f sha=' + 'b' * 40, calls[0])
                if code:
                    self.assertEqual(len(calls), 1)
                else:
                    self.assertIn('release create v1 --repo make-work/agent --verify-tag --prerelease=true', calls[1])
                    self.assertEqual(calls[1].split()[-4:], [mw.DMG, mw.ZIP, 'SHA256SUMS', mw.MANIFEST])
                    self.assertIn('fixture', (root / 'summary').read_text())

    def test_cache_is_confined_to_the_credential_free_build(self):
        path = mw.ROOT / '.github/workflows/makework-qa.yml'
        # macOS ships Ruby's YAML parser. YAML 1.1 reads the key 'on' as true.
        workflow = json.loads(subprocess.check_output([
            '/usr/bin/ruby', '-ryaml', '-rjson', '-e', 'puts JSON.generate(YAML.safe_load(File.read(ARGV[0])))', path]))
        trigger = workflow.get('on', workflow.get('true'))
        self.assertEqual(set(trigger), {'workflow_dispatch'})
        inputs = trigger['workflow_dispatch']['inputs']
        self.assertIs(inputs['publish_release']['default'], False)
        self.assertIs(inputs['prerelease']['default'], True)
        self.assertEqual(inputs['release_tag']['default'], '')
        clean = inputs['clean_cache']
        self.assertEqual(clean['type'], 'boolean')
        self.assertIs(clean['default'], False)
        jobs = workflow['jobs']
        steps = jobs['build']['steps']
        caches = [(job, step) for job, config in jobs.items() for step in config['steps']
                  if step.get('uses', '').lower().startswith('actions/cache')]
        pin = '55cc8345863c7cc4c66a329aec7e433d2d1c52a9'
        self.assertEqual([(job, step['uses']) for job, step in caches],
                         [('build', f'actions/cache/{op}@{pin}') for op in ('restore', 'save')])
        restore, save = [step for _, step in caches]
        prefix = 'makework-arm64-${{ steps.compatibility.outputs.key }}-'
        scratch = '.build/public-release-swiftpm'
        self.assertEqual(restore['with'], {'path': scratch, 'key': prefix + '${{ github.sha }}', 'restore-keys': prefix})
        self.assertEqual(save['with'], {'path': scratch, 'key': '${{ steps.swiftpm.outputs.cache-primary-key }}'})
        self.assertEqual(restore['id'], 'swiftpm')
        self.assertEqual(restore['if'], '${{ !inputs.clean_cache }}')
        self.assertEqual(save['if'], "${{ !inputs.clean_cache && steps.swiftpm.outputs.cache-hit != 'true' }}")
        key = next(step for step in steps if step.get('id') == 'compatibility')
        self.assertIn('Scripts/ci_release_cache.py --sentry 0', key['run'])
        self.assertEqual(key['if'], restore['if'])
        build = next(step for step in steps if './conductor release artifact' in step.get('run', ''))
        self.assertEqual(build['env']['REPOPROMPT_RELEASE_ARCHS'], 'arm64')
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
        sign, rest = rest.split('\n  qualify:\n')
        qualify, publish = rest.split('\n  publish:\n')
        self.assertEqual(workflow.count('actions/upload-artifact@'), 4)
        self.assertIn('path: ${{ runner.temp }}/stage.zip', build)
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
        if [[ $DMG_TEST == true ]]; then [[ $3 == "$RUNNER_TEMP/return/MakeWork-Agent-arm64.dmg" ]] || exit 76; fi ;;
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
        result = subprocess.run(['/bin/bash', mw.SCRIPTS / 'makework_ci.sh', ('notarize-dmg' if overrides.get('DMG_TEST') else 'notarize') if submit else 'notary-status'],
                                env=env, capture_output=True, text=True, timeout=10)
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
