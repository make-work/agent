#!/usr/bin/env python3
"""Qualify an alpha, then explicitly promote the same release. One credential per invocation."""
import hashlib, json, os, re, subprocess, sys, tempfile, time
from contextlib import nullcontext
from email.utils import formatdate
from pathlib import Path
from urllib.error import HTTPError
from urllib.parse import urlparse
from urllib.request import HTTPRedirectHandler, Request, build_opener
from xml.etree import ElementTree
from xml.sax.saxutils import escape

if __name__ == '__main__':
    sys.path.insert(0, str(Path(__file__).resolve().parent))
import makework_artifact as mw
from makework_artifact import require, ZIP, DMG, MANIFEST

SOURCE, META = 'make-work/agent', 'make-work/agent-updates'
GENESIS = 'a439da765d6a6c1ae088dadbb4cbc098988ae9bc'
SOURCE_BRANCH, META_BRANCH, FROZEN_BRANCH = 'main', 'minibrain-agent', 'main'
# Build 67 is the last release that shared RepoPrompt CE's identity. Its feed stays at this exact commit on
# FROZEN_BRANCH for the copies that read it. META_BRANCH continues from the same commit with later builds.
ANCHOR = '23751510c69178c946a8550e730da09e8ac0b6e6'
ANCHOR_BUILD = 67
ANCHOR_XML_SHA256 = 'cdc6ed6c81283db6483011c647ab8d859f10aa04591bea4e2fb1e7d3700d3afe'
LAST_STABLE_ONLY = 86
XML, STABLE, ALPHA, LIMIT = 'appcast.xml', 'stable/appcast.xml', 'alpha/appcast.xml', 1 << 20
ALPHA_FEED = mw.FEED.rsplit('/', 2)[0] + '/' + ALPHA
CHANNEL = '<sparkle:channel>alpha</sparkle:channel>\n'
SIGNATURES = b'<!-- sparkle-signatures:\n'
FILES = (ZIP, DMG, MANIFEST, 'SHA256SUMS', XML)
# Builds before 80 published the DMG under this filename; history replay still validates them.
HISTORICAL_FILES = (ZIP, 'MakeWork-Agent-arm64.dmg', MANIFEST, 'SHA256SUMS', XML)
DOWNLOAD = f'https://github.com/{SOURCE}/releases/download/'
SPARKLE = 'http://www.andymatuschak.org/xml-namespaces/sparkle'
ENV = os.environ

def emit(name, value):
    with open(ENV['GITHUB_OUTPUT'], 'a') as out:
        print(f'{name}={value}', file=out)

def body(tag, build, size, signature, version, date, *, alpha=False, release=None):
    label = f'{escape(version)} ({build})' if release is None else f'{release} (build {build})'
    return f'''<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="{SPARKLE}">
<channel><title>{mw.PRODUCT}</title><item>
<title>{mw.PRODUCT} {label}</title>
<pubDate>{date}</pubDate>
{CHANNEL if alpha else ''}<sparkle:version>{build}</sparkle:version>
<sparkle:shortVersionString>{escape(version)}</sparkle:shortVersionString>
<sparkle:minimumSystemVersion>{mw.MIN_OS}</sparkle:minimumSystemVersion>
<enclosure url="{DOWNLOAD}{tag}/{ZIP}" length="{size}" type="application/octet-stream" sparkle:installationType="application" sparkle:edSignature="{mw.canonical(signature, 64)}"/>
</item></channel></rss>
'''.encode()

def split_feed(data):
    prefix, sep, trailer = data.partition(SIGNATURES)
    match = re.fullmatch(rb'edSignature: (\S+)\nlength: ([1-9][0-9]*)\n-->\n', trailer)
    require(len(data) <= LIMIT and sep and b'<!' not in prefix and b'\0' not in prefix and match
            and str(len(prefix)).encode() == match[2], 'feed framing')
    return prefix, mw.canonical(match[1].decode(), 64)

