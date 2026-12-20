#!/usr/bin/env python3
"""Delphi warning baseline and gate.

Reads Delphi build output and turns each compiler warning (W####, not the
H#### hints) into a key:

    project|platform|file|code|message

Paths use forward slashes and are relative to the repo. Line numbers are
left out of the key, so an edit that moves code up or down does not change
it; the same warning can occur several times in one file, so each key
carries a count.

Inputs (files or directories; a directory is searched for all of these):
  * a relay result zip (the result_zip_url download): build.log inside it
  * a build.log (or any *.log) from the relay or from MSBuild / dcc
  * the relay's get_job / compile JSON (project_file, platform, lines)

The project and platform come from the JSON fields, else from the
"[dir\\Project.dproj]" suffix and the "Embarcadero Delphi for Win64"
banner in the log. --project / --platform override both.

Usage:
  delphi-warnings.py INPUT...                   print keys with counts
  delphi-warnings.py --check BASELINE INPUT...  exit 1 on any new warning
  delphi-warnings.py --update BASELINE INPUT... rewrite the builds' rows

--check and --update only look at the project/platform pairs the inputs
cover; rows for other builds in the baseline are left alone.

Baseline format: one "key|count" row per line, sorted; "#" lines are
comments.

The relay cannot run in CI, so this is a tool for whoever builds with
Delphi (see docs/contributing.md), not a CI job.
"""
import argparse
import glob
import io
import json
import os
import posixpath
import re
import sys
import zipfile

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

# file(line): warning W1050: message [dir\Project.dproj]
# file(line,col) also occurs in some dcc versions.
WARN_RE = re.compile(
    r'^\s*(?P<file>[^\s(][^()]*?)\((?P<line>\d+)(?:,\d+)?\):\s+'
    r'warning\s+(?P<code>W\d+):\s*(?P<msg>.*?)\s*$')
# IDE / msbuild "[dcc64 Warning] file(line): W1050 message"
IDE_RE = re.compile(
    r'^\s*\[dcc\w*\s+Warning\]\s+(?P<file>[^()]+?)\((?P<line>\d+)'
    r'(?:,\d+)?\):\s+(?P<code>W\d+)\s+(?P<msg>.*?)\s*$')
PROJ_SUFFIX_RE = re.compile(r'\s*\[(?P<proj>[^\[\]]+\.dproj)\]\s*$', re.I)
BANNER_RE = re.compile(r'Embarcadero Delphi for (?P<plat>\w+) compiler')
# MSBuild repeats every warning in a summary after this line.
SUMMARY_RE = re.compile(r'^\s*Build (succeeded|FAILED)\.\s*$')
# Short platform names dcc prints in its banner -> relay platform names.
BANNER_PLATFORMS = {'win32': 'Win32', 'win64': 'Win64', 'win64x': 'Win64x',
                    'linux64': 'Linux64', 'osx64': 'OSX64',
                    'osxarm64': 'OSXARM64'}


def top_dirs():
    try:
        return {d for d in os.listdir(REPO)
                if os.path.isdir(os.path.join(REPO, d))
                and not d.startswith('.')}
    except OSError:
        return set()


TOP_DIRS = top_dirs() | {'src', 'studio', 'desktop', 'browser-desktop'}


def known_projects():
    """Repo paths of the .dproj files, longest first."""
    found = {'src/pasclaw/PasClaw.dproj', 'studio/PasclawStudio.dproj',
             'desktop/PasclawDesktop.dproj',
             'browser-desktop/PasclawBrowser.dproj'}
    for pat in ('*/*.dproj', '*/*/*.dproj'):
        for f in glob.glob(os.path.join(REPO, pat)):
            rel = os.path.relpath(f, REPO).replace(os.sep, '/')
            if not rel.startswith(('.', 'build/', 'vendor/')):
                found.add(rel)
    return sorted(found, key=lambda r: (-len(r), r))


KNOWN_PROJECTS = known_projects()


def is_abs(p):
    return bool(re.match(r'^[A-Za-z]:/', p)) or p.startswith('/')


