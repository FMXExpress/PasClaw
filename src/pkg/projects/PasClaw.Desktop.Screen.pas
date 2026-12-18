(*
  PasClaw.Desktop.Screen - the agent reads and works the desktop's screen.

  Four tools: ui_tree lists every open window on the PasClaw desktop and
  the controls in it, one line each (role, name, position and size, a text
  box's value); ui_click clicks one of them by name; ui_type types into a
  text box; ui_point highlights one for a moment and clicks nothing. The
  same shape as a screen reader's view of a window, and as olo's
  `olo-screen tree` / `click --name`.

  Three things keep the person in the picture, each done by the desktop
  (PasClaw.Client.Screen has the rules) and each something a desktop says
  it does on connect (&uicaps=). For one that does not, the tool says so
  rather than pretend:

    numbers   ui_tree {"numbered":true} writes [n] before each control
              and the desktop draws the same n beside it; a click, typing
              or pointing may then give "number" for "name". A number
              whose control has since gone or changed is refused.
    takeover  every request carries "run", the turn asking. When the
              person uses the mouse or keyboard while that turn is working
              the screen, its next click or typing is refused, and stays
              refused until they have been quiet for a few seconds.
    changed   a click's answer says whether anything on the screen is
              different after it.

  The windows live in the desktop process, not here, so a tool call is a
  round trip over the desktop's own event feed:

    1. the tool publishes {"type":"screen_request","id":...,"client":...,
       "run":...,"do":"tree"|"find"|"click"|"type"|"point","args":{...}}
       on /v1/desktop/events;
    2. the desktop named by "client" walks its controls (FMX's Children),
       acts if asked, and POSTs the answer to /v1/desktop/screen/<id>;
    3. ScreenAnswer wakes the waiting call, whose result is that answer.

  Offered only while a desktop that can answer is connected: a desktop
  says so on connect (GET /v1/desktop/events?ui=1), and ScreenTools is a
  live source on the registry, so the tools are in a request's tool list
  exactly then. The native desktop and the browser desktop say so; Studio
  does not.

  Reading asks nobody. A click or typing changes the screen, so it asks
  the person first, with the permission question the gateway already
  shows on the desktop -- unless the desktop's "Agent clicks and typing"
  switch is set to allowed, a permissions rule for the tool has spoken,
  or they allowed it for this chat already. It looks before it asks: the
  desktop finds the control first (do: "find"), so a name that finds
  nothing, or several things, goes back to the agent without bothering
  anyone, and the question names the one control it found. The click
  then carries that control's line ("expect"), and the desktop refuses
  it if the name has come to find something else in the meantime.

  The desktop refuses, asked or not, anything that would give the
  person's own answers -- a decision, a held tool call, a verdict on a
  task -- and the switch itself.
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
  ScreenToolPoint = 'ui_point';

  { How long a call waits for the desktop to answer. A desktop answers in
    well under a second; one that does not is hung or gone. }
  ScreenDefaultWaitMs = 20000;

(* Offer the screen tools on Reg: a live source, listed only while a
   desktop that can answer is connected. Safe to call for several
   registries. *)
procedure RegisterScreenTools(Reg: TToolRegistry);

{ The live source itself: the four tools while DesktopScreenClient is
  someone, else nothing. Public for tests. }
function ScreenTools: TToolList;


(* One round trip to the desktop: publish the request, wait for the
   answer. Verb: tree, find (the control a click or typing names, as one
   line, touching nothing), click or type. True with the desktop's text in Answer; False with Err (no
   desktop, it did not answer in time, or it said why it could not). *)
function ScreenRequest(const Verb, ArgsJSON: string; out Answer, Err: string;
  WaitMs: Integer = ScreenDefaultWaitMs): Boolean;

(* The desktop's answer to request Id (POST /v1/desktop/screen/<id>):
   {"ok":true,"text":"..."} or {"ok":false,"error":"..."}. False when no
   call is waiting on that id -- answered already, timed out, or never
   asked. *)
function ScreenAnswer(const Id, Body: string): Boolean;

(* The args as the desktop reads them: a JSON object ('{}' for anything
   else) whose "index" is a number and whose "double" / "submit" are true
   or false. A workflow step fills its args from a template, and a template
   always leaves a STRING -- "index":"2", "submit":"true" -- which the
   desktop's typed readers take as not given. Text that is not a number,
   or not a yes or no, is dropped, which is what not given means. Public
   for tests. *)
function ScreenNormalizeArgs(const ArgsJSON: string): string;

implementation

uses
  SyncObjs, DateUtils,
  PasClaw.JSON,
  PasClaw.Permissions,      { Decide / ResourceOf: has a rule spoken? }
  PasClaw.Tools.ToolLoop,   { DispatchAskOperator: the question, once found }
  PasClaw.Desktop.Events,
  PasClaw.Client.Screen;    { ScreenCap*: what a desktop says it does }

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

function ArgInt(const ArgsJSON, Key: string): Integer;
var
  Obj: TJsonObject;
begin
  Result := 0;
  try
    Obj := TJsonObject.Parse(ArgsJSON);
  except
    Exit;
  end;
  if Obj = nil then Exit;
  try
    Result := Integer(Obj.GetInt(Key, 0));
  finally
    Obj.Free;
  end;
end;

{ A member that should be a number, given as text: the number, or gone. }
procedure NormalizeInt(Obj: TJsonObject; const Key: string);
var
  Raw: string;
  N: Int64;
begin
  if not Obj.Has(Key) then Exit;
  Raw := Trim(Obj.GetRaw(Key, ''));
  if (Raw = '') or (Raw[1] <> '"') then Exit;   { a number already, or not ours to fix }
  Raw := Trim(Obj.GetStr(Key, ''));
  Obj.Remove(Key);
  if TryStrToInt64(Raw, N) then Obj.PutInt(Key, N);
end;

{ A member that should be true or false, given as text. }
procedure NormalizeBool(Obj: TJsonObject; const Key: string);
var
  Raw: string;
begin
  if not Obj.Has(Key) then Exit;
  Raw := Trim(Obj.GetRaw(Key, ''));
  if (Raw = '') or (Raw[1] <> '"') then Exit;
  Raw := LowerCase(Trim(Obj.GetStr(Key, '')));
  Obj.Remove(Key);
  if (Raw = 'true') or (Raw = '1') or (Raw = 'yes') then Obj.PutBool(Key, True)
  else if (Raw = 'false') or (Raw = '0') or (Raw = 'no') then Obj.PutBool(Key, False);
end;

function ScreenNormalizeArgs(const ArgsJSON: string): string;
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
    NormalizeInt(Obj, 'index');
    NormalizeInt(Obj, 'number');
    NormalizeBool(Obj, 'double');
    NormalizeBool(Obj, 'submit');
    Result := Obj.ToJSON;
  finally
    Obj.Free;
  end;
end;

function ArgBool(const ArgsJSON, Key: string): Boolean;
var
  Obj: TJsonObject;
begin
  Result := False;
  try
    Obj := TJsonObject.Parse(ScreenNormalizeArgs(ArgsJSON));
  except
    Exit;
  end;
  if Obj = nil then Exit;
  try
    Result := Obj.GetBool(Key, False);
  finally
    Obj.Free;
  end;
end;

(* The args as a JSON object to forward: an empty object for anything
   that is not one, so the desktop never has to defend against a bare
   string -- and typed as the desktop reads them (ScreenNormalizeArgs). *)
function ArgsObject(const ArgsJSON: string): string;
begin
  Result := ScreenNormalizeArgs(ArgsJSON);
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
               '","run":"' + JsonEscape(CurrentDispatchTurnId) +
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

function Quoted(const S: string): string;
var
  T: string;
begin
  T := S;
  if Length(T) > 80 then T := Copy(T, 1, 77) + '...';
  Result := '"' + T + '"';
end;

{ The args with one more string member, for the desktop. }
function WithMember(const ArgsJSON, Key, Value: string): string;
var
  Obj: TJsonObject;
begin
  Obj := nil;
  try
    Obj := TJsonObject.Parse(ArgsObject(ArgsJSON));
  except
    Obj := nil;
  end;
  if Obj = nil then Obj := TJsonObject.Create;
  try
    Obj.PutStr(Key, Value);
    Result := Obj.ToJSON;
  finally
    Obj.Free;
  end;
end;

(* Does this click or typing need the person's say-so? Not while the
   desktop's switch is on. Not when a permissions rule has spoken for it:
   "allow" answered in advance, "ask" was asked at the tool loop's gate
   (and "deny" never reaches the tool). Otherwise yes. *)
function NeedsAsk(const ToolName, ArgsJSON: string): Boolean;
begin
  if DesktopScreenAuto(DesktopScreenClient) then Exit(False);
  Result := Decide(ToolName, ResourceOf(ToolName, ArgsJSON)).Effect = peNone;
end;

{ Does the desktop the tools act on say it does Cap (its &uicaps=)? }
function Can(const Cap: string): Boolean;
begin
  Result := DesktopScreenCan(DesktopScreenClient, Cap);
end;

(* A control is named by "name", or by "number" from a numbered ui_tree.
   False with the error when neither is given, or the desktop gives out
   no numbers. *)
function TargetGiven(const ToolName, ArgsJSON: string; out ErrMsg: string): Boolean;
begin
  Result := False;
  ErrMsg := '';
  if ArgInt(ArgsJSON, 'number') > 0 then
  begin
    if not Can(ScreenCapNumbers) then
    begin
      ErrMsg := 'The connected desktop gives out no numbers, so "number" ' +
                'means nothing to it and nothing was done. Give "name": the ' +
                'control''s name as ui_tree lists it.';
      Exit;
    end;
    Exit(True);
  end;
  if ArgOf(ArgsJSON, 'name') = '' then
  begin
    ErrMsg := ToolName + ' needs "name" (the control''s name as ui_tree lists ' +
              'it) or "number" (from ui_tree with "numbered": true).';
    Exit;
  end;
  Result := True;
end;

(* What an older desktop leaves unchecked, said after its answer to a
   click or typing so the model does not take silence for "it worked" or
   for "nobody else is at the controls". '' for a desktop that does both. *)
function UncheckedNote: string;
var
  NoChanged, NoTakeover: Boolean;
begin
  Result := '';
  NoChanged := not Can(ScreenCapChanged);
  NoTakeover := not Can(ScreenCapTakeover);
  if NoChanged and NoTakeover then
    Result := 'this desktop does not say whether that changed anything, and ' +
              'does not pause when the person takes over the mouse or keyboard'
  else if NoChanged then
    Result := 'this desktop does not say whether that changed anything'
  else if NoTakeover then
    Result := 'this desktop does not pause when the person takes over the ' +
              'mouse or keyboard';
  if Result <> '' then Result := #10#10 + '(Not checked: ' + Result + '.)';
end;

(* A click or typing. Asked, it looks first: the desktop finds the control
   without touching it, and a name that finds nothing or several things
   goes back to the agent with nobody bothered. Found, the question names
   that one control; allowed, the desktop acts on it only if the name
   still finds it ("expect"). *)
function Act(const ToolName, Verb, ArgsJSON: string; out ErrMsg: string): string;
var
  Found, Refusal, What: string;
begin
  Result := '';
  ErrMsg := '';
  if not TargetGiven(ToolName, ArgsJSON, ErrMsg) then Exit;
  if not NeedsAsk(ToolName, ArgsJSON) then
  begin
    if ScreenRequest(Verb, ArgsJSON, Result, ErrMsg) then
      Result := Result + UncheckedNote
    else
      Result := '';
    Exit;
  end;
  (* Only a call that came round the tool loop has someone to ask. PasClaw's
     MCP server calls the tool directly; that is refused, not let through
     unasked. *)
  if not DispatchGatePassed then
  begin
    ErrMsg := 'Clicking and typing on the desktop needs the person''s say-so, ' +
              'and this call has nobody to ask.';
    Exit;
  end;
  if not ScreenRequest('find', WithMember(ArgsJSON, 'for', Verb), Found, ErrMsg) then
    Exit;
  if Verb = 'type' then
    What := 'type ' + Quoted(ArgOf(ArgsJSON, 'text')) + ' into ' + Found
  else if ArgBool(ArgsJSON, 'double') then
    What := 'double-click ' + Found
  else
    What := 'click ' + Found;
  if not DispatchAskOperator(ToolName, ArgsJSON,
       'An agent wants to ' + What + ' on your desktop. Allow for this session ' +
       'to stop being asked in this chat; set "Agent clicks and typing" to ' +
       'allowed in the desktop''s Menu to stop being asked at all.', Refusal) then
  begin
    Result := Refusal;
    Exit;
  end;
  if ScreenRequest(Verb, WithMember(ArgsJSON, 'expect', Found), Result, ErrMsg) then
    Result := Result + UncheckedNote
  else
    Result := '';
end;

function Tool_UITree(const ArgsJSON: string; out ErrMsg: string): string;
begin
  Result := '';
  if ArgBool(ArgsJSON, 'numbered') and not Can(ScreenCapNumbers) then
  begin
    ErrMsg := 'The connected desktop does not draw numbers on its controls, ' +
              'so nothing was numbered. Call ui_tree without "numbered" and ' +
              'name the control instead.';
    Exit;
  end;
  if not ScreenRequest('tree', ArgsJSON, Result, ErrMsg) then Result := '';
end;

function Tool_UIPoint(const ArgsJSON: string; out ErrMsg: string): string;
begin
  Result := '';
  if not Can(ScreenCapPoint) then
  begin
    ErrMsg := 'The connected desktop cannot highlight a control (it does not ' +
              'support ui_point), so nothing was shown. Name the control to ' +
              'the person in words instead.';
    Exit;
  end;
  if not TargetGiven(ScreenToolPoint, ArgsJSON, ErrMsg) then Exit;
  if not ScreenRequest('point', ArgsJSON, Result, ErrMsg) then Result := '';
end;

function Tool_UIClick(const ArgsJSON: string; out ErrMsg: string): string;
begin
  Result := Act(ScreenToolClick, 'click', ArgsJSON, ErrMsg);
end;

function Tool_UIType(const ArgsJSON: string; out ErrMsg: string): string;
var
  Obj: TJsonObject;
  HasText: Boolean;
begin
  Result := '';
  if not TargetGiven(ScreenToolType, ArgsJSON, ErrMsg) then Exit;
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
  Result := Act(ScreenToolType, 'type', ArgsJSON, ErrMsg);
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
      'error that lists them."},' +
    '"number":{"type":"integer","description":"Instead of a name: the ' +
      'control''s number from the last ui_tree with numbered: true, the one ' +
      'drawn beside it on the desktop -- what the person means by \"click ' +
      '2\". Refused if that control has gone or changed since."}';

  TreeDesc =
    'Read the PasClaw desktop''s screen as text: each open window, then the ' +
    'controls in it, one per line -- role, "name", position and size, and a ' +
    'text box''s value. For what only the screen has: a dialog, an app ' +
    'window, what the person is looking at. Projects, tasks and apps are ' +
    'quicker and surer through their own tools.';
  TreeSchema =
    '{"type":"object","properties":{"window":{"type":"string",' +
    '"description":"Only this window''s controls (its title, or part of ' +
    'it). Leave it out for every window."},' +
    '"numbered":{"type":"boolean","description":"Number the controls: [n] ' +
    'before each one here, and the same n drawn beside it on the desktop, ' +
    'so the person can pick one by number and ui_click can take ' +
    '\"number\"."}}}';

  PointDesc =
    'Show the person which control you mean: highlights one control on the ' +
    'PasClaw desktop for a few seconds, found as ui_click finds it, and ' +
    'clicks nothing. Use it before a click that matters, or to ask "this ' +
    'one?".';
  PointSchema =
    '{"type":"object","properties":{' + TargetProps + '}}';

  ClickDesc =
    'Click a control on the PasClaw desktop, found by its name as ui_tree ' +
    'lists it. double: a double click, which opens a desktop icon or a ' +
    'tree item. Asks the person first, unless they let agents use the ' +
    'screen. Says whether anything changed, then returns the screen after ' +
    'the click: when nothing changed, do not go on as if it worked. ' +
    'Refused while the person is using the mouse or keyboard themselves: ' +
    'stop then, and ask them.';
  ClickSchema =
    '{"type":"object","properties":{' + TargetProps + ',' +
    '"double":{"type":"boolean","description":"A double click."}}}';

  TypeDesc =
    'Type into a text box on the PasClaw desktop, found by name as ' +
    'ui_click finds a control. Replaces what is in it. submit: press Enter ' +
    'after. Asks the person first, unless they allowed agent clicks and typing. ' +
    'Says whether anything changed, then returns the screen after. Refused ' +
    'while the person is using the mouse or keyboard themselves.';
  TypeSchema =
    '{"type":"object","properties":{' + TargetProps + ',' +
    '"text":{"type":"string","description":"What to type; \"\" clears ' +
      'it."},' +
    '"submit":{"type":"boolean","description":"Press Enter after typing."}},' +
    '"required":["text"]}';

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
  SetLength(Result, 4);
  Result[0] := MakeTool(ScreenToolTree, TreeDesc, TreeSchema, Tool_UITree, tcReadOnly);
  Result[1] := MakeTool(ScreenToolClick, ClickDesc, ClickSchema, Tool_UIClick, tcMutating);
  Result[2] := MakeTool(ScreenToolType, TypeDesc, TypeSchema, Tool_UIType, tcMutating);
  Result[3] := MakeTool(ScreenToolPoint, PointDesc, PointSchema, Tool_UIPoint, tcReadOnly);
end;

procedure RegisterScreenTools(Reg: TToolRegistry);
begin
  if Reg <> nil then Reg.AddDynamicSource(ScreenTools);
end;

initialization
  GLock := TCriticalSection.Create;
  GPending := TList.Create;

finalization
  FreeAndNil(GPending);
  FreeAndNil(GLock);

end.
