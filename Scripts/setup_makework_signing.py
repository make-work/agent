#!/usr/bin/env python3
"""Check signing policy or interactively provision the empty signing environment."""
from contextlib import contextmanager
import base64
import getpass
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import stat
import subprocess
import sys
import uuid
import warnings

# Isolated mode excludes the script directory. Import only the adjacent reviewed policy.
if __name__ == '__main__':
    sys.path.insert(0, str(Path(__file__).resolve().parent))
import makework_artifact as mw

REPO = 'make-work/agent'
ENV = 'makework-signing'
BASE = f'repos/{REPO}/environments/{ENV}'
NAMES = ('DEVELOPER_ID_APPLICATION_P12_BASE64', 'DEVELOPER_ID_APPLICATION_P12_PASSWORD',
         'REPOPROMPT_CE_PROVISIONING_PROFILE_BASE64', 'NOTARYTOOL_PRIVATE_KEY_BASE64',
         'NOTARYTOOL_KEY_ID', 'NOTARYTOOL_ISSUER_ID')


def require(condition):
    if not condition:
        raise ValueError('precondition failed')


def gh(*args, data=b''):
    # Ignore host overrides, debug tracing, tokens and other ambient gh options.
    env = dict(HOME=os.environ['HOME'], PATH='/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin',
               GH_HOST='github.com', GH_PROMPT_DISABLED='1', GH_NO_UPDATE_NOTIFIER='1')
    return subprocess.run(['gh', *args], env=env, cwd='/', input=data, capture_output=True, check=True).stdout


def api(path):
    return json.loads(gh('api', '--hostname', 'github.com', path))


class CheckFailure(ValueError):
    pass


@contextmanager
def evidence(label):
    # Only fixed stage labels cross the CLI boundary. Never echo an API response.
    try:
        yield
    except (ValueError, KeyError, TypeError, IndexError, OSError, subprocess.SubprocessError):
        raise CheckFailure(label) from None


def graphql_bypass_check(reviewed_sha):
    query = '''query {
      repository(owner: "make-work", name: "agent") {
        nameWithOwner
        defaultBranchRef {
          name target { oid }
          branchProtectionRule { bypassPullRequestAllowances(first: 1) { totalCount } }
        }
      }
    }'''
    response = json.loads(gh('api', '--hostname', 'github.com', 'graphql', '-f', 'query=' + query))
    require('errors' not in response)
    repo = response['data']['repository']
    ref = repo['defaultBranchRef']
    require(repo['nameWithOwner'] == REPO and ref['name'] == 'main' and ref['target']['oid'] == reviewed_sha)
    count = ref['branchProtectionRule']['bypassPullRequestAllowances']['totalCount']
    require(type(count) is int and count == 0)


def main_protection(reviewed_sha):
    with evidence('classic main protection, force pushes and deletion'):
        rule = api(f'repos/{REPO}/branches/main/protection')
        require(rule['enforce_admins']['enabled'] is True and rule['allow_force_pushes']['enabled'] is False
                and rule['allow_deletions']['enabled'] is False)
    with evidence('solo PR review count and last push approval'):
        reviews = rule['required_pull_request_reviews']
        count = reviews['required_approving_review_count']
        require(type(count) is int and count == 0 and reviews['require_last_push_approval'] is False)
    if 'bypass_pull_request_allowances' in reviews:
        with evidence('REST PR bypass allowances'):
            bypass = reviews['bypass_pull_request_allowances']
            require(all(bypass[key] == [] for key in ('users', 'teams', 'apps')))
    else:
        with evidence('GraphQL main revision and PR bypass allowances'):
            graphql_bypass_check(reviewed_sha)
    with evidence('push restrictions and sole administrator'):
        push = rule['restrictions']
        require(push['teams'] == [] and push['apps'] == [] and [u['login'] for u in push['users']] == ['crstdr'])
        admins = api(f'repos/{REPO}/collaborators?permission=admin&per_page=100')
        require([u['login'] for u in admins] == ['crstdr'])


