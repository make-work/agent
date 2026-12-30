#!/usr/bin/env python3
"""Trusted Make Work driver. Never import, source or execute anything from the stage."""
from __future__ import annotations

import base64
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

if __name__ == '__main__':
    sys.path.insert(0, str(Path(__file__).resolve().parent))
import product_identity

SCRIPTS = Path(__file__).resolve().parent
ROOT = SCRIPTS.parent
TEAM = 'USTGZADT6L'
BUNDLE = 'dev.minibrain.agent'
LABEL = f'Developer ID Application: Make Work Ltd ({TEAM})'


def requirement(identifier):
    return (f'anchor apple generic and identifier "{identifier}" and certificate leaf[subject.OU] = "{TEAM}" '
            'and certificate leaf[field.1.2.840.113635.100.6.1.13] exists')


REQUIREMENT = requirement(BUNDLE)
# The names packaging, signing and delivery share. The signing requirements above and the
# Sparkle pins below are trust decisions and never derive from these.
AGENT = product_identity.IDENTITIES[product_identity.MINIBRAIN_AGENT, 'release']
STAGE = 'RepoPrompt'
EXECUTABLE = AGENT.executable
HELPER = AGENT.helper
HELPER_IDENTIFIER = 'repoprompt-mcp'
BUILD = Path('.build/release')
DEBUG_SYMBOLS = Path('.build/debug-symbols/release')
APP = BUILD / f'{STAGE}.app'
PRODUCT = AGENT.display_name
FINAL = f'{AGENT.support_directory}.app'
# An unsigned candidate must not run as the product, so it carries an identifier no build accepts.
CANDIDATE_BUNDLE = BUNDLE + '.candidate'
CASK = 'minibrain-agent'
# The cask that installs builds up to 67. Both apps use this bundle identifier, so only one may be installed.
EARLIER_CASK = 'make-work-agent'
MANIFEST = f'{STAGE}-artifact-manifest.json'
ZIP = 'MakeWork-signed.zip'
DMG = 'Minibrain-Agent-arm64.dmg'
DSYMS = 'MakeWork-dSYMs-arm64.zip'
DMG_ID = BUNDLE + '.dmg'
ARCHS = 'arm64'
FLOOR = 44
FEED = 'https://raw.githubusercontent.com/make-work/agent-updates/minibrain-agent/stable/appcast.xml'
# Builds up to 67 read this feed. RepoPrompt CE still names it but cannot start the updater.
REPOPROMPT_CE_FEED = 'https://raw.githubusercontent.com/make-work/agent-updates/main/stable/appcast.xml'
PUBLIC_KEY = 'yA5f285WxOqZNz9yHjx6tw0sSjO4jr9gXPVgqOsN6+U='
MIN_OS = '14.0'


def plist_identity(product, configuration):
    """Product registrations in Info.plist that no build setting supplies."""
    identity = product_identity.IDENTITIES[product, configuration]
    # Release and debug builds of RepoPrompt CE share these names.
    ce = product == product_identity.REPOPROMPT_CE
    name = 'RepoPrompt CE' if ce else identity.display_name
    update_name = 'Minibrain Agent' if ce else name  # Preserve the existing CE template value.
    return {'__PRODUCT_NAME__': name, '__SENTENCE_NAME__': name if ce else 'Agent',
            '__URL_NAME__': identity.url_name, '__URL_SCHEME__': identity.url_scheme,
            '__DOCUMENT_TYPE__': identity.document_type, '__UPDATE_FEED__': product_feed(product), '__UPDATE_NAME__': update_name}


def product_feed(product):
    return {product_identity.REPOPROMPT_CE: REPOPROMPT_CE_FEED, product_identity.MINIBRAIN_AGENT: FEED}[product]