def longest_repo_suffix(p):
    """The longest tail of an absolute path that exists in this checkout."""
    parts = p.split('/')
    for i in range(1, len(parts)):
        tail = '/'.join(parts[i:])
        if tail and os.path.exists(os.path.join(REPO, *tail.split('/'))):
            return '/'.join(parts[:i]) + '/', tail
    return None


def norm_project(p):
    """A .dproj as printed -> (repo path, checkout root or '').

    For an absolute path the checkout root is found from the END of the
    path: the known repo path of the project (src/pasclaw/PasClaw.dproj,
    ...) or else the longest tail that exists in this checkout. Cutting at
    the first folder named like a repo folder would be wrong for a
    checkout under C:\\src\\PasClaw.
    """
    if not p:
        return '', ''
    p = p.strip().replace('\\', '/')
    if not is_abs(p):
        return posixpath.normpath(p), ''
    low = p.lower()
    for rel in KNOWN_PROJECTS:
        if low.endswith('/' + rel.lower()):
            return rel, p[:len(p) - len(rel)]
    hit = longest_repo_suffix(p)
    if hit:
        return hit[1], hit[0]
    return p, ''


def strip_to_repo(p, root):
    """Cut an absolute warning path down to the part under the repo."""
    if root and p.lower().startswith(root.lower()):
        return p[len(root):]
    hit = longest_repo_suffix(p)
    if hit:
        return hit[1]
    return p        # outside the checkout (say the RTL): keep it whole


def norm_file(f, project, root=''):
    """Make a warning's file path repo-relative.

    dcc prints paths relative to the project's directory: a unit found
    through the search path shows as src\\pkg\\... (relative to the zip
    root on the relay) while a unit next to the .dproj shows bare, e.g.
    MasterDetail.pas for studio/PasclawStudio.dproj.
    """
    f = f.strip().replace('\\', '/')
    if is_abs(f):
        return posixpath.normpath(strip_to_repo(f, root))
    first = f.split('/', 1)[0]
    if first in TOP_DIRS:
        return posixpath.normpath(f)
    base = posixpath.dirname(project) if project else ''
    return posixpath.normpath(posixpath.join(base, f))


class Build:
    """Warnings of one project/platform build."""

    def __init__(self, source):
        self.source = source
        self.project = ''
        self.platform = ''
        self.root = ''          # checkout root, for absolute paths
        self.raw = []           # (file as printed, code, message)
        self.from_json = False
        self.reported = None    # the JSON's warning_count

    def set_project(self, p):
        self.project, root = norm_project(p)
        if root:
            self.root = root

    def incomplete(self):
        """The relay's JSON keeps at most 200 lines: count must match."""
        return self.reported is not None and self.reported != len(self.raw)

    def keys(self):
        out = {}
        for f, code, msg in self.items():
            k = '|'.join((self.project, self.platform, f, code, msg))
            out[k] = out.get(k, 0) + 1
        return out

    def items(self):
        for f, code, msg in self.raw:
            yield norm_file(f, self.project, self.root), code, msg


def parse_lines(lines, build):
    """Collect warnings from log lines into build; sniff project/platform."""
    for line in lines:
        line = line.rstrip('\r\n')
        if SUMMARY_RE.match(line):
            break
        m = BANNER_RE.search(line)
        if m and not build.platform:
            build.platform = BANNER_PLATFORMS.get(m.group('plat').lower(),
                                                  m.group('plat'))
            continue
        pm = PROJ_SUFFIX_RE.search(line)
        if pm:
            line = line[:pm.start()]
            if not build.project:
                build.set_project(pm.group('proj'))
        m = WARN_RE.match(line) or IDE_RE.match(line)
        if m:
            msg = re.sub(r'\s+', ' ', m.group('msg')).strip()
            build.raw.append((m.group('file'), m.group('code'), msg))
    return build


def parse_json(data, source):
    b = Build(source)
    b.set_project(data.get('project_file') or '')
    b.platform = data.get('platform') or ''
    b.from_json = True
    if isinstance(data.get('warning_count'), int):
        b.reported = data['warning_count']
    return parse_lines(data.get('lines') or [], b)


def parse_text(text, source):
    stripped = text.lstrip()
    if stripped.startswith('{'):
        try:
            data = json.loads(text)
        except ValueError:
            data = None
        if isinstance(data, dict) and 'lines' in data:
            return parse_json(data, source)
    return parse_lines(text.splitlines(), Build(source))