def preflight(existing, ids, reviewed_sha, *, read_only=False, updates=False):
    with evidence('independently reviewed full SHA'):
        require(re.fullmatch('[0-9a-f]{40}', reviewed_sha) and reviewed_sha != '0' * 40)
    with evidence('public repository and default branch'):
        repo = api('repos/' + REPO)
        require(repo['full_name'] == REPO and repo['default_branch'] == 'main' and repo['archived'] is False
                and repo['visibility'] == 'public' and repo['private'] is False)
    with evidence('protected main branch and reviewed SHA'):
        branch = api('repos/' + REPO + '/branches/main')
        require(branch['name'] == 'main' and branch['protected'] is True and branch['commit']['sha'] == reviewed_sha)
    main_protection(reviewed_sha)
    current = environment(repo, ENV, existing, ids, reviewed_sha, read_only)
    if updates:
        seen = {current[1]}
        for name, secret in [('makework-sparkle-signing', 'MAKEWORK_SPARKLE_SEED'),
                             ('makework-updates-publish', 'MAKEWORK_UPDATES_TOKEN')]:
            seen.add(environment(repo, name, {secret}, None, reviewed_sha)[1])
        with evidence('distinct signing and publishing environments'):
            require(len(seen) == 3)
    return current


def environment(repo, name, existing, ids, reviewed_sha, read_only=False):
    base = BASE if name == ENV else f'repos/{REPO}/environments/{name}'
    with evidence('signing environment, reviewer and admin bypass'):
        env = api(base)
        require(env['name'] == name and env['can_admins_bypass'] is False)
        policy = env['deployment_branch_policy']
        require(len(policy) == 2 and policy['protected_branches'] is False and policy['custom_branch_policies'] is True)
        require(isinstance(env['protection_rules'], list))
        rules = [r for r in env['protection_rules'] if r['type'] == 'required_reviewers']
        require(not rules or (len(rules) == 1 and rules[0]['reviewers'] == []))
    with evidence('main-only deployment policy'):
        policies = api(base + '/deployment-branch-policies')
        require(type(policies['total_count']) is int and policies['total_count'] == len(policies['branch_policies']) == 1)
        policy = policies['branch_policies'][0]
        require(policy['type'] == 'branch' and policy['name'] == 'main')
    with evidence('environment secret inventory'):
        secrets = api(base + '/secrets')
        require(isinstance(secrets['secrets'], list))
        names = {s['name'] for s in secrets['secrets']}
        require(type(secrets['total_count']) is int and secrets['total_count'] == len(secrets['secrets']) == len(names))
        require(names == existing or (read_only and names == set(NAMES)))
    with evidence('repository and environment identity'):
        current = (repo['id'], env['id'], reviewed_sha)
        require(all(type(i) is int and i > 0 for i in current[:2]) and (ids is None or current == ids))
        return current


def external_file(path, suffix):
    require(path.is_absolute() and path.suffix == suffix and path == path.resolve(strict=True))
    require(mw.ROOT not in path.parents and not any((p / '.git').exists() for p in path.parents))
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), 'rb') as stream:
        info = os.fstat(stream.fileno())
        require(stat.S_ISREG(info.st_mode) and info.st_nlink == 1 and info.st_uid == os.getuid()
                and not info.st_mode & 0o022 and 0 < info.st_size <= 36 * 1024)
        data = stream.read(36 * 1024 + 1)
        require(len(data) == info.st_size)
        return data


def inspect_bytes(command, data, descriptors=()):
    # Neither diagnostics nor decoded material may reach a terminal or temporary file.
    return subprocess.run(command, input=data, pass_fds=descriptors, capture_output=True, check=True,
                          cwd='/', env={'PATH': '/usr/bin:/bin'}, timeout=20)


def encrypted_export(p12, password):
    require(0 < len(password) <= 255 and not any(c in password for c in (b'\0', b'\n', b'\r')))
    reader, writer = os.pipe()
    with os.fdopen(reader, 'rb') as pipe:
        with os.fdopen(writer, 'wb') as sink:
            sink.write(password + b'\n')
        result = inspect_bytes(['/usr/bin/openssl', 'pkcs12', '-clcerts', '-info', '-nodes',
                                '-passin', f'fd:{reader}'], p12, (pipe.fileno(),))
    require(re.search(rb'(?im)^MAC (?:verified OK|Iteration )|^MAC: ', result.stderr))
    require(len(re.findall(rb'(?im)^Shrouded Keybag:', result.stderr)) == 1
            and not re.search(rb'(?im)^Key bag', result.stderr))
    certs = re.findall(rb'-----BEGIN CERTIFICATE-----.*?-----END CERTIFICATE-----', result.stdout, re.S)
    keys = re.findall(rb'-----BEGIN (?:RSA |EC )?PRIVATE KEY-----.*?-----END (?:RSA |EC )?PRIVATE KEY-----', result.stdout, re.S)
    require(len(certs) == len(keys) == 1)
    return certs[0], keys[0]