def verify(data, tag, build, size, archive=None, version=None, date=None, *, alpha=False, release=None):
    prefix, feed_signature = split_feed(data)
    with tempfile.TemporaryDirectory() as tmp:
        key, xml = Path(tmp)/'key', Path(tmp)/XML
        key.write_text(mw.PUBLIC_KEY)
        xml.write_bytes(prefix)
        verifier = ('xcrun', 'swift', mw.SCRIPTS/'verify_sparkle_signature.swift', key)
        mw.run(*verifier, feed_signature, xml)
        # Historical feeds retain their original OS floor and formatting.
        try:
            root = ElementTree.fromstring(prefix.decode())
        except (UnicodeError, ElementTree.ParseError):
            require(False, 'malformed appcast')
        ns = '{' + SPARKLE + '}'
        channel = root.find('channel')
        item = root.find('channel/item')
        require(root.tag == 'rss' and channel is not None and root.findall('.//channel') == [channel] and item is not None
                and root.findall('.//item') == [item], 'feed items')
        markers = root.findall('.//' + ns + 'channel')
        if alpha:
            marker = item.find(ns + 'channel')
            require(marker is not None and markers == [marker] and marker.text == 'alpha'
                    and not marker.attrib and len(marker) == 0, 'alpha channel')
        else:
            require(not markers, 'default channel')
        version_nodes = item.findall(ns + 'version')
        if release is not None:
            titles = item.findall('title')
            require(len(titles) == 1 and not len(titles[0]) and titles[0].text == f'{mw.PRODUCT} {release} (build {build})',
                    'feed release title')
        enclosure = item.find('enclosure')
        require(len(version_nodes) == 1 and version_nodes[0].text == str(build) and len(version_nodes[0]) == 0
                and enclosure is not None and root.findall('.//enclosure') == [enclosure]
                and enclosure.get('url') == f'{DOWNLOAD}{tag}/{ZIP}' and enclosure.get('length') == str(size)
                and enclosure.get('type') == 'application/octet-stream' and enclosure.get(ns + 'installationType') == 'application', 'feed enclosure')
        signature = mw.canonical(enclosure.get(ns + 'edSignature', ''), 64)
        if archive is not None:
            require(prefix == body(tag, build, size, signature, version, date, alpha=alpha, release=release), 'unexpected appcast')
            mw.run(*verifier, signature, archive)
        return signature

def sign(seed, archive, xml, tag, build, version, date, *, alpha, signature=None, release=None):
    def private(*args):
        result = subprocess.run(args, input=seed, capture_output=True, timeout=180)
        require(result.returncode == 0, 'Sparkle signer failed')
        return result.stdout.decode().strip()
    require(seed and private('xcrun', 'swift', mw.SCRIPTS/'derive_sparkle_public_key.swift', '-') == mw.PUBLIC_KEY, 'Sparkle key')
    signer = (mw.ROOT/'Vendor/Sparkle/bin/sign_update', '--ed-key-file', '-')
    require(alpha == (signature is None), 'enclosure signing mode')
    if alpha:
        signature = private(*signer, '-p', archive)
    xml.parent.mkdir()
    xml.write_bytes(body(tag, build, archive.stat().st_size, signature, version, date, alpha=alpha, release=release))
    private(*signer, '--disable-signing-warning', xml)
    emit('digest', mw.digest(xml))

def unique(pairs):
    require(len(dict(pairs)) == len(pairs), 'duplicate JSON keys')
    return dict(pairs)

def validate(record, *, allow_historical=False, allow_promotion=False, numbered=False):
    # The original qualification record and asset inventory never change on promotion.
    if allow_promotion and 'promotion' in record:
        record = record.copy()
        promotion = record.pop('promotion')
        require(set(promotion) == {'predecessor', 'xmlSha256', 'signature'}
                and re.fullmatch('[0-9a-f]{40}', promotion['predecessor'])
                and re.fullmatch('[0-9a-f]{64}', promotion['xmlSha256']), 'promotion record')
        mw.canonical(promotion['signature'], 64)
    allowed_assets = (set(FILES), set(HISTORICAL_FILES)) if allow_historical else (set(FILES),)
    keys = set('build tag commit predecessor runId qaId xmlId stageSha256 receiptSha256 assets'.split())
    if numbered:
        keys.update(('release', 'attempt'))
        require(all(type(record.get(k)) is int and 1 <= record[k] <= 9999 for k in ('release', 'attempt')),
                'release numbers')
    require(set(record) == keys
            and type(record['build']) is int and mw.FLOOR < record['build'] <= 9999 and set(record['assets']) in allowed_assets
            and all(re.fullmatch('[1-9][0-9]*', record[k]) for k in ('runId', 'qaId', 'xmlId'))
            and all(re.fullmatch('[0-9a-f]{40}', record[k]) for k in ('commit', 'predecessor'))
            and all(re.fullmatch('[0-9a-f]{64}', record[k]) for k in ('stageSha256', 'receiptSha256')), 'release record')
    mw.validate_tag(record['tag'])
    for asset in record['assets'].values():
        require(set(asset) == {'size', 'sha256'} and type(asset['size']) is int and asset['size'] > 0
                and re.fullmatch('[0-9a-f]{64}', asset['sha256']), 'asset record')

