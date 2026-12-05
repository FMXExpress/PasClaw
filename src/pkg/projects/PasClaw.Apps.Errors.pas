(*
  PasClaw.Apps.Errors - what a running app threw, kept for the agent that
  builds it.

  An html app is model-authored JavaScript running in a sandboxed window,
  and when it breaks it breaks THERE: an uncaught TypeError in a game loop,
  a rejected promise, a console.error. The model fixing it saw none of
  that. It got "the keys don't work" and a thousand lines of source, and
  went looking for the bug in the key handling -- read, edit, read, "fixed"
  -- while the window kept throwing "this.hud.triggerPainFlash is not a
  function" at game.js:901 every time the player was hurt, which had
  stopped the loop the keys fed.

  The app SDK (pasclaw.js, PasClaw.Apps.AppSDK) now reports those errors:
  a framed app through the desktop page it sits in (the web desktop
  forwards it with its own bearer), a standalone one (the FMX desktop's
  app windows, a tab) to the gateway directly, on the apps origin like
  its state calls. This unit holds them, per project, for the CURRENT
  LOAD of the app only: every load sends a run id, and a run id other
  than the one held starts the list again -- so an error from code the
  agent has since replaced does not outlive the reload that replaced it.

  The agent gets them two ways: a project chat's turn ("desktop-<p>", the
  session both desktops use) carries them in its system prompt while
  there are any (AppErrorsSessionNote), and `project action="errors"`
  reads them from any chat.

  Distinct errors only (kind, message, file, line), each with how many
  times it happened; at most AppErrorsMax of them, the rest counted. In
  memory: they describe a running window, and a gateway restart is a
  reload anyway.
*)
unit PasClaw.Apps.Errors;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

const
  AppErrorsMax = 20;