def validate_inputs(p12, password, profile, p8):
    cert, key = encrypted_export(p12, password)
    def openssl(data, *args):
        return inspect_bytes(['/usr/bin/openssl', *args], data).stdout

    public = openssl(cert, 'x509', '-noout', '-pubkey')
    require(public and public == openssl(key, 'pkey', '-pubout', '-passin', 'pass:'))
    subject = openssl(cert, 'x509', '-noout', '-subject', '-nameopt', 'RFC2253').decode().strip()
    parts = re.sub(r'^subject=\s*', '', subject).split(',')
    require('CN=' + mw.LABEL in parts and 'OU=' + mw.TEAM in parts)
    openssl(cert, 'x509', '-noout', '-checkend', '0')
    require(b'1.2.840.113635.100.6.1.13:' in openssl(cert, 'x509', '-noout', '-text'))
    der = openssl(cert, 'x509', '-outform', 'DER')
    decoded = plistlib.loads(inspect_bytes(['/usr/bin/security', 'cms', '-D'], profile).stdout)
    require(der in decoded['DeveloperCertificates'])
    mw.profile_check(decoded, hashlib.sha1(der).hexdigest().upper())
    require(p8.startswith(b'-----BEGIN PRIVATE KEY-----') and openssl(p8, 'pkey', '-pubout', '-passin', 'pass:'))


def inputs():
    warnings.simplefilter('error', getpass.GetPassWarning)
    def hidden(label):
        return getpass.getpass(label + ': ')

    def file(label, suffix):
        path = Path(hidden(label + ' absolute path'))
        return path, external_file(path, suffix)

    _, p12 = file('Encrypted certificate export', '.p12')
    password = hidden('Export password').encode()
    _, profile = file('Developer ID profile', '.provisionprofile')
    path, key = file('App Store Connect team key', '.p8')
    match = re.fullmatch(r'AuthKey_([A-Z0-9]{10})', path.stem)
    require(match)
    issuer = str(uuid.UUID(hidden('Issuer UUID'))).encode()
    validate_inputs(p12, password, profile, key)
    return base64.b64encode(p12), password, base64.b64encode(profile), base64.b64encode(key), match[1].encode(), issuer


def provision(reviewed_sha):
    written = set()
    ids = preflight(written, None, reviewed_sha)
    values = inputs()
    require(len(values) == len(NAMES) and all(0 < len(v) <= 49152 and b'\n' not in v and b'\r' not in v for v in values))
    for name, value in zip(NAMES, values):
        preflight(written, ids, reviewed_sha)
        gh('secret', 'set', name, '-R', 'github.com/' + REPO, '-e', ENV, data=value)
        written.add(name)
    preflight(written, ids, reviewed_sha)


def main(args):
    if len(args) == 2 and args[0] in ('--check', '--check-updates'):
        try:
            updates = args[0] == '--check-updates'
            preflight(set(NAMES) if updates else set(), None, args[1], read_only=not updates, updates=updates)
        except CheckFailure as error:
            sys.exit(f'Check failed or evidence unavailable for {error}.')
        except (Exception, KeyboardInterrupt):
            sys.exit('Read-only check could not complete.')
        print('Read-only preflight passed. No secret values requested or written.')
        return
    if len(args) != 1 or not re.fullmatch('[0-9a-f]{40}', args[0]):
        sys.exit('Usage: setup_makework_signing.py [--check|--check-updates] REVIEWED_SHA')
    if 'CI' in os.environ or not sys.stdin.isatty() or not sys.stderr.isatty():
        sys.exit('Provisioning requires a local interactive terminal.')
    try:
        provision(args[0])
    except (Exception, KeyboardInterrupt):
        sys.exit('Stopped. Check protections, gh access and input formats. Partial writes may remain.')
    print('Six environment secret names verified.')


if __name__ == '__main__':
    main(sys.argv[1:])
