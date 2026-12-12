(*
  PasClaw.Desktop.Screen - the agent reads and works the desktop's screen.

  Three tools: ui_tree lists every open window on the PasClaw desktop and
  the controls in it, one line each (role, name, position and size, a text
  box's value); ui_click clicks one of them by name; ui_type types into a
  text box. The same shape as a screen reader's view of a window, and as
  olo's `olo-screen tree` / `click --name`.

  The windows live in the desktop process, not here, so a tool call is a
  round trip over the desktop's own event feed:

    1. the tool publishes {"type":"screen_request","id":...,"client":...,
       "do":"tree"|"click"|"type","args":{...}} on /v1/desktop/events;
    2. the desktop named by "client" walks its controls (FMX's Children),
       acts if asked, and POSTs the answer to /v1/desktop/screen/<id>;
    3. ScreenAnswer wakes the waiting call, whose result is that answer.

  Offered only while a desktop that can answer is connected: a desktop
  says so on connect (GET /v1/desktop/events?ui=1), and ScreenTools is a
  live source on the registry, so the tools are in a request's tool list
  exactly then. Only the native desktop says so; the browser desktop and
  Studio do not.

  Reading asks nobody. A click or typing changes the screen, so it asks
  the person first, with the permission question the gateway already
  shows on the desktop (ScreenConsent, a consent probe) -- unless the
  desktop's "Agent clicks and typing" switch is set to allowed, a
  permissions rule for the tool says allow, or they allowed it for this
  chat already. The desktop itself refuses, asked or not, a click in
  Needs you (where those questions are answered) and on that switch.
*)
unit PasClaw.Desktop.Screen;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

uses
  SysUtils, Classes,
  PasClaw.Tools.Types,
  PasClaw.Tools.Registry;

const
  ScreenToolTree  = 'ui_tree';
  ScreenToolClick = 'ui_click';
  ScreenToolType  = 'ui_type';

  { How long a call waits for the desktop to answer. A desktop answers in
    well under a second; one that does not is hung or gone. }
  ScreenDefaultWaitMs = 20000;

(* Offer the screen tools on Reg (a live source: listed only while a
   desktop that can answer is connected) and install the ask-first check
   for clicks and typing. Safe to call for several registries. *)
procedure RegisterScreenTools(Reg: TToolRegistry);

{ The live source itself: the three tools while DesktopScreenClient is
  someone, else nothing. Public for tests. }
function ScreenTools: TToolList;

(* Why a call needs the person's say-so: '' for ui_tree, and for a click
   or typing while the desktop's switch is on; otherwise the question's
   reason. Then the previous consent probe, for every other tool. Public
   for tests. *)
function ScreenConsent(const ToolName, ArgsJSON: string): string;

(* One round trip to the desktop: publish the request, wait for the
   answer. True with the desktop's text in Answer; False with Err (no
   desktop, it did not answer in time, or it said why it could not). *)
function ScreenRequest(const Verb, ArgsJSON: string; out Answer, Err: string;
  WaitMs: Integer = ScreenDefaultWaitMs): Boolean;

(* The desktop's answer to request Id (POST /v1/desktop/screen/<id>):
   {"ok":true,"text":"..."} or {"ok":false,"error":"..."}. False when no
   call is waiting on that id -- answered already, timed out, or never
   asked. *)
function ScreenAnswer(const Id, Body: string): Boolean;

implementation

uses
  SyncObjs, DateUtils,
  PasClaw.JSON,
  PasClaw.Desktop.Events;

type
  TScreenPending = class
  public
    Id: string;
    Event: TEvent;
    Body: string;
    constructor Create(const AId: string);
    destructor Destroy; override;
  end;

var
  GLock: TCriticalSection = nil;
  GPending: TList = nil;
  GSeq: Integer = 0;
  GPrevProbe: TConsentProbe = nil;
  GChained: Boolean = False;

constructor TScreenPending.Create(const AId: string);
begin
  inherited Create;
  Id := AId;
  Event := TEvent.Create(nil, True, False, '');
end;

destructor TScreenPending.Destroy;
begin
  Event.Free;
  inherited Destroy;
end;

function ArgOf(const ArgsJSON, Key: string): string;
var
  Obj: TJsonObject;
begin
  Result := '';
  try
    Obj := TJsonObject.Parse(ArgsJSON);
  except
    Exit;
  end;
  if Obj = nil then Exit;
  try
    Result := Trim(Obj.GetStr(Key, ''));
  finally
    Obj.Free;
  end;
end;

(* The args as a JSON object to forward: an empty object for anything
   that is not one, so the desktop never has to defend against a bare
   string. *)
function ArgsObject(const ArgsJSON: string): string;
var
  Obj: TJsonObject;
begin
  Result := '{}';
  if Trim(ArgsJSON) = '' then Exit;
  try
    Obj := TJsonObject.Parse(ArgsJSON);
  except
    Exit;
  end;
  if Obj = nil then Exit;
  try
    Result := Obj.ToJSON;
  finally
    Obj.Free;
  end;
end;

function ScreenRequest(const Verb, ArgsJSON: string; out Answer, Err: string;
  WaitMs: Integer): Boolean;
var
  Client, Id: string;
  P: TScreenPending;
  Obj: TJsonObject;
  i: Integer;
begin
  Result := False;
  Answer := '';
  Err := '';
  Client := DesktopScreenClient;
  if Client = '' then
  begin
    Err := 'No PasClaw desktop is connected to show its screen.';
    Exit;
  end;
  GLock.Acquire;
  try
    Inc(GSeq);
    { The millisecond of the day keeps a restarted gateway's ids apart from
      ones a desktop may still be answering, as the permission asks do. }
    Id := 'scr-' + IntToHex(MilliSecondOfTheDay(Now) and $FFFFFF, 6) + '-' +
          IntToStr(GSeq);
    P := TScreenPending.Create(Id);
    GPending.Add(P);
  finally
    GLock.Release;
  end;
  try
    PublishRaw('{"type":"screen_request","id":"' + JsonEscape(Id) +
               '","client":"' + JsonEscape(Client) +
               '","do":"' + JsonEscape(Verb) +
               '","args":' + ArgsObject(ArgsJSON) + '}');
    if P.Event.WaitFor(Cardinal(WaitMs)) <> wrSignaled then
    begin
      Err := 'The desktop did not answer within ' + IntToStr(WaitMs div 1000) +
             ' s -- it may be busy or closed. Try again, or ask the person.';
      Exit;
    end;
    Obj := nil;
    try
      Obj := TJsonObject.Parse(P.Body);
    except
      Obj := nil;
    end;
    if Obj = nil then
    begin
      Err := 'The desktop''s answer was not readable.';
      Exit;
    end;
    try
      if Obj.GetBool('ok', False) then
      begin
        Answer := Obj.GetStr('text', '');
        Result := True;
      end
      else
      begin
        Err := Obj.GetStr('error', '');
        if Err = '' then Err := 'The desktop could not do that.';
      end;
    finally
      Obj.Free;
    end;
  finally
    GLock.Acquire;
    try
      i := GPending.IndexOf(P);
      if i >= 0 then GPending.Delete(i);
    finally
      GLock.Release;
    end;
    P.Free;
  end;
end;

function ScreenAnswer(const Id, Body: string): Boolean;
var
  i: Integer;
  P: TScreenPending;
begin
  Result := False;
  GLock.Acquire;
  try
    for i := 0 to GPending.Count - 1 do
    begin
      P := TScreenPending(GPending[i]);
      if P.Id = Id then
      begin
        P.Body := Body;
        P.Event.SetEvent;
        Exit(True);
      end;
    end;
  finally
    GLock.Release;
  end;
end;

{ ------------------------------------------------------------ the tools -- }

(* A click or typing that came round the tool loop's gate -- every rule
   satisfied, every question answered -- or one the desktop's switch
   allows anyway. PasClaw's MCP server calls RunTool directly, with nobody
   to ask; that call is refused rather than let through unasked. *)
function MayAct(out ErrMsg: string): Boolean;
begin
  ErrMsg := '';
  Result := DispatchGatePassed or DesktopScreenAuto(DesktopScreenClient);
  if not Result then
    ErrMsg := 'Clicking and typing on the desktop needs the person''s say-so, ' +
              'and this call has nobody to ask.';
end;

function Tool_UITree(const ArgsJSON: string; out ErrMsg: string): string;
begin
  Result := '';
  if not ScreenRequest('tree', ArgsJSON, Result, ErrMsg) then Result := '';
end;

function Tool_UIClick(const ArgsJSON: string; out ErrMsg: string): string;
begin
  Result := '';
  if ArgOf(ArgsJSON, 'name') = '' then
  begin
    ErrMsg := 'ui_click needs "name": the control''s name as ui_tree lists it.';
    Exit;
  end;
  if not MayAct(ErrMsg) then Exit;
  if not ScreenRequest('click', ArgsJSON, Result, ErrMsg) then Result := '';
end;

function Tool_UIType(const ArgsJSON: string; out ErrMsg: string): string;
var
  Obj: TJsonObject;
  HasText: Boolean;
begin
  Result := '';
  if ArgOf(ArgsJSON, 'name') = '' then
  begin
    ErrMsg := 'ui_type needs "name": the text box''s name as ui_tree lists it.';
    Exit;
  end;
  HasText := False;
  try
    Obj := TJsonObject.Parse(ArgsJSON);
    try
      HasText := (Obj <> nil) and Obj.Has('text');
    finally
      Obj.Free;
    end;
  except
    HasText := False;
  end;
  if not HasText then
  begin
    ErrMsg := 'ui_type needs "text": what to type ("" clears the box).';
    Exit;
  end;
  if not MayAct(ErrMsg) then Exit;
  if not ScreenRequest('type', ArgsJSON, Result, ErrMsg) then Result := '';
end;

const
  TargetProps =
    '"name":{"type":"string","description":"The control''s name as ui_tree ' +
      'lists it, in quotes there. Matched ignoring case: an exact name first, ' +
      'else one that contains it."},' +
    '"role":{"type":"string","description":"Only controls of this role ' +
      '(button, edit, memo, checkbox, item, tab, icon, window...), when names ' +
      'repeat."},' +
    '"window":{"type":"string","description":"Only controls in this window ' +
      '(its title, or part of it)."},' +
    '"index":{"type":"integer","description":"Which of several matches, 1 = ' +
      'the first in ui_tree''s order. Without it, several matches are an ' +
      'error that lists them."}';

  TreeDesc =
    'Read the PasClaw desktop''s screen as text: each open window, then the ' +
    'controls in it, one per line -- role, "name", position and size, and a ' +
    'text box''s value. For what only the screen has: a dialog, an app ' +
    'window, what the person is looking at. Projects, tasks and apps are ' +
    'quicker and surer through their own tools.';
  TreeSchema =
    '{"type":"object","properties":{"window":{"type":"string",' +
    '"description":"Only this window''s controls (its title, or part of ' +
    'it). Leave it out for every window."}}}';

  ClickDesc =
    'Click a control on the PasClaw desktop, found by its name as ui_tree ' +
    'lists it. double: a double click, which opens a desktop icon or a ' +
    'tree item. Asks the person first, unless they let agents use the ' +
    'screen. Returns the screen after the click.';
  ClickSchema =
    '{"type":"object","properties":{' + TargetProps + ',' +
    '"double":{"type":"boolean","description":"A double click."}},' +
    '"required":["name"]}';

  TypeDesc =
    'Type into a text box on the PasClaw desktop, found by name as ' +
    'ui_click finds a control. Replaces what is in it. submit: press Enter ' +
    'after. Asks the person first, unless they allowed agent clicks and typing. ' +
    'Returns the screen after.';
  TypeSchema =
    '{"type":"object","properties":{' + TargetProps + ',' +
    '"text":{"type":"string","description":"What to type; \"\" clears ' +
      'it."},' +
    '"submit":{"type":"boolean","description":"Press Enter after typing."}},' +
    '"required":["name","text"]}';

function MakeTool(const Name, Desc, Schema: string; H: TToolHandler;
  Cat: TToolCategory): TTool;
begin
  Result := Default(TTool);
  Result.Name := Name;
  Result.Description := Desc;
  Result.Schema := Schema;
  Result.Handler := H;
  Result.Category := Cat;
  { one screen: a click must never run beside a read of it }
  Result.SerialOnly := True;
end;

function ScreenTools: TToolList;
begin
  Result := nil;
  if DesktopScreenClient = '' then Exit;
  SetLength(Result, 3);
  Result[0] := MakeTool(ScreenToolTree, TreeDesc, TreeSchema, Tool_UITree, tcReadOnly);
  Result[1] := MakeTool(ScreenToolClick, ClickDesc, ClickSchema, Tool_UIClick, tcMutating);
  Result[2] := MakeTool(ScreenToolType, TypeDesc, TypeSchema, Tool_UIType, tcMutating);
end;

{ ------------------------------------------------------------- consent -- }

function Quoted(const S: string): string;
var
  T: string;
begin
  T := S;
  if Length(T) > 80 then T := Copy(T, 1, 77) + '...';
  Result := '"' + T + '"';
end;

function ScreenConsent(const ToolName, ArgsJSON: string): string;
var
  Name, Win, What: string;
begin
  Result := '';
  if (ToolName = ScreenToolClick) or (ToolName = ScreenToolType) then
  begin
    if DesktopScreenAuto(DesktopScreenClient) then Exit;
    Name := ArgOf(ArgsJSON, 'name');
    Win := ArgOf(ArgsJSON, 'window');
    if ToolName = ScreenToolClick then
      What := 'click ' + Quoted(Name)
    else
      What := 'type ' + Quoted(ArgOf(ArgsJSON, 'text')) + ' into ' + Quoted(Name);
    if Win <> '' then What := What + ' in ' + Quoted(Win);
    Result := 'An agent wants to ' + What + ' on your desktop. ' +
              'Allow for this session to stop being asked in this chat; set ' +
              '"Agent clicks and typing" to allowed in the desktop''s Menu to ' +
              'stop being asked at all.';
    Exit;
  end;
  if Assigned(GPrevProbe) then Result := GPrevProbe(ToolName, ArgsJSON);
end;

procedure RegisterScreenTools(Reg: TToolRegistry);
begin
  GLock.Acquire;
  try
    if not GChained then
    begin
      { Chained, not replaced: the desktop tool's team_up question is
        PasClaw.Projects.Tools' probe, installed at its initialization. }
      GPrevProbe := ConsentProbe;
      ConsentProbe := ScreenConsent;
      GChained := True;
    end;
  finally
    GLock.Release;
  end;
  if Reg <> nil then Reg.AddDynamicSource(ScreenTools);
end;

initialization
  GLock := TCriticalSection.Create;
  GPending := TList.Create;

finalization
  FreeAndNil(GPending);
  FreeAndNil(GLock);

end.
