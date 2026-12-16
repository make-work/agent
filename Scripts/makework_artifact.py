#!/usr/bin/env python3
"""Trusted Make Work driver. Never import, source or execute anything from the stage."""
from __future__ import annotations

import datetime
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import uuid

SCRIPTS = Path(__file__).resolve().parent
ROOT = SCRIPTS.parent
TEAM = 'USTGZADT6L'
BUNDLE = 'dev.minibrain.agent'
LABEL = f'Developer ID Application: Make Work Ltd ({TEAM})'


def requirement(identifier):
    return (f'anchor apple generic and identifier "{identifier}" and certificate leaf[subject.OU] = "{TEAM}" '
            'and certificate leaf[field.1.2.840.113635.100.6.1.13] exists')


REQUIREMENT = requirement(BUNDLE)
BUILD = Path('.build/release')
APP = BUILD / 'RepoPrompt.app'
FINAL = 'RepoPrompt CE.app'
MANIFEST = 'RepoPrompt-artifact-manifest.json'
ZIP = 'MakeWork-signed.zip'
ARCHS = 'arm64'


def require(ok, reason):
    if not ok:
        raise SystemExit(f'Make Work validation failed: {reason}')


def run(*args, **kwargs):
    subprocess.run(args, check=True, cwd=ROOT, **kwargs)


def output(*args):
    return subprocess.check_output(args, cwd=ROOT)


def digest(path):
    sha = hashlib.sha256()
    with path.open('rb') as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b''):
            sha.update(block)
    return sha.hexdigest()


def reviewed(commit):
    require(re.fullmatch('[0-9a-f]{40}', commit) and output('git', 'rev-parse', 'HEAD').decode().strip() == commit,
            'reviewed checkout SHA')
    require(not output('git', 'status', '--porcelain', '--untracked-files=normal'), 'dirty checkout')


def context(env):
    forbidden = ('REPOPROMPT_STABLE_', 'REPOPROMPT_TIP_', 'REPOPROMPT_IDENTITY_', 'REPOPROMPT_SENTRY_',
                 'EXPECTED_', 'ROLLOUT_', 'LOCAL_SIGNING_', 'LOCAL_SELF_SIGNED', 'SENTRY_')
    require(not any(k.startswith(forbidden) for k in env) and not set(env).intersection({
        'BUNDLE_ID', 'SIGNING_TEAM_ID', 'RELEASE_TAG', 'RELEASE_ALLOW_ADHOC_SIGNING', 'CODESIGN', 'LIPO',
        'REPOPROMPT_RELEASE_BUILD_NUMBER_OVERRIDE', 'REPOPROMPT_ENABLE_SENTRY', 'REPOPROMPT_UPLOAD_SENTRY_SYMBOLS',
        'REPOPROMPT_RELEASE_ARCHS', 'REPOPROMPT_CODEX_ARCH', 'REPOPROMPT_EXPECTED_ARCHITECTURES',
        'REPOPROMPT_CONTROL_PLANE_SCRIPTS_DIR'}), 'mixed release context')
    require(env.get('SIGN_IDENTITY') == LABEL, 'identity label')
    profile = Path(env.get('REPOPROMPT_PROVISIONING_PROFILE', ''))
    require(profile.is_absolute() and not profile.is_symlink() and ROOT not in profile.resolve().parents
            and profile.is_file(), 'external profile required')


def profile_check(profile, fingerprint):
    claims = profile['Entitlements']
    require(profile['TeamIdentifier'] == [TEAM] and profile['ApplicationIdentifierPrefix'] == [TEAM]
            and profile['ProvisionsAllDevices'] is True and 'ProvisionedDevices' not in profile
            and claims['com.apple.application-identifier'] == f'{TEAM}.{BUNDLE}'
            and claims['com.apple.developer.team-identifier'] == TEAM
            and profile['ExpirationDate'] > datetime.datetime.utcnow(), 'Developer ID profile')
    require(any(hashlib.sha1(cert).hexdigest().upper() == fingerprint for cert in profile['DeveloperCertificates']),
            'profile certificate membership')


def identity(listing):
    matches = re.findall(r'^\s*\d+\) ([0-9A-Fa-f]{40}) "' + re.escape(LABEL) + r'"\s*$', listing, re.M)
    require(len(matches) == 1, 'expected one valid Make Work signing identity')
    return matches[0].upper()


