#!/usr/bin/env python3
"""Release-only signer, verifier and resumable publisher. One credential per invocation."""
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
XML, STABLE, LIMIT = 'appcast.xml', 'stable/appcast.xml', 1 << 20
FILES = (ZIP, DMG, MANIFEST, 'SHA256SUMS', XML)
# Builds before 80 published the DMG under this filename; history replay still validates them.
HISTORICAL_FILES = (ZIP, 'MakeWork-Agent-arm64.dmg', MANIFEST, 'SHA256SUMS', XML)
DOWNLOAD = f'https://github.com/{SOURCE}/releases/download/'
SPARKLE = 'http://www.andymatuschak.org/xml-namespaces/sparkle'
ENV = os.environ

def emit(name, value):
    with open(ENV['GITHUB_OUTPUT'], 'a') as out:
        print(f'{name}={value}', file=out)

def body(tag, build, size, signature, version, date):
    return f'''<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="{SPARKLE}">
<channel><title>{mw.PRODUCT}</title><item>
<title>{mw.PRODUCT} {escape(version)} ({build})</title>
<pubDate>{date}</pubDate>
<sparkle:version>{build}</sparkle:version>
<sparkle:shortVersionString>{escape(version)}</sparkle:shortVersionString>
<sparkle:minimumSystemVersion>{mw.MIN_OS}</sparkle:minimumSystemVersion>
<enclosure url="{DOWNLOAD}{tag}/{ZIP}" length="{size}" type="application/octet-stream" sparkle:installationType="application" sparkle:edSignature="{mw.canonical(signature, 64)}"/>
</item></channel></rss>
'''.encode()

def verify(data, tag, build, size, archive=None, version=None, date=None):
    prefix, sep, trailer = data.partition(b'<!-- sparkle-signatures:\n')
    match = re.fullmatch(rb'edSignature: (\S+)\nlength: ([1-9][0-9]*)\n-->\n', trailer)
    require(len(data) <= LIMIT and sep and b'<!' not in prefix and b'\0' not in prefix and match
            and str(len(prefix)).encode() == match[2], 'feed framing')
    with tempfile.TemporaryDirectory() as tmp:
        key, xml = Path(tmp)/'key', Path(tmp)/XML
        key.write_text(mw.PUBLIC_KEY)
        xml.write_bytes(prefix)
        verifier = ('xcrun', 'swift', mw.SCRIPTS/'verify_sparkle_signature.swift', key)
        mw.run(*verifier, mw.canonical(match[1].decode(), 64), xml)
        # Historical feeds retain their original OS floor and formatting.
        try:
            root = ElementTree.fromstring(prefix.decode())
        except (UnicodeError, ElementTree.ParseError):
            require(False, 'malformed appcast')
        ns = '{' + SPARKLE + '}'
        channel = root.find('channel')
        item = root.find('channel/item')
        require(root.tag == 'rss' and channel is not None and root.findall('.//channel') == [channel] and item is not None
                and root.findall('.//item') == [item] and root.find('.//' + ns + 'channel') is None, 'feed items')
        version_nodes = item.findall(ns + 'version')
        enclosure = item.find('enclosure')
        require(len(version_nodes) == 1 and version_nodes[0].text == str(build) and len(version_nodes[0]) == 0
                and enclosure is not None and root.findall('.//enclosure') == [enclosure]
                and enclosure.get('url') == f'{DOWNLOAD}{tag}/{ZIP}' and enclosure.get('length') == str(size)
                and enclosure.get('type') == 'application/octet-stream' and enclosure.get(ns + 'installationType') == 'application', 'feed enclosure')
        signature = mw.canonical(enclosure.get(ns + 'edSignature', ''), 64)
        if archive is not None:
            require(prefix == body(tag, build, size, signature, version, date), 'unexpected appcast')
            mw.run(*verifier, signature, archive)

