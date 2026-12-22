program session_pin_race_tests;
(*
  The pin and the transcript under load (review of the pin: a pin that
  rewrote the session file could overwrite a save that landed meanwhile,
  and a save could write back an older pin).

  One writer appends messages to a session and saves after each, the way a
  running turn does. Against it, at the same time: two threads of this
  process and a second process (this program again, --pinner) pin and
  unpin the same session as fast as they can. Afterwards:

    - every appended message is in the file, in order, none twice;
    - the pin is what the last call set, pinned and then unpinned;
    - a pin set while the writer is still saving is there when it stops.

  Runs against an isolated PASCLAW_HOME (the Makefile target sets it).
*)

{$mode delphi}{$H+}

uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils, Classes, Process,
  PasClaw.Utils,
  PasClaw.Providers.Types,
  PasClaw.Session.Store;

const
  Id       = '20260101T000009-pinrace9';
  Saves    = 400;
  PinCalls = 1500;

procedure Fail_(const Msg: string);
begin
  WriteLn('FAIL: ' + Msg);
  Halt(1);
end;

procedure Check(Cond: Boolean; const Msg: string);
begin
  if not Cond then Fail_(Msg);
end;

type
  TSaver = class(TThread)
  public
    First, Count: Integer;
    Failed: string;
    procedure Execute; override;
  end;

  TPinner = class(TThread)
  public
    Calls: Integer;
    Failed: string;
    procedure Execute; override;
  end;

procedure TSaver.Execute;
var
  S: TSession;
  i: Integer;
begin
  try
    { one handle for the whole run: what a turn in flight holds }
    S := TSession.Create(Id);
    try
      for i := First to First + Count - 1 do
      begin
        SetLength(S.Messages, Length(S.Messages) + 1);
        S.Messages[High(S.Messages)] := MakeMessage(mrUser, Format('m%d', [i]));
        S.Save;
      end;
    finally
      S.Free;
    end;
  except
    on E: Exception do Failed := E.ClassName + ': ' + E.Message;
  end;
end;

procedure PinLoop(Calls: Integer);
var
  i: Integer;
  At: Int64;
begin
  for i := 1 to Calls do
    if not SetSessionPinned(Id, Odd(i), At) then
      raise Exception.Create('SetSessionPinned answered False');
end;

procedure TPinner.Execute;
begin
  try
    PinLoop(Calls);
  except
    on E: Exception do Failed := E.ClassName + ': ' + E.Message;
  end;
end;

procedure CheckMessages(Want: Integer; const What: string);
var
  S: TSession;
  i: Integer;
begin
  S := TSession.Create(Id);
  try
    Check(S.MetaExists, What + ': the session still loads');
    Check(Length(S.Messages) = Want,
      Format('%s: %d messages in the file, %d were saved', [What, Length(S.Messages), Want]));
    for i := 0 to High(S.Messages) do
      Check(S.Messages[i].Content = Format('m%d', [i]),
        Format('%s: message %d is "%s"', [What, i, S.Messages[i].Content]));
  finally
    S.Free;
  end;
end;

function LoadPinnedAt: Int64;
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

var
  S: TSession;
  Saver: TSaver;
  Pinners: array[0..1] of TPinner;
  Child: TProcess;
  At: Int64;
  i: Integer;
  H: string;
begin
  H := GetEnvironmentVariable('PASCLAW_HOME');
  if (H = '') or (Pos('session-pin-race', H) = 0) then
  begin
    WriteLn('session_pin_race_tests: SKIP -- run through make test-session-pin-race');
    Halt(0);
  end;
  if (ParamCount >= 2) and (ParamStr(1) = '--pinner') then
  begin
    { the second process }
    PinLoop(StrToInt(ParamStr(2)));
    Halt(0);
  end;

  S := TSession.Create(Id);
  try
    S.Meta.Title := 'race';
    S.Save;
  finally
    S.Free;
  end;

  { 1. saves against pins from two threads and another process }
  Child := TProcess.Create(nil);
  Child.Executable := ParamStr(0);
  Child.Parameters.Add('--pinner');
  Child.Parameters.Add(IntToStr(PinCalls));
  Child.Options := [];
  Saver := TSaver.Create(True);
  Saver.First := 0;
  Saver.Count := Saves;
  for i := 0 to High(Pinners) do
  begin
    Pinners[i] := TPinner.Create(True);
    Pinners[i].Calls := PinCalls;
  end;
  Child.Execute;
  Saver.Start;
  for i := 0 to High(Pinners) do Pinners[i].Start;
  Saver.WaitFor;
  for i := 0 to High(Pinners) do Pinners[i].WaitFor;
  Child.WaitOnExit;
  Check(Child.ExitStatus = 0, 'the second process pinned without an error');
  Child.Free;
  Check(Saver.Failed = '', 'the saver: ' + Saver.Failed);
  for i := 0 to High(Pinners) do
    Check(Pinners[i].Failed = '', 'a pinner: ' + Pinners[i].Failed);
  Saver.Free;
  for i := 0 to High(Pinners) do Pinners[i].Free;
  CheckMessages(Saves, 'after the race');

  { 2. the last call decides }
  Check(SetSessionPinned(Id, True, At) and (At > 0), 'pin last');
  Check(LoadPinnedAt = At, 'pinned, as the last call said');
  Check(SetSessionPinned(Id, False, At), 'unpin last');
  Check(LoadPinnedAt = 0, 'unpinned, as the last call said');

  { 3. a pin made while a handle loaded before it keeps saving }
  Saver := TSaver.Create(True);
  Saver.First := Saves;
  Saver.Count := Saves;
  Saver.Start;
  Sleep(5);
  Check(SetSessionPinned(Id, True, At), 'pin under a running saver');
  Saver.WaitFor;
  Check(Saver.Failed = '', 'the second saver: ' + Saver.Failed);
  Saver.Free;
  Check(LoadPinnedAt = At, 'the pin outlives the saves of an older handle');
  CheckMessages(Saves * 2, 'after the second run');
  Check(not FileExists(SessionPath(Id) + '.pin.tmp'), 'no temp file left');

  WriteLn('session_pin_race_tests: OK');
end.
