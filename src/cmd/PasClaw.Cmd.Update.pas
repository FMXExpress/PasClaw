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

function Cmd_Update_Run(const Argv: array of string): Integer;
var
  i: Integer;
  CheckOnly, Checked: Boolean;
  Owner, Repo, Err, Done, Blocker: string;
  Info: TReleaseInfo;
  Current, BinPath: string;
  Cmp: Integer;
begin
  CheckOnly := False;
  Owner := DefaultUpdateOwner;
  Repo  := DefaultUpdateRepo;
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
  if HostBuildFlavour <> '' then
    PrintLn('  build:    ' + HostBuildFlavour + ' (updates from pasclaw-<version>' +
            HostAssetSuffix + ')');
  PrintLn('  fetching latest release...');

  if not FetchLatestRelease(Owner, Repo, Info, Err) then
  begin
    PrintLn(Ansi.Yellow + '  ' + Err + Ansi.Reset);
    if ManualUpdateHint(HostBuildFlavour, Owner, Repo) <> '' then
      PrintLn('  ' + ManualUpdateHint(HostBuildFlavour, Owner, Repo) + '.');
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
    else if HostBuildFlavour <> '' then
      PrintLn(Ansi.Yellow + '  ' + NoAssetMessage(HostPlatformName, HostBuildFlavour,
              Info.TagName) + ' -- see ' + Info.HtmlUrl + Ansi.Reset)
    else
      PrintLn(Ansi.Yellow + '  no *' + HostAssetSuffix +
              ' in this release -- see ' + Info.HtmlUrl + Ansi.Reset);
    Exit(0);
  end;
  PrintLn('  asset:    ' + Info.AssetName + '  (' + IntToStr(Info.AssetSize) + ' bytes)');

  if CheckOnly then Exit(0);

  BinPath := ParamStr(0);
  Blocker := SelfUpdateBlocker(BinPath);
  if Blocker <> '' then
  begin
    PrintLn(Ansi.Yellow + '  ' + Blocker + Ansi.Reset);
    Exit(1);
  end;
  PrintLn('  downloading...');
  if not ApplyUpdate(Info, BinPath, Checked, Done, Err) then
  begin
    if Checked then PrintLn('  sha256 matches the release.');
    PrintLn(Ansi.Red + '  ' + Err + Ansi.Reset);
    Exit(1);
  end;
  if Checked then PrintLn('  sha256 matches the release.');
  PrintLn(Ansi.Green + '  ' + Info.TagName + ': ' + Done + Ansi.Reset);
  Result := 0;
end;

end.
