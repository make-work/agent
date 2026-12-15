#!/usr/bin/env python3
"""Offline policy and boundary checks. All security, CLI and network interfaces are fake."""
import base64
import datetime
import hashlib
import json
from pathlib import Path
import plistlib
import re
import subprocess
import tempfile
import unittest
from unittest.mock import patch
import uuid
import zipfile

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
            for key in ('SENTRY_DSN', 'LOCAL_SELF_SIGNED_RELEASE', 'REPOPROMPT_IDENTITY_MIGRATION_PHASE',
                        'REPOPROMPT_TIP_ARCHIVE_CONTRACT', 'REPOPROMPT_STABLE_RELEASE_CONTEXT', 'SIGN_IDENTITY',
                        'REPOPROMPT_RELEASE_BUILD_NUMBER_OVERRIDE', 'EXPECTED_SIGN_IDENTITY', 'BUNDLE_ID'):
                with self.assertRaises(SystemExit):
                    mw.context({**env, key: 'bad'})

    def test_unsigned_metadata_and_extra_code(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(mw, 'run'), patch.object(subprocess, 'check_output', return_value=b'Signature=adhoc\n'):
            app = Path(tmp)
            (app / 'Contents').mkdir()
            info = app / 'Contents/Info.plist'
            info.write_bytes(plistlib.dumps(dict(RepoPromptSigningMode='release-candidate-adhoc',
                                                 RepoPromptIdentityMigrationPhase='disabled', RepoPromptSentryDSN='')))
            mw.candidate(app)
            with patch.object(subprocess, 'check_output', side_effect=[b'Signature=adhoc'] * 3 + [b'Authority=other']):
                with self.assertRaisesRegex(SystemExit, 'ad-hoc candidate'):
                    mw.candidate(app)
            for name in ('hidden', 'embedded.provisionprofile', 'RepoPromptIdentityAnchor'):
                path = app / 'Contents' / name
                path.write_bytes(bytes.fromhex('cffaedfe') if name == 'hidden' else b'')
                with self.assertRaises(SystemExit):
                    mw.candidate(app)
                path.unlink()

    def test_distribution_requires_world_traversal(self):
        with tempfile.TemporaryDirectory() as tmp:
            app = Path(tmp) / mw.FINAL
            binaries = app / 'Contents/MacOS'
            binaries.mkdir(parents=True)
            for path in (app, app / 'Contents', binaries):
                path.chmod(0o755)
            for name in ('RepoPrompt', 'repoprompt-mcp'):
                (binaries / name).touch()
                (binaries / name).chmod(0o755)
            mw.distribution_modes(app)
            binaries.chmod(0o700)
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
            for name in (mw.ZIP, mw.MANIFEST):
                (root / name).write_bytes(b'fixture')
            (root / 'SHA256SUMS').write_bytes(mw.checksums(mw.digest(root / mw.ZIP), mw.digest(root / mw.MANIFEST)))
            receipt = root / 'receipt.json'
            receipt.write_text(json.dumps(dict(commit='approved', stage='hash', archive=mw.digest(root / mw.ZIP),
                                               manifest=mw.digest(root / mw.MANIFEST), notary=uid)))
            with self.assertRaisesRegex(SystemExit, 'return receipt'):
                mw.qualify(root, 'other', 'hash', mw.digest(receipt))
            with self.assertRaisesRegex(SystemExit, 'return receipt'):
                mw.qualify(root, 'approved', 'different-stage', mw.digest(receipt))
            with self.assertRaisesRegex(SystemExit, 'return digest'):
                mw.qualify(root, 'approved', 'hash', '0' * 64)
            (root / mw.MANIFEST).write_bytes(b'changed')
            (root / 'SHA256SUMS').write_bytes(mw.checksums(mw.digest(root / mw.ZIP), mw.digest(root / mw.MANIFEST)))
            with self.assertRaises(SystemExit):
                mw.qualify(root, 'approved', 'hash', mw.digest(receipt))
            tools.assert_not_called()

    def test_signed_handoff_checks_exact_files_before_upload_and_runs_smoke_only_in_qualification(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(mw, 'reviewed'), patch.object(mw, 'signed'):
            root = Path(tmp) / 'return'
            smoke = []
            def run(tool, *args):
                if tool == 'ditto' and '-c' in args:
                    args[-1].write_bytes(b'synthetic ZIP')
                elif tool == 'ditto':
                    (Path(args[-1]) / mw.FINAL).mkdir()
                elif tool == mw.SCRIPTS / 'write_app_artifact_manifest.py':
                    args[args.index('--output') + 1].write_bytes(b'synthetic manifest')
                elif tool == mw.SCRIPTS / 'smoke_packaged_mcp_roundtrip.sh':
                    smoke.append(args[-1])
            with patch.object(mw, 'run', run):
                mw.finish(Path(tmp) / mw.FINAL, root, 'approved', 'stage', dict(status='Accepted', id=str(uuid.uuid4())))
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
            for name in (mw.ZIP, mw.MANIFEST):
                (root / name).write_bytes(b'fixture')
            receipt = root / 'receipt.json'
            receipt.write_text(json.dumps(dict(commit='approved', stage='hash', archive=mw.digest(root / mw.ZIP),
                                               manifest=mw.digest(root / mw.MANIFEST), notary=str(uuid.uuid4()))))
            expected = mw.digest(receipt)
            def run(tool, *args):
                if tool == 'ditto':
                    (Path(args[-1]) / mw.FINAL).mkdir()
                if str(tool).endswith('smoke_packaged_mcp_roundtrip.sh'):
                    (root / target).write_bytes(b'mutated')
                    (root / 'SHA256SUMS').write_bytes(mw.checksums(mw.digest(root / mw.ZIP), mw.digest(root / mw.MANIFEST)))
            for target in ('hidden', mw.ZIP, mw.MANIFEST):
                (root / 'SHA256SUMS').write_bytes(mw.checksums(mw.digest(root / mw.ZIP), mw.digest(root / mw.MANIFEST)))
                mw.verify_return(root, 'approved', 'hash', expected)
                with patch.object(mw, 'run', run), self.assertRaises(SystemExit):
                    mw.qualify(root, 'approved', 'hash', expected)
                if target == 'hidden':
                    (root / target).unlink()
                else:
                    (root / target).write_bytes(b'fixture')
            (root / 'SHA256SUMS').unlink()
            (root / 'SHA256SUMS').symlink_to(receipt)
            with self.assertRaisesRegex(SystemExit, 'unexpected files'):
                mw.verify_return(root, 'approved', 'hash', expected)

    def test_helper_architecture_and_identity_before_profile_checks(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(mw, 'distribution_modes'), \
                patch.object(mw, 'run') as run, patch.object(mw, 'output') as output:
            root = Path(tmp)
            helper = root / 'Contents/MacOS/repoprompt-mcp'
            helper.parent.mkdir(parents=True)
            helper.touch()
            output.return_value = b'arm64'
            with self.assertRaisesRegex(SystemExit, 'MCP architectures'):
                mw.signed(root)
            output.return_value = b'x86_64 arm64'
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
                'python3': '[[ -f $REPOPROMPT_PROVISIONING_PROFILE && -z ${DEVELOPER_ID_APPLICATION_P12_PASSWORD:-} ]] || exit 2\nexit 42',
                'ditto': ':', 'xcrun': 'exit 43',
            }
            for name, body in stubs.items():
                (root / name).write_text('#!/bin/bash\n' + body + '\n')
                (root / name).chmod(0o755)
            env = dict(PATH=tmp, RUNNER_TEMP=tmp, GITHUB_ACTIONS='true', RUNNER_ENVIRONMENT='github-hosted',
                       GITHUB_REPOSITORY='make-work/agent', GITHUB_REF='refs/heads/main', GITHUB_REF_PROTECTED='true',
                       GITHUB_EVENT_NAME='workflow_dispatch', GITHUB_SHA='a' * 40, STAGE_SHA256='b' * 64)
            for action, code, names in [('sign', 42, setup.NAMES[:3]), ('notarize', 43, setup.NAMES[3:])]:
                result = subprocess.run(['/bin/bash', mw.SCRIPTS / 'makework_ci.sh', action],
                                        env={**env, **dict.fromkeys(names, 'synthetic')}, capture_output=True)
                self.assertEqual(result.returncode, code, result.stderr)
                self.assertNotIn(b'synthetic', result.stdout + result.stderr)
                self.assertFalse(list(root.glob('makework.*')))
            self.assertEqual((root / 'events').read_text().splitlines(), ['restored', 'deleted'])

    def test_only_manual_workflow_has_one_protected_job(self):
        workflows = mw.ROOT / '.github/workflows'
        self.assertEqual([p.name for p in workflows.iterdir()], ['makework-qa.yml'])
        workflow = (workflows / 'makework-qa.yml').read_text()
        build, rest = workflow.split('\n  sign:\n')
        sign, qualify = rest.split('\n  qualify:\n')
        self.assertIn('on:\n  workflow_dispatch:\n\npermissions:\n  contents: read', build)
        for gate in ("github.repository == 'make-work/agent'", "github.ref == 'refs/heads/main'", 'github.ref_protected'):
            self.assertIn(gate, build)
            self.assertIn(gate, sign)
        self.assertIn('needs: build', sign)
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
        self.assertNotRegex(workflow, r'publish|: write|release\.sh|pull_request|actions/cache|CI_KEYCHAIN_PASSWORD')
        for ref in re.findall(r'uses: (.*)', workflow):
            self.assertRegex(ref, r'^actions/[\w-]+@[a-f0-9]{40}$')


    def test_public_transfers_have_fixed_files_names_and_retention(self):
        workflow = (mw.ROOT / '.github/workflows/makework-qa.yml').read_text()
        build, rest = workflow.split('\n  sign:\n')
        sign, qualify = rest.split('\n  qualify:\n')
        self.assertEqual(workflow.count('actions/upload-artifact@'), 3)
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
                    '${{ runner.temp }}/return/' + name for name in (mw.ZIP, mw.MANIFEST, 'SHA256SUMS', 'receipt.json')
                ])
        self.assertNotIn('MakeWork-QA-', sign)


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
        self.rule = dict(type='required_reviewers', prevent_self_review=False,
                         reviewers=[dict(type='User', reviewer=dict(login='crstdr'))])
        self.env = dict(name=setup.ENV, id=2, can_admins_bypass=False, protection_rules=[self.rule],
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

    def test_unsafe_target_never_prompts_or_writes(self):
        for target, key, value in [(self.repo, 'full_name', 'other'), (self.env, 'can_admins_bypass', True),
                                   (self.rule, 'reviewers', []), (self.policy, 'type', 'tag'), (self.policy, 'name', '*'),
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