def decode(raw):
    for enc in ('utf-8-sig', 'cp1252', 'latin-1'):
        try:
            return raw.decode(enc)
        except UnicodeDecodeError:
            pass
    return raw.decode('latin-1')


def parse_zip(path):
    with zipfile.ZipFile(path) as z:
        names = z.namelist()
        log = next((n for n in names
                    if posixpath.basename(n).lower() == 'build.log'), None)
        if log is None:
            raise ValueError('%s: no build.log inside' % path)
        b = parse_text(decode(z.read(log)), path)
        job = next((n for n in names
                    if posixpath.basename(n).lower() == 'job.json'), None)
        if job is not None:
            apply_meta(b, json.loads(decode(z.read(job))))
        return b


def apply_meta(b, data):
    if data.get('project_file'):
        b.set_project(data['project_file'])
    if data.get('platform'):
        b.platform = data['platform']


def collect(inputs):
    """Expand directories; yield the files worth reading."""
    for p in inputs:
        if os.path.isdir(p):
            for root, dirs, files in os.walk(p):
                dirs.sort()
                for f in sorted(files):
                    low = f.lower()
                    if low.endswith(('.zip', '.log', '.json')) and \
                            low != 'result.json':
                        yield os.path.join(root, f)
        else:
            yield p


def load(inputs, project='', platform=''):
    builds = []
    for path in collect(inputs):
        if path.lower().endswith('.zip'):
            b = parse_zip(path)
        else:
            with open(path, 'rb') as fh:
                b = parse_text(decode(fh.read()), path)
            # A job.json (the get_job JSON) saved next to a build.log
            # names that build.
            side = os.path.join(os.path.dirname(path), 'job.json')
            if os.path.basename(path).lower() == 'build.log' and \
                    os.path.isfile(side):
                with open(side, 'rb') as fh:
                    apply_meta(b, json.loads(decode(fh.read())))
        if project:
            b.set_project(project)
        if platform:
            b.platform = platform
        builds.append(b)
    return builds


def die(msg):
    """Refuse to judge the build: exit 2, never a pass or a plain fail."""
    print(msg, file=sys.stderr)
    sys.exit(2)


def merge(builds):
    """{(project, platform): {key: count}}.

    Refuses builds it can't name, and relay JSON whose lines were cut
    (warning_count higher than the lines kept) unless a build.log for the
    same build is among the inputs, which is then used instead.
    """
    logs = {(b.project, b.platform) for b in builds if not b.from_json}
    out = {}
    for b in builds:
        if b.from_json and (b.project, b.platform) in logs:
            continue        # the build.log of this build is here: use it
        if b.incomplete():
            die(
                'error: %s: the JSON lists %d warning line(s) but reports'
                ' warning_count %d; the relay keeps only 200 lines. Use'
                ' the build.log from the result zip (result_zip_url)'
                ' instead.' % (b.source, len(b.raw), b.reported))
        if not b.project or not b.platform:
            if not b.raw:
                print('note: %s: no warnings and no project/platform found;'
                      ' skipped (save the get_job JSON as job.json next to'
                      ' it, or pass --project/--platform)' % b.source,
                      file=sys.stderr)
                continue
            die('error: %s: cannot tell the project or platform;'
                             ' pass --project/--platform' % b.source)
        scope = out.setdefault((b.project, b.platform), {})
        for k, n in b.keys().items():
            # Two inputs for the same build (say the zip and its JSON)
            # describe one build, so take the larger count, not the sum.
            scope[k] = max(scope.get(k, 0), n)
    return out


def read_baseline(path):
    rows = {}
    if not os.path.exists(path):
        return rows
    with open(path, encoding='utf-8') as fh:
        for ln in fh:
            ln = ln.rstrip('\n')
            if not ln.strip() or ln.startswith('#'):
                continue
            key, _, n = ln.rpartition('|')
            rows[key] = rows.get(key, 0) + int(n)
    return rows


def scope_of(key):
    p = key.split('|', 2)
    return (p[0], p[1])


