#!/usr/bin/env python3
"""Tests for scripts/delphi-warnings.py: the parser and the --check gate.

Samples live in src/tests/fixtures/delphi_warnings/:
  main.log    the "baseline" build (relay build.log shape)
  moved.log   the same warnings at other line numbers   -> pass
  new.log     one warning in a file that had none        -> fail
  more.log    a third copy of an existing warning        -> fail
  fewer.log   one copy of a warning fixed                -> pass + notice
  job.json    the relay's get_job JSON (lines, no suffix)
  msbuild.log absolute paths, (line,col), MSBuild's repeated summary
  srcroot.log main.log from a local MSBuild in C:\\src\\PasClaw (a checkout
              under a folder named like a repo folder)
  truncated.json relay JSON whose lines were cut (warning_count 2, 1 line)

Usage: python3 -I src/tests/delphi_warnings_test.py   (exit 0 when all hold)
"""
import os
import shutil
import subprocess
import sys
import tempfile
import zipfile

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(os.path.dirname(HERE))
TOOL = os.path.join(REPO, 'scripts', 'delphi-warnings.py')
FIX = os.path.join(HERE, 'fixtures', 'delphi_warnings')

failures = []


def run(*args):
    p = subprocess.run([sys.executable, '-I', TOOL] + list(args),
                       stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                       universal_newlines=True)
    return p.returncode, p.stdout


def expect(name, cond, detail=''):
    if cond:
        print('ok   ' + name)
    else:
        print('FAIL ' + name + ('\n' + detail if detail else ''))
        failures.append(name)


def fix(name):
    return os.path.join(FIX, name)


P = 'src/pasclaw/PasClaw.dproj|Win64|'
OUTLINE = (P + 'src/pkg/tools/PasClaw.Tools.Outline.pas|W1050|WideChar '
           "reduced to byte char in set expressions. Consider using "
           "'CharInSet' function in 'System.SysUtils' unit.")


def test_parse():
    rc, out = run(fix('main.log'))
    rows = out.splitlines()
    expect('parse: exit 0', rc == 0, out)
    expect('parse: hints are not warnings',
           not any('H2077' in r for r in rows), out)
    expect('parse: one row per key, count 2 for the repeated warning',
           OUTLINE + '|2' in rows, out)
    expect('parse: line numbers left out of the key',
           not any('(140)' in r or '|140|' in r for r in rows), out)
    expect('parse: project suffix stripped, path uses forward slashes',
           all('[' not in r and '\\' not in r for r in rows), out)
    expect('parse: a bare unit name resolves to the project dir',
           P + 'src/pasclaw/PasClaw.Main.pas|W1036|Variable \'X\' might '
           'not have been initialized|1' in rows, out)
    expect('parse: four keys in all', len(rows) == 4, out)


def test_json():
    rc, out = run(fix('job.json'))
    expect('json: project and platform from the get_job fields',
           out.strip() == 'studio/PasclawStudio.dproj|Win32|'
           "studio/MasterDetail.pas|W1057|Implicit string cast from "
           "'AnsiString' to 'string'|1", out)


def test_msbuild():
    rc, out = run(fix('msbuild.log'))
    rows = out.splitlines()
    expect('msbuild: summary repeat not double counted, abs paths cut',
           rows == [
               'desktop/PasclawDesktop.dproj|Win64|desktop/uDesktopMain.pas'
               "|W1000|Symbol 'FileAge' is deprecated|1",
               'desktop/PasclawDesktop.dproj|Win64|src/pkg/json/'
               'PasClaw.JSON.pas|W1050|WideChar reduced to byte char in set'
               ' expressions.|1'], out)


def test_gate(tmp):
    base = os.path.join(tmp, 'baseline.txt')
    rc, out = run('--update', base, fix('main.log'))
    expect('update: writes the baseline', rc == 0 and os.path.exists(base),
           out)
    with open(base) as fh:
        text = fh.read()
    expect('update: header lists the build and its total',
           '#   src/pasclaw/PasClaw.dproj Win64: 5\n' in text, text)

    rc, out = run('--check', base, fix('main.log'))
    expect('check: same counts pass', rc == 0 and 'OK' in out, out)
    expect('check: same counts print no notice', 'notice' not in out, out)

    rc, out = run('--check', base, fix('moved.log'))
    expect('check: moved lines pass', rc == 0 and 'notice' not in out, out)

    rc, out = run('--check', base, fix('new.log'))
    expect('check: a new warning fails', rc == 1, out)
    expect('check: the new key is named',
           'NEW WARNING (0 -> 1): ' + P +
           'src/pkg/agent/PasClaw.Decisions.pas|W1050' in out, out)

    rc, out = run('--check', base, fix('more.log'))
    expect('check: a higher count fails', rc == 1, out)
    expect('check: the count change is shown',
           'NEW WARNING (2 -> 3): ' + OUTLINE in out, out)

    rc, out = run('--check', base, fix('fewer.log'))
    expect('check: a lower count passes', rc == 0, out)
    expect('check: a lower count says the baseline can shrink',
           'baseline can shrink' in out and '--update' in out and
           'fewer (2 -> 1): ' + OUTLINE in out, out)

    # Builds not in the input are not checked: a Win32 row stays put.
    with open(base, 'a') as fh:
        fh.write('src/pasclaw/PasClaw.dproj|Win32|src/x.pas|W1000|y|4\n')
    rc, out = run('--check', base, fix('main.log'))
    expect('check: other builds in the baseline are ignored',
           rc == 0 and 'notice' not in out, out)

    rc, out = run('--update', base, fix('fewer.log'))
    with open(base) as fh:
        text = fh.read()
    expect('update: shrinks this build, keeps the others',
           OUTLINE + '|1\n' in text and '|Win32|src/x.pas|' in text, text)

    rc, out = run('--check', os.path.join(tmp, 'missing.txt'),
                  fix('main.log'))
    expect('check: a missing baseline is an error, not a pass', rc == 2,
           out)


