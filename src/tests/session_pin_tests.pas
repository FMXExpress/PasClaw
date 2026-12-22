program session_pin_tests;
(*
  The pin on a chat session (meta.pinned_at, PasClaw.Session.Store):

    - SetSessionPinned stamps the time, keeps it on a second pin, clears
      it on unpin, and says False for a session that is not there. A
      session that was never pinned has no "pinned_at" key in its file.
    - Pinning does not touch updated_at, and ListSessions stays
      newest-first: the pinned group is the clients' to draw.
    - The pin is the FILE's. A handle loaded before the pin and saved
      after it -- a rename, a compaction that swaps the transcript, a
      turn that was running -- keeps the pin; one loaded while pinned
      and saved after the unpin does not bring it back.
    - A save that lands between SetSessionPinned's read and its swap is
      not lost: the pin is tried again on the new file.
    - ResetSessionStats keeps it; an export carries it and an import of
      that export is pinned too.
    - The maintenance pass removes no session, pinned or not, however old.

  PASCLAW_HOME must be a scratch directory; `make test-session-pin` sets it.
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}
{$IFDEF FPC}{$CODEPAGE UTF8}{$ENDIF}

uses
  SysUtils, Classes, DateUtils,
  PasClaw.Utils,
  PasClaw.Providers.Types,
  PasClaw.Session.Store,
  PasClaw.Session.Port,
  PasClaw.Maintain;

procedure Fail_(const Msg: string);
begin
  WriteLn('FAIL: ' + Msg);
  Halt(1);
end;

procedure Check(Cond: Boolean; const Msg: string);
begin
  if not Cond then Fail_(Msg);
end;

function NowUnixUTC: Int64;
begin
  Result := DateTimeToUnix(Now, False);
end;

function HomeLooksIsolated: Boolean;
var
  H: string;
begin
  H := GetEnvironmentVariable('PASCLAW_HOME');
  Result := (H <> '') and (Pos('session-pin', H) > 0);
end;

procedure MakeSession(const Id, Title: string; Updated: Int64; Turns: Integer);
var
  S: TSession;
  i: Integer;
begin
  if FileExists(SessionPath(Id)) then DeleteFile(SessionPath(Id));
  S := TSession.Create(Id);
  try
    S.Meta.Title := Title;
    S.Meta.CreatedAt := Updated;
    S.Meta.UpdatedAt := Updated;
    SetLength(S.Messages, Turns * 2);
    for i := 0 to Turns - 1 do
    begin
      S.Messages[i * 2]     := MakeMessage(mrUser, Format('question %d', [i]));
      S.Messages[i * 2 + 1] := MakeMessage(mrAssistant, Format('answer %d', [i]));
    end;
    S.Save;
  finally
    S.Free;
  end;
end;

function LoadPinnedAt(const Id: string): Int64;
var
  S: TSession;
begin
  S := TSession.Create(Id);
  try
    Result := S.Meta.PinnedAt;
  finally
    S.Free;
  end;
end;

procedure TestSetAndClear;
const
  Id = '20260101T000001-pin00001';
var
  At, At2: Int64;
  Before: Int64;
  S: TSession;
begin
  MakeSession(Id, 'first', 1000, 2);
  Check(Pos('pinned_at', ReadFileText(SessionPath(Id))) = 0,
        'a session never pinned has no pinned_at key');
  Check(StoredSessionPinnedAt(Id) = 0, 'not pinned to start with');

  Before := NowUnixUTC - 2;
  Check(SetSessionPinned(Id, True, At), 'pin answers True');
  Check(At >= Before, 'pin stamps the time');
  Check(StoredSessionPinnedAt(Id) = At, 'the file holds the pin');
  Check(LoadPinnedAt(Id) = At, 'a load reads the pin');

  S := TSession.Create(Id);
  try
    Check(S.Meta.UpdatedAt = 1000, 'pinning leaves updated_at alone');
    Check(Length(S.Messages) = 4, 'pinning leaves the transcript alone');
    Check(S.Meta.Title = 'first', 'pinning leaves the title alone');
  finally
    S.Free;
  end;

  Sleep(1100);
  Check(SetSessionPinned(Id, True, At2), 'a second pin answers True');
  Check(At2 = At, 'a second pin keeps the first time');

  Check(SetSessionPinned(Id, False, At2), 'unpin answers True');
  Check(At2 = 0, 'unpin reports 0');
  Check(LoadPinnedAt(Id) = 0, 'unpinned on disk');
  Check(Pos('pinned_at', ReadFileText(SessionPath(Id))) = 0,
        'unpin takes the key out again');
  Check(SetSessionPinned(Id, False, At2), 'a second unpin answers True');

  Check(not SetSessionPinned('20260101T000001-nosuch00', True, At2),
        'no such session: False');
  Check(not SetSessionPinned('../etc/passwd', True, At2), 'unsafe id: False');