def read_state(git, sha):
    files = {}
    for entry in git('ls-tree', '-r', '-z', sha).split(b'\0')[:-1]:
        match = re.fullmatch(rb'100644 blob ([a-f0-9]{40})\t(state\.json|(?:stable|alpha)/appcast\.xml)', entry)
        require(match and match[2].decode() not in files, 'metadata tree')
        files[match[2].decode()] = match[1].decode()
    require('state.json' in files, 'missing state')
    state = json.loads(read_blob(git, files.pop('state.json')), object_pairs_hook=unique)
    require(isinstance(state, dict) and type(state.get('schema')) is int and state['schema'] in (1, 2, 3), 'state schema')
    legacy = state['schema'] == 1
    slots = ('stable', 'pending') if legacy else ('stable', 'alpha', 'pending')
    floors = ('highWater',) if legacy else ('stableHighWater', 'alphaHighWater')
    require(set(state) == {'schema', *slots, *floors} and (not legacy or ALPHA not in files)
            and all(type(state[k]) is int and mw.FLOOR <= state[k] <= 9999 for k in floors), 'state schema')
    for slot in slots:
        record = state[slot]
        if record is not None:
            require(isinstance(record, dict) and type(record.get('build')) is int, 'release record')
            validate(record, allow_historical=legacy, allow_promotion=not legacy and slot != 'alpha',
                     numbered=state['schema'] == 3 and record['build'] != 88)
    return state, files

def read_blob(git, oid):
    require(0 < int(git('cat-file', '-s', oid)) <= LIMIT, 'metadata blob size')
    return git('cat-file', 'blob', oid)

def channels(state):
    # Schema transitions piggyback on reservations. Never write a standalone migration.
    if state['schema'] >= 2:
        return state
    require(state['pending'] is None and state['stable'] and state['stable']['build'] == state['highWater'] == LAST_STABLE_ONLY,
            'expected completed B86 stable release')
    validate(state['stable'])  # Never carry a historical asset layout into schema 2.
    return dict(schema=2, stableHighWater=state['highWater'], alphaHighWater=state['highWater'],
                stable=state['stable'], alpha=None, pending=None)

def next_alpha(state):
    require(state['pending'] is None, 'foreign reservation')
    stable = state['stable']
    if state['schema'] == 2:
        require(stable and state['alpha'] and 'promotion' in stable
                and stable == dict(state['alpha'], promotion=stable['promotion'])
                and stable['build'] == state['stableHighWater'] == state['alphaHighWater'] == 88,
                'expected completed B88 promotion')
    build = state['alphaHighWater'] + 1
    require(state['stableHighWater'] < build <= 9999, 'Sparkle build capacity exhausted')
    return dict(release=stable.get('release', stable['build']) + 1, attempt=build - stable['build'], build=build)


def parent_of(record):
    return record.get('promotion', record)['predecessor']

def reservation(state, record, head):
    require(state['pending'] is None and record and parent_of(record) == head, 'invalid reservation')
    build = record['build']
    if 'promotion' in record:
        require(state['alpha'] and record == dict(state['alpha'], promotion=record['promotion'])
                and build == state['alphaHighWater'] > state['stableHighWater'], 'invalid promotion')
        return dict(state, pending=record, stableHighWater=build)
    require(build > state['alphaHighWater'], 'stale alpha build')
    if state['schema'] == 3 or build > 88:
        expected = next_alpha(state)
        require(all(record.get(k) == v for k, v in expected.items()), 'invalid alpha numbering')
        return dict(state, schema=3, pending=record, alphaHighWater=build)
    return dict(state, pending=record, alphaHighWater=build)

def advancement(state):
    record = state['pending']
    slot = 'stable' if 'promotion' in record else 'alpha'
    return {**state, slot: record, 'pending': None}

def promoted_feed(alpha_xml, promotion):
    # Retain just the new feed signature and digest. A retry needs neither the seed nor a workflow artifact.
    prefix, _ = split_feed(alpha_xml)
    require(prefix.count(CHANNEL.encode()) == 1, 'noncanonical alpha channel')
    prefix = prefix.replace(CHANNEL.encode(), b'')
    data = prefix + SIGNATURES + f"edSignature: {promotion['signature']}\nlength: {len(prefix)}\n-->\n".encode()
    require(hashlib.sha256(data).hexdigest() == promotion['xmlSha256'], 'promotion feed mismatch')
    return data

def verify_release_feed(xml, record, *, alpha):
    require(record['assets'][XML] == dict(size=len(xml), sha256=hashlib.sha256(xml).hexdigest()), 'release feed')
    verify(xml, record['tag'], record['build'], record['assets'][ZIP]['size'], alpha=alpha, release=record.get('release'))

def replay_channels(git, parent, previous, feeds, state, current):
    previous = channels(previous)
    reserved = previous['pending']
    if reserved is None:
        record = state['pending']
        require(state == reservation(previous, record, parent) and current == feeds, 'invalid reservation')
        if 'promotion' in record:
            xml = promoted_feed(read_blob(git, feeds[ALPHA]), record['promotion'])
            verify(xml, record['tag'], record['build'], record['assets'][ZIP]['size'], release=record.get('release'))
    elif state == advancement(previous):
        require(set(current) == {STABLE, ALPHA}, 'missing channel feed')
        xml = read_blob(git, current[ALPHA])
        if 'promotion' in reserved:
            require(current[STABLE] == current[ALPHA] and xml == promoted_feed(read_blob(git, feeds[ALPHA]), reserved['promotion']),
                    'promotion feeds')
        else:
            require(current[STABLE] == feeds[STABLE], 'alpha changed stable feed')
            verify_release_feed(xml, reserved, alpha=True)
    else:
        require(state == dict(previous, pending=None) and current == feeds, 'invalid abandonment')

