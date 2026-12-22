program updater_version_tests;
{ CompareVersions (PasClaw.Updater), which `pasclaw update` uses to decide
  whether the latest release is newer than this build. A dev build's version
  is `git describe` output (v0.1.5-36-g4f611ca); comparing it with the tag it
  sits on (v0.1.5) used to loop for ever. Run it under a time limit when
  checking that: a regression hangs rather than fails.

  Then PickAsset: which file of a release each platform installs from. The
  names are the ones release-artifacts.yml uploads; the setup zip must win
  over the portable zip and over a bare setup exe. }
{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$APPTYPE CONSOLE}
uses
  SysUtils, PasClaw.JSON, PasClaw.Updater;

var
  Fails: Integer = 0;

const
  ReleaseAssets =
    { The DOS and Windows XP zips come first: no platform's suffix may
      match either (an XP zip ends in -x86.zip, not -x86-setup.zip). }
    '[{"name":"pasclaw-0.1.6-dos.zip","browser_download_url":"https://x/dos","size":8},' +
    ' {"name":"pasclaw-0.1.6-winxp-x86.zip","browser_download_url":"https://x/xp","size":9},' +
    ' {"name":"PasClaw-0.1.6-x64-portable.zip","browser_download_url":"https://x/p64","size":1},' +
    ' {"name":"PasClaw-0.1.6-x64-setup.exe","browser_download_url":"https://x/e64","size":2},' +
    ' {"name":"PasClaw-0.1.6-x64-setup.zip","browser_download_url":"https://x/s64","size":3,' +
    '  "digest":"sha256:abc"},' +
    ' {"name":"PasClaw-0.1.6-x86-portable.zip","browser_download_url":"https://x/p86","size":4},' +
    ' {"name":"PasClaw-0.1.6-x86-setup.zip","browser_download_url":"https://x/s86","size":5},' +
    ' {"name":"pasclaw-0.1.6-linux-aarch64.tar.gz","browser_download_url":"https://x/la","size":6},' +
    ' {"name":"pasclaw-0.1.6-linux-x86_64.tar.gz","browser_download_url":"https://x/lx","size":7}]';

procedure CheckPick(const Suffix, WantName, WantUrl: string);
var
  Arr: TJsonArray;
  Url, Name, Digest: string;
  Size: Int64;
  Got: Boolean;
begin
  Arr := TJsonArray.Parse(ReleaseAssets);
  try
    Got := PickAsset(Arr, Suffix, Url, Name, Digest, Size);
  finally
    Arr.Free;
  end;
  if (Got = (WantName <> '')) and (Name = WantName) and (Url = WantUrl) then
    WriteLn(Format('  ok: %s -> %s', [Suffix, Name]))
  else
  begin
    WriteLn(Format('FAIL: %s -> %s %s, want %s %s', [Suffix, Name, Url, WantName, WantUrl]));
    Inc(Fails);
  end;
end;

procedure CheckContainer(const Mountinfo: string; Want: Boolean; const What: string);
begin
  if MountinfoSaysContainer(Mountinfo) = Want then
    WriteLn('  ok: mountinfo of ' + What + ': container ' + BoolToStr(Want, True))
  else
  begin
    WriteLn('FAIL: mountinfo of ' + What + ': want container ' + BoolToStr(Want, True));
    Inc(Fails);
  end;
end;

procedure Check(const A, B: string; Want: Integer);
var
  Got: Integer;
begin
  Got := CompareVersions(A, B);
  if Got = Want then
    WriteLn(Format('  ok: %s vs %s = %d', [A, B, Got]))
  else
  begin
    WriteLn(Format('FAIL: %s vs %s = %d, want %d', [A, B, Got, Want]));
    Inc(Fails);
  end;
end;