end;

procedure TestListOrderUnchanged;
const
  Old = '20260101T000002-pinold00';
  New_ = '20260101T000003-pinnew00';
var
  L: TSessionMetaArray;
  At: Int64;
  i, IOld, INew: Integer;
begin
  MakeSession(Old, 'old one', 2000, 1);
  MakeSession(New_, 'new one', 3000, 1);
  Check(SetSessionPinned(Old, True, At), 'pin the old one');
  L := ListSessions;
  IOld := -1; INew := -1;
  for i := 0 to High(L) do
  begin
    if L[i].Id = Old then IOld := i;
    if L[i].Id = New_ then INew := i;
  end;
  Check((IOld >= 0) and (INew >= 0), 'both listed');
  Check(INew < IOld, 'the list is still newest-first: the pin does not reorder it');
  Check(L[IOld].PinnedAt = At, 'the list carries the pin');
  Check(L[INew].PinnedAt = 0, 'and none for the other');
end;

procedure TestStaleHandleKeepsPin;
const
  Id = '20260101T000004-pinstale';
var
  Stale: TSession;
  At, At2: Int64;
begin
  MakeSession(Id, 'before rename', 4000, 6);
  Stale := TSession.Create(Id);          { loaded BEFORE the pin }
  try
    Check(Stale.Meta.PinnedAt = 0, 'the handle starts unpinned');
    Check(SetSessionPinned(Id, True, At), 'pin behind its back');
    { A rename and a compaction at once: new title, a summary in the
      system prompt, most of the transcript gone. }
    Stale.Meta.Title := 'after rename';
    Stale.Meta.SystemPromptOverride := 'summary of the earlier turns';
    SetLength(Stale.Messages, 2);
    Stale.Touch;
    Stale.Save;
    Check(Stale.Meta.PinnedAt = At, 'the saving handle learns the pin');
  finally
    Stale.Free;
  end;
  Check(LoadPinnedAt(Id) = At, 'the pin survives a stale handle''s save');
  Stale := TSession.Create(Id);
  try
    Check(Stale.Meta.Title = 'after rename', 'and the rename landed');
    Check(Length(Stale.Messages) = 2, 'and the compaction landed');
    { Loaded pinned; unpinned behind its back; saved. }
    Check(SetSessionPinned(Id, False, At2), 'unpin behind its back');
    Stale.Meta.Title := 'third name';
    Stale.Save;
  finally
    Stale.Free;
  end;
  Check(LoadPinnedAt(Id) = 0, 'a stale handle does not bring an old pin back');
end;

const
  RaceId = '20260101T000005-pinrace0';
var
  RaceHits: Integer = 0;

procedure RaceProbe;
var
  S: TSession;
begin
  Inc(RaceHits);
  if RaceHits > 1 then Exit;             { once: the retry must then go through }
  S := TSession.Create(RaceId);
  try
    S.Meta.Title := 'saved meanwhile';
    S.Save;
  finally
    S.Free;
  end;
end;

procedure TestConcurrentSaveIsNotLost;
var
  At: Int64;
  S: TSession;