def history(git, head):
    previous, feed = read_state(git, GENESIS)
    require(previous == dict(schema=1, highWater=mw.FLOOR, stable=None, pending=None) and not feed, 'metadata genesis')
    parent, anchored = GENESIS, False
    # At most one reservation and one closing commit per build per channel.
    limit = 4 * (9999 - mw.FLOOR) + 1
    chain = git('log', '--first-parent', '--reverse', '--format=%H %P', f'--max-count={limit}', f'{GENESIS}..{head}')
    for line in chain.decode().splitlines():
        sha, *parents = line.split()
        require(parents == [parent], 'nonlinear metadata history')
        state, current_feed = read_state(git, sha)
        if state['schema'] >= 2:
            require(state['schema'] >= previous['schema'], 'metadata schema rollback')
            require(anchored, 'metadata transition before the anchor release')
            replay_channels(git, parent, previous, feed, state, current_feed)
            previous, feed, parent = state, current_feed, sha
            continue
        require(previous['schema'] == 1, 'metadata schema rollback')
        high, stable, pending = state['highWater'], state['stable'], state['pending']
        old_high, reserved = previous['highWater'], previous['pending']
        require(high >= old_high, 'metadata highWater decreased')
        if reserved is None:
            require(pending is not None and pending['predecessor'] == parent and pending['build'] == high > old_high
                    and stable == previous['stable'] and current_feed == feed, 'invalid reservation')
        elif stable == reserved:
            require(pending is None and high == old_high and current_feed, 'invalid advancement')
            verify_release_feed(read_blob(git, current_feed[STABLE]), stable, alpha=False)
        else:
            require(pending is None and high == old_high and stable == previous['stable'] and current_feed == feed, 'invalid abandonment')
        if sha == ANCHOR:
            require(high == ANCHOR_BUILD and pending is None and stable is not None and stable['build'] == ANCHOR_BUILD
                    and stable['assets'][XML]['sha256'] == ANCHOR_XML_SHA256, 'anchor release')
            anchored = True
        previous, feed, parent = state, current_feed, sha
    require(parent == head, 'incomplete metadata history')
    require(anchored, 'metadata history without the anchor release')
    return previous

def snapshot(build=None, predecessor='', record=None, *, promote='', numbers=None):
    with tempfile.TemporaryDirectory() as tmp:
        def git(*args):
            return subprocess.check_output(['git', '-c', 'protocol.version=2', '-c', 'core.hooksPath=/dev/null',
                '-c', 'http.followRedirects=false', *args], cwd=tmp, env=dict(PATH=ENV['PATH'], HOME=tmp,
                GIT_CONFIG_NOSYSTEM='1', GIT_TERMINAL_PROMPT='0'), timeout=120)
        # A missing branch fails here. No other branch is a substitute.
        git('clone', '--bare', '--single-branch', '--branch', META_BRANCH, '--no-tags', '--filter=blob:none', f'https://github.com/{META}.git', '.')
        git('fetch', '--no-tags', '--filter=blob:none', 'origin', f'refs/heads/{FROZEN_BRANCH}:refs/frozen')
        require(git('rev-parse', 'refs/frozen').decode().strip() == ANCHOR, 'frozen metadata branch moved')
        head = git('rev-parse', f'refs/heads/{META_BRANCH}').decode().strip()
        git('merge-base', '--is-ancestor', GENESIS, head)
        state = channels(history(git, head))
    if build is None and not promote and record is None:
        return head, state, 'preview'
    if record and 'promotion' in record:
        promote = record['tag']
    alpha, pending = state['alpha'], state['pending']
    if promote:
        require(alpha and alpha['tag'] == promote and alpha['build'] == state['alphaHighWater'], 'not the completed high-water alpha')
        build = alpha['build']
    require(type(build) is int, 'missing or invalid build')
    slot = 'stable' if promote else 'alpha'
    high, current = state[slot + 'HighWater'], state[slot]
    if pending is not None:
        require(build == high and (pending == record or (promote and record is None and 'promotion' in pending))
                and (not predecessor or parent_of(pending) == predecessor), 'foreign reservation')
        mode = 'resume'
    elif current and current['build'] == high == build and (current == record or (promote and record is None)):
        require(not predecessor or parent_of(current) == predecessor, 'completed predecessor')
        mode = 'completed'
    else:
        require(build > high and (not predecessor or head == predecessor), 'stale build or predecessor')
        if numbers is not None:
            require(numbers == next_alpha(state) and numbers['build'] == build, 'stale alpha numbering')
        if record is not None:
            reservation(state, record, head)  # Reject a mismatched tuple before any publisher side effects.
        mode = 'new'
    return head, state, mode

