#!/usr/bin/env python3
"""Fail when the source version is BEHIND the newest release tag.

Why. VersionFallback in PasClaw.Config is the product version, and the
Delphi build has no PASCLAW_VERSION env-var equivalent -- so it reports
VersionFallback verbatim. The Windows binaries on every release ARE the
Delphi build. When v0.1.3 shipped with VersionFallback still reading
'0.1.0-dev', every Windows user saw 0.1.0-dev in `pasclaw version`, in
/v1/version, in the gateway's Server: header, in the system prompt the
model reads, and in `pasclaw update`, which compared 0.1.0-dev against
v0.1.3 and told a freshly installed user they were out of date. It had
drifted silently across three releases because nothing checked.

The rule: VersionFallback must be >= the newest tag. Equal is the normal
state. Ahead is legitimate -- at release time the bump commit lands
before the tag exists. Behind is the bug, and the only state this fails.

Skips cleanly when no tags are reachable (shallow clone, fresh fork, CI
without fetch-depth 0) rather than failing: absent tags are not evidence
of a stale version.

Also checks the other places a release has to touch, so a partial bump
cannot pass: the .dproj FileVersion / ProductVersion strings, the FOUR
structured MajorVer / MinorVer / Release / Build entries beside them,
the installer default, and the value installer/README.md documents that
default as. A doc that disagrees with the script it documents sends the
reader to a wrong `iscc` invocation, and it drifted on the very first
bump after this lint was written (Codex P2 on PR #601).

The structured four are easy to miss and they are not decoration: Delphi
writes them into the binary's VS_FIXEDFILEINFO block, which is the
version Windows itself reports -- Explorer's details pane, installer
upgrade comparisons, most inventory tooling. The string FileVersion can
say one thing while the fixed block says another. The commit that added
this lint had to change Release from 0 to 3 and still would have passed
without this check (Codex P2 on PR #599).

The native clients are checked too: studio/PasclawStudio.dproj and
desktop/PasclawDesktop.dproj. They ship in the same release under the same
version, and their exes said 1.0.0.0 in v0.1.7 because nothing bumped
them. These two keep the version the way current RAD Studio writes it, as
MSBuild properties in the Win32 and Win64 groups: VerInfo_MajorVer /
VerInfo_MinorVer / VerInfo_Release (the fixed block) and the FileVersion=
and ProductVersion= entries of VerInfo_Keys (the strings). Every
occurrence has to agree, so one platform cannot be bumped without the
other. Only the Windows keys are looked at; the Android versionName and
the Apple CFBundleVersion entries in the same files are left alone.
"""
import re
import subprocess
import sys

CONFIG = 'src/pkg/config/PasClaw.Config.pas'
DPROJ = 'src/pasclaw/PasClaw.dproj'
ISS = 'installer/pasclaw.iss'
ISS_DOC = 'installer/README.md'
CLIENT_DPROJS = ['studio/PasclawStudio.dproj', 'desktop/PasclawDesktop.dproj']


def parts(v):
    """Numeric segments of a version; a -suffix sorts BEFORE the release."""
    v = v.strip().lstrip('vV')
    pre = '-' in v
    nums = [int(n) for n in re.findall(r'\d+', v.split('-')[0])]
    while len(nums) < 3:
        nums.append(0)
    return (nums[:3], 0 if pre else 1)


def read(path, pattern):
    m = re.search(pattern, open(path).read())
    return m.group(1) if m else None