def check_architectures(app):
    for name in ('RepoPrompt', 'repoprompt-mcp'):
        binary = app / 'Contents/MacOS' / name
        require(output('lipo', '-archs', binary).decode().split() == [ARCHS], f'{name} architectures')


def candidate(app):
    check_architectures(app)
    info = plistlib.loads((app / 'Contents/Info.plist').read_bytes())
    require(info['RepoPromptIdentityMigrationPhase'] == 'disabled' and not info['RepoPromptSentryDSN']
            and info['RepoPromptSigningMode'] == 'release-candidate-adhoc', 'candidate markers')
    run('codesign', '--verify', '--deep', '--strict', '--all-architectures', app)
    for executable in (app, app / 'Contents/MacOS/repoprompt-mcp'):
        for arch in ARCHS.split(','):
            details = subprocess.check_output(['codesign', '-dv', '--arch', arch, '--verbose=4', executable], stderr=subprocess.STDOUT)
            require(b'Signature=adhoc' in details.splitlines(), 'expected ad-hoc candidate')
    # Sparkle is discarded in full and replaced from the reviewed checkout. Codex is
    # checked against the pinned inventory by validate_staged_release.sh.
    for path in app.rglob('*'):
        relative = path.relative_to(app).as_posix()
        require(path.name not in {'embedded.provisionprofile', 'RepoPromptIdentityAnchor'}, 'profile or anchor in stage')
        if (path.is_symlink() or not path.is_file() or relative in {'Contents/MacOS/RepoPrompt', 'Contents/MacOS/repoprompt-mcp'}
                or relative.startswith(('Contents/Frameworks/Sparkle.framework/', 'Contents/Resources/BundledRuntimes/Codex/'))):
            continue
        with path.open('rb') as stream:
            magic = stream.read(4).hex()
        require(not path.stat().st_mode & 0o111 and magic not in {
            'feedface', 'feedfacf', 'cefaedfe', 'cffaedfe', 'cafebabe', 'bebafeca', 'cafebabf', 'bfbafeca'},
            'unexpected staged executable')


def distribution_modes(app):
    for path in [app, *app.rglob('*')]:
        if path.is_symlink():
            continue
        mode = path.stat().st_mode
        needed = 0o555 if path.is_dir() or mode & 0o111 else 0o444
        require(mode & needed == needed and not mode & 0o022, 'unsafe or private distribution permissions')
    for name in ('RepoPrompt', 'repoprompt-mcp'):
        require((app / 'Contents/MacOS' / name).stat().st_mode & 0o111 == 0o111, 'missing executable permissions')


def helper_check(helper, arch, certificate, prefix):
    run('codesign', '-d', '--arch', arch, '--extract-certificates=' + str(prefix), helper)
    require(Path(str(prefix) + '0').read_bytes() == certificate, 'MCP certificate differs from app')
    claims = output('codesign', '-d', '--arch', arch, '--entitlements', ':-', helper).strip()
    require(not claims or plistlib.loads(claims) == {}, 'MCP helper must have no entitlements')


def signed(app, selected=None):
    distribution_modes(app)
    run('codesign', '--verify', '--strict', '--deep', '--all-architectures', app)
    run('codesign', '--verify', '--strict', '--all-architectures', '-R=' + REQUIREMENT, app)
    helper = app / 'Contents/MacOS/repoprompt-mcp'
    require(helper.is_file() and not helper.is_symlink(), 'invalid MCP helper')
    check_architectures(app)
    run('codesign', '--verify', '--strict', '--all-architectures', '-R=' + requirement('repoprompt-mcp'), helper)
    info = plistlib.loads((app / 'Contents/Info.plist').read_bytes())
    require(info['CFBundleIdentifier'] == BUNDLE and info['RepoPromptSigningMode'] == 'makework-developer-id'
            and info['RepoPromptIdentityMigrationPhase'] == 'disabled' and not info['RepoPromptSentryDSN']
            and info['RepoPromptDebugSecureStorageBackend'] == 'keychain', 'signed app metadata')
    profile = app / 'Contents/embedded.provisionprofile'
    run('python3', SCRIPTS / 'embedded_provisioning_profile.py', 'validate', profile)
    decoded = plistlib.loads(output('security', 'cms', '-D', '-i', profile))
    expected = (ROOT / 'AppBundle/RepoPrompt.entitlements.template').read_text()
    expected = plistlib.loads(expected.replace('__BUNDLE_ID__', BUNDLE).replace('__SIGNING_TEAM_ID__', TEAM).encode())
    with tempfile.TemporaryDirectory() as tmp:
        for arch in ARCHS.split(','):
            prefix = Path(tmp) / arch
            run('codesign', '-d', '--arch', arch, '--extract-certificates=' + str(prefix), app)
            actual = output('codesign', '-d', '--arch', arch, '--entitlements', ':-', app)
            require(plistlib.loads(actual) == expected, 'unexpected entitlements')
            certificate = Path(str(prefix) + '0').read_bytes()
            require(certificate in decoded['DeveloperCertificates'], 'unexpected leaf certificate')
            leaf = hashlib.sha1(certificate).hexdigest().upper()
            require(selected is None or leaf == selected, 'wrong signing certificate')
            profile_check(decoded, leaf)
            helper_check(helper, arch, certificate, Path(tmp) / ('helper-' + arch))
    run('python3', SCRIPTS / 'codex_runtime_artifact.py', '--manifest', ROOT / 'Vendor/Codex/manifest.json',
        'verify-bundle', '--arch', ARCHS, '--bundle', app / 'Contents/Resources/BundledRuntimes/Codex',
        '--signed-team-identifier', TEAM)


