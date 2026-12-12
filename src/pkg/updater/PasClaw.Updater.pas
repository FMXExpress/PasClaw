(*
  PasClaw.Updater - self-update from the GitHub release assets.

  Flow:
    1. GET <api>/repos/<owner>/<repo>/releases/latest (api is
       https://api.github.com, or $PASCLAW_UPDATE_API for a mirror/test).
    2. Compare tag_name (e.g. "v0.2.0") against this build's version.
    3. Pick the asset this build installs from, by how its name ends:
         Windows x64 / ARM64   PasClaw-<ver>-x64-setup.zip  (x64 runs
                                emulated on Windows on ARM)
         Windows x86           PasClaw-<ver>-x86-setup.zip
         Linux x86_64          pasclaw-<ver>-linux-x86_64.tar.gz
         Linux aarch64         pasclaw-<ver>-linux-aarch64.tar.gz
       No other platform has a published build.
    4. Download the bytes to a work dir; when the release lists a
       sha256 digest for the asset, check it.
    5. Windows: unzip, then open the setup exe with /DIR set to this
       binary's folder, so the copy that ran `pasclaw update` is the one
       replaced (a running .exe can't be overwritten; the installer can,
       once pasclaw exits). Linux: untar, copy the new `pasclaw` next to
       this one, then rename it over -- replacing a running executable
       is legal there.
*)
unit PasClaw.Updater;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

uses
  SysUtils,
  PasClaw.JSON;

type
  TReleaseInfo = record
    TagName:     string;
    Name:        string;
    HtmlUrl:     string;
    AssetUrl:    string;
    AssetName:   string;
    AssetSize:   Int64;
    AssetDigest: string;     { "sha256:<hex>" when GitHub lists one }
    Found:       Boolean;
  end;

{ This build's OS and CPU, as the release names spell them: windows-x64,
  linux-x86_64, ... }
function HostPlatformName: string;
{ How the name of the asset this build updates from ends; '' when no
  release asset is built for this platform. }
function HostAssetSuffix: string;
function CompareVersions(const A, B: string): Integer;     { -1, 0, +1 }
function NormalizeVersion(const V: string): string;
{ The first asset whose name ends with Suffix (case-insensitive). }
function PickAsset(Assets: TJsonArray; const Suffix: string;
                   out Url, Name, Digest: string; out Size: Int64): Boolean;
function FetchLatestRelease(const Owner, Repo: string;
                            out Info: TReleaseInfo;
                            out ErrMsg: string): Boolean;
{ Raw bytes of URL into DestPath. With Digest ("sha256:<hex>") the file
  must match it; Checked says whether it was checked. }
function DownloadAsset(const URL, DestPath, Digest: string;
                       out Checked: Boolean;
                       out ErrMsg: string): Boolean;
{ Install from the downloaded archive (a setup zip on Windows, a tarball
  elsewhere) over TargetBinary. Done says what happened, for the user. }
function InstallUpdate(const Archive, TargetBinary: string;
                       out Done, ErrMsg: string): Boolean;
{ A new folder for one update's files, under the temp folder: a random
  name, made in one step that fails when the name exists, readable only
  by this user (0700 on POSIX; Windows' %TEMP% is the user's own). }
function CreatePrivateWorkDir(out Dir, ErrMsg: string): Boolean;
{ Delete Dir and everything under it. }
function RemoveTree(const Dir: string): Boolean;

implementation

uses
  Classes,
  { No Winapi.Windows: its DeleteFile and FindClose would hide SysUtils'. }
  {$IFDEF FPC}{$IFDEF UNIX} BaseUnix, {$ENDIF}{$ENDIF}
  {$IFNDEF FPC} System.IOUtils, {$ENDIF}
  {$IFNDEF FPC}{$IFDEF POSIX} Posix.SysStat, Posix.UniStd, Posix.Errno, {$ENDIF}{$ENDIF}
  PasClaw.Crypto.HMAC,
  PasClaw.Crypto.Random,
  PasClaw.Platform,
  PasClaw.Providers.HTTP,
  PasClaw.Skills.Zip;

{$IFNDEF MSWINDOWS}
function LastOSErrno: Integer;
(* errno for the "rename failed" diagnostic (the Windows install runs
   the installer instead). Not SysUtils.GetLastOSError: Delphi for Linux
   doesn't declare it (E2003, PR #229). *)
begin
  {$IFDEF FPC}
  Result := GetLastOSError;
  {$ELSE}
  Result := errno;
  {$ENDIF}
end;
{$ENDIF}

function HostPlatformName: string;
begin
  {$IF DEFINED(MSWINDOWS) OR DEFINED(WINDOWS)}
    { Delphi's Windows-on-ARM target (if it ships) would define
      CPUARM64; FPC's Windows-aarch64 cross-build defines CPUAARCH64.
      For 64-bit x86, Delphi defines CPUX64 / CPU64BITS and FPC
      CPUX86_64. (Codex P2 on PR #115.) }
    {$IF DEFINED(CPUARM64) OR DEFINED(CPUAARCH64)}
      Result := 'windows-arm64';
    {$ELSEIF DEFINED(CPUX86_64) OR DEFINED(CPUX64) OR DEFINED(CPU64BITS)}
      Result := 'windows-x64';
    {$ELSE}
      Result := 'windows-x86';
    {$ENDIF}
  {$ELSEIF DEFINED(DARWIN) OR DEFINED(MACOS)}
    {$IF DEFINED(CPUAARCH64) OR DEFINED(CPUARM64)}
      Result := 'macos-arm64';
    {$ELSE}
      Result := 'macos-x86_64';
    {$ENDIF}
  {$ELSEIF DEFINED(LINUX)}
    {$IF DEFINED(CPUAARCH64) OR DEFINED(CPUARM64)}
      Result := 'linux-aarch64';
    {$ELSEIF DEFINED(CPUX86_64) OR DEFINED(CPUX64)}
      Result := 'linux-x86_64';
    {$ELSE}
      Result := 'linux-i386';
    {$ENDIF}
  {$ELSE}
    Result := 'unknown';
  {$ENDIF}
end;

function HostAssetSuffix: string;
var
  P: string;
begin
  P := HostPlatformName;
  if (P = 'windows-x64') or (P = 'windows-arm64') then Result := '-x64-setup.zip'
  else if P = 'windows-x86' then Result := '-x86-setup.zip'
  else if (P = 'linux-x86_64') or (P = 'linux-aarch64') then
    Result := '-' + P + '.tar.gz'
  else Result := '';
end;

function NormalizeVersion(const V: string): string;
var
  s: string;
begin
  s := Trim(V);
  if (s <> '') and ((s[1] = 'v') or (s[1] = 'V')) then
    s := Copy(s, 2, MaxInt);
  Result := s;
end;

function ParseNum(const S: string; var Pos: Integer): Integer;
var
  N: string;
begin
  N := '';
  while (Pos <= Length(S)) and (S[Pos] >= '0') and (S[Pos] <= '9') do
  begin
    N := N + S[Pos];
    Inc(Pos);
  end;
  if N = '' then Result := 0 else Result := StrToIntDef(N, 0);
  if (Pos <= Length(S)) and (S[Pos] = '.') then Inc(Pos);
end;

{ The dotted number at the front of a version, and what follows it:
  v0.1.5-36-g4f611ca -> '0.1.5' + '-36-g4f611ca'. }
procedure SplitVersion(const V: string; out Core, Suffix: string);
var
  S: string;
  i: Integer;
begin
  S := NormalizeVersion(V);
  i := 1;
  while (i <= Length(S)) and (((S[i] >= '0') and (S[i] <= '9')) or (S[i] = '.')) do
    Inc(i);
  Core   := Copy(S, 1, i - 1);
  Suffix := Copy(S, i, MaxInt);
end;

{ `git describe` past a tag: -<commits>-g<hash>, maybe -dirty after it.
  Commits is how far past the tag; -1 when Suffix is not that shape. }
function GitDescribeCommits(const Suffix: string): Integer;
var
  i, Start: Integer;
  Rest: string;
begin
  Result := -1;
  if (Length(Suffix) < 4) or (Suffix[1] <> '-') then Exit;
  i := 2;
  Start := i;
  while (i <= Length(Suffix)) and (Suffix[i] >= '0') and (Suffix[i] <= '9') do Inc(i);
  if (i = Start) or (i + 1 > Length(Suffix)) or (Suffix[i] <> '-') or (Suffix[i + 1] <> 'g') then Exit;
  Inc(i, 2);
  Start := i;
  while (i <= Length(Suffix)) and
        (((Suffix[i] >= '0') and (Suffix[i] <= '9')) or
         ((Suffix[i] >= 'a') and (Suffix[i] <= 'f'))) do Inc(i);
  if i = Start then Exit;
  Rest := Copy(Suffix, i, MaxInt);
  if (Rest <> '') and (Rest <> '-dirty') then Exit;
  Result := StrToIntDef(Copy(Suffix, 2, Pos('-g', Suffix) - 2), -1);
end;

(* -1 when A is older than B, 0 the same, +1 newer. The dotted numbers
   decide; with the same numbers, a `git describe` suffix is AFTER the
   release (a dev build on top of v0.1.5 is up to date) and any other
   suffix BEFORE it (v0.2.0-rc1 is older than v0.2.0).

   The numbers used to be read straight off the whole string by ParseNum,
   which stops at a character that is neither digit nor dot without moving
   past it: from a dev build (v0.1.5-36-g4f611ca against the latest tag
   v0.1.5) the loop below never ended, and `pasclaw update --check` spun at
   full CPU. Reading only the dotted part, every character is consumed. *)
function CompareVersions(const A, B: string): Integer;
var
  Pa, Pb: Integer;
  Na, Nb: Integer;
  Ca, Cb, Xa, Xb: string;
  Ga, Gb, Ra, Rb: Integer;
begin
  SplitVersion(A, Ca, Xa);
  SplitVersion(B, Cb, Xb);
  Pa := 1; Pb := 1;
  while (Pa <= Length(Ca)) or (Pb <= Length(Cb)) do
  begin
    if Pa <= Length(Ca) then Na := ParseNum(Ca, Pa) else Na := 0;
    if Pb <= Length(Cb) then Nb := ParseNum(Cb, Pb) else Nb := 0;
    if Na < Nb then Exit(-1);
    if Na > Nb then Exit( 1);
  end;
  if Xa = Xb then Exit(0);
  { Rank: a pre-release below the release, a dev build above it. }
  Ga := GitDescribeCommits(Xa);
  Gb := GitDescribeCommits(Xb);
  if Xa = '' then Ra := 0 else if Ga >= 0 then Ra := 1 else Ra := -1;
  if Xb = '' then Rb := 0 else if Gb >= 0 then Rb := 1 else Rb := -1;
  if Ra < Rb then Exit(-1);
  if Ra > Rb then Exit( 1);
  if (Ga >= 0) and (Gb >= 0) then
  begin
    if Ga < Gb then Exit(-1);
    if Ga > Gb then Exit( 1);
  end;
  Result := 0;
end;

function EndsWithText(const S, Tail: string): Boolean;
begin
  Result := (Tail <> '') and (Length(S) >= Length(Tail)) and
            SameText(Copy(S, Length(S) - Length(Tail) + 1, MaxInt), Tail);
end;

function PickAsset(Assets: TJsonArray; const Suffix: string;
                   out Url, Name, Digest: string; out Size: Int64): Boolean;
var
  i: Integer;
  Obj: TJsonObject;
  AName: string;
begin
  Url := '';
  Name := '';
  Digest := '';
  Size := 0;
  Result := False;
  if (Assets = nil) or (Suffix = '') then Exit;
  for i := 0 to Assets.Count - 1 do
  begin
    Obj := Assets.ItemObject(i);
    if Obj = nil then Continue;
    try
      AName := Obj.GetStr('name', '');
      if EndsWithText(AName, Suffix) then
      begin
        Name   := AName;
        Url    := Obj.GetStr('browser_download_url', '');
        Size   := Obj.GetInt('size', 0);
        Digest := Obj.GetStr('digest', '');
        Exit(Url <> '');
      end;
    finally
      Obj.Free;
    end;
  end;
end;

function UpdateApiBase: string;
begin
  Result := Trim(GetEnvironmentVariable('PASCLAW_UPDATE_API'));
  if Result = '' then Result := 'https://api.github.com';
  while (Result <> '') and (Result[Length(Result)] = '/') do
    SetLength(Result, Length(Result) - 1);
end;

function FetchLatestRelease(const Owner, Repo: string;
                            out Info: TReleaseInfo;
                            out ErrMsg: string): Boolean;
var
  Url: string;
  Headers: array of THeaderPair;
  Resp: THTTPResult;
  Root: TJsonObject;
  Assets: TJsonArray;
begin
  ErrMsg := '';
  Info := Default(TReleaseInfo);
  SetLength(Headers, 2);
  Headers[0] := MakeHeader('Accept',     'application/vnd.github+json');
  Headers[1] := MakeHeader('X-GitHub-Api-Version', '2022-11-28');
  Url := Format('%s/repos/%s/%s/releases/latest', [UpdateApiBase, Owner, Repo]);
  Resp := GetJSONURL(Url, Headers, 30);
  if (Resp.StatusCode < 200) or (Resp.StatusCode >= 300) then
  begin
    if Resp.StatusCode = 0 then
      ErrMsg := 'github API: ' + Resp.ErrorMsg
    else
      ErrMsg := Format('github API status=%d', [Resp.StatusCode]);
    Exit(False);
  end;

  Root := TJsonObject.Parse(Resp.Body);
  if Root = nil then begin ErrMsg := 'bad JSON from github'; Exit(False); end;
  try
    Info.TagName := Root.GetStr('tag_name', '');
    Info.Name    := Root.GetStr('name',     Info.TagName);
    Info.HtmlUrl := Root.GetStr('html_url', '');
    Info.Found   := Info.TagName <> '';
    Assets := Root.ChildArray('assets');
    if Assets <> nil then
    try
      PickAsset(Assets, HostAssetSuffix, Info.AssetUrl, Info.AssetName,
                Info.AssetDigest, Info.AssetSize);
    finally
      Assets.Free;
    end;
  finally
    Root.Free;
  end;
  Result := Info.Found;
end;

function FileSHA256Hex(const Path: string): string;
var
  F: TFileStream;
  B: TBytes;
begin
  F := TFileStream.Create(Path, fmOpenRead or fmShareDenyWrite);
  try
    SetLength(B, F.Size);
    if Length(B) > 0 then F.ReadBuffer(B[0], Length(B));
  finally
    F.Free;
  end;
  Result := BytesToHexLower(SHA256Bytes(B));
end;

function DownloadAsset(const URL, DestPath, Digest: string;
                       out Checked: Boolean;
                       out ErrMsg: string): Boolean;
var
  Headers: array of THeaderPair;
  Resp: THTTPResult;
  Strm: TFileStream;
  Want, Got: string;
begin
  ErrMsg := '';
  Checked := False;
  Result := False;
  SetLength(Headers, 1);
  Headers[0] := MakeHeader('Accept', 'application/octet-stream');
  { browser_download_url redirects to a signed CDN URL; GetURLToStream
    follows it, and writes the bytes as they are (GetJSONURL decoded
    them as UTF-8, which mangled every binary download). }
  try
    Strm := TFileStream.Create(DestPath, fmCreate);
    try
      Resp := GetURLToStream(URL, Strm, Headers, 120);
    finally
      Strm.Free;
    end;
  except
    on E: Exception do
    begin
      ErrMsg := 'write failed: ' + E.Message;
      DeleteFile(DestPath);
      Exit;
    end;
  end;
  if (Resp.StatusCode < 200) or (Resp.StatusCode >= 300) then
  begin
    if Resp.StatusCode = 0 then ErrMsg := Resp.ErrorMsg
    else ErrMsg := Format('download status=%d', [Resp.StatusCode]);
    DeleteFile(DestPath);
    Exit;
  end;
  if SameText(Copy(Digest, 1, 7), 'sha256:') then
  begin
    Want := LowerCase(Trim(Copy(Digest, 8, MaxInt)));
    try
      Got := FileSHA256Hex(DestPath);
    except
      on E: Exception do
      begin
        ErrMsg := 'cannot read the download: ' + E.Message;
        Exit;
      end;
    end;
    if Got <> Want then
    begin
      ErrMsg := 'checksum mismatch (sha256 ' + Got + ', the release lists ' + Want + ')';
      DeleteFile(DestPath);
      Exit;
    end;
    Checked := True;
  end;
  Result := True;
end;

function TempRoot: string;
begin
  {$IFDEF FPC}
  Result := GetTempDir;
  {$ELSE}
  Result := TPath.GetTempPath;
  {$ENDIF}
end;

(* Not a predictable name made with ForceDirectories: on a shared /tmp
   another user could create that folder first, with their own `pasclaw`
   in it where the extracted one is looked for, and ForceDirectories
   takes a folder that is already there. (Codex P1 on PR #719.) *)
function CreatePrivateWorkDir(out Dir, ErrMsg: string): Boolean;
var
  Tries: Integer;
  Name: string;
begin
  Dir := '';
  ErrMsg := '';
  Result := False;
  for Tries := 1 to 5 do
  begin
    try
      Name := IncludeTrailingPathDelimiter(TempRoot) + 'pasclaw-update-' +
              BytesToHexLower(GetRandomBytes(12));
    except
      on E: Exception do
      begin
        ErrMsg := E.Message;
        Exit;
      end;
    end;
    { CreateDir is mkdir / CreateDirectory: it fails when the name exists,
      a symlink included. Nobody else can write into it even before the
      chmod (the umask leaves at most 0755). }
    if CreateDir(Name) then
    begin
      {$IFDEF FPC}{$IFDEF UNIX}
      FpChmod(Name, &700);
      {$ENDIF}{$ENDIF}
      {$IFNDEF FPC}{$IFDEF POSIX}
      Posix.SysStat.chmod(PAnsiChar(UTF8String(Name)), $1C0);  { 0700 }
      {$ENDIF}{$ENDIF}
      Dir := Name;
      Exit(True);
    end;
  end;
  ErrMsg := 'cannot create a private folder in ' + TempRoot;
end;

function RemoveTree(const Dir: string): Boolean;
const
  SymLinkAttr = $400;   { faSymLink; Delphi marks the name platform-only }
var
  SR: TSearchRec;
  Child: string;
begin
  if FindFirst(IncludeTrailingPathDelimiter(Dir) + '*', faAnyFile, SR) = 0 then
  try
    repeat
      if (SR.Name = '.') or (SR.Name = '..') then Continue;
      Child := IncludeTrailingPathDelimiter(Dir) + SR.Name;
      { A symlink to a directory is removed as a link, not followed. }
      if ((SR.Attr and faDirectory) <> 0) and ((SR.Attr and SymLinkAttr) = 0) then
        RemoveTree(Child)
      else
        DeleteFile(Child);
    until FindNext(SR) <> 0;
  finally
    FindClose(SR);
  end;
  Result := RemoveDir(Dir);
end;

{ A file directly in Dir named Name, or ending with it when EndsWith. }
function FindFileIn(const Dir, Name: string; EndsWith: Boolean): string;
var
  SR: TSearchRec;
  Base: string;
  Hit: Boolean;
begin
  Result := '';
  Base := IncludeTrailingPathDelimiter(Dir);
  if FindFirst(Base + '*', faAnyFile, SR) = 0 then
  try
    repeat
      if (SR.Attr and faDirectory) <> 0 then Continue;
      if EndsWith then Hit := EndsWithText(SR.Name, Name)
      else Hit := SR.Name = Name;
      if Hit then Exit(Base + SR.Name);
    until FindNext(SR) <> 0;
  finally
    FindClose(SR);
  end;
end;

{ FindFileIn on Dir, then on each folder directly under it: the archives
  wrap their contents in a <name>-<ver>-<arch>/ folder. }
function FindInArchiveDir(const Dir, Name: string; EndsWith: Boolean): string;
var
  SR: TSearchRec;
  Base: string;
begin
  Result := FindFileIn(Dir, Name, EndsWith);
  if Result <> '' then Exit;
  Base := IncludeTrailingPathDelimiter(Dir);
  if FindFirst(Base + '*', faDirectory, SR) = 0 then
  try
    repeat
      if (SR.Name = '.') or (SR.Name = '..') or ((SR.Attr and faDirectory) = 0) then
        Continue;
      Result := FindFileIn(Base + SR.Name, Name, EndsWith);
      if Result <> '' then Exit;
    until FindNext(SR) <> 0;
  finally
    FindClose(SR);
  end;
end;

{$IFDEF MSWINDOWS}
const
  SW_SHOWNORMAL_ = 1;
function ShellExecuteW(hwnd: NativeUInt;
                       lpOperation, lpFile, lpParameters, lpDirectory: PWideChar;
                       nShowCmd: Integer): NativeUInt; stdcall;
  external 'shell32.dll' name 'ShellExecuteW';

function InstallUpdate(const Archive, TargetBinary: string;
                       out Done, ErrMsg: string): Boolean;
var
  Dir, Setup, InstallDir: string;
  SetupW, ParamsW, DirW: UnicodeString;
  Rc: NativeUInt;
begin
  Done := '';
  ErrMsg := '';
  Result := False;
  Dir := ChangeFileExt(Archive, '') + '-files';
  if not ExtractZipToDir(Archive, Dir, ErrMsg) then
  begin
    ErrMsg := 'unzip: ' + ErrMsg;
    Exit;
  end;
  Setup := FindInArchiveDir(Dir, '-setup.exe', True);
  if Setup = '' then
  begin
    ErrMsg := 'no *-setup.exe in ' + ExtractFileName(Archive);
    Exit;
  end;
  (* Into the folder this binary runs from, so an installed copy is
     upgraded in place and a portable copy is replaced where it is. No
     trailing backslash: before a closing quote it would escape it. *)
  InstallDir := ExcludeTrailingPathDelimiter(ExtractFilePath(ExpandFileName(TargetBinary)));
  SetupW  := UnicodeString(Setup);
  ParamsW := UnicodeString('/DIR="' + InstallDir + '"');
  DirW    := UnicodeString(ExtractFileDir(Setup));
  { The shell, not CreateProcess: the installer asks for elevation. }
  Rc := ShellExecuteW(0, 'open', PWideChar(SetupW), PWideChar(ParamsW),
                      PWideChar(DirW), SW_SHOWNORMAL_);
  if Rc <= 32 then
  begin
    ErrMsg := Format('could not start %s (ShellExecute %d)', [Setup, Integer(Rc)]);
    Exit;
  end;
  Done := 'the installer is open: finish it there. It installs into ' +
          InstallDir + ' (close any other running pasclaw first).';
  Result := True;
end;
{$ELSE}

function CopyFileBytes(const Src, Dst: string): Boolean;
var
  I, O: TFileStream;
begin
  I := TFileStream.Create(Src, fmOpenRead or fmShareDenyWrite);
  try
    O := TFileStream.Create(Dst, fmCreate);
    try
      if I.Size > 0 then O.CopyFrom(I, I.Size);
    finally
      O.Free;
    end;
  finally
    I.Free;
  end;
  Result := True;
end;

function InstallUpdate(const Archive, TargetBinary: string;
                       out Done, ErrMsg: string): Boolean;
var
  Dir, NewBin, Staged, Output: string;
  Args: TStringList;
  Rc: Integer;
begin
  Done := '';
  ErrMsg := '';
  Result := False;
  Dir := Archive + '-files';
  if not ForceDirectories(Dir) then
  begin
    ErrMsg := 'cannot create ' + Dir;
    Exit;
  end;
  { tar from its argv: no shell sees the paths. }
  Args := TStringList.Create;
  try
    Args.Add('-xzf');
    Args.Add(Archive);
    Args.Add('-C');
    Args.Add(Dir);
    Rc := RunArgvCapture('tar', Args, '', Output, 120000);
  finally
    Args.Free;
  end;
  if Rc <> 0 then
  begin
    ErrMsg := Format('tar exited %d: %s', [Rc, Trim(Output)]);
    Exit;
  end;
  NewBin := FindInArchiveDir(Dir, 'pasclaw', False);
  if NewBin = '' then
  begin
    ErrMsg := 'no pasclaw binary in ' + ExtractFileName(Archive);
    Exit;
  end;
  { Staged next to the target, so the rename stays on one filesystem
    and is atomic. }
  Staged := TargetBinary + '.new';
  try
    CopyFileBytes(NewBin, Staged);
  except
    on E: Exception do
    begin
      ErrMsg := 'cannot write ' + Staged + ': ' + E.Message +
                ' (does this user own ' + ExtractFileDir(TargetBinary) + '?)';
      DeleteFile(Staged);
      Exit;
    end;
  end;
  {$IFDEF FPC}{$IFDEF UNIX}
  FpChmod(Staged, &755);
  {$ENDIF}{$ENDIF}
  {$IFNDEF FPC}{$IFDEF POSIX}
  Posix.SysStat.chmod(PAnsiChar(AnsiString(Staged)), $1ED);  { 0755 }
  {$ENDIF}{$ENDIF}
  if not RenameFile(Staged, TargetBinary) then
  begin
    ErrMsg := 'rename failed (errno=' + IntToStr(LastOSErrno) + ')';
    DeleteFile(Staged);
    Exit;
  end;
  Done := 'replaced ' + TargetBinary;
  Result := True;
end;
{$ENDIF}

end.