def render_info_plist(template, fields, product=product_identity.REPOPROMPT_CE, configuration='release'):
    """Render the reviewed template for packaging and for the staged-release comparison."""
    text = template.read_text(encoding='utf-8')
    for token, value in {**fields, **plist_identity(product, configuration)}.items():
        text = text.replace(token, value)
    unresolved = sorted(set(re.findall('__[A-Z0-9_]+__', text)))
    require(not unresolved, f'unresolved Info.plist fields: {unresolved}')
    if product == product_identity.REPOPROMPT_CE:
        return text
    # MCP uses a UNIX socket and no Bonjour service. Only Remote reaches the local network.
    info = plistlib.loads(text.encode())
    del info['NSBonjourServices']
    info['NSLocalNetworkUsageDescription'] = (
        "Agent uses the local network when you turn on Remote, so your paired devices can connect directly.")
    return plistlib.dumps(info).decode()


def build_number():
    number = os.environ.get('MAKEWORK_BUILD', '')
    require(re.fullmatch('[1-9][0-9]{0,3}', number) and int(number) > 88, 'workflow build number')
    return number


def release_numbers():
    build = int(build_number())
    release, attempt = (os.environ.get(key, '') for key in ('MAKEWORK_RELEASE', 'MAKEWORK_ATTEMPT'))
    require(all(re.fullmatch('[1-9][0-9]{0,3}', s) for s in (release, attempt))
            and 89 <= int(release) <= build - int(attempt) + 1, 'workflow release numbers')
    return dict(build=build, release=int(release), attempt=int(attempt))


def signed_numbers():
    fields = dict(CFBundleVersion=build_number())
    if os.environ.get('MAKEWORK_RELEASE') or os.environ.get('MAKEWORK_ATTEMPT'):
        fields['MakeWorkRelease'] = str(release_numbers()['release'])
    return fields


def canonical(value, size):
    raw = base64.b64decode(value, validate=True)
    require(len(raw) == size and base64.b64encode(raw).decode() == value, 'invalid Sparkle encoding')
    return value


def policy(info, product=product_identity.MINIBRAIN_AGENT, configuration='release'):
    identity = plist_identity(product, configuration)
    feed = identity['__UPDATE_FEED__']
    upstream = json.loads((SCRIPTS / 'apple_identity_policy.json').read_bytes())['sparkle'].values()
    require(canonical(PUBLIC_KEY, 32) not in upstream and feed not in upstream, 'upstream Sparkle policy')
    require(len(set(base64.b64decode(PUBLIC_KEY))) > 1, 'degenerate Sparkle key')
    expected = dict(SUFeedURL=feed, SUPublicEDKey=PUBLIC_KEY, SUBundleName=identity['__UPDATE_NAME__'], LSMinimumSystemVersion=MIN_OS,
                    SUVerifyUpdateBeforeExtraction=True, SURequireSignedFeed=True, SUSignedFeedFailureExpirationInterval=0,
                    SUEnableAutomaticChecks=False, SUAutomaticallyUpdate=False, SUAllowsAutomaticUpdates=False)
    require(all(type(info.get(k)) is type(v) and info[k] == v for k, v in expected.items()), 'Sparkle policy')


def require(ok, reason):
    if not ok:
        raise SystemExit(f'Make Work validation failed: {reason}')


def child_env():
    # Filter names before looking up values, including during pre-sign checks.
    return {key: os.environ[key] for key in os.environ if key != 'MAKEWORK_SPARKLE_SEED'}


def run(*args, **kwargs):
    if 'env' not in kwargs:
        kwargs['env'] = child_env()
    subprocess.run(args, check=True, cwd=ROOT, **kwargs)


def output(*args):
    return subprocess.check_output(args, cwd=ROOT, env=child_env())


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
    forbidden = ('REPOPROMPT_STABLE_', 'REPOPROMPT_TIP_', 'REPOPROMPT_IDENTITY_',
                 'EXPECTED_', 'ROLLOUT_', 'LOCAL_SIGNING_', 'LOCAL_SELF_SIGNED')
    require(not any(k.startswith(forbidden) for k in env) and not set(env).intersection({
        'BUNDLE_ID', 'SIGNING_TEAM_ID', 'RELEASE_TAG', 'RELEASE_ALLOW_ADHOC_SIGNING', 'CODESIGN', 'LIPO',
        'REPOPROMPT_RELEASE_BUILD_NUMBER_OVERRIDE', 'REPOPROMPT_GENERATE_DSYMS',
        'REPOPROMPT_RELEASE_ARCHS', 'REPOPROMPT_CODEX_ARCH', 'REPOPROMPT_EXPECTED_ARCHITECTURES',
        'REPOPROMPT_CONTROL_PLANE_SCRIPTS_DIR', 'MAKEWORK_PRODUCT'}), 'mixed release context')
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
    for name in (EXECUTABLE, HELPER):
        binary = app / 'Contents/MacOS' / name
        require(output('lipo', '-archs', binary).decode().split() == [ARCHS], f'{name} architectures')


