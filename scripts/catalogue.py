#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Modcron marketplace catalogue tool (Python 3 standard library + the `openssl` command; no CI, run by hand).

  catalogue.py check                          validate every plugins/*.json
  catalogue.py build [--out DIR] [--sequence N] [--key-id FP] [--days 14]
                                              assemble DIR/catalogue.json (default dist/); plugins with no version are left out
  catalogue.py add-version ID VERSION --tag T --url U --sha256 H --size N --node-api X.Y
                          [--tested-up-to X.Y] [--tested-with 0.3.1,...] [--platform any] [--notes TEXT] [--native-access]
                          [--published YYYY-MM-DD] [--max X.Y] [--entries DIR]
                                              add a plugin version to its entry (the release script calls this)
  catalogue.py verify CATALOGUE SIG [--keys keys] [--downloads] [--allow-expired]
                                              check the signature against the public keys in keys/, the format,
                                              the expiry (it prints the sequence; a server is the one that compares it with its own copy), and with --downloads the sha256 of every jar

Signature file catalogue.json.sig: {"format": 1, "keyId": "<16 hex>", "alg": "Ed25519", "sig": "<base64>"}; sig = the raw
64-byte Ed25519 signature over the exact bytes of catalogue.json (openssl pkeyutl -rawin). keyId = first 16 hex of SHA-256 of the raw 32-byte public key.
"""
import argparse, base64, datetime, hashlib, json, os, re, subprocess, sys, tempfile, urllib.request, glob

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ID_RE = re.compile(r'^[a-z0-9][a-z0-9.-]*$')
VER_RE = re.compile(r'^[0-9]+(\.[0-9]+){0,3}(-[0-9A-Za-z.-]+)?(\+[0-9A-Za-z.-]+)?$')
API_RE = re.compile(r'^[0-9]+\.[0-9]+$')
LEVELS = ('official', 'reviewed', 'community')
FORMAT = 1


def die(msg):
    print('catalogue.py: ' + msg, file=sys.stderr)
    sys.exit(1)


def load_entries(entries_dir):
    out = {}
    for p in sorted(glob.glob(os.path.join(entries_dir, '*.json'))):
        with open(p) as f:
            try:
                e = json.load(f)
            except ValueError as ex:
                die('%s: not JSON: %s' % (p, ex))
        e['_file'] = p
        out[e.get('id')] = e
    return out


def vkey(v):
    core = v.split('-')[0].split('+')[0]
    nums = [int(x) for x in core.split('.')]
    pre = v.split('-', 1)[1] if '-' in v else None
    # a release sorts after its own pre-releases
    return (nums + [0] * (4 - len(nums)), 1 if pre is None else 0, pre or '')


def check_entry(e):
    errs, p = [], e.get('_file', '?')
    def need(cond, msg):
        if not cond: errs.append('%s: %s' % (os.path.basename(p), msg))
    i = e.get('id')
    need(isinstance(i, str) and ID_RE.match(i or ''), 'id missing or not lower case / digits / . / -')
    need(os.path.basename(p) == '%s.json' % i, 'file name must be <id>.json')
    for k in ('name', 'description', 'family', 'repository', 'licence'):
        need(isinstance(e.get(k), str) and e[k], '%s missing' % k)
    need(e.get('level') in LEVELS, 'level must be one of %s' % '/'.join(LEVELS))
    m = e.get('maintainer') or {}
    need(m.get('github') and m.get('name'), 'maintainer needs github and name')
    need(re.match(r'^[\w.-]+/[\w.-]+$', e.get('repository', '') or ''), 'repository must be owner/repo')
    need(isinstance(e.get('nodeTypes'), list) and isinstance(e.get('serviceTypes'), list), 'nodeTypes and serviceTypes must be lists')
    seen = set()
    for v in e.get('versions', []):
        ver = v.get('version', '')
        need(VER_RE.match(ver), 'version %r is not a version servers understand' % ver)
        need(ver not in seen, 'version %s twice' % ver); seen.add(ver)
        for k in ('nodeTypes', 'serviceTypes'):   # per version, read from the jar itself (catalogue 15 on)
            l = v.get(k)
            need(isinstance(l, list) and all(isinstance(x, str) and x for x in l) and len(set(l)) == len(l), '%s: %s must be a list of type ids (read from the jar; [] for none)' % (ver, k))
        need(v.get('tag'), '%s: tag missing' % ver)
        need(re.match(r'^\d{4}-\d{2}-\d{2}$', v.get('published', '') or ''), '%s: published must be YYYY-MM-DD' % ver)
        c = v.get('compat') or {}
        na = c.get('nodeApi') or {}
        for k in ('builtFor', 'min', 'testedUpTo'):
            need(API_RE.match(na.get(k, '') or ''), '%s: compat.nodeApi.%s must be major.minor' % (ver, k))
        need(na.get('max') is None or API_RE.match(na.get('max')), '%s: compat.nodeApi.max must be major.minor or null' % ver)
        need(isinstance(c.get('modcron', {}).get('testedWith'), list), '%s: compat.modcron.testedWith must be a list' % ver)
        need(c.get('platforms') == 'any' or isinstance(c.get('platforms'), list), '%s: compat.platforms must be "any" or a list' % ver)
        need(c.get('nativeAccess') is None or isinstance(c.get('nativeAccess'), bool), '%s: compat.nativeAccess must be true or false' % ver)
        d = v.get('downloads') or []
        need(d, '%s: downloads missing' % ver)
        for x in d:
            need(re.match(r'^[0-9a-f]{64}$', x.get('sha256', '') or ''), '%s: sha256 must be 64 hex digits' % ver)
            need(isinstance(x.get('size'), int) and x['size'] > 0, '%s: size missing' % ver)
            need(re.match(r'^(https://|file://|[A-Za-z0-9._-][A-Za-z0-9._/-]*$)', x.get('url', '') or ''), '%s: url must be https://, a relative path beside the catalogue (mirrors, USB), or file:// in a test' % ver)
        w = v.get('withdrawn')
        need(w is None or (w.get('at') and w.get('reason') and w.get('action') in ('update', 'remove')), '%s: withdrawn needs at, reason, action update|remove' % ver)
    return errs


def cmd_check(a):
    entries = load_entries(a.entries)
    if not entries: die('no entries in %s' % a.entries)
    errs = [m for e in entries.values() for m in check_entry(e)]
    for m in errs: print(m, file=sys.stderr)
    if errs: sys.exit(1)
    print('check: %d entries ok (%d with a version)' % (len(entries), sum(1 for e in entries.values() if e.get('versions'))))


def next_sequence(hist):
    nums = [int(m.group(1)) for f in glob.glob(os.path.join(hist, 'catalogue-*.json'))
            for m in [re.search(r'catalogue-(\d+)\.json$', f)] if m]
    return max(nums, default=0) + 1


def cmd_build(a):
    entries = load_entries(a.entries)
    errs = [m for e in entries.values() for m in check_entry(e)]
    if errs:
        for m in errs: print(m, file=sys.stderr)
        sys.exit(1)
    seq = a.sequence or next_sequence(a.history)
    if seq < next_sequence(a.history): die('sequence %d is not above the last signed catalogue' % seq)
    now = datetime.datetime.now(datetime.timezone.utc).replace(microsecond=0)
    plugins = []
    for i in sorted(entries):
        e = {k: v for k, v in entries[i].items() if not k.startswith('_')}
        if not e.get('versions'): continue
        e['versions'] = sorted(e['versions'], key=lambda v: vkey(v['version']), reverse=True)
        plugins.append(e)
    cat = {'format': FORMAT, 'generated': now.isoformat().replace('+00:00', 'Z'), 'sequence': seq,
           'expires': (now + datetime.timedelta(days=a.days)).isoformat().replace('+00:00', 'Z'),
           'signedBy': a.key_id, 'plugins': plugins}
    os.makedirs(a.out, exist_ok=True)
    path = os.path.join(a.out, 'catalogue.json')
    with open(path, 'w') as f:
        f.write(json.dumps(cat, indent=2, sort_keys=False) + '\n')
    print('build: %s: sequence %d, %d plugins, %d versions' % (path, seq, len(plugins), sum(len(p['versions']) for p in plugins)))


def cmd_add_version(a):
    p = os.path.join(a.entries, a.id + '.json')
    if not os.path.exists(p): die('no entry %s' % p)
    e = json.load(open(p)); e['_file'] = p
    if any(v['version'] == a.version for v in e['versions']): die('%s %s is listed already (a listed version is never changed: withdraw it, release a new one)' % (a.id, a.version))
    types = json.load(open(a.types_json))   # one line of jar-types.sh: every node and service type id the jar declares
    if types.get('jar') and not a.url.endswith('/' + os.path.basename(types['jar'])): die('types file is for %s, the url is %s' % (os.path.basename(types['jar']), a.url))
    for k in ('nodeTypes', 'serviceTypes'):
        if not isinstance(types.get(k), list): die('types file has no %s list' % k)
    v = {'version': a.version, 'tag': a.tag, 'published': a.published or datetime.date.today().isoformat(),
         'notes': a.notes or '',
         'compat': {'nodeApi': {'builtFor': a.node_api, 'min': a.node_api, 'testedUpTo': a.tested_up_to or a.node_api, 'max': a.max},
                    'modcron': {'testedWith': [x for x in (a.tested_with or '').split(',') if x]},
                    'platforms': a.platform},
         'nodeTypes': types['nodeTypes'], 'serviceTypes': types['serviceTypes'],
         'downloads': [{'platform': a.platform, 'url': a.url, 'sha256': a.sha256, 'size': a.size}],
         'withdrawn': None}
    if a.native_access: v['compat']['nativeAccess'] = True   # only when the jar's manifest says so (release-plugin.sh reads it)
    e['versions'].append(v)
    errs = check_entry(e)
    if errs: die('; '.join(errs))
    del e['_file']
    open(p, 'w').write(json.dumps(e, indent=2) + '\n')
    print('add-version: %s %s added' % (a.id, a.version))


def key_id_of(pem):
    der = subprocess.run(['openssl', 'pkey', '-pubin', '-in', pem, '-outform', 'DER'], capture_output=True, check=True).stdout
    return hashlib.sha256(der[-32:]).hexdigest()[:16]


def fetch(url):
    with urllib.request.urlopen(url, timeout=60) as r:
        return r.read()


def cmd_verify(a):
    raw = open(a.catalogue, 'rb').read()
    sj = json.load(open(a.sig))
    if sj.get('format') != 1 or sj.get('alg') != 'Ed25519': die('signature file: format 1 and alg Ed25519 expected (ES256 is not supported by this tool yet)')
    sig = base64.b64decode(sj['sig'])
    cat = json.loads(raw)
    if cat.get('format') != FORMAT: die('format %r is not %d' % (cat.get('format'), FORMAT))
    kid = cat.get('signedBy')
    if sj.get('keyId') != kid: die('the signature file names key %s, the catalogue %s' % (sj.get('keyId'), kid))
    pem = os.path.join(a.keys, '%s.pub.pem' % kid)
    if not (kid and os.path.exists(pem)): die('signed by key %s, which is not in %s' % (kid, a.keys))
    if key_id_of(pem) != kid: die('%s does not hold key %s' % (pem, kid))
    with tempfile.TemporaryDirectory() as t:
        open(t + '/c', 'wb').write(raw); open(t + '/s', 'wb').write(sig)
        r = subprocess.run(['openssl', 'pkeyutl', '-verify', '-pubin', '-inkey', pem, '-rawin', '-in', t + '/c', '-sigfile', t + '/s'], capture_output=True, text=True)
        if r.returncode != 0: die('signature does not match (%s)' % (r.stdout + r.stderr).strip())
    exp = datetime.datetime.fromisoformat(cat['expires'].replace('Z', '+00:00'))
    if exp < datetime.datetime.now(datetime.timezone.utc) and not a.allow_expired: die('catalogue expired at %s' % cat['expires'])
    n = 0
    for p in cat['plugins']:
        errs = check_entry(dict(p, _file=p['id'] + '.json'))
        if cat['sequence'] < 15:   # per-version type lists are required from catalogue 15 on; older catalogues stay valid
            errs = [m for m in errs if 'must be a list of type ids (read from the jar' not in m]
        if errs: die('; '.join(errs))
        if a.downloads:
            for v in p['versions']:
                for d in v['downloads']:
                    data = fetch(d['url'])
                    if hashlib.sha256(data).hexdigest() != d['sha256'] or len(data) != d['size']:
                        die('%s %s: the download at %s does not match its sha256/size' % (p['id'], v['version'], d['url']))
                    n += 1
    print('verify: signature ok (key %s…), sequence %d, %d plugins%s' % (kid[:12], cat['sequence'], len(cat['plugins']), ', %d downloads match' % n if a.downloads else ''))


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest='cmd', required=True)
    for name in ('check', 'build', 'add-version'):
        s = sub.add_parser(name); s.add_argument('--entries', default=os.path.join(ROOT, 'plugins'))
    s = sub.choices['build']
    s.add_argument('--out', default=os.path.join(ROOT, 'dist')); s.add_argument('--sequence', type=int)
    s.add_argument('--history', default=os.path.join(ROOT, 'history')); s.add_argument('--days', type=int, default=14)
    s.add_argument('--key-id', required=True)
    s = sub.choices['add-version']
    s.add_argument('id'); s.add_argument('version'); s.add_argument('--tag', required=True); s.add_argument('--url', required=True)
    s.add_argument('--sha256', required=True); s.add_argument('--size', type=int, required=True); s.add_argument('--node-api', required=True)
    s.add_argument('--tested-up-to'); s.add_argument('--tested-with'); s.add_argument('--platform', default='any')
    s.add_argument('--notes'); s.add_argument('--published'); s.add_argument('--max')
    s.add_argument('--types-json', required=True, help='file with the jar-types.sh line of this jar: {"jar":..., "nodeTypes":[...], "serviceTypes":[...]}')
    s.add_argument('--native-access', action='store_true', help="the jar's manifest says Modcron-Plugin-Native-Access: true")
    s = sub.add_parser('verify'); s.add_argument('catalogue'); s.add_argument('sig')
    s.add_argument('--keys', default=os.path.join(ROOT, 'keys')); s.add_argument('--downloads', action='store_true'); s.add_argument('--allow-expired', action='store_true')
    a = ap.parse_args()
    {'check': cmd_check, 'build': cmd_build, 'add-version': cmd_add_version, 'verify': cmd_verify}[a.cmd](a)


if __name__ == '__main__':
    main()