def test_inputs(tmp):
    """A directory of saved relay result zips works as input."""
    d = os.path.join(tmp, 'results')
    os.makedirs(d)
    with zipfile.ZipFile(os.path.join(d, 'pasclaw-win64.zip'), 'w') as z:
        z.write(fix('main.log'), 'build.log')
        z.writestr('result.json', '{"exit_code":0,"warning_count":6}')
    sub = os.path.join(d, 'studio-win32')
    os.makedirs(sub)
    shutil.copy(fix('job.json'), os.path.join(sub, 'job.json'))
    rc, out = run(d)
    rows = out.splitlines()
    expect('dir: reads zips and job.json', rc == 0 and len(rows) == 5 and
           OUTLINE + '|2' in rows, out)

    base = os.path.join(tmp, 'b2.txt')
    run('--update', base, d)
    rc, out = run('--check', base, d)
    expect('dir: check against its own baseline passes', rc == 0, out)

    # A build.log with no hint lines and no banner can't be placed.
    bad = os.path.join(tmp, 'bare.log')
    with open(bad, 'w') as fh:
        fh.write("x.pas(1): warning W1000: Symbol 'Time' is deprecated\n")
    rc, out = run(bad)
    expect('unnamed build with warnings is an error', rc != 0 and
           '--project' in out, out)
    rc, out = run('--project', 'studio/PasclawStudio.dproj',
                  '--platform', 'Win64', bad)
    expect('--project/--platform name it',
           rc == 0 and out.startswith('studio/PasclawStudio.dproj|Win64|'
                                      'studio/x.pas|W1000|'), out)


def test_checkout_root(tmp):
    """A checkout under C:\\src\\PasClaw keys the same as the relay build."""
    rc, relay = run(fix('main.log'))
    rc2, local = run(fix('srcroot.log'))
    expect('root: C:\\src\\PasClaw log gives the relay\'s keys',
           rc == 0 and rc2 == 0 and local == relay, local)
    base = os.path.join(tmp, 'root-baseline.txt')
    run('--update', base, fix('main.log'))
    rc, out = run('--check', base, fix('srcroot.log'))
    expect('root: checks clean against the relay baseline',
           rc == 0 and 'NEW WARNING' not in out and 'notice' not in out, out)
    d = os.path.join(tmp, 'desk')
    os.makedirs(d)
    with open(os.path.join(d, 'b.log'), 'w') as fh:
        fh.write('  Embarcadero Delphi for Win64 compiler version 37.0\n'
                 'C:\\src\\PasClaw\\src\\pkg\\json\\PasClaw.JSON.pas(874): '
                 'warning W1050: x [C:\\src\\PasClaw\\desktop\\'
                 'PasclawDesktop.dproj]\n'
                 'uDesktopMain.pas(88): warning W1000: y '
                 '[C:\\src\\PasClaw\\desktop\\PasclawDesktop.dproj]\n')
    rc, out = run(d)
    expect('root: desktop project and its paths are repo paths',
           out.splitlines() == [
               'desktop/PasclawDesktop.dproj|Win64|desktop/uDesktopMain.pas'
               '|W1000|y|1',
               'desktop/PasclawDesktop.dproj|Win64|src/pkg/json/'
               'PasClaw.JSON.pas|W1050|x|1'], out)


def test_truncated_json(tmp):
    """Relay JSON keeps 200 lines; a cut list must not pass or shrink."""
    base = os.path.join(tmp, 'trunc-baseline.txt')
    run('--update', base, fix('main.log'))
    with open(base) as fh:
        before = fh.read()
    rc, out = run('--check', base, fix('truncated.json'))
    expect('truncated: --check refuses (exit 2)', rc == 2, out)
    expect('truncated: says to use the build.log',
           'build.log' in out and 'warning_count 2' in out, out)
    rc, out = run('--update', base, fix('truncated.json'))
    with open(base) as fh:
        after = fh.read()
    expect('truncated: --update refuses and leaves the baseline',
           rc == 2 and after == before, out)

    # With the full log next to it (in a zip, or as a sidecar), the log
    # is used and the cut JSON is ignored.
    zp = os.path.join(tmp, 'both.zip')
    with zipfile.ZipFile(zp, 'w') as z:
        z.write(fix('main.log'), 'build.log')
        z.write(fix('truncated.json'), 'job.json')
    rc, out = run('--check', base, zp)
    expect('truncated: a zip with the log uses the log', rc == 0, out)
    d = os.path.join(tmp, 'side')
    os.makedirs(d)
    shutil.copy(fix('main.log'), os.path.join(d, 'build.log'))
    shutil.copy(fix('truncated.json'), os.path.join(d, 'job.json'))
    rc, out = run('--check', base, d)
    expect('truncated: a build.log beside the JSON wins', rc == 0, out)


def main():
    tmp = tempfile.mkdtemp(prefix='delphi-warnings-test-')
    try:
        test_parse()
        test_json()
        test_msbuild()
        test_gate(tmp)
        test_inputs(tmp)
        test_checkout_root(tmp)
        test_truncated_json(tmp)
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    if failures:
        print('FAIL: %d case(s): %s' % (len(failures), ', '.join(failures)))
        return 1
    print('delphi_warnings_test: all cases pass')
    return 0


if __name__ == '__main__':
    sys.exit(main())