class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, *args):
        return None

http = build_opener(NoRedirect)

def api(path='', method='GET', data=None, *, missing=False):
    upload = isinstance(data, Path)
    host = 'uploads' if upload else 'api'
    headers = {'Authorization': 'Bearer ' + token, 'Content-Type': 'application/octet-stream' if upload else 'application/json'}
    if upload:
        headers['Content-Length'] = str(data.stat().st_size)
    with data.open('rb') if upload else nullcontext(json.dumps(data).encode() if data else None) as payload:
        req = Request(f'https://{host}.github.com/repos/{repo}{path}', payload, headers, method=method)
        try:
            with http.open(req, timeout=300) as response:
                return json.load(response, object_pairs_hook=unique)
        except HTTPError as e:
            if not missing or e.code != 404:
                raise

def download(url, expected, destination=None):
    try:
        response = http.open(url, timeout=180)
    except HTTPError as e:
        target = e.headers.get('Location', '')
        require(e.code == 302 and re.match(r'https://(release-assets|objects)\.githubusercontent\.com/', target), 'asset redirect')
        response = http.open(target, timeout=180)
    with response, (destination.open('xb') if destination is not None else nullcontext()) as output:
        sha, size = hashlib.sha256(), 0
        for block in iter(lambda: response.read(LIMIT), b''):
            size += len(block)
            require(size <= expected['size'], 'oversized asset')
            sha.update(block)
            if output is not None:
                output.write(block)
        require(expected == dict(size=size, sha256=sha.hexdigest()), 'public asset')

def branch_head(branch):
    return api('/git/ref/heads/' + branch)['object']['sha']

def metadata(head, state, mode, record, xml, advance):
    identity = api()
    require(identity['full_name'] == META and type(identity['id']) is int and identity['id'] == 1504312782
            and branch_head(META_BRANCH) == head, 'metadata identity or ref')
    promoting = 'promotion' in record
    if (advance and mode == 'resume') or (not advance and mode == 'new'):
        if advance:
            require(state['pending'] == record, 'reservation changed')
            state = advancement(state)
        else:
            state = reservation(state, record, head)
        changes = {'state.json': json.dumps(state, sort_keys=True) + '\n'}
        if advance:
            changes[ALPHA] = xml.read_bytes().decode()
            if promoting:
                changes[STABLE] = changes[ALPHA]
        base = api('/git/commits/' + head)['tree']['sha']
        tree = [dict(path=k, mode='100644', type='blob', content=v) for k,v in changes.items()]
        sha = api('/git/trees', 'POST', dict(base_tree=base, tree=tree))['sha']
        head = api('/git/commits', 'POST', dict(message='Release ' + record['tag'], tree=sha, parents=[head]))['sha']
        api('/git/refs/heads/' + META_BRANCH, 'PATCH', dict(sha=head, force=False))
        require(branch_head(META_BRANCH) == head and snapshot(record['build'], parent_of(record), record)[:2] == (head, state), 'metadata readback')
    if not advance:
        return emit('head', head)
    waiting = {ALPHA_FEED, mw.FEED} if promoting else {ALPHA_FEED}
    expected = xml.read_bytes()
    for delay in (0, 5, 15, 30, 60, 120, 120):
        time.sleep(delay)
        for url in tuple(waiting):
            try:
                with http.open(url, timeout=30) as response:
                    if response.read(LIMIT + 1) == expected:
                        waiting.remove(url)
            except OSError:
                pass
        if not waiting:
            return
    sys.exit('Metadata committed; raw feed propagation unconfirmed. Retry publish only.')

def title(record, alpha):
    if 'release' in record:
        return f"{mw.PRODUCT} {record['release']}" + (f"-alpha.{record['attempt']}" if alpha else '')
    return f"{mw.PRODUCT} {record['build']}" + ('-alpha' if alpha else '')

def check_tag(value, commit):
    require(value['object']['type'] == 'commit' and value['object']['sha'] == commit, 'tag target')

def check_latest(tag, release_id=None):
    latest = api('/releases/latest')
    require(latest['tag_name'] == tag and latest['draft'] is False and latest['prerelease'] is False
            and latest['immutable'] is True and (release_id is None or latest['id'] == release_id), 'unexpected Latest release')