begin
  { Plain releases. }
  Check('v0.1.5', 'v0.1.5', 0);
  Check('0.1.5', 'v0.1.5', 0);
  Check('v0.1.4', 'v0.1.5', -1);
  Check('v0.1.10', 'v0.1.9', 1);
  Check('v0.2', 'v0.2.0', 0);
  { A dev build on top of the latest tag is up to date (this one hung). }
  Check('v0.1.5-36-g4f611ca', 'v0.1.5', 1);
  Check('v0.1.5-36-g4f611ca-dirty', 'v0.1.5', 1);
  Check('v0.1.5', 'v0.1.5-36-g4f611ca', -1);
  { ...but one on an older tag is not. }
  Check('v0.1.4-3-gabc1234', 'v0.1.5', -1);
  Check('v0.1.5-2-gabc1234', 'v0.1.5-36-g4f611ca', -1);
  { A pre-release is older than its release. }
  Check('v0.2.0-rc1', 'v0.2.0', -1);
  Check('v0.2.0', 'v0.2.0-rc1', 1);
  Check('v0.2.0-rc1', 'v0.1.9', 1);
  { No version from git at all: terminates, and the release counts as newer. }
  Check('dev', 'v0.1.5', -1);
  Check('', 'v0.1.5', -1);

  { Each platform's asset. }
  CheckPick('-x64-setup.zip', 'PasClaw-0.1.6-x64-setup.zip', 'https://x/s64');
  CheckPick('-x86-setup.zip', 'PasClaw-0.1.6-x86-setup.zip', 'https://x/s86');
  CheckPick('-linux-x86_64.tar.gz', 'pasclaw-0.1.6-linux-x86_64.tar.gz', 'https://x/lx');
  CheckPick('-linux-aarch64.tar.gz', 'pasclaw-0.1.6-linux-aarch64.tar.gz', 'https://x/la');
  { Case does not matter; no suffix (no published build) picks nothing. }
  CheckPick('-X64-SETUP.ZIP', 'PasClaw-0.1.6-x64-setup.zip', 'https://x/s64');
  CheckPick('', '', '');
  CheckPick('-linux-riscv64.tar.gz', '', '');
  { The root filesystem says container: a hosted gateway's (containerd), a
    Docker one, a podman one -- not a plain disk, nor an overlay that is
    not a container's layers. }
  CheckContainer('3089 2850 0:345 / / rw,relatime - overlay overlay rw,lowerdir=' +
    '/var/lib/containerd/io.containerd.snapshotter.v1.overlayfs/snapshots/13/fs,upperdir=' +
    '/var/lib/containerd/io.containerd.snapshotter.v1.overlayfs/snapshots/14/fs', True, 'containerd');
  CheckContainer('612 580 0:52 / / rw,relatime master:309 - overlay overlay rw,lowerdir=' +
    '/var/lib/docker/overlay2/l/ABC:/var/lib/docker/overlay2/l/DEF', True, 'docker');
  CheckContainer('20 1 0:40 / / rw - overlay overlay rw,lowerdir=/home/u/.local/share/containers/storage/overlay/l/X',
    True, 'podman');
  CheckContainer('28 1 254:0 / / rw,relatime - ext4 /dev/vda rw,discard', False, 'a plain disk');
  CheckContainer('25 1 0:22 / / rw - overlay overlay rw,lowerdir=/run/live/rootfs/filesystem.squashfs',
    False, 'a live CD''s overlay');
  CheckContainer('99 28 0:60 / /var/lib/docker/overlay2/x/merged rw - overlay overlay rw,lowerdir=/var/lib/docker/overlay2/l/A'#10 +
    '28 1 254:0 / / rw,relatime - ext4 /dev/vda rw', False, 'a host running Docker (its own root is a disk)');

  { This build's own suffix is one of those (Linux CI) or none. }
  if (HostPlatformName = 'linux-x86_64') and (HostAssetSuffix <> '-linux-x86_64.tar.gz') then
  begin
    WriteLn('FAIL: HostAssetSuffix on linux-x86_64 = ' + HostAssetSuffix);
    Inc(Fails);
  end
  else
    WriteLn('  ok: ' + HostPlatformName + ' installs from *' + HostAssetSuffix);
  if Fails > 0 then
  begin
    WriteLn(Format('updater_version_tests: %d failed', [Fails]));
    Halt(1);
  end;
  WriteLn('updater_version_tests: OK');
end.