def product_metadata(app, info, bundle):
    """The package is this product throughout, and nothing else registers or runs from it."""
    binaries = app / 'Contents/MacOS'
    links = product_identity.helper_links(app / 'Contents', HELPER)
    expected_names = {EXECUTABLE, HELPER} | {path.name for path in links if path.parent == binaries}
    require({path.name for path in binaries.iterdir()} == expected_names, 'executable inventory')
    for name in (EXECUTABLE, HELPER):
        path = binaries / name
        require(path.is_file() and not path.is_symlink() and os.access(path, os.X_OK), 'invalid executable')
    for link, target in links.items():
        require(link.is_symlink() and os.readlink(link) == target, 'invalid helper link')
    expected = dict(CFBundleIdentifier=bundle, CFBundleExecutable=EXECUTABLE, CFBundleName=PRODUCT, CFBundleDisplayName=PRODUCT)
    require(all(info.get(key) == value for key, value in expected.items()), 'product names')
    require([scheme for entry in info['CFBundleURLTypes'] for scheme in entry['CFBundleURLSchemes']] == [AGENT.url_scheme]
            and [entry['UTTypeIdentifier'] for entry in info['UTExportedTypeDeclarations']] == [AGENT.document_type]
            and 'NSBonjourServices' not in info, 'product registrations')