begin
  MakeSession(RaceId, 'racy', 5000, 1);
  RaceHits := 0;
  Check(SetSessionPinned(RaceId, True, At, RaceProbe), 'pin with a save in the middle');
  Check(RaceHits = 2, 'the swap was refused once and tried again');
  S := TSession.Create(RaceId);
  try
    Check(S.Meta.Title = 'saved meanwhile', 'the other save is still there');
    Check(S.Meta.PinnedAt > 0, 'and so is the pin');
  finally
    S.Free;
  end;
  Check(not FileExists(SessionPath(RaceId) + '.pin.tmp'), 'no temp file left');
end;

procedure TestStatsResetKeepsPin;
const
  Id = '20260101T000006-pinstats';
var
  S: TSession;
  At: Int64;
begin
  MakeSession(Id, 'stats', 6000, 1);
  S := TSession.Create(Id);
  try
    S.Meta.Stats.Turns := 3;
    S.Meta.Stats.InputTokens := 100;
    S.Save;
  finally
    S.Free;
  end;
  Check(SetSessionPinned(Id, True, At), 'pin');
  Check(ResetSessionStats(Id), 'stats reset');
  Check(LoadPinnedAt(Id) = At, 'the stats reset keeps the pin');
end;

procedure TestExportImport;
const
  Id = '20260101T000007-pinport0';
var
  At: Int64;
  Body, Err: string;
  Ids: TImportedIds;
begin
  MakeSession(Id, 'travels', 7000, 2);
  Check(SetSessionPinned(Id, True, At), 'pin');
  Check(ExportSessionJSON(Id, Body, Err), 'export: ' + Err);
  Check(Pos('"pinned_at"', Body) > 0, 'the export carries the pin');
  Check(ImportSessions(Body, Ids, Err) = 1, 'import: ' + Err);
  Check(Ids[0] <> Id, 'the import is a copy');
  Check(LoadPinnedAt(Ids[0]) = At, 'the imported copy is pinned, at the same time');
  Check(LoadPinnedAt(Id) = At, 'the original still is');
  { And an export of an unpinned one imports unpinned. }
  Check(SetSessionPinned(Id, False, At), 'unpin');
  Check(ExportSessionJSON(Id, Body, Err), 'export 2');
  Check(ImportSessions(Body, Ids, Err) = 1, 'import 2');
  Check(LoadPinnedAt(Ids[0]) = 0, 'an unpinned export imports unpinned');
end;

procedure TestMaintenanceKeepsSessions;
const
  Pinned = '20240101T000008-pinmaint';
  Plain  = '20240101T000009-oldplain';
var
  O: TMaintainOptions;
  R: TMaintainReport;
  Err: string;
  At, NowU: Int64;
begin
  NowU := NowUnixUTC;
  { Two years old, both. }
  MakeSession(Pinned, 'old and pinned', NowU - 730 * 86400, 1);
  MakeSession(Plain, 'old and not', NowU - 730 * 86400, 1);
  Check(SetSessionPinned(Pinned, True, At), 'pin');
  O := DefaultMaintainOptions(nil);
  O.Home := GetEnvironmentVariable('PASCLAW_HOME');
  O.Workspace := 'workspace';
  O.Today := FormatDateTime('yyyy-mm-dd', Now);
  O.NowUnix := NowU;
  O.SinceDays := 1;
  O.Review := False;
  O.DoBackup := False;
  O.Scars := False;
  O.Version := 'test';
  Check(RunMaintenance(O, R, Err), 'maintenance runs: ' + Err);
  Check(FileExists(SessionPath(Pinned)), 'maintenance keeps an old pinned session');
  Check(LoadPinnedAt(Pinned) = At, 'and its pin');
  Check(FileExists(SessionPath(Plain)), 'maintenance removes no session at all');
end;

begin
  if not HomeLooksIsolated then
  begin
    WriteLn('session_pin_tests: SKIP -- run through make test-session-pin');
    Halt(0);
  end;
  TestSetAndClear;
  TestListOrderUnchanged;
  TestStaleHandleKeepsPin;
  TestConcurrentSaveIsNotLost;
  TestStatsResetKeepsPin;
  TestExportImport;
  TestMaintenanceKeepsSessions;
  WriteLn('session_pin_tests: OK');
end.