def check_client_dproj(path, want, fallback, problems):
    """A FireMonkey client's Windows version info must be `want` (x.y.z)."""
    try:
        text = open(path).read()
    except OSError as e:
        problems.append(f"{path}: cannot read ({e.strerror})")
        return
    for key in ('FileVersion', 'ProductVersion'):
        # ";FileVersion=0.1.7.0;" inside a Windows VerInfo_Keys list.
        found = re.findall(r'[>;]%s=([\d.]+);' % key, text)
        if len(found) < 2:
            problems.append(
                f"{path}: expected {key}= in the Win32 and the Win64 "
                f"VerInfo_Keys, found {len(found)}")
        for got in found:
            if '.'.join(str(n) for n in parts(got)[0]) != want:
                problems.append(
                    f"{path}: {key} is {got}, but VersionFallback is "
                    f"{fallback}")
    w = [int(x) for x in want.split('.')]
    for prop, n in (('VerInfo_MajorVer', w[0]), ('VerInfo_MinorVer', w[1]),
                    ('VerInfo_Release', w[2])):
        found = re.findall(r'<%s>(\d+)</%s>' % (prop, prop), text)
        if len(found) < 2:
            problems.append(
                f"{path}: expected {prop} in the Win32 and the Win64 "
                f"group, found {len(found)} -- without it MSBuild writes "
                f"1.0.0 into the exe's VS_FIXEDFILEINFO")
        for got in found:
            if int(got) != n:
                problems.append(
                    f"{path}: {prop} is {got}, but VersionFallback is "
                    f"{fallback} -- the exe's VS_FIXEDFILEINFO would "
                    f"report the stale one")


def main():
    fallback = read(CONFIG, r"VersionFallback\s*=\s*'([^']+)'")
    if not fallback:
        print(f"{CONFIG}: VersionFallback not found")
        return 1

    problems = []

    # Everything else must agree with the fallback's numeric version.
    want = '.'.join(str(n) for n in parts(fallback)[0])
    for path, pat, label in [
        (DPROJ, r'"FileVersion">([\d.]+)<', 'FileVersion'),
        (DPROJ, r'"ProductVersion">([\d.]+)<', 'ProductVersion'),
        (ISS, r'#define MyAppVersion "([^"]+)"', 'MyAppVersion'),
        (ISS_DOC, r'\| `MyAppVersion` \| `([\d.]+)` \|', 'documented MyAppVersion default'),
    ]:
        got = read(path, pat)
        if got is None:
            problems.append(f"{path}: {label} not found")
        elif '.'.join(str(n) for n in parts(got)[0]) != want:
            problems.append(
                f"{path}: {label} is {got}, but VersionFallback is {fallback}")

    # The structured fields Delphi writes into VS_FIXEDFILEINFO. Compared
    # against the .dproj's own FileVersion, which is the four-part form:
    # Major.Minor.Release.Build. Build is free -- Delphi can auto-increment
    # it and a release does not have to touch it -- so only the first three
    # are pinned, against the first three of FileVersion.
    fileversion = read(DPROJ, r'"FileVersion">([\d.]+)<')
    structured = {}
    for field in ('MajorVer', 'MinorVer', 'Release', 'Build'):
        v = read(DPROJ, r'VersionInfo Name="%s">(\d+)<' % field)
        if v is None:
            problems.append(f"{DPROJ}: structured {field} not found")
        else:
            structured[field] = int(v)

    if fileversion and len(structured) == 4:
        fv = [int(x) for x in fileversion.split('.')]
        while len(fv) < 4:
            fv.append(0)
        got3 = [structured['MajorVer'], structured['MinorVer'],
                structured['Release']]
        if got3 != fv[:3]:
            problems.append(
                f"{DPROJ}: structured MajorVer.MinorVer.Release is "
                f"{'.'.join(str(x) for x in got3)}, but FileVersion is "
                f"{fileversion} -- Delphi writes the structured four into "
                f"VS_FIXEDFILEINFO, so the binary would report the stale one")

    for path in CLIENT_DPROJS:
        check_client_dproj(path, want, fallback, problems)

    try:
        tag = subprocess.run(['git', 'describe', '--tags', '--abbrev=0'],
                             capture_output=True, text=True, timeout=10)
        latest = tag.stdout.strip() if tag.returncode == 0 else ''
    except Exception:
        latest = ''

    if not latest:
        print(f"version sync: VersionFallback={fallback}; "
              "no tags reachable, tag comparison skipped")
    elif parts(fallback) < parts(latest):
        problems.append(
            f"{CONFIG}: VersionFallback is {fallback}, BEHIND the newest "
            f"tag {latest} -- Delphi builds ship this string verbatim")
    else:
        print(f"version sync: VersionFallback={fallback}, newest tag={latest}")

    for p in problems:
        print('  ' + p)
    if problems:
        print(f"version sync: {len(problems)} problem(s)")
        return 1
    print("version sync: OK")
    return 0


if __name__ == '__main__':
    sys.exit(main())