def candidate(app):
    check_architectures(app)
    info = plistlib.loads((app / 'Contents/Info.plist').read_bytes())
    policy(info)
    product_metadata(app, info, CANDIDATE_BUNDLE)
    require(info['RepoPromptIdentityMigrationPhase'] == 'disabled'
            and info['RepoPromptSigningMode'] == 'release-candidate-adhoc', 'candidate markers')
    run('codesign', '--verify', '--deep', '--strict', '--all-architectures', app)
    for executable in (app, app / 'Contents/MacOS' / HELPER):
        for arch in ARCHS.split(','):
            details = subprocess.check_output(['codesign', '-dv', '--arch', arch, '--verbose=4', executable], stderr=subprocess.STDOUT)
            require(b'Signature=adhoc' in details.splitlines(), 'expected ad-hoc candidate')
    # Sparkle is discarded in full and replaced from the reviewed checkout. Codex is
    # checked against the pinned inventory by validate_staged_release.sh.
    for path in app.rglob('*'):
        relative = path.relative_to(app).as_posix()
        require(path.name not in {'embedded.provisionprofile', 'RepoPromptIdentityAnchor'}, 'profile or anchor in stage')
        if (path.is_symlink() or not path.is_file() or relative in {f'Contents/MacOS/{EXECUTABLE}', f'Contents/MacOS/{HELPER}'}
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
    for name in (EXECUTABLE, HELPER):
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
    helper = app / 'Contents/MacOS' / HELPER
    require(helper.is_file() and not helper.is_symlink(), 'invalid MCP helper')
    check_architectures(app)
    run('codesign', '--verify', '--strict', '--all-architectures', '-R=' + requirement(HELPER_IDENTIFIER), helper)
    info = plistlib.loads((app / 'Contents/Info.plist').read_bytes())
    policy(info)
    if os.environ.get('GITHUB_ACTIONS') == 'true':
        require({k: info[k] for k in ('CFBundleVersion', 'MakeWorkRelease') if k in info} == signed_numbers(),
                'signed build or release number')
    product_metadata(app, info, BUNDLE)
    require(info['RepoPromptSigningMode'] == 'makework-developer-id'
            and info['RepoPromptIdentityMigrationPhase'] == 'disabled'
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


def archive_dsyms(destination, commit):
    reviewed(commit)
    require(not destination.exists(), 'existing debug symbols archive')
    run('bash', '-ec',
        'source "$1"; configure_release_dsym_mappings "$2" "$5"; '
        'verify_release_dsym_uuids_before_signing "$3" "$4" "${RELEASE_DSYM_MAPPINGS[@]}"',
        'makework-dsyms', SCRIPTS / 'release_debug_symbols.sh', EXECUTABLE, ROOT / DEBUG_SYMBOLS, ROOT / APP, HELPER)
    run('ditto', '-c', '-k', '--norsrc', ROOT / DEBUG_SYMBOLS, destination)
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
        run('python3', SCRIPTS / 'extract_staged_release.py', local, base, STAGE, '--makework', umask=0o022)
        env = dict(child_env(), REPOPROMPT_APPROVED_SOURCE_ROOT=str(ROOT), REPOPROMPT_RELEASE_SOURCE_ROOT=str(base),
                   RELEASE_COMMIT=commit)
        if destination is None:
            run(SCRIPTS / 'validate_staged_release.sh', '--makework', env=env)
            candidate(base / APP)
            return
        before = plistlib.loads((base / APP / 'Contents/Info.plist').read_bytes())
        if os.environ.get('GITHUB_ACTIONS') == 'true':
            require('MakeWorkRelease' not in before, 'unexpected candidate release number')
            before.update(signed_numbers())
        run(SCRIPTS / 'sign_staged_release.sh', '--makework', env=env, umask=0o022)
        before.update(CFBundleIdentifier=BUNDLE, RepoPromptSigningMode='makework-developer-id',
                      RepoPromptDebugSecureStorageBackend='keychain')
        require(before == plistlib.loads((base / APP / 'Contents/Info.plist').read_bytes()), 'unexpected plist changes')
        run('ditto', base / APP, destination, umask=0o022)


def submission(result):
    require(result.get('status') == 'Accepted', 'notarization not accepted')
    return str(uuid.UUID(result['id']))


def checksums(archive_hash, manifest_hash, dmg_hash):
    return f'{archive_hash}  {ZIP}\n{manifest_hash}  {MANIFEST}\n{dmg_hash}  {DMG}\n'.encode()


def sign_dmg(app, directory):
    selected = identity(output('security', 'find-identity', '-v', '-p', 'codesigning').decode())
    signed(app, selected)
    image = directory / DMG
    with tempfile.TemporaryDirectory() as tmp:
        source = Path(tmp) / 'payload'
        source.mkdir()
        source.chmod(0o755)
        run('ditto', app, source / FINAL, umask=0o022)
        (source / 'Applications').symlink_to('/Applications')
        run('hdiutil', 'create', '-fs', 'HFS+', '-format', 'UDZO', '-volname', PRODUCT,
            '-srcfolder', source, image, umask=0o022)
    run('codesign', '--sign', selected, '--timestamp', '--identifier', DMG_ID, image)
    run('codesign', '--verify', '--strict', '-R=' + requirement(DMG_ID), image)


def finish(app, directory, result):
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
    (directory.parent / 'app-notary-id').write_text(notary_id)


def finish_dmg(directory, commit, stage_hash, result):
    dmg_notary = submission(result)
    notary_id = str(uuid.UUID((directory.parent / 'app-notary-id').read_text()))
    image = directory / DMG
    run('xcrun', 'stapler', 'staple', image, umask=0o022)
    image.chmod(0o644)
    run('xcrun', 'stapler', 'validate', image)
    receipt = dict(commit=commit, stage=stage_hash, archive=digest(directory / ZIP), manifest=digest(directory / MANIFEST),
                   notary=notary_id, dmg=digest(image), dmg_notary=dmg_notary)
    for name, data in [('SHA256SUMS', checksums(receipt['archive'], receipt['manifest'], receipt['dmg'])),
                       ('receipt.json', (json.dumps(receipt, sort_keys=True) + '\n').encode())]:
        with (directory / name).open('xb') as stream:
            stream.write(data)
            os.fchmod(stream.fileno(), 0o644)


def verify_manifest(directory, build, version):
    manifest = json.loads((directory / MANIFEST).read_bytes())
    require(manifest['bundle'] == dict(identifier=BUNDLE, build_number=str(build), marketing_version=version,
            signing_mode='makework-developer-id', architecture_policy='host-native', architectures=[ARCHS]),
            'signed manifest')


def verify_return(directory, commit, stage_hash, receipt_hash):
    reviewed(commit)
    require(directory.is_dir() and not directory.is_symlink(), 'invalid return directory')
    files = list(directory.iterdir())
    require({p.name for p in files} == {ZIP, DMG, MANIFEST, 'SHA256SUMS', 'receipt.json'} and
            all(not p.is_symlink() and p.is_file() and p.stat().st_nlink == 1 for p in files), 'unexpected files')
    if os.environ.get('GITHUB_ACTIONS') == 'true':
        verify_manifest(directory, build_number(), marketing())
    path = directory / 'receipt.json'
    receipt_bytes = path.read_bytes()
    require(hashlib.sha256(receipt_bytes).hexdigest() == receipt_hash, 'return digest')
    receipt = json.loads(receipt_bytes)
    archive_hash, manifest_hash = digest(directory / ZIP), digest(directory / MANIFEST)
    dmg_hash = digest(directory / DMG)
    require((directory / 'SHA256SUMS').read_bytes() == checksums(archive_hash, manifest_hash, dmg_hash), 'return checksums')
    require(receipt == dict(commit=commit, stage=stage_hash, archive=archive_hash,
                            manifest=manifest_hash, notary=str(uuid.UUID(receipt['notary'])),
                            dmg=dmg_hash, dmg_notary=str(uuid.UUID(receipt['dmg_notary']))), 'return receipt')


def verify_dmg(directory):
    image = directory / DMG
    run('codesign', '--verify', '--strict', '-R=' + requirement(DMG_ID), image)
    run('xcrun', 'stapler', 'validate', image)
    run('spctl', '-a', '-t', 'open', '--context', 'context:primary-signature', '-v', image)
    with tempfile.TemporaryDirectory() as tmp:
        mount = Path(tmp) / 'volume'
        mount.mkdir()
        run('hdiutil', 'attach', '-nobrowse', '-readonly', '-mountpoint', mount, image)
        try:
            link = mount / 'Applications'
            app = mount / FINAL
            require(link.is_symlink() and os.readlink(link) == '/Applications', 'Applications link')
            require(app.is_dir() and not app.is_symlink(), 'mounted app')
            require({p.name for p in mount.iterdir() if not p.name.startswith('.')} == {FINAL, 'Applications'},
                    'unexpected image contents')
            signed(app)
            run('xcrun', 'stapler', 'validate', app)
            run(SCRIPTS / 'write_app_artifact_manifest.py', 'verify', '--app', app,
                '--manifest', directory / MANIFEST, '--expected-architectures', ARCHS)
        finally:
            run('hdiutil', 'detach', mount)


def marketing():
    return output('bash', '-ec', 'source Scripts/load_release_metadata.sh; load_release_metadata .; echo "$MARKETING_VERSION"').decode().strip()


def alpha_tag(version, commit, numbers, requested):
    return validate_tag(requested or f"v{version}-b{numbers['release']}.{numbers['attempt']}-{commit[:8]}")


def release_tag(directory, requested, numbers=None):
    if not requested:
        bundle = json.loads((directory / MANIFEST).read_bytes())['bundle']
        commit = json.loads((directory / 'receipt.json').read_bytes())['commit']
        if numbers is not None:
            require(bundle['build_number'] == str(numbers['build']), 'release tag build')
            return alpha_tag(bundle['marketing_version'], commit, numbers, requested)
        requested = f"v{bundle['marketing_version']}-b{bundle['build_number']}-{commit[:8]}"
    return validate_tag(requested)


def validate_tag(requested):
    require(re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9._-]{0,63}', requested)
            and '..' not in requested and not requested.lower().endswith(('.', '.lock'))
            and not requested.lower().startswith('tip-') and requested.upper() not in ('HEAD', 'AUTO_MERGE', 'BISECT_LOG')
            and not re.fullmatch(r'(?i)[a-f0-9]{4,64}|.*_HEAD', requested), 'invalid release tag')
    return requested


def render_cask(directory, requested, promoted_digest=None):
    if promoted_digest is None:
        tag = release_tag(directory, requested)
        expected = json.loads((directory / 'receipt.json').read_bytes())['dmg']
    else:
        # Promotion pins the public DMG via the completed qualification record, not an expiring receipt.
        tag = validate_tag(requested)
        expected = promoted_digest
    sha = digest(directory / DMG)
    require(sha == expected, 'cask image digest')
    return f"""cask "{CASK}" do
  version "{tag}"
  sha256 "{sha}"

  url "https://github.com/make-work/agent/releases/download/#{{version}}/{DMG}"
  name "{PRODUCT}"
  desc "{PRODUCT} for Apple Silicon"
  homepage "https://github.com/make-work/agent"

  auto_updates true
  conflicts_with cask: "{EARLIER_CASK}"
  depends_on arch: :arm64

  app "{FINAL}"
end
"""


def qualify(directory, commit, stage_hash, receipt_hash):
    verify_return(directory, commit, stage_hash, receipt_hash)
    verify_dmg(directory)
    with tempfile.TemporaryDirectory() as tmp:
        run('ditto', '-x', '-k', directory / ZIP, tmp)
        app = Path(tmp) / FINAL
        require(list(Path(tmp).iterdir()) == [app] and not app.is_symlink(), 'single app required')
        signed(app)
        run('xcrun', 'stapler', 'validate', app)
        run('spctl', '--assess', '--type', 'execute', '--verbose=4', app)
        run(SCRIPTS / 'smoke_packaged_mcp_roundtrip.sh', app, 'Make Work QA', directory / MANIFEST, product_identity.MINIBRAIN_AGENT,
            env=dict(os.environ, REPOPROMPT_EXPECTED_ARCHITECTURES=ARCHS))
    verify_return(directory, commit, stage_hash, receipt_hash)


if __name__ == '__main__':
    command, *args = sys.argv[1:]
    if command == 'requirement':
        print(REQUIREMENT)
    elif command == 'build-number':
        print(build_number())
    elif command == 'policy':
        template, product = Path(args[0]), args[1]
        fields = dict.fromkeys(re.findall('__[A-Z0-9_]+__', template.read_text(encoding='utf-8')), 'preflight')
        for configuration in ('release', 'debug'):
            policy(plistlib.loads(render_info_plist(template, fields, product, configuration).encode()), product, configuration)
    elif command == 'render-plist':
        template, destination, product, configuration, *fields = args
        rendered = render_info_plist(Path(template), dict(field.split('=', 1) for field in fields), product, configuration)
        Path(destination).write_text(rendered, encoding='utf-8')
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
    elif command == 'archive-dsyms':
        archive_dsyms(Path(args[0]).absolute(), args[1])
    elif command in ('check', 'sign'):
        archive, commit, checksum = args[:3]
        process(Path(archive), commit, checksum, Path(args[3]).absolute() if command == 'sign' else None)
    elif command == 'finish':
        finish(Path(args[0]), Path(args[1]), json.load(sys.stdin))
    elif command == 'sign-dmg':
        sign_dmg(Path(args[0]), Path(args[1]))
    elif command == 'finish-dmg':
        finish_dmg(Path(args[0]), args[1], args[2], json.load(sys.stdin))
    elif command == 'validate-tag':
        validate_tag(args[0])
    elif command == 'release-tag':
        print(release_tag(Path(args[0]), args[1]))
    elif command == 'render-cask':
        print(render_cask(Path(args[0]), *args[1:]), end='')
    elif command == 'verify-return':
        verify_return(Path(args[0]), *args[1:])
    elif command == 'qualify':
        qualify(Path(args[0]), *args[1:])
    else:
        raise SystemExit('unknown Make Work command')