def check_release(r, record, *, draft, alpha):
    require(type(r['id']) is int and r['id'] > 0 and r['tag_name'] == record['tag'] and r['name'] == title(record, alpha)
            and r['prerelease'] is alpha and type(draft) is bool and r['draft'] is draft, 'release ownership')
    assets = record['assets']
    names = {a['name'] for a in r['assets']}
    require(len(names) == len(r['assets']) and names <= assets.keys() and (draft or (names == assets.keys() and r['immutable'] is True)), 'asset inventory')
    for a in r['assets']:
        expected = assets[a['name']]
        require(a['state'] == 'uploaded' and a['size'] == expected['size'] and a['digest'] == 'sha256:' + expected['sha256'], 'asset mismatch')
    return assets.keys() - names

def download_release(record, directory=None):
    if directory is not None:
        directory.mkdir()
    for name, asset in record['assets'].items():
        download(DOWNLOAD + record['tag'] + '/' + name, asset, directory/name if directory is not None else None)

def source(head, mode, record, paths, publish, *, stable_tag):
    tag, commit = record['tag'], record['commit']
    check_latest(stable_tag)
    notes = ('Apple Silicon (arm64) only. Keeps its own data, settings and command line tool, separate from RepoPrompt CE. '
             f"Licensed under Apache 2.0. Source commit {commit}. Run {record['runId']}.")
    require(api('/git/ref/heads/' + tag, missing=True) is None, 'ambiguous branch')
    ref = '/git/ref/tags/' + tag
    target = api(ref, missing=True)
    if target is not None: check_tag(target, commit)
    page, matches = 1, []
    while True:
        batch = api(f'/releases?per_page=100&page={page}')
        matches.extend(r for r in batch if r['tag_name'] == tag or r['body'] == notes)
        if len(batch) < 100: break
        page += 1
    require(len(matches) <= 1 and (mode != 'new' or (not target and not matches)), 'occupied tag or duplicate release')
    def check(r, draft):
        # Public notes can be edited during dogfooding. A draft must still be ours.
        require(not draft or r['body'] == notes, 'foreign draft')
        return check_release(r, record, draft=draft, alpha=True)
    release = matches[0] if matches else None
    if release is not None: check(release, release['draft'])
    public = release and release['draft'] is False
    require((not public or target) and (mode != 'completed' or public), 'missing public release')
    require(public or branch_head(SOURCE_BRANCH) == commit, 'source main moved')
    if not publish:
        return emit('head', head)
    if not public:
        if not target:
            api('/git/refs', 'POST', dict(ref='refs/tags/' + tag, sha=commit))
        check_tag(api(ref), commit)
        if not release:
            release = api('/releases', 'POST', dict(tag_name=tag, name=title(record, True), body=notes,
                                                    draft=True, prerelease=True, make_latest='false'))
        path = '/releases/' + str(release['id'])
        for name in sorted(check(api(path), True)):
            api(path + '/assets?name=' + name, 'POST', paths[name])
        require(not check(api(path), True) and snapshot(record['build'], record['predecessor'], record)[0] == head
                and branch_head(SOURCE_BRANCH) == commit, 'draft or reservation changed')
        api(path, 'PATCH', dict(draft=False, prerelease=True, make_latest='false'))
    check_tag(api(ref), commit)
    check(api('/releases/tags/' + tag), False)
    check_latest(stable_tag)
    download_release(record)

def promotion_source(record, mode, stable_tag):
    tag, commit = record['tag'], record['commit']
    require(api('/git/ref/heads/' + tag, missing=True) is None, 'ambiguous branch')
    check_tag(api('/git/ref/tags/' + tag), commit)
    release = api('/releases/tags/' + tag)
    alpha = release['prerelease']
    require(type(alpha) is bool and (mode == 'resume' or alpha == (mode == 'new')), 'unexpected promotion status')
    # After PATCH, the original approved run may finish metadata even if main has since advanced.
    if alpha:
        require(branch_head(SOURCE_BRANCH) == commit, 'promotion source main moved')
    check_release(release, record, draft=False, alpha=alpha)
    check_latest(stable_tag if alpha else tag, None if alpha else release['id'])
    return release

def promote_release(head, mode, record, stable_tag):
    # A crash after PATCH leaves the reservation in place. Never search for a different prerelease.
    release = promotion_source(record, mode, stable_tag)
    if release['prerelease']:
        require(mode == 'resume' and snapshot(record['build'], parent_of(record), record)[0] == head
                and branch_head(SOURCE_BRANCH) == record['commit'], 'promotion reservation changed')
        api('/releases/' + str(release['id']), 'PATCH', dict(prerelease=False, make_latest='true', name=title(record, False)))
        require(promotion_source(record, 'completed', stable_tag)['id'] == release['id'], 'promoted release changed')
    download_release(record)

def check_xml(xml):
    require(not xml.parent.is_symlink() and list(xml.parent.iterdir()) == [xml] and not xml.is_symlink() and xml.is_file()
            and xml.stat().st_nlink == 1 and xml.stat().st_size <= LIMIT and mw.digest(xml) == ENV['XML_SHA256'], 'XML transfer')

