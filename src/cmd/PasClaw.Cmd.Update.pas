(*
  Update - self-update from the GitHub release assets.

    pasclaw update              # check + download + install
    pasclaw update --check      # only report what's available
    pasclaw update --repo o/r   # override the release repo

  Windows downloads the setup zip and opens the installer; Linux
  downloads the tarball and replaces this binary. See PasClaw.Updater.
*)
unit PasClaw.Cmd.Update;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}
{$IFDEF FPC}
  {$CODEPAGE UTF8}
  {$WARN IMPLICIT_STRING_CAST OFF}
  {$WARN IMPLICIT_STRING_CAST_LOSS OFF}
{$ENDIF}

interface

function Cmd_Update_Run(const Argv: array of string): Integer;

implementation

uses
  SysUtils,
  {$IFNDEF FPC}System.IOUtils,{$ENDIF}
  PasClaw.Config,
  PasClaw.CliUI,
  PasClaw.Logger,
  PasClaw.Updater;

procedure Help;
begin
  PrintLn('Usage: pasclaw update [--check] [--repo owner/name]');
end;

function SplitRepo(const Slug: string; out Owner, Repo: string): Boolean;
var
  p: Integer;
begin
  p := Pos('/', Slug);
  if p = 0 then Exit(False);
  Owner := Copy(Slug, 1, p - 1);
  Repo  := Copy(Slug, p + 1, MaxInt);
  Result := (Owner <> '') and (Repo <> '');
end;

function TempRoot: string;
begin
  {$IFDEF FPC}
  Result := GetTempDir;
  {$ELSE}
  Result := TPath.GetTempPath;
  {$ENDIF}
end;

function Cmd_Update_Run(const Argv: array of string): Integer;
var
  i: Integer;
  CheckOnly, Checked: Boolean;
  Owner, Repo, Err, Done: string;
  Info: TReleaseInfo;
  Current, BinPath, WorkDir, Archive: string;
  Cmp: Integer;
begin
  CheckOnly := False;
  Owner := 'FMXExpress';
  Repo  := 'PasClaw';
  i := 0;
  while i <= High(Argv) do
  begin
    if Argv[i] = '--check' then begin CheckOnly := True; Inc(i); Continue; end;
    if Argv[i] = '--repo'  then
    begin
      if i = High(Argv) then begin Help; Exit(1); end;
      if not SplitRepo(Argv[i + 1], Owner, Repo) then
      begin
        PrintLnErr('invalid --repo "' + Argv[i + 1] + '" (expected owner/name)');
        Exit(1);
      end;
      Inc(i, 2);
      Continue;
    end;
    if (Argv[i] = '-h') or (Argv[i] = '--help') then begin Help; Exit(0); end;
    Inc(i);
  end;

  Current := FormatVersion;
  PrintLn(Ansi.Bold + 'PasClaw update' + Ansi.Reset);
  PrintLn('  current:  ' + Current);
  PrintLn('  repo:     ' + Owner + '/' + Repo);
  PrintLn('  platform: ' + HostPlatformName);
  PrintLn('  fetching latest release...');

  if not FetchLatestRelease(Owner, Repo, Info, Err) then
  begin
    PrintLn(Ansi.Yellow + '  ' + Err + Ansi.Reset);
    if Pos('404', Err) > 0 then
      PrintLn('  (no releases published yet -- this is expected for a fresh repo)');
    Exit(0);
  end;

  PrintLn('  latest:   ' + Info.TagName + '  (' + Info.HtmlUrl + ')');
  Cmp := CompareVersions(Current, Info.TagName);
  if Cmp >= 0 then
  begin
    PrintLn(Ansi.Green + '  up to date.' + Ansi.Reset);
    Exit(0);
  end;
  PrintLn(Ansi.Bold + '  update available.' + Ansi.Reset);

  if Info.AssetUrl = '' then
  begin
    if HostAssetSuffix = '' then
      PrintLn(Ansi.Yellow + '  releases have no ' + HostPlatformName +
              ' build -- build it from source, see ' + Info.HtmlUrl + Ansi.Reset)
    else
      PrintLn(Ansi.Yellow + '  no *' + HostAssetSuffix +
              ' in this release -- see ' + Info.HtmlUrl + Ansi.Reset);
    Exit(0);
  end;
  PrintLn('  asset:    ' + Info.AssetName + '  (' + IntToStr(Info.AssetSize) + ' bytes)');

  if CheckOnly then Exit(0);

  BinPath := ParamStr(0);
  { A fixed archive name in a fresh folder: the asset name comes from
    the release and never becomes part of a path. }
  WorkDir := IncludeTrailingPathDelimiter(TempRoot) +
             'pasclaw-update-' + NormalizeVersion(Info.TagName) + '-' +
             FormatDateTime('yyyymmdd-hhnnsszzz', Now);
  if not ForceDirectories(WorkDir) then
  begin
    PrintLn(Ansi.Red + '  cannot create ' + WorkDir + Ansi.Reset);
    Exit(1);
  end;
  if SameText(ExtractFileExt(Info.AssetName), '.zip') then
    Archive := IncludeTrailingPathDelimiter(WorkDir) + 'update.zip'
  else
    Archive := IncludeTrailingPathDelimiter(WorkDir) + 'update.tar.gz';
  PrintLn('  downloading...');
  if not DownloadAsset(Info.AssetUrl, Archive, Info.AssetDigest, Checked, Err) then
  begin
    PrintLn(Ansi.Red + '  download failed: ' + Err + Ansi.Reset);
    RemoveTree(WorkDir);
    Exit(1);
  end;
  if Checked then PrintLn('  sha256 matches the release.');
  Result := 0;
  if not InstallUpdate(Archive, BinPath, Done, Err) then
  begin
    PrintLn(Ansi.Red + '  install failed: ' + Err + Ansi.Reset);
    Result := 1;
  end
  else
    PrintLn(Ansi.Green + '  ' + Info.TagName + ': ' + Done + Ansi.Reset);
  {$IFDEF MSWINDOWS}
  { The installer runs from WorkDir; Windows clears %TEMP% in time. }
  if Result <> 0 then RemoveTree(WorkDir);
  {$ELSE}
  RemoveTree(WorkDir);
  {$ENDIF}
end;

end.