def stage(destination, commit):
    reviewed(commit)
    require(not destination.exists(), 'existing stage')
    with tempfile.TemporaryDirectory() as tmp:
        base = Path(tmp) / 'stage'
        (base / BUILD).mkdir(parents=True)
        for item in (APP, BUILD / MANIFEST, 'LICENSE', 'THIRD_PARTY_NOTICES.md', 'ThirdPartyLicenses', 'version.env'):
            run('ditto', ROOT / item, base / item)
        (base / 'RELEASE_COMMIT').write_text(commit + '\n')
        run('ditto', '-c', '-k', '--norsrc', base, destination)
    print(digest(destination))


def process(archive, commit, checksum, destination=None):
    reviewed(commit)
    if destination:
        context(os.environ)
        require(not destination.exists(), 'existing signed destination')
    with tempfile.TemporaryDirectory() as tmp:
        base = Path(tmp) / 'stage'
        local = Path(tmp) / 'stage.zip'
        shutil.copyfile(archive, local)
        require(digest(local) == checksum, 'stage digest')
        # Keep the outer temporary directory private. App directories inside it
        # must be traversable after installation even with a private caller umask.
        run('python3', SCRIPTS / 'extract_staged_release.py', local, base, 'RepoPrompt', umask=0o022)
        env = dict(os.environ, REPOPROMPT_APPROVED_SOURCE_ROOT=str(ROOT), REPOPROMPT_RELEASE_SOURCE_ROOT=str(base),
                   RELEASE_COMMIT=commit)
        if destination is None:
            run(SCRIPTS / 'validate_staged_release.sh', '--makework', env=env)
            candidate(base / APP)
            return
        before = plistlib.loads((base / APP / 'Contents/Info.plist').read_bytes())
        run(SCRIPTS / 'sign_staged_release.sh', '--makework', env=env, umask=0o022)
        before.update(CFBundleIdentifier=BUNDLE, RepoPromptSigningMode='makework-developer-id',
                      RepoPromptDebugSecureStorageBackend='keychain')
        require(before == plistlib.loads((base / APP / 'Contents/Info.plist').read_bytes()), 'unexpected plist changes')
        run('ditto', base / APP, destination, umask=0o022)


def submission(result):
    require(result.get('status') == 'Accepted', 'notarization not accepted')
    return str(uuid.UUID(result['id']))


def checksums(archive_hash, manifest_hash):
    return f'{archive_hash}  {ZIP}\n{manifest_hash}  {MANIFEST}\n'.encode()