def publish(action, head, state, mode, record, xml, paths=None):
    require(token and (action == 'inspect' or head == ENV['EXPECTED_HEAD'])
            and (mode != 'new' or action in ('inspect', 'reserve')), 'publication head')
    if repo == META:
        metadata(head, state, mode, record, xml, action == 'advance')
        if action == 'advance' and 'promotion' in record:
            emit('dmg_sha256', record['assets'][DMG]['sha256'])
        return
    require(action in ('inspect', 'release'), 'unknown action')
    stable_tag = state['stable']['tag']
    if 'promotion' not in record:
        return source(head, mode, record, paths, action == 'release', stable_tag=stable_tag)
    if action == 'inspect':
        return emit('head', head)
    promote_release(head, mode, record, stable_tag)

def verify_public(directory, record, version, date):
    # Never extract or run a download in either the Sparkle or publication job.
    assets = record['assets']
    require(directory.is_dir() and not directory.is_symlink() and {p.name for p in directory.iterdir()} == set(FILES),
            'public file inventory')
    for name, expected in assets.items():
        path = directory/name
        require(not path.is_symlink() and path.is_file() and path.stat().st_nlink == 1
                and path.stat().st_size == expected['size'] and mw.digest(path) == expected['sha256'], 'public file changed')
    mw.verify_manifest(directory, record['build'], version)
    require((directory/'SHA256SUMS').read_bytes() == mw.checksums(*(assets[k]['sha256'] for k in (ZIP, MANIFEST, DMG))),
            'public checksums')
    return verify((directory/XML).read_bytes(), record['tag'], record['build'], assets[ZIP]['size'],
                  directory/ZIP, version, date, alpha=True, release=record.get('release'))

def promote(action, tag):
    require(action in ('prepare', 'sign', 'inspect', 'reserve', 'release', 'advance'), 'promotion action')
    head, state, mode = snapshot(promote=tag)
    candidate = state['alpha']
    commit, build = candidate['commit'], candidate['build']
    require(commit == ENV['GITHUB_SHA'], 'promotion requires the approved candidate SHA')
    mw.reviewed(commit)
    prior = state['pending'] if mode == 'resume' else state['stable'] if mode == 'completed' else None
    predecessor = parent_of(prior) if prior else head
    require(action == 'prepare' or predecessor == ENV['PREDECESSOR'], 'promotion predecessor changed')
    directory, xml = Path(ENV['RUNNER_TEMP'])/'alpha', Path(ENV['RUNNER_TEMP'])/'xml'/XML
    if action in ('prepare', 'inspect'):
        require(token, 'missing source token')
        promotion_source(candidate, mode, state['stable']['tag'])
        download_release(candidate, directory)
    version = mw.marketing()
    date = formatdate(int(mw.output('git', 'show', '-s', '--format=%ct', commit)), usegmt=True)
    signature = verify_public(directory, candidate, version, date)
    if action in ('prepare', 'sign'):
        if prior:
            require(action == 'prepare', 'promotion has already been signed')
            xml.parent.mkdir()
            xml.write_bytes(promoted_feed((directory/XML).read_bytes(), prior['promotion']))
            emit('digest', mw.digest(xml))
        else:
            mw.run(mw.SCRIPTS/'verify_sparkle_vendor.sh')
            if action == 'sign':
                seed = ENV.pop('MAKEWORK_SPARKLE_SEED', '').encode()
                return sign(seed, directory/ZIP, xml, tag, build, version, date, alpha=False, signature=signature, release=candidate.get('release'))
        return emit('predecessor', predecessor)
    check_xml(xml)
    data = xml.read_bytes()
    require(verify(data, tag, build, candidate['assets'][ZIP]['size'], directory/ZIP, version, date,
                   release=candidate.get('release')) == signature,
            'promotion changed enclosure signature')
    promotion = dict(predecessor=predecessor, xmlSha256=ENV['XML_SHA256'], signature=split_feed(data)[1])
    record = dict(candidate, promotion=promotion)
    validate(record, allow_promotion=True, numbered=state['schema'] == 3 and build > 88)
    require((not prior or prior == record) and data == promoted_feed((directory/XML).read_bytes(), promotion),
            'promotion evidence changed')
    publish(action, head, state, mode, record, xml)