def sign(seed, archive, xml, tag, build, version, date):
    def private(*args):
        result = subprocess.run(args, input=seed, capture_output=True, timeout=180)
        require(result.returncode == 0, 'Sparkle signer failed')
        return result.stdout.decode().strip()
    require(seed and private('xcrun', 'swift', mw.SCRIPTS/'derive_sparkle_public_key.swift', '-') == mw.PUBLIC_KEY, 'Sparkle key')
    signer = (mw.ROOT/'Vendor/Sparkle/bin/sign_update', '--ed-key-file', '-')
    xml.parent.mkdir()
    xml.write_bytes(body(tag, build, archive.stat().st_size, private(*signer, '-p', archive), version, date))
    private(*signer, '--disable-signing-warning', xml)
    emit('digest', mw.digest(xml))

def unique(pairs):
    require(len(dict(pairs)) == len(pairs), 'duplicate JSON keys')
    return dict(pairs)

def validate(record, *, allow_historical=False):
    allowed_assets = (set(FILES), set(HISTORICAL_FILES)) if allow_historical else (set(FILES),)
    require(set(record) == set('build tag commit predecessor runId qaId xmlId stageSha256 receiptSha256 assets'.split())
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
        match = re.fullmatch(rb'100644 blob ([a-f0-9]{40})\t(state\.json|stable/appcast\.xml)', entry)
        require(match and match[2].decode() not in files, 'metadata tree')
        files[match[2].decode()] = match[1].decode()
    require('state.json' in files, 'missing state')
    state = json.loads(read_blob(git, files['state.json']), object_pairs_hook=unique)
    require(isinstance(state, dict) and set(state) == {'schema', 'highWater', 'stable', 'pending'}
            and type(state['schema']) is int and state['schema'] == 1 and type(state['highWater']) is int
            and mw.FLOOR <= state['highWater'] <= 9999, 'state schema')
    for slot in ('stable', 'pending'):
        if state[slot] is not None:
            validate(state[slot], allow_historical=True)
    return state, files.get(STABLE)

def read_blob(git, oid):
    require(0 < int(git('cat-file', '-s', oid)) <= LIMIT, 'metadata blob size')
    return git('cat-file', 'blob', oid)

def history(git, head):
    previous, feed = read_state(git, GENESIS)
    require(previous == dict(schema=1, highWater=mw.FLOOR, stable=None, pending=None) and feed is None, 'metadata genesis')
    parent, anchored = GENESIS, False
    # Each reservation consumes at least one build and permits only one closing commit.
    limit = 2 * (9999 - mw.FLOOR) + 1
    chain = git('log', '--first-parent', '--reverse', '--format=%H %P', f'--max-count={limit}', f'{GENESIS}..{head}')
    for line in chain.decode().splitlines():
        sha, *parents = line.split()
        require(parents == [parent], 'nonlinear metadata history')
        state, current_feed = read_state(git, sha)
        high, stable, pending = state['highWater'], state['stable'], state['pending']
        old_high, reserved = previous['highWater'], previous['pending']
        require(high >= old_high, 'metadata highWater decreased')
        if reserved is None:
            require(pending is not None and pending['predecessor'] == parent and pending['build'] == high > old_high
                    and stable == previous['stable'] and current_feed == feed, 'invalid reservation')
        elif stable == reserved:
            require(pending is None and high == old_high and current_feed, 'invalid advancement')
            xml = read_blob(git, current_feed)
            require(stable['assets'][XML] == dict(size=len(xml), sha256=hashlib.sha256(xml).hexdigest()), 'stable feed')
            verify(xml, stable['tag'], high, stable['assets'][ZIP]['size'])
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

def snapshot(build, predecessor='', record=None):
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
        state = history(git, head)
        high, stable, pending = state['highWater'], state['stable'], state['pending']
        if pending is not None:
            require(record == pending and high == build and pending['predecessor'] == predecessor, 'foreign reservation')
            mode = 'resume'
        elif record and stable == record and high == build:
            mode = 'completed'
        else:
            require(build > high and (not predecessor or head == predecessor), 'stale build or predecessor')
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

def download(url, expected):
    try:
        response = http.open(url, timeout=180)
    except HTTPError as e:
        target = e.headers.get('Location', '')
        require(e.code == 302 and re.match(r'https://(release-assets|objects)\.githubusercontent\.com/', target), 'asset redirect')
        response = http.open(target, timeout=180)
    with response:
        sha, size = hashlib.sha256(), 0
        for block in iter(lambda: response.read(LIMIT), b''):
            size += len(block)
            require(size <= expected['size'], 'oversized asset')
            sha.update(block)
        require(expected == dict(size=size, sha256=sha.hexdigest()), 'public asset')

def branch_head(branch):
    return api('/git/ref/heads/' + branch)['object']['sha']

def metadata(head, state, mode, record, xml, advance):
    identity = api()
    require(identity['full_name'] == META and type(identity['id']) is int and identity['id'] == 1504312782
            and branch_head(META_BRANCH) == head, 'metadata identity or ref')
    if (advance and mode == 'resume') or (not advance and mode == 'new'):
        if advance:
            state.update(stable=state['pending'], pending=None)
        else:
            state.update(highWater=record['build'], pending=record)
        changes = {'state.json': json.dumps(state, sort_keys=True) + '\n'}
        if advance:
            changes[STABLE] = xml.read_bytes().decode()
        base = api('/git/commits/' + head)['tree']['sha']
        tree = [dict(path=k, mode='100644', type='blob', content=v) for k,v in changes.items()]
        sha = api('/git/trees', 'POST', dict(base_tree=base, tree=tree))['sha']
        head = api('/git/commits', 'POST', dict(message='Release ' + record['tag'], tree=sha, parents=[head]))['sha']
        api('/git/refs/heads/' + META_BRANCH, 'PATCH', dict(sha=head, force=False))
        require(branch_head(META_BRANCH) == head and snapshot(record['build'], record['predecessor'], record)[:2] == (head, state), 'metadata readback')
    if not advance:
        return emit('head', head)
    for delay in (0, 5, 15, 30, 60, 120, 120):
        time.sleep(delay)
        try:
            with http.open(mw.FEED, timeout=30) as response:
                if response.read(LIMIT + 1) == xml.read_bytes():
                    return
        except OSError:
            pass
    sys.exit('Metadata committed; raw feed propagation unconfirmed. Retry publish only.')

def source(head, mode, record, paths, publish):
    tag, commit, assets = record['tag'], record['commit'], record['assets']
    notes = ('Apple Silicon (arm64) only. Keeps its own data, settings and command line tool, separate from RepoPrompt CE. '
             f"Licensed under Apache 2.0. Source commit {commit}. Run {record['runId']}.")
    require(api('/git/ref/heads/' + tag, missing=True) is None, 'ambiguous branch')
    ref = '/git/ref/tags/' + tag
    target = api(ref, missing=True)
    def check_tag(value):
        require(value['object']['type'] == 'commit' and value['object']['sha'] == commit, 'tag target')
    if target is not None: check_tag(target)
    page, matches = 1, []
    while True:
        batch = api(f'/releases?per_page=100&page={page}')
        matches.extend(r for r in batch if r['tag_name'] == tag or r['body'] == notes)
        if len(batch) < 100: break
        page += 1
    require(len(matches) <= 1 and (mode != 'new' or (not target and not matches)), 'occupied tag or duplicate release')
    def check(r, draft):
        require(r['tag_name'] == tag and r['body'] == notes and r['prerelease'] is False and type(draft) is bool and r['draft'] is draft, 'release ownership')
        names = {a['name'] for a in r['assets']}
        require(len(names) == len(r['assets']) and names <= assets.keys() and (draft or (names == assets.keys() and r['immutable'] is True)), 'asset inventory')
        for a in r['assets']:
            expected = assets[a['name']]
            require(a['state'] == 'uploaded' and a['size'] == expected['size'] and a['digest'] == 'sha256:' + expected['sha256'], 'asset mismatch')
        return assets.keys() - names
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
        check_tag(api(ref))
        if not release:
            release = api('/releases', 'POST', dict(tag_name=tag, name=f'{mw.PRODUCT} {tag}', body=notes, draft=True, prerelease=False))
        path = '/releases/' + str(release['id'])
        for name in sorted(check(api(path), True)):
            api(path + '/assets?name=' + name, 'POST', paths[name])
        require(not check(api(path), True) and snapshot(record['build'], record['predecessor'], record)[0] == head
                and branch_head(SOURCE_BRANCH) == commit, 'draft or reservation changed')
        api(path, 'PATCH', dict(draft=False, prerelease=False))
    check_tag(api(ref))
    check(api('/releases/tags/' + tag), False)
    for name, asset in assets.items():
        download(DOWNLOAD + tag + '/' + name, asset)

def main(action):
    global token, repo
    repo = META if action in ('reserve', 'advance') else SOURCE
    token = ENV.pop('MAKEWORK_UPDATES_TOKEN' if repo == META else 'GH_TOKEN', '')
    inputs = json.loads(Path(ENV['GITHUB_EVENT_PATH']).read_bytes(), object_pairs_hook=unique)['inputs']
    pub = inputs.get('publish_release')
    require(set(inputs) <= {'publish_release','release_tag','clean_cache'} and isinstance(inputs.get('release_tag', ''), str)
            and all(type(v) is bool or v in ('true', 'false') for v in (pub, inputs.get('clean_cache', False))), 'dispatch inputs')
    require(ENV.get('GITHUB_ACTIONS') == 'true' and ENV['GITHUB_REPOSITORY'] == SOURCE and ENV['GITHUB_REF'] == 'refs/heads/main'
            and ENV['GITHUB_REF_PROTECTED'] == 'true' and ENV['GITHUB_EVENT_NAME'] == 'workflow_dispatch', 'workflow context')
    release = pub is True or pub == 'true'
    commit, build, version = ENV['GITHUB_SHA'], int(mw.build_number()), mw.marketing()
    tag = mw.validate_tag(inputs.get('release_tag') or f'v{version}-b{build}-{commit[:8]}')
    if action == 'preflight':
        if release:
            require(token and branch_head(SOURCE_BRANCH) == commit and not api('/git/ref/heads/' + tag, missing=True)
                    and not api('/git/ref/tags/' + tag, missing=True), 'source head or tag')
        return emit('predecessor', snapshot(build)[0] if release else '')
    directory, xml = Path(ENV['RUNNER_TEMP'])/'return', Path(ENV['RUNNER_TEMP'])/'xml'/XML
    stage, receipt, predecessor = ENV['STAGE_SHA256'], ENV['RECEIPT_SHA256'], ENV['PREDECESSOR']
    mw.verify_return(directory, commit, stage, receipt)
    if action == 'recheck' and not release:
        return require(not predecessor and not ENV['XML_SHA256'], 'unexpected QA evidence')
    require(release and re.fullmatch('[0-9a-f]{40}', predecessor) and mw.release_tag(directory, inputs.get('release_tag')) == tag, 'release inputs')
    archive = directory/ZIP
    date = formatdate(int(mw.output('git', 'show', '-s', '--format=%ct', commit)), usegmt=True)
    if action in ('prepare', 'sign', 'verify'):
        snapshot(build, predecessor)
    if action in ('prepare', 'sign'):
        mw.run(mw.SCRIPTS/'verify_sparkle_vendor.sh')
        if action == 'sign':
            seed = ENV.pop('MAKEWORK_SPARKLE_SEED', '').encode()
            sign(seed, archive, xml, tag, build, version, date)
        return
    require(list(xml.parent.iterdir()) == [xml] and not xml.is_symlink() and xml.is_file() and xml.stat().st_size <= LIMIT
            and mw.digest(xml) == ENV['XML_SHA256'], 'XML transfer')
    if action == 'recheck': return
    verify(xml.read_bytes(), tag, build, archive.stat().st_size, archive, version, date)
    if action == 'verify':
        return
    paths = {name: xml if name == XML else directory/name for name in FILES}
    record = dict(build=build, tag=tag, commit=commit, predecessor=predecessor, runId=ENV['GITHUB_RUN_ID'], qaId=ENV['QA_ID'],
                  xmlId=ENV['XML_ID'], stageSha256=stage, receiptSha256=receipt, assets={k:dict(size=v.stat().st_size, sha256=mw.digest(v)) for k,v in paths.items()})
    validate(record)
    head, state, mode = snapshot(build, predecessor, record)
    require(token and (action == 'inspect' or head == ENV['EXPECTED_HEAD']) and (mode != 'new' or action in ('inspect','reserve')), 'publication head')
    if repo == META:
        return metadata(head, state, mode, record, xml, action == 'advance')
    require(action in ('inspect', 'release'), 'unknown action')
    source(head, mode, record, paths, action == 'release')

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