def finish(app, directory, commit, stage_hash, result):
    notary_id = submission(result)
    require(stat.S_ISDIR(app.lstat().st_mode) and stat.S_ISDIR((app / 'Contents').lstat().st_mode),
            'expected real app and Contents directories')
    run('xcrun', 'stapler', 'staple', app, umask=0o022)
    # Stapler can atomically install a 0600 ticket even with a distribution umask.
    ticket = app / 'Contents/CodeResources'
    entry = ticket.lstat()
    require(stat.S_ISREG(entry.st_mode), 'expected a regular CodeResources ticket')
    with os.fdopen(os.open(ticket, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), 'rb') as stream:
        opened = os.fstat(stream.fileno())
        require(os.path.samestat(entry, opened) and opened.st_nlink == 1, 'replaced or linked CodeResources ticket')
        os.fchmod(stream.fileno(), 0o644)
    run('xcrun', 'stapler', 'validate', app)
    distribution_modes(app)

    directory.mkdir()
    directory.chmod(0o755)
    run(SCRIPTS / 'write_app_artifact_manifest.py', 'write', '--app', app, '--output', directory / MANIFEST,
        '--expected-architectures', ARCHS, umask=0o022)
    run('ditto', '-c', '-k', '--keepParent', app, directory / ZIP, umask=0o022)
    receipt = dict(commit=commit, stage=stage_hash, archive=digest(directory / ZIP), manifest=digest(directory / MANIFEST), notary=notary_id)
    for name, data in [('SHA256SUMS', checksums(receipt['archive'], receipt['manifest'])),
                       ('receipt.json', (json.dumps(receipt, sort_keys=True) + '\n').encode())]:
        with (directory / name).open('xb') as stream:
            stream.write(data)
            os.fchmod(stream.fileno(), 0o644)


def verify_return(directory, commit, stage_hash, receipt_hash):
    reviewed(commit)
    require(directory.is_dir() and not directory.is_symlink(), 'invalid return directory')
    files = list(directory.iterdir())
    require({p.name for p in files} == {ZIP, MANIFEST, 'SHA256SUMS', 'receipt.json'} and
            all(not p.is_symlink() and p.is_file() and p.stat().st_nlink == 1 for p in files), 'unexpected files')
    path = directory / 'receipt.json'
    receipt_bytes = path.read_bytes()
    require(hashlib.sha256(receipt_bytes).hexdigest() == receipt_hash, 'return digest')
    receipt = json.loads(receipt_bytes)
    archive_hash, manifest_hash = digest(directory / ZIP), digest(directory / MANIFEST)
    require((directory / 'SHA256SUMS').read_bytes() == checksums(archive_hash, manifest_hash), 'return checksums')
    require(receipt == dict(commit=commit, stage=stage_hash, archive=archive_hash,
                            manifest=manifest_hash, notary=str(uuid.UUID(receipt['notary']))), 'return receipt')


def qualify(directory, commit, stage_hash, receipt_hash):
    verify_return(directory, commit, stage_hash, receipt_hash)
    with tempfile.TemporaryDirectory() as tmp:
        run('ditto', '-x', '-k', directory / ZIP, tmp)
        app = Path(tmp) / FINAL
        require(list(Path(tmp).iterdir()) == [app] and not app.is_symlink(), 'single app required')
        signed(app)
        run('xcrun', 'stapler', 'validate', app)
        run('spctl', '--assess', '--type', 'execute', '--verbose=4', app)
        run(SCRIPTS / 'smoke_packaged_mcp_roundtrip.sh', app, 'Make Work QA', directory / MANIFEST,
            env=dict(os.environ, REPOPROMPT_EXPECTED_ARCHITECTURES=ARCHS))
    verify_return(directory, commit, stage_hash, receipt_hash)


if __name__ == '__main__':
    command, *args = sys.argv[1:]
    if command == 'requirement':
        print(REQUIREMENT)
    elif command == 'context':
        context(os.environ)
        reviewed(os.environ['RELEASE_COMMIT'])
    elif command == 'identity':
        selected = identity(output('security', 'find-identity', '-v', '-p', 'codesigning').decode())
        profile_check(plistlib.loads(Path(args[0]).read_bytes()), selected)
        print(selected)
    elif command == 'candidate':
        candidate(Path(args[0]))
    elif command == 'signed':
        signed(Path(args[0]), args[1])
    elif command == 'stage':
        stage(Path(args[0]).absolute(), args[1])
    elif command in ('check', 'sign'):
        archive, commit, checksum = args[:3]
        process(Path(archive), commit, checksum, Path(args[3]).absolute() if command == 'sign' else None)
    elif command == 'finish':
        finish(Path(args[0]), Path(args[1]), args[2], args[3], json.load(sys.stdin))
    elif command == 'verify-return':
        verify_return(Path(args[0]), *args[1:])
    elif command == 'qualify':
        qualify(Path(args[0]), *args[1:])
    else:
        raise SystemExit('unknown Make Work command')