def main(action):
    global token, repo
    repo = META if action in ('reserve', 'advance') else SOURCE
    token = ENV.pop('MAKEWORK_UPDATES_TOKEN' if repo == META else 'GH_TOKEN', '')
    inputs = json.loads(Path(ENV['GITHUB_EVENT_PATH']).read_bytes(), object_pairs_hook=unique)['inputs']
    pub = inputs.get('publish_release')
    promotion = inputs.get('promote_alpha', '')
    require(set(inputs) <= {'publish_release','release_tag','clean_cache','promote_alpha'}
            and isinstance(inputs.get('release_tag', ''), str) and isinstance(promotion, str)
            and all(type(v) is bool or v in ('true', 'false') for v in (pub, inputs.get('clean_cache', False))), 'dispatch inputs')
    require(ENV.get('GITHUB_ACTIONS') == 'true' and ENV['GITHUB_REPOSITORY'] == SOURCE and ENV['GITHUB_REF'] == 'refs/heads/main'
            and ENV['GITHUB_REF_PROTECTED'] == 'true' and ENV['GITHUB_EVENT_NAME'] == 'workflow_dispatch', 'workflow context')
    release = pub is True or pub == 'true'
    if promotion:
        require(not release and not inputs.get('release_tag') and inputs.get('clean_cache', False) in (False, 'false'),
                'promotion is separate from building or publishing an alpha')
        return promote(action, mw.validate_tag(promotion))
    commit, version = ENV['GITHUB_SHA'], mw.marketing()
    requested = inputs.get('release_tag', '')
    if action in ('preflight', 'check-numbering'):
        head, state, _ = snapshot()
        numbers = next_alpha(state)
        if action == 'check-numbering':
            # A promotion can change the release and attempt without consuming a wire build.
            require(ENV.get('PREDECESSOR') == head, 'stale signing predecessor')
            if release:
                return require(mw.release_numbers() == numbers, 'stale signing numbers')
            return require(not ENV.get('MAKEWORK_RELEASE') and not ENV.get('MAKEWORK_ATTEMPT')
                           and mw.build_number() == str(numbers['build']), 'invalid QA preview')
        tag = mw.alpha_tag(version, commit, numbers, requested)
        if release:
            require(token and branch_head(SOURCE_BRANCH) == commit and not api('/git/ref/heads/' + tag, missing=True)
                    and not api('/git/ref/tags/' + tag, missing=True), 'source head or tag')
            emit('release', numbers['release'])
            emit('attempt', numbers['attempt'])
        label = f'{title(numbers, True)} · {tag}' if release else 'QA only (unreserved preview)'
        print(f"{label} · Sparkle build {numbers['build']} · metadata {head}")
        emit('build', numbers['build'])
        return emit('predecessor', head)
    directory, xml = Path(ENV['RUNNER_TEMP'])/'return', Path(ENV['RUNNER_TEMP'])/'xml'/XML
    stage, receipt, predecessor = ENV['STAGE_SHA256'], ENV['RECEIPT_SHA256'], ENV['PREDECESSOR']
    mw.verify_return(directory, commit, stage, receipt)
    if action == 'recheck' and not release:
        return require(not predecessor and not ENV['XML_SHA256'], 'unexpected QA evidence')
    numbers = mw.release_numbers()
    build = numbers['build']
    tag = mw.alpha_tag(version, commit, numbers, requested)
    require(release and re.fullmatch('[0-9a-f]{40}', predecessor) and mw.release_tag(directory, requested, numbers) == tag, 'release inputs')
    archive = directory/ZIP
    date = formatdate(int(mw.output('git', 'show', '-s', '--format=%ct', commit)), usegmt=True)
    if action in ('prepare', 'sign', 'verify'):
        snapshot(build, predecessor, numbers=numbers)
    if action in ('prepare', 'sign'):
        mw.run(mw.SCRIPTS/'verify_sparkle_vendor.sh')
        if action == 'sign':
            seed = ENV.pop('MAKEWORK_SPARKLE_SEED', '').encode()
            sign(seed, archive, xml, tag, build, version, date, alpha=True, release=numbers['release'])
        return
    check_xml(xml)
    if action == 'recheck': return
    verify(xml.read_bytes(), tag, build, archive.stat().st_size, archive, version, date, alpha=True, release=numbers['release'])
    if action == 'verify':
        return
    paths = {name: xml if name == XML else directory/name for name in FILES}
    record = dict(numbers, tag=tag, commit=commit, predecessor=predecessor, runId=ENV['GITHUB_RUN_ID'], qaId=ENV['QA_ID'],
                  xmlId=ENV['XML_ID'], stageSha256=stage, receiptSha256=receipt, assets={k:dict(size=v.stat().st_size, sha256=mw.digest(v)) for k,v in paths.items()})
    validate(record, numbered=True)
    head, state, mode = snapshot(build, predecessor, record)
    publish(action, head, state, mode, record, xml, paths)

def cli(action):
    try:
        main(action)
    except (Exception, SystemExit) as error:
        if action == 'sign':
            sys.exit('Make Work update signing failed.')
        if isinstance(error, SystemExit):
            raise
        detail = type(error).__name__
        if isinstance(error, HTTPError):
            # Bodyless HTTPError on Python 3.9 sets filename but not url.
            detail += f' {error.code} {urlparse(error.filename).path!r}'
        sys.exit(f'Make Work update failed ({detail}); inspect release evidence before retrying.')

if __name__ == '__main__':
    cli(sys.argv[1])
