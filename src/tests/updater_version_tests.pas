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
  SysUtils, PasClaw.JSON, PasClaw.Platform, PasClaw.Updater;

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

  { A release from before the Windows XP zip existed (v0.1.7), or one
    whose XP job failed: every other asset, and no -winxp-x86.zip. }
  ReleaseAssetsNoXP =
    '[{"name":"PasClaw-0.1.7-x64-portable.zip","browser_download_url":"https://x/p64","size":1},' +
    ' {"name":"PasClaw-0.1.7-x64-setup.zip","browser_download_url":"https://x/s64","size":3},' +
    ' {"name":"PasClaw-0.1.7-x86-portable.zip","browser_download_url":"https://x/p86","size":4},' +
    ' {"name":"PasClaw-0.1.7-x86-setup.zip","browser_download_url":"https://x/s86","size":5},' +
    ' {"name":"PasClaw-Studio-0.1.7-x86-portable.zip","browser_download_url":"https://x/st","size":5},' +
    ' {"name":"pasclaw-0.1.7-dos.zip","browser_download_url":"https://x/dos","size":8},' +
    ' {"name":"pasclaw-0.1.7-linux-x86_64.tar.gz","browser_download_url":"https://x/lx","size":7}]';

{ What the build of APlatform and AFlavour installs from, out of AssetsJson. }
procedure CheckBuildPick(const AssetsJson, APlatform, AFlavour, WantName: string);
var
  Arr: TJsonArray;
  Url, Name, Digest: string;
  Size: Int64;
begin
  Arr := TJsonArray.Parse(AssetsJson);
  try
    PickAsset(Arr, AssetSuffixFor(APlatform, AFlavour), Url, Name, Digest, Size);
  finally
    Arr.Free;
  end;
  if Name = WantName then
    WriteLn(Format('  ok: %s%s installs from "%s"', [APlatform, AFlavour, Name]))
  else
  begin
    WriteLn(Format('FAIL: %s "%s" installs from "%s", want "%s"',
                   [APlatform, AFlavour, Name, WantName]));
    Inc(Fails);
  end;
end;

procedure CheckText(const What, Got, Needle: string; Want: Boolean);
begin
  if (Pos(Needle, Got) > 0) = Want then
    WriteLn('  ok: ' + What)
  else
  begin
    WriteLn('FAIL: ' + What + ': "' + Got + '"');
    Inc(Fails);
  end;
end;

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

  (* Which asset each build installs from. The Windows XP build (Free
     Pascal, 32-bit Windows) is windows-x86 too, and takes its own zip and
     nothing else: never the Delphi installer, whatever the platform. *)
  CheckBuildPick(ReleaseAssets, 'windows-x86', WinXPBuildFlavour, 'pasclaw-0.1.6-winxp-x86.zip');
  CheckBuildPick(ReleaseAssets, 'windows-x64', WinXPBuildFlavour, 'pasclaw-0.1.6-winxp-x86.zip');
  CheckBuildPick(ReleaseAssetsNoXP, 'windows-x86', WinXPBuildFlavour, '');
  CheckBuildPick(ReleaseAssetsNoXP, 'windows-x64', WinXPBuildFlavour, '');
  { The Delphi builds and Linux, as before, with or without an XP zip. }
  CheckBuildPick(ReleaseAssets, 'windows-x86', '', 'PasClaw-0.1.6-x86-setup.zip');
  CheckBuildPick(ReleaseAssets, 'windows-x64', '', 'PasClaw-0.1.6-x64-setup.zip');
  CheckBuildPick(ReleaseAssets, 'windows-arm64', '', 'PasClaw-0.1.6-x64-setup.zip');
  CheckBuildPick(ReleaseAssets, 'linux-x86_64', '', 'pasclaw-0.1.6-linux-x86_64.tar.gz');
  CheckBuildPick(ReleaseAssets, 'linux-aarch64', '', 'pasclaw-0.1.6-linux-aarch64.tar.gz');
  CheckBuildPick(ReleaseAssets, 'macos-arm64', '', '');
  CheckBuildPick(ReleaseAssetsNoXP, 'windows-x86', '', 'PasClaw-0.1.7-x86-setup.zip');
  CheckBuildPick(ReleaseAssetsNoXP, 'windows-x64', '', 'PasClaw-0.1.7-x64-setup.zip');
  CheckBuildPick(ReleaseAssetsNoXP, 'linux-x86_64', '', 'pasclaw-0.1.7-linux-x86_64.tar.gz');
  if AssetSuffixFor('windows-x86', WinXPBuildFlavour) = WinXPAssetSuffix then
    WriteLn('  ok: the Windows XP build''s suffix is ' + WinXPAssetSuffix)
  else begin WriteLn('FAIL: the Windows XP build''s suffix'); Inc(Fails); end;

  { A release with no XP zip says so, names the zip, and not as "windows-x86". }
  CheckText('no XP zip: says there is no Windows XP build',
    NoAssetMessage('windows-x86', WinXPBuildFlavour, 'v0.1.7'), 'this release has no Windows XP build', True);
  CheckText('no XP zip: names the zip',
    NoAssetMessage('windows-x86', WinXPBuildFlavour, 'v0.1.7'), 'pasclaw-0.1.7-winxp-x86.zip', True);
  CheckText('no XP zip: says the other Windows downloads are not it',
    NoAssetMessage('windows-x86', WinXPBuildFlavour, 'v0.1.7'), 'not installed over this one', True);
  CheckText('another platform''s message is as it was',
    NoAssetMessage('linux-x86_64', '', 'v0.1.7') + '|', 'this release has no linux-x86_64 build|', True);
  CheckText('the XP hint names the OpenSSL DLLs',
    ManualUpdateHint(WinXPBuildFlavour, 'FMXExpress', 'PasClaw'), 'libeay32.dll', True);
  CheckText('the XP hint names the releases page',
    ManualUpdateHint(WinXPBuildFlavour, 'FMXExpress', 'PasClaw'),
    'https://github.com/FMXExpress/PasClaw/releases', True);
  CheckText('no hint for another build', ManualUpdateHint('', 'o', 'r') + '|', '|', True);
  if ManualUpdateHint('', 'o', 'r') <> '' then begin WriteLn('FAIL: a hint for a standard build'); Inc(Fails); end;
  { This build, compiled for Linux, is no Windows XP build. }
  {$IFDEF LINUX}
  if HostBuildFlavour <> '' then begin WriteLn('FAIL: HostBuildFlavour on Linux = ' + HostBuildFlavour); Inc(Fails); end
  else WriteLn('  ok: a Linux build has no build flavour');
  {$ENDIF}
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
