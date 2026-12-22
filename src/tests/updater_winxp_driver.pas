program updater_winxp_driver;
(* What the Windows XP build's `pasclaw update` does, run on this machine:
   the release list read as that build reads it (its own asset or none),
   and the install as it runs it (InstallExeFromZip through ApplyUpdateAs).
   src/tests/update_winxp_e2e.py drives it against a fake release server
   (PASCLAW_UPDATE_API).

     updater_winxp_driver check
     updater_winxp_driver apply TARGET [fail-rename-N]

   fail-rename-N makes the Nth rename of the install fail (1: moving the
   old program aside, 2: putting the new one in place). Prints key=value
   lines; exits 0 done, 3 no asset, 1 failed. *)
{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}
uses
  {$IFDEF FPC}{$IFDEF UNIX}cthreads,{$ENDIF}{$ENDIF}
  SysUtils, PasClaw.Platform, PasClaw.Updater;

var
  FailAt: Integer = 0;
  Renames: Integer = 0;

function TestRename(const OldName, NewName: string): Boolean;
begin
  Inc(Renames);
  if Renames = FailAt then Exit(False);
  Result := RenameFile(OldName, NewName);
end;

var
  Info: TReleaseInfo;
  Err, Done, Arg: string;
  Checked: Boolean;
begin
  if not FetchLatestReleaseFor('o', 'r', AssetSuffixFor('windows-x86', WinXPBuildFlavour), Info, Err) then
  begin
    WriteLn('error=' + Err);
    WriteLn('hint=' + ManualUpdateHint(WinXPBuildFlavour, 'o', 'r'));
    Halt(1);
  end;
  WriteLn('latest=' + Info.TagName);
  WriteLn('asset=' + Info.AssetName);
  if ParamStr(1) <> 'apply' then
  begin
    { What the gateway's GET /v1/update gives as its blocker. }
    if Info.AssetUrl = '' then
    begin
      WriteLn('message=' + NoAssetMessage('windows-x86', WinXPBuildFlavour, Info.TagName));
      Halt(3);
    end;
    Halt(0);
  end;
  Arg := ParamStr(3);
  if Copy(Arg, 1, 12) = 'fail-rename-' then
  begin
    FailAt := StrToIntDef(Copy(Arg, 13, MaxInt), 0);
    UpdaterRename := TestRename;
  end;
  if ApplyUpdateAs(WinXPBuildFlavour, Info, ParamStr(2), Checked, Done, Err) then
  begin
    WriteLn('checked=' + BoolToStr(Checked, True));
    WriteLn('done=' + Done);
    Halt(0);
  end;
  WriteLn('checked=' + BoolToStr(Checked, True));
  WriteLn('error=' + Err);
  if Info.AssetUrl = '' then Halt(3);
  Halt(1);
end.