def check(baseline, scopes):
    """Return (failures, shrinkable) as lists of (key, old, new)."""
    worse, better = [], []
    for scope, keys in sorted(scopes.items()):
        base = {k: n for k, n in baseline.items() if scope_of(k) == scope}
        for k in sorted(set(base) | set(keys)):
            old, new = base.get(k, 0), keys.get(k, 0)
            if new > old:
                worse.append((k, old, new))
            elif new < old:
                better.append((k, old, new))
    return worse, better


HEADER = """\
# Delphi compiler warnings on main, one row per warning kind:
#   project|platform|file|code|message|count
# Line numbers are left out on purpose. Checked by
#   make delphi-warnings-check DELPHI_RESULTS=<dir of saved relay results>
# Regenerate rows for the builds you have results for with
#   python3 -I scripts/delphi-warnings.py --update delphi-warnings-baseline.txt <dir>
# Builds checked (warnings on main when this file was last updated):
"""


def write_baseline(path, rows, scopes):
    totals = {}
    for k, n in rows.items():
        totals[scope_of(k)] = totals.get(scope_of(k), 0) + n
    for s in scopes:
        totals.setdefault(s, 0)
    with open(path, 'w', encoding='utf-8', newline='\n') as fh:
        fh.write(HEADER)
        for (proj, plat), n in sorted(totals.items()):
            fh.write('#   %s %s: %d\n' % (proj, plat, n))
        for k in sorted(rows):
            if rows[k] > 0:
                fh.write('%s|%d\n' % (k, rows[k]))


def read_covered(path):
    """Builds listed in the header, including ones with 0 warnings."""
    out = set()
    if not os.path.exists(path):
        return out
    with open(path, encoding='utf-8') as fh:
        for ln in fh:
            m = re.match(r'^#\s{3}(\S+\.dproj) (\S+): \d+$', ln.rstrip('\n'))
            if m:
                out.add((m.group(1), m.group(2)))
    return out


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split('\n\n')[0])
    g = ap.add_mutually_exclusive_group()
    g.add_argument('--check', metavar='BASELINE')
    g.add_argument('--update', metavar='BASELINE')
    ap.add_argument('--project', default='',
                    help='repo path of the .dproj, e.g. src/pasclaw/PasClaw.dproj')
    ap.add_argument('--platform', default='', help='e.g. Win64')
    ap.add_argument('inputs', nargs='+')
    a = ap.parse_args(argv)

    scopes = merge(load(a.inputs, a.project, a.platform))
    if not scopes:
        print('error: no builds found in %s' % ' '.join(a.inputs),
              file=sys.stderr)
        return 2

    if a.update:
        rows = {k: n for k, n in read_baseline(a.update).items()
                if scope_of(k) not in scopes}
        for keys in scopes.values():
            rows.update(keys)
        covered = read_covered(a.update) | set(scopes)
        write_baseline(a.update, rows, covered)
        for (proj, plat), keys in sorted(scopes.items()):
            print('%s %s: %d warnings' % (proj, plat, sum(keys.values())))
        print('wrote %s' % a.update)
        return 0

    if a.check:
        if not os.path.exists(a.check):
            print('error: no baseline at %s' % a.check, file=sys.stderr)
            return 2
        baseline = read_baseline(a.check)
        worse, better = check(baseline, scopes)
        for (proj, plat), keys in sorted(scopes.items()):
            base = sum(n for k, n in baseline.items()
                       if scope_of(k) == (proj, plat))
            print('%s %s: %d warnings (baseline %d)'
                  % (proj, plat, sum(keys.values()), base))
        for k, old, new in worse:
            print('NEW WARNING (%d -> %d): %s' % (old, new, k))
        if better:
            print('notice: %d warning kind(s) went down; the baseline can'
                  ' shrink (run with --update %s):' % (len(better), a.check))
            for k, old, new in better:
                print('  fewer (%d -> %d): %s' % (old, new, k))
        if worse:
            print('FAIL: %d warning kind(s) new or more frequent than in %s'
                  % (len(worse), a.check))
            return 1
        print('OK: no new Delphi warnings')
        return 0

    for scope in sorted(scopes):
        for k, n in sorted(scopes[scope].items()):
            print('%s|%d' % (k, n))
    return 0


if __name__ == '__main__':
    sys.exit(main())