type
  TAppError = record
    Kind:    string;    { error | rejection | console | resource }
    Message: string;
    Source:  string;    { the app's file, relative: "game.js" }
    Line:    Integer;
    Col:     Integer;
    Stack:   string;
    Count:   Integer;
    LastAt:  TDateTime;
  end;
  TAppErrorArray = array of TAppError;

(* One message from the app's SDK, its JSON body:
    {"run": "<id of this load>", "load": true}   -- the app (re)loaded
    {"run": "...", "kind", "message", "source", "line", "col", "stack",
     "count"}                                    -- count: repeats batched
  A run id other than the one held starts the project's list again.
  False, and why, for a body that is not one of those. *)
function AppErrorsReportJSON(const Project, Body: string; out Err: string): Boolean;

{ The same, already parsed. Kind '' is a load with nothing to report. }
procedure AppErrorsReport(const Project, Run: string; const E: TAppError);

procedure AppErrorsClear(const Project: string);

{ The current load's errors, oldest first; Dropped = how many distinct
  ones did not fit. }
function AppErrorsList(const Project: string; out Dropped: Integer): TAppErrorArray;

(* {"project","run","errors":[{kind,message,source,line,col,stack,count}],
   "dropped"} *)
function AppErrorsJSON(const Project: string): string;

{ For a model: a numbered list with file:line, count and the top of each
  stack; '' when the current load has reported nothing. }
function AppErrorsText(const Project: string): string;

{ The system-prompt section for a project chat -- session "desktop-<p>" --
  whose app has reported errors since it last loaded; '' otherwise. }
function AppErrorsSessionNote(const SessionId: string): string;

implementation

uses
  SysUtils, Classes, SyncObjs,
  PasClaw.JSON;

const
  MaxMessage = 400;
  SupersededMax = 16;
  MaxStack   = 1500;
  StackLines = 4;

type
  TAppErrorLog = class
    Run:     string;
    Items:   TAppErrorArray;
    Dropped: Integer;
    { Loads a newer one replaced, newest last (at most SupersededMax). }
    Old:     array of string;
  end;

var
  GLock: TCriticalSection = nil;
  GLogs: TStringList = nil;     { project -> TAppErrorLog (owned) }

function Clip(const S: string; Max: Integer): string;
begin
  if Length(S) <= Max then Exit(S);
  Result := Copy(S, 1, Max - 3) + '...';
end;

{ Caller holds GLock. }
function LogFor(const Project: string; Create: Boolean): TAppErrorLog;
var
  I: Integer;
begin
  Result := nil;
  I := GLogs.IndexOf(Project);
  if I >= 0 then Exit(TAppErrorLog(GLogs.Objects[I]));
  if not Create then Exit;
  Result := TAppErrorLog.Create;
  GLogs.AddObject(Project, Result);
end;

procedure AppErrorsReport(const Project, Run: string; const E: TAppError);
var
  L: TAppErrorLog;
  I, N: Integer;
begin
  if Project = '' then Exit;
  GLock.Acquire;
  try
    L := LogFor(Project, True);
    if Run <> L.Run then
    begin
      (* A load a newer one replaced is still talking when the app is open
         twice -- a tab left open while the desktop reloads it, the FMX
         window beside the web desktop. Its reports must not take the list
         back to its run: the two windows would wipe each other's errors in
         turn, and code since replaced would become the agent's current
         errors. A load that came before the current one is ignored; any
         other run is a new load. *)
      for I := 0 to High(L.Old) do
        if L.Old[I] = Run then Exit;
      if L.Run <> '' then
      begin
        N := Length(L.Old);
        if N >= SupersededMax then
        begin
          for I := 1 to N - 1 do L.Old[I - 1] := L.Old[I];
          L.Old[N - 1] := L.Run;
        end
        else
        begin
          SetLength(L.Old, N + 1);
          L.Old[N] := L.Run;
        end;
      end;
      L.Run := Run;
      SetLength(L.Items, 0);
      L.Dropped := 0;
    end;
    if E.Kind = '' then Exit;
    { the SDK sends a repeat as one report with how many there were }
    for I := 0 to High(L.Items) do
      if (L.Items[I].Kind = E.Kind) and (L.Items[I].Message = Clip(E.Message, MaxMessage)) and
         (L.Items[I].Source = E.Source) and (L.Items[I].Line = E.Line) then
      begin
        if E.Count > 1 then Inc(L.Items[I].Count, E.Count)
        else Inc(L.Items[I].Count);
        L.Items[I].LastAt := Now;
        Exit;
      end;
    if Length(L.Items) >= AppErrorsMax then
    begin
      Inc(L.Dropped);
      Exit;
    end;
    N := Length(L.Items);
    SetLength(L.Items, N + 1);
    L.Items[N] := E;
    L.Items[N].Message := Clip(E.Message, MaxMessage);
    L.Items[N].Stack := Clip(E.Stack, MaxStack);
    if E.Count > 1 then L.Items[N].Count := E.Count else L.Items[N].Count := 1;
    L.Items[N].LastAt := Now;
  finally
    GLock.Release;
  end;
end;

function AppErrorsReportJSON(const Project, Body: string; out Err: string): Boolean;
var
  O: TJsonObject;
  E: TAppError;
  Run: string;
begin
  Result := False;
  Err := '';
  O := JsonTryParse(Body);
  if O = nil then
  begin
    Err := 'send a JSON object: {"run", "load":true} or {"run", "kind", "message", ...}';
    Exit;
  end;
  try
    Run := Trim(O.GetStr('run', ''));
    if Run = '' then
    begin
      Err := 'a report needs the "run" of the load it comes from';
      Exit;
    end;
    E := Default(TAppError);
    if not O.GetBool('load', False) then
    begin
      E.Message := Trim(O.GetStr('message', ''));
      if E.Message = '' then
      begin
        Err := 'an error report needs a "message"';
        Exit;
      end;
      E.Kind := LowerCase(Trim(O.GetStr('kind', 'error')));
      if (E.Kind <> 'error') and (E.Kind <> 'rejection') and
         (E.Kind <> 'console') and (E.Kind <> 'resource') then
        E.Kind := 'error';
      E.Source := Clip(Trim(O.GetStr('source', '')), 200);
      E.Line := Integer(O.GetInt('line', 0));
      E.Col := Integer(O.GetInt('col', 0));
      E.Stack := O.GetStr('stack', '');
      E.Count := Integer(O.GetInt('count', 1));
      if E.Count > 1000000 then E.Count := 1000000;
    end;
  finally
    O.Free;
  end;
  AppErrorsReport(Project, Clip(Run, 80), E);
  Result := True;
end;

procedure AppErrorsClear(const Project: string);
var
  L: TAppErrorLog;
begin
  GLock.Acquire;
  try
    L := LogFor(Project, False);
    if L = nil then Exit;
    SetLength(L.Items, 0);
    L.Dropped := 0;
  finally
    GLock.Release;
  end;
end;

function AppErrorsList(const Project: string; out Dropped: Integer): TAppErrorArray;
var
  L: TAppErrorLog;
begin
  Result := nil;
  Dropped := 0;
  GLock.Acquire;
  try
    L := LogFor(Project, False);
    if L = nil then Exit;
    Result := Copy(L.Items, 0, Length(L.Items));
    Dropped := L.Dropped;
  finally
    GLock.Release;
  end;
end;

function AppErrorsJSON(const Project: string): string;
var
  Items: TAppErrorArray;
  Dropped, I: Integer;
  Root, Item: TJsonObject;
  Arr: TJsonArray;
  Run: string;
  L: TAppErrorLog;
begin
  Items := AppErrorsList(Project, Dropped);
  Run := '';
  GLock.Acquire;
  try
    L := LogFor(Project, False);
    if L <> nil then Run := L.Run;
  finally
    GLock.Release;
  end;
  Root := TJsonObject.Create;
  try
    Root.PutStr('project', Project);
    Root.PutStr('run', Run);
    Arr := TJsonArray.Create;
    for I := 0 to High(Items) do
    begin
      Item := TJsonObject.Create;
      Item.PutStr('kind', Items[I].Kind);
      Item.PutStr('message', Items[I].Message);
      Item.PutStr('source', Items[I].Source);
      Item.PutInt('line', Items[I].Line);
      Item.PutInt('col', Items[I].Col);
      Item.PutStr('stack', Items[I].Stack);
      Item.PutInt('count', Items[I].Count);
      Arr.AddObject(Item);
    end;
    Root.PutArray('errors', Arr);
    Root.PutInt('dropped', Dropped);
    Result := Root.ToJSON;
  finally
    Root.Free;
  end;
end;

{ The first few frames of a stack, without the line that only repeats
  the message (V8 starts a stack with "TypeError: ..."). }
function StackHead(const Stack, Message: string): string;
var
  L: TStringList;
  I, Kept: Integer;
  S: string;
begin
  Result := '';
  if Trim(Stack) = '' then Exit;
  L := TStringList.Create;
  try
    L.Text := Stack;
    Kept := 0;
    for I := 0 to L.Count - 1 do
    begin
      S := Trim(L[I]);
      if (S = '') or ((I = 0) and (Pos(Message, S) > 0)) then Continue;
      Result := Result + '     ' + S + #10;
      Inc(Kept);
      if Kept >= StackLines then Break;
    end;
  finally
    L.Free;
  end;
end;

function AppErrorsText(const Project: string): string;
var
  Items: TAppErrorArray;
  Dropped, I: Integer;
  Where, What: string;
begin
  Result := '';
  Items := AppErrorsList(Project, Dropped);
  if Length(Items) = 0 then Exit;
  for I := 0 to High(Items) do
  begin
    case Items[I].Kind[1] of
      'r': if Items[I].Kind = 'rejection' then What := 'unhandled rejection: '
           else What := 'failed to load: ';
      'c': What := 'console.error: ';
    else
      What := '';
    end;
    Where := Items[I].Source;
    if Items[I].Line > 0 then
    begin
      Where := Where + ':' + IntToStr(Items[I].Line);
      if Items[I].Col > 0 then Where := Where + ':' + IntToStr(Items[I].Col);
    end;
    Result := Result + IntToStr(I + 1) + '. ' + What + Items[I].Message;
    if Where <> '' then Result := Result + '  -- ' + Where;
    if Items[I].Count > 1 then
      Result := Result + '  (' + IntToStr(Items[I].Count) + ' times)';
    Result := Result + #10 + StackHead(Items[I].Stack, Items[I].Message);
  end;
  if Dropped > 0 then
    Result := Result + Format('(and %d more distinct error(s) not kept)', [Dropped]) + #10;
end;

function AppErrorsSessionNote(const SessionId: string): string;
const
  Prefix = 'desktop-';
var
  Project, Text: string;
begin
  Result := '';
  if Copy(SessionId, 1, Length(Prefix)) <> Prefix then Exit;
  Project := Copy(SessionId, Length(Prefix) + 1, MaxInt);
  if Project = '' then Exit;
  Text := AppErrorsText(Project);
  if Text = '' then Exit;
  Result := #10#10 + '## The app''s runtime errors' + #10#10 +
    'The app in projects/' + Project + '/app/ is open in the user''s ' +
    'desktop, and since it last loaded it reported these -- uncaught ' +
    'exceptions, rejected promises, console.error and files that failed ' +
    'to load, oldest first. They are very likely what the user is ' +
    'describing even when they name a symptom ("the keys don''t work"): ' +
    'find and fix their cause first. The list starts again each time the ' +
    'app reloads, which the desktop does after a turn changes it; ' +
    '`project action="errors"` reads it again.' + #10#10 + Text;
end;

procedure FreeLogs;
var
  I: Integer;
begin
  if GLogs = nil then Exit;
  for I := 0 to GLogs.Count - 1 do GLogs.Objects[I].Free;
  FreeAndNil(GLogs);
end;

initialization
  GLock := TCriticalSection.Create;
  GLogs := TStringList.Create;
  GLogs.CaseSensitive := True;

finalization
  FreeLogs;
  FreeAndNil(GLock);

end.
