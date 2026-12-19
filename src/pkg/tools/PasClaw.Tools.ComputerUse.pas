(*
  PasClaw.Tools.ComputerUse - the agent sees and works the REAL computer.

  ui_tree / ui_click / ui_type (PasClaw.Desktop.Screen) only reach
  PasClaw's own desktop windows. These reach whatever is on the screen of
  the machine PasClaw runs on:

    screen_capture   a screenshot (the whole screen or a region), saved as
                     a PNG and handed to the model as an image
                     (PasClaw.Providers.ToolImage), with its pixel size
    screen_windows   the open windows: id, title, rectangle; with
                     "raise", bring one to the front
    screen_move      move the pointer
    screen_click     click (left / middle / right, single or double)
    screen_scroll    turn the wheel
    screen_type      type text into whatever has the keyboard
    screen_key       press a key or a chord ("ctrl+s"), or a few in a row

  Coordinates are pixels of the most recent screenshot, so the model
  points at what it was shown; a scaled or cropped screenshot is
  converted back to screen pixels here.

  What stands between the model and the machine, in the order a call
  meets it:

    1. The switch. "computer_use": {"enabled": false} is the default and
       then none of this is registered. Enabled alone is read-only
       (capture and the window list); "control": true adds the rest. Read
       again on every call, so turning it off stops a running agent.
    2. The hard floors (below). No setting lifts them.
    3. The pause when the person takes over: the pointer is not where the
       agent left it, so the action is not done, and nothing is done until
       the pointer has been still for a while.
    4. The operator's say-so, through the permission question PasClaw
       already asks (DispatchAskOperator: allow once, allow for this
       session, deny; a permissions rule answers in advance). With nobody
       to ask, the answer is no.

  Every action done, and every action refused, is logged.

  WHICH computer. Two can be offered, and the tools pick at each call:

    a client's  a connected PasClaw Studio whose "Let PasClaw use this
                computer" is on (PasClaw.Desktop.Computer): the tools act
                on THAT computer, the one the person is sitting at, and
                say so in their description and their results. When
                several offer, the most recent wins. Preferred over the
                gateway's own: someone who switched it on in Studio
                means that computer. The level is the one Studio offers
                (look, or look and act), not computer_use.control;
                computer_use.enabled is not needed for it. A deny rule
                for screen_* still refuses every call.
    the gateway's own   computer_use.enabled on, as above.

  The tools are a live source on the registry: listed while one of the
  two is there, and not otherwise, so the model never sees a screen tool
  nobody can serve.

  The floors, the pause on takeover, the question and the action itself
  are PasClaw.ComputerUse.Act, run here for the gateway's screen and in
  Studio for its own (where the person at that computer answers the
  question). This unit checks what it can before it sends a request on
  (the switch, the chords, the text, what the call says it types into),
  turns the model's image pixels into screen pixels, keeps each
  conversation's last screenshot, and writes the results.

  The machine itself is PasClaw.Platform.Screen, through that interface
  only, so the rules are the same on every platform and are tested
  against a stand-in screen.
*)
unit PasClaw.Tools.ComputerUse;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}
{$IFDEF FPC}
  {$CODEPAGE UTF8}
  {$WARN IMPLICIT_STRING_CAST OFF}
  {$WARN IMPLICIT_STRING_CAST_LOSS OFF}
{$ENDIF}

interface

uses
  SysUtils, Classes,
  PasClaw.Config,
  PasClaw.Platform.Screen,
  PasClaw.Tools.Types,
  PasClaw.Tools.Registry;

const
  CUToolCapture = 'screen_capture';
  CUToolWindows = 'screen_windows';
  CUToolMove    = 'screen_move';
  CUToolClick   = 'screen_click';
  CUToolScroll  = 'screen_scroll';
  CUToolType    = 'screen_type';
  CUToolKey     = 'screen_key';

  CUCapturesDirName = 'screen-captures';   { under the PasClaw home }
  CUCapturesKept    = 12;                  { older screenshots are deleted }
  { the largest screenshot a client may send back }
  CUClientImageMaxBytes = 24 * 1024 * 1024;

(* Offer the tools on R: a live source, listing the ones the computer that
   is there allows -- a client's (see above), else the gateway's own as CU
   says: none when computer_use.enabled is off; screen_capture and
   screen_windows when it is on; the five that act as well when
   computer_use.control is on too. *)
procedure RegisterComputerUseTools(R: TToolRegistry; const CU: TComputerUseConfig);

(* The switch flipped while PasClaw runs (Settings saved): the gateway's
   own screen is offered as CU now says, with no restart. Turning it off
   was already immediate (every call reads the setting again); this also
   takes the tools out of what the model is shown. *)
procedure ApplyComputerUseTools(R: TToolRegistry; const CU: TComputerUseConfig);

{ What the gateway's own screen is offered as (the last Register / Apply). }
function LocalComputerUse: TComputerUseConfig;

{ ---- the hard floors (PasClaw.ComputerUse.Act), here for their tests ---- }

function ParseKeyChords(const S: string; out Chords: TScreenChordArray;
  out Err: string): Boolean;
function ChordIsHardFloor(const C: TScreenChord; out Why: string): Boolean;
function ChordText(const C: TScreenChord): string;
function LooksLikeCredentialPrompt(const S: string): Boolean;

{ Forget where the pointer was left and the last screenshot's geometry.
  For tests. }
procedure ResetComputerUseState;

var
  { For tests: when set, the conversation every call is taken to belong to. }
  ComputerUseTestSessionKey: string = '';

implementation

uses
  SyncObjs,
  PasClaw.JSON,
  PasClaw.Logger,
  PasClaw.Utils,                  { JoinPath }
  PasClaw.Permissions,            { Decide / ResourceOf / SessionAllowed }
  PasClaw.Tools.ToolLoop,         { DispatchAskOperator, CurrentDispatchSessionKey }
  PasClaw.Providers.ToolImage,    { the marker that makes a saved PNG an image for the model }
  PasClaw.ComputerUse.Act,        { the floors, the takeover pause, the action }
  PasClaw.Desktop.Computer;       { a client's computer: the round trip }

function ParseKeyChords(const S: string; out Chords: TScreenChordArray;
  out Err: string): Boolean;
begin
  Result := PasClaw.ComputerUse.Act.ParseKeyChords(S, Chords, Err);
end;

function ChordIsHardFloor(const C: TScreenChord; out Why: string): Boolean;
begin
  Result := PasClaw.ComputerUse.Act.ChordIsHardFloor(C, Why);
end;

function ChordText(const C: TScreenChord): string;
begin
  Result := PasClaw.ComputerUse.Act.ChordText(C);
end;

function LooksLikeCredentialPrompt(const S: string): Boolean;
begin
  Result := PasClaw.ComputerUse.Act.LooksLikeCredentialPrompt(S);
end;

procedure LogLine(Warn: Boolean; const Line: string);
begin
  if Warn then LogWarn('%s', [Line]) else LogInfo('%s', [Line]);
end;

procedure Refused(const ToolName, Why: string);
begin
  LogWarn('computer_use: %s refused: %s', [ToolName, Why]);
end;

{ ---- settings ---- }

function Settings: TComputerUseConfig;
var
  C: TConfig;
begin
  C := LoadEffectiveConfig;
  try
    Result := C.ComputerUse;
  finally
    C.Free;
  end;
end;

{ ---- state: the gateway's own offer, the last screenshots ---- }

var
  GLock: TCriticalSection = nil;
  { one request at a time to a client's computer, as to this one }
  GClientLock: TCriticalSection = nil;
  GShotSeq: Integer = 0;
  GLocalCU: TComputerUseConfig;

(* The last screenshot of each conversation on each computer: image pixel
   -> screen pixel. Kept per conversation, because a model's coordinates
   are pixels of the image IT was given: with one shared geometry,
   another conversation's capture in between would send this one's click
   somewhere else. And per computer: a picture of one computer says
   nothing about another's pixels. *)
type
  TShotGeometry = record
    Key: string;                  { conversation and computer }
    Origin: TScreenPoint;         { the screen pixel of the image's (0,0) }
    SrcW, SrcH: Integer;          { screen pixels it covers }
    W, H: Integer;                { the image's own size }
    Seq: Integer;                 { for letting the oldest go }
  end;
const
  MaxShotGeometries = 64;
var
  GShots: array of TShotGeometry;

function LocalComputerUse: TComputerUseConfig;
begin
  GLock.Enter;
  try
    Result := GLocalCU;
  finally
    GLock.Leave;
  end;
end;

function ShotKey: string;
begin
  Result := ComputerUseTestSessionKey;
  if Result = '' then Result := CurrentDispatchSessionKey;
end;

{ Under GLock. -1 when this conversation has taken no screenshot. }
function FindShot(const Key: string): Integer;
var
  I: Integer;
begin
  for I := 0 to High(GShots) do
    if GShots[I].Key = Key then Exit(I);
  Result := -1;
end;

{ Under GLock. }
procedure RememberShot(const G: TShotGeometry);
var
  I, Oldest: Integer;
begin
  I := FindShot(G.Key);
  if I < 0 then
  begin
    if Length(GShots) >= MaxShotGeometries then
    begin
      Oldest := 0;
      for I := 1 to High(GShots) do
        if GShots[I].Seq < GShots[Oldest].Seq then Oldest := I;
      I := Oldest;
    end
    else
    begin
      SetLength(GShots, Length(GShots) + 1);
      I := High(GShots);
    end;
  end;
  GShots[I] := G;
end;

procedure ResetComputerUseState;
begin
  GLock.Enter;
  try
    SetLength(GShots, 0);
  finally
    GLock.Leave;
  end;
  CUResetTakeover;
end;

{ ---- arguments ---- }

function ParseArgs(const ArgsJSON: string): TJsonObject;
begin
  Result := nil;
  if Trim(ArgsJSON) <> '' then
    try
      Result := TJsonObject.Parse(ArgsJSON);
    except
      Result := nil;
    end;
  if Result = nil then Result := TJsonObject.Create;
end;

function ArgStr(const ArgsJSON, Key: string): string;
var
  O: TJsonObject;
begin
  O := ParseArgs(ArgsJSON);
  try
    Result := O.GetStr(Key, '');
  finally
    O.Free;
  end;
end;

function ArgInt(const ArgsJSON, Key: string; out V: Integer): Boolean;
var
  O: TJsonObject;
begin
  V := 0;
  O := ParseArgs(ArgsJSON);
  try
    Result := O.Has(Key);
    if Result then V := Integer(O.GetInt(Key, 0));
  finally
    O.Free;
  end;
end;

function ArgBool(const ArgsJSON, Key: string): Boolean;
var
  O: TJsonObject;
begin
  O := ParseArgs(ArgsJSON);
  try
    Result := O.GetBool(Key, False);
  finally
    O.Free;
  end;
end;

{ ---- which computer ---- }

type
  TCUTarget = record
    Client: Boolean;          { a client's computer, not this one }
    Id, Name: string;         { the client's }
    Level: Integer;           { the client's: 1 look, 2 look and act }
    CU: TComputerUseConfig;   { the settings, read now }
    B: TScreenBackend;        { this computer's }
  end;

(* The computer this call works, and whether it may: a client's when one
   offers (at the level it offers), else this one when the switch is on.
   False with the tool's result in Msg. *)
function TargetFor(const ToolName: string; NeedControl: Boolean;
  out T: TCUTarget; out Msg: string): Boolean;
var
  Why: string;
begin
  Result := False;
  Msg := '';
  T := Default(TCUTarget);
  T.CU := Settings;
  if ComputerProvider(T.Id, T.Name, T.Level) then
  begin
    T.Client := True;
    if NeedControl and (T.Level < 2) then
    begin
      Msg := 'Refused: "' + T.Name + '" lets PasClaw look only. Screenshots and the ' +
             'window list are allowed there; moving the pointer, clicking, typing and ' +
             'pressing keys need the person at that computer to turn on "use the mouse ' +
             'and keyboard" in its PasClaw Studio.';
      Refused(ToolName, 'the computer "' + T.Name + '" offers look only');
      Exit;
    end;
    Exit(True);
  end;
  if not T.CU.Enabled then
  begin
    Msg := 'Refused: computer use is off ("computer_use": {"enabled": false} in config.json). ' +
           'Only the operator can turn it on.';
    Refused(ToolName, 'computer_use.enabled is off');
    Exit;
  end;
  if NeedControl and not T.CU.Control then
  begin
    Msg := 'Refused: computer use is read-only here. Screenshots and the window list ' +
           'are allowed; moving the pointer, clicking, typing and pressing keys need ' +
           '"computer_use": {"control": true} in config.json, which only the operator can set.';
    Refused(ToolName, 'computer_use.control is off (read-only)');
    Exit;
  end;
  T.B := ScreenBackend;
  if not T.B.Available(Why) then
  begin
    Msg := Why;
    Refused(ToolName, Why);
    Exit;
  end;
  Result := True;
end;

{ The key a conversation's screenshots of this computer are kept under. }
function GeoKey(const T: TCUTarget): string;
begin
  if T.Client then Result := ShotKey + '|computer:' + T.Name
  else Result := ShotKey + '|here';
end;

{ Said after a result on a client's computer, so neither the model nor the
  person reading the transcript takes it for the gateway's. }
function WhereNote(const T: TCUTarget): string;
begin
  if T.Client then
    Result := ' (On "' + T.Name + '", the computer whose PasClaw Studio offers it.)'
  else
    Result := '';
end;

{ ---- the person's say-so, for this computer's own screen ---- }

(* Only a call that came round the tool loop has someone to ask. A
   permissions "allow" rule answers in advance, or this chat was allowed
   for the session; "deny" never reaches the tool. Asked is True when a
   person was (or may have been) asked just now, by the tool loop's gate
   (an "ask" rule) or here. *)
function OperatorAllows(const ToolName, ArgsJSON, Reason: string;
  out Asked: Boolean; out Msg: string): Boolean;
var
  Res: string;
  Eff: TPermEffect;
begin
  Msg := '';
  Asked := False;
  if not DispatchGatePassed then
  begin
    Msg := 'Refused: seeing or working the real screen needs the person''s say-so, ' +
           'and this call has nobody to ask.';
    Refused(ToolName, 'not dispatched by a tool loop, nobody to ask');
    Exit(False);
  end;
  Res := ResourceOf(ToolName, ArgsJSON);
  Eff := Decide(ToolName, Res).Effect;
  if Eff = peAllow then Exit(True);
  Asked := not SessionAllowed(CurrentDispatchSessionKey, ToolName, Res);
  if Eff = peAsk then Exit(True);   { the loop's gate asked, and was told yes }
  Result := DispatchAskOperator(ToolName, ArgsJSON, Reason, Msg);
end;

const
  AskTail = ' Allow for this session to stop being asked in this chat; a ' +
            'permissions "allow" rule for the tool stops it for good.';

type
  TGatewayAsker = class(TCUAsker)
  public
    function Allow(const Req: TCURequest; const What: string;
      out Asked: Boolean; out Refusal: string): Boolean; override;
    function AskedBefore(const Req: TCURequest): Boolean; override;
  end;

function TGatewayAsker.Allow(const Req: TCURequest; const What: string;
  out Asked: Boolean; out Refusal: string): Boolean;
var
  Reason: string;
begin
  if Req.Verb = cvCapture then
    Reason := 'An agent wants to take a screenshot of ' + What + ' -- the real screen, ' +
              'with whatever is on it -- and send it to the model.' + AskTail
  else
    Reason := 'An agent wants to ' + What + ' on your REAL screen (not a PasClaw window).' +
              AskTail;
  Result := OperatorAllows(Req.Tool, Req.ArgsJSON, Reason, Asked, Refusal);
end;

function TGatewayAsker.AskedBefore(const Req: TCURequest): Boolean;
var
  Res: string;
begin
  Res := ResourceOf(Req.Tool, Req.ArgsJSON);
  Result := (Decide(Req.Tool, Res).Effect = peAsk) and
            not SessionAllowed(CurrentDispatchSessionKey, Req.Tool, Res);
end;

var
  GAsker: TGatewayAsker = nil;

{ ---- doing it, here or there ---- }

(* Req on the computer T names. OutFile: where a screenshot goes. *)
function Perform(const T: TCUTarget; Req: TCURequest; const OutFile: string): TCUOutcome;
var
  Body, Err: string;
  Longest: Integer;
begin
  Req.QuietMs := T.CU.QuietMs;
  Req.MaxEdge := T.CU.MaxImageEdge;
  if not T.Client then
    Exit(CUPerform(T.B, Req, GAsker, OutFile));

  Result := Default(TCUOutcome);
  GClientLock.Enter;
  try
    if not ComputerRequest(T.Id, CurrentDispatchTurnId, ShotKey, Req.Tool,
         CUVerbName(Req.Verb), CURequestToJSON(Req), Body, Err) then
    begin
      Result.Err := Err;
      Refused(Req.Tool, Err);
      Exit;
    end;
  finally
    GClientLock.Leave;
  end;
  if not CUOutcomeFromJSON(Body, OutFile, CUClientImageMaxBytes, Result, Err) then
  begin
    Result := Default(TCUOutcome);
    Result.Err := Err;
    Exit;
  end;
  if Result.Done and (Req.Verb = cvCapture) then
  begin
    if Result.ImageFile = '' then
    begin
      Result := Default(TCUOutcome);
      Result.Err := 'the computer sent no picture';
      Exit;
    end;
    if Result.ImgW > Result.ImgH then Longest := Result.ImgW else Longest := Result.ImgH;
    if (Req.MaxEdge > 0) and (Longest > Req.MaxEdge) then
    begin
      SysUtils.DeleteFile(Result.ImageFile);
      Result := Default(TCUOutcome);
      Result.Err := Format('the computer sent a picture larger than computer_use.max_image_edge ' +
                           '(%d pixels)', [Req.MaxEdge]);
      Exit;
    end;
  end;
  if (not Result.Done) and (Result.Refusal <> '') then
    Refused(Req.Tool, 'on "' + T.Name + '": ' + Result.Refusal);
end;

(* The tool's result for an outcome that was not done: a refusal is the
   result, an error the error. True when it was done. *)
function Finished(const T: TCUTarget; const O: TCUOutcome; out Result_, ErrMsg: string): Boolean;
begin
  Result_ := '';
  ErrMsg := '';
  Result := O.Done;
  if Result then Exit;
  if O.Err <> '' then ErrMsg := O.Err + WhereNote(T)
  else Result_ := O.Refusal + WhereNote(T);
end;

{ ---- coordinates ---- }

(* A point the model gave, in pixels of the last screenshot of this
   computer in this conversation, as a screen pixel. Before any
   screenshot the two are the same, and the computer that acts checks
   the point against its screen. *)
function ToScreen(const T: TCUTarget; IX, IY: Integer; out SX, SY: Integer;
  out Err: string): Boolean;
var
  At: Integer;
  G: TShotGeometry;
begin
  Err := '';
  SX := IX;
  SY := IY;
  { this conversation's own last screenshot, not whoever captured last }
  GLock.Enter;
  try
    At := FindShot(GeoKey(T));
    if At >= 0 then G := GShots[At];
  finally
    GLock.Leave;
  end;
  if At < 0 then Exit(True);
  if (IX < 0) or (IY < 0) or (IX >= G.W) or (IY >= G.H) then
  begin
    Err := Format('(%d, %d) is outside the last screenshot, which is %dx%d pixels. ' +
      'Coordinates are pixels of the most recent screen_capture image, (0,0) top-left.',
      [IX, IY, G.W, G.H]);
    Exit(False);
  end;
  { the middle of the screen pixels this image pixel stands for }
  SX := G.Origin.X + (IX * G.SrcW + G.SrcW div 2) div G.W;
  SY := G.Origin.Y + (IY * G.SrcH + G.SrcH div 2) div G.H;
  Result := True;
end;

function PointArgs(const ToolName, ArgsJSON: string; out IX, IY: Integer;
  out Err: string): Boolean;
begin
  Err := '';
  Result := ArgInt(ArgsJSON, 'x', IX) and ArgInt(ArgsJSON, 'y', IY);
  if not Result then
    Err := ToolName + ' needs "x" and "y": a point in pixels of the last screenshot.';
end;

function NewRequest(V: TCUVerb; const Tool, ArgsJSON: string): TCURequest;
begin
  Result := Default(TCURequest);
  Result.Verb := V;
  Result.Tool := Tool;
  Result.ArgsJSON := ArgsJSON;
  Result.Button := 1;
  Result.Count := 1;
end;

{ ---- screen_capture ---- }

function CapturesDir: string;
begin
  Result := JoinPath(GetHome, CUCapturesDirName);
end;

{ Keep the newest CUCapturesKept screenshots; delete the rest. }
procedure PruneCaptures(const Dir: string);
var
  SR: TSearchRec;
  Names: TStringList;
  i: Integer;
begin
  Names := TStringList.Create;
  try
    if FindFirst(JoinPath(Dir, 'shot-*.png'), faAnyFile, SR) = 0 then
    try
      repeat
        Names.Add(SR.Name);
      until FindNext(SR) <> 0;
    finally
      SysUtils.FindClose(SR);
    end;
    Names.Sort;   { the name starts with the time, so this is oldest first }
    for i := 0 to Names.Count - 1 - CUCapturesKept do
      SysUtils.DeleteFile(JoinPath(Dir, Names[i]));
  finally
    Names.Free;
  end;
end;

function Tool_Capture(const ArgsJSON: string; out ErrMsg: string): string;
var
  T: TCUTarget;
  Req: TCURequest;
  O: TCUOutcome;
  SrcW, SrcH, Seq: Integer;
  Dir, FileName, What: string;
  Geo: TShotGeometry;
begin
  Result := '';
  ErrMsg := '';
  if not TargetFor(CUToolCapture, False, T, Result) then Exit;
  Req := NewRequest(cvCapture, CUToolCapture, ArgsJSON);
  Req.HasRegion := ArgInt(ArgsJSON, 'width', Req.Region.W) and
                   ArgInt(ArgsJSON, 'height', Req.Region.H);
  if Req.HasRegion then
  begin
    ArgInt(ArgsJSON, 'x', Req.Region.X);
    ArgInt(ArgsJSON, 'y', Req.Region.Y);
  end
  else
  begin
    Req.Region.W := 0;
    Req.Region.H := 0;
  end;

  Dir := CapturesDir;
  if not ForceDirectories(Dir) then
  begin
    ErrMsg := 'could not create ' + Dir;
    Exit;
  end;
  GLock.Enter;
  try
    Inc(GShotSeq);
    Seq := GShotSeq;
  finally
    GLock.Leave;
  end;
  FileName := JoinPath(Dir, Format('shot-%s-%d.png',
    [FormatDateTime('yyyymmdd-hhnnss', Now), Seq]));

  O := Perform(T, Req, FileName);
  if not Finished(T, O, Result, ErrMsg) then Exit;

  if Req.HasRegion then
  begin
    SrcW := Req.Region.W;
    SrcH := Req.Region.H;
    What := Format('the region %dx%d at (%d, %d) of your screen', [SrcW, SrcH, Req.Region.X, Req.Region.Y]);
  end
  else
  begin
    SrcW := O.ScrW;
    SrcH := O.ScrH;
    What := 'your whole screen';
  end;
  if (SrcW < 1) or (SrcH < 1) or (O.ImgW < 1) or (O.ImgH < 1) then
  begin
    ErrMsg := 'the computer did not say how large its screen is' + WhereNote(T);
    Exit;
  end;
  GLock.Enter;
  try
    Geo.Key := GeoKey(T);
    Geo.Origin.X := Req.Region.X;
    Geo.Origin.Y := Req.Region.Y;
    Geo.SrcW := SrcW;
    Geo.SrcH := SrcH;
    Geo.W := O.ImgW;
    Geo.H := O.ImgH;
    Geo.Seq := Seq;
    RememberShot(Geo);
    PruneCaptures(Dir);
  finally
    GLock.Leave;
  end;

  if T.Client then
    LogInfo('computer_use: screen_capture %s on "%s" -> %dx%d image, %s',
      [What, T.Name, O.ImgW, O.ImgH, FileName])
  else
    LogInfo('computer_use: screen_capture %s -> %dx%d image, %s',
      [What, O.ImgW, O.ImgH, FileName]);

  if Req.HasRegion then
    Result := Format('Screenshot of the region %dx%d at (%d, %d) of the screen (the screen is %dx%d).',
      [SrcW, SrcH, Req.Region.X, Req.Region.Y, O.ScrW, O.ScrH])
  else
    Result := Format('Screenshot of the whole screen (%dx%d).', [O.ScrW, O.ScrH]);
  if T.Client then
    Result := Result + sLineBreak + 'This is the screen of "' + T.Name + '", the computer ' +
      'whose PasClaw Studio offers it -- not the one PasClaw runs on. The person there ' +
      'answers each question about it.';
  Result := Result + sLineBreak +
    Format('Image size: %dx%d pixels.', [O.ImgW, O.ImgH]);
  if (O.ImgW <> SrcW) or (O.ImgH <> SrcH) then
    Result := Result + ' Scaled down; the screen_* tools convert for you.';
  Result := Result + sLineBreak +
    'Coordinates for screen_click, screen_move and screen_scroll are pixels of THIS ' +
    'image: (0,0) is its top-left corner.';
  if O.HavePointer and (O.Pointer.X >= Req.Region.X) and (O.Pointer.Y >= Req.Region.Y) and
     (O.Pointer.X < Req.Region.X + SrcW) and (O.Pointer.Y < Req.Region.Y + SrcH) then
    Result := Result + sLineBreak + Format('The pointer is at (%d, %d) in this image.',
      [((O.Pointer.X - Req.Region.X) * O.ImgW) div SrcW,
       ((O.Pointer.Y - Req.Region.Y) * O.ImgH) div SrcH]);
  Result := Result + sLineBreak + 'Saved: ' + FileName;
  if T.CU.AttachImages then
  begin
    SetToolImageDir(Dir);
    Result := Result + sLineBreak + ToolImageMarker(FileName);
  end
  else
    Result := Result + sLineBreak + 'The picture is not attached (computer_use.attach_images ' +
              'is off): this result is all the model gets.';
end;

{ ---- screen_windows ---- }

function Tool_Windows(const ArgsJSON: string; out ErrMsg: string): string;
var
  T: TCUTarget;
  Req: TCURequest;
  O: TCUOutcome;
  RaiseId: string;
  i: Integer;
  Lines: TStringList;
begin
  Result := '';
  ErrMsg := '';
  RaiseId := Trim(ArgStr(ArgsJSON, 'raise'));
  { bringing a window to the front changes the screen: that is control }
  if not TargetFor(CUToolWindows, RaiseId <> '', T, Result) then Exit;

  if RaiseId <> '' then
  begin
    Req := NewRequest(cvRaise, CUToolWindows, ArgsJSON);
    Req.WindowId := RaiseId;
    O := Perform(T, Req, '');
    if not Finished(T, O, Result, ErrMsg) then Exit;
    LogInfo('computer_use: screen_windows raise id=%s', [RaiseId]);
    Result := 'Window ' + RaiseId + ' was asked to come to the front. Take a screenshot to see.' +
              WhereNote(T);
    Exit;
  end;

  O := Perform(T, NewRequest(cvWindows, CUToolWindows, ArgsJSON), '');
  if not Finished(T, O, Result, ErrMsg) then Exit;
  LogInfo('computer_use: screen_windows listed %d window(s)', [Length(O.Wins)]);
  if Length(O.Wins) = 0 then Exit('(no named windows are open)' + WhereNote(T));
  Lines := TStringList.Create;
  try
    Lines.Add(Format('%d window(s). Rectangles are in SCREEN pixels: x, y, width x height.',
      [Length(O.Wins)]) + WhereNote(T));
    for i := 0 to High(O.Wins) do
      Lines.Add(Format('id %s  at %d, %d  %dx%d  "%s"',
        [O.Wins[i].Id, O.Wins[i].Rect.X, O.Wins[i].Rect.Y, O.Wins[i].Rect.W, O.Wins[i].Rect.H,
         O.Wins[i].Title]));
    Result := TrimRight(Lines.Text);
  finally
    Lines.Free;
  end;
end;

{ ---- the tools that act ---- }

function Tool_Move(const ArgsJSON: string; out ErrMsg: string): string;
var
  T: TCUTarget;
  Req: TCURequest;
  O: TCUOutcome;
  IX, IY: Integer;
begin
  Result := '';
  ErrMsg := '';
  if not TargetFor(CUToolMove, True, T, Result) then Exit;
  if not PointArgs(CUToolMove, ArgsJSON, IX, IY, ErrMsg) then Exit;
  Req := NewRequest(cvMove, CUToolMove, ArgsJSON);
  if not ToScreen(T, IX, IY, Req.X, Req.Y, ErrMsg) then Exit;
  O := Perform(T, Req, '');
  if not Finished(T, O, Result, ErrMsg) then Exit;
  LogInfo('computer_use: screen_move to screen (%d, %d)', [Req.X, Req.Y]);
  Result := Format('Pointer moved to screen pixel (%d, %d).', [Req.X, Req.Y]) + WhereNote(T);
end;

function Tool_Click(const ArgsJSON: string; out ErrMsg: string): string;
var
  T: TCUTarget;
  Req: TCURequest;
  O: TCUOutcome;
  IX, IY: Integer;
  BName: string;
begin
  Result := '';
  ErrMsg := '';
  if not TargetFor(CUToolClick, True, T, Result) then Exit;
  if not PointArgs(CUToolClick, ArgsJSON, IX, IY, ErrMsg) then Exit;
  Req := NewRequest(cvClick, CUToolClick, ArgsJSON);
  BName := LowerCase(Trim(ArgStr(ArgsJSON, 'button')));
  if (BName = '') or (BName = 'left') then
  begin
    Req.Button := 1; BName := 'left';
  end
  else if BName = 'middle' then Req.Button := 2
  else if BName = 'right' then Req.Button := 3
  else
  begin
    ErrMsg := 'screen_click: "button" is left, middle or right.';
    Exit;
  end;
  if ArgBool(ArgsJSON, 'double') then Req.Count := 2 else Req.Count := 1;
  if not ToScreen(T, IX, IY, Req.X, Req.Y, ErrMsg) then Exit;
  O := Perform(T, Req, '');
  if not Finished(T, O, Result, ErrMsg) then Exit;
  LogInfo('computer_use: screen_click %s button x%d at screen (%d, %d)',
    [BName, Req.Count, Req.X, Req.Y]);
  if Req.Count = 2 then
    Result := Format('Double-clicked the %s button at screen pixel (%d, %d).', [BName, Req.X, Req.Y])
  else
    Result := Format('Clicked the %s button at screen pixel (%d, %d).', [BName, Req.X, Req.Y]);
  Result := Result + ' Take a screenshot to see what it did.' + WhereNote(T);
end;

function Tool_Scroll(const ArgsJSON: string; out ErrMsg: string): string;
var
  T: TCUTarget;
  Req: TCURequest;
  O: TCUOutcome;
  IX, IY, Amount: Integer;
  Dir: string;
begin
  Result := '';
  ErrMsg := '';
  if not TargetFor(CUToolScroll, True, T, Result) then Exit;
  if not PointArgs(CUToolScroll, ArgsJSON, IX, IY, ErrMsg) then Exit;
  if not ArgInt(ArgsJSON, 'amount', Amount) then Amount := 3;
  if (Amount < 1) or (Amount > 30) then
  begin
    ErrMsg := 'screen_scroll: "amount" is 1 to 30 wheel notches.';
    Exit;
  end;
  Req := NewRequest(cvScroll, CUToolScroll, ArgsJSON);
  Dir := LowerCase(Trim(ArgStr(ArgsJSON, 'direction')));
  if (Dir = '') or (Dir = 'down') then
  begin
    Req.DY := Amount; Dir := 'down';
  end
  else if Dir = 'up' then Req.DY := -Amount
  else if Dir = 'right' then Req.DX := Amount
  else if Dir = 'left' then Req.DX := -Amount
  else
  begin
    ErrMsg := 'screen_scroll: "direction" is up, down, left or right.';
    Exit;
  end;
  if not ToScreen(T, IX, IY, Req.X, Req.Y, ErrMsg) then Exit;
  O := Perform(T, Req, '');
  if not Finished(T, O, Result, ErrMsg) then Exit;
  LogInfo('computer_use: screen_scroll %s x%d at screen (%d, %d)', [Dir, Amount, Req.X, Req.Y]);
  Result := Format('Scrolled %s %d notch(es) at screen pixel (%d, %d).',
    [Dir, Amount, Req.X, Req.Y]) + WhereNote(T);
end;

function Tool_Type(const ArgsJSON: string; out ErrMsg: string): string;
var
  T: TCUTarget;
  Req: TCURequest;
  O: TCUOutcome;
begin
  Result := '';
  ErrMsg := '';
  if not TargetFor(CUToolType, True, T, Result) then Exit;
  Req := NewRequest(cvType, CUToolType, ArgsJSON);
  Req.Text := ArgStr(ArgsJSON, 'text');
  Req.Into := ArgStr(ArgsJSON, 'into');
  ErrMsg := CUCheckText(Req.Text);
  if ErrMsg <> '' then Exit;
  (* Refused here, before anything is sent, when the call itself says it
     types into a password field; the computer that types checks again,
     with the focused window as well. *)
  if T.Client and LooksLikeCredentialPrompt(Req.Into) then
  begin
    Refused(CUToolType, 'the call says it is typing into "' + Req.Into + '", a password or sign-in field');
    Result := 'Refused: the call says it is typing into "' + Req.Into + '", a password or ' +
              'sign-in field. The agent never types passwords or other secrets, and no ' +
              'setting or permission changes that. Ask the person to type it.';
    Exit;
  end;
  O := Perform(T, Req, '');
  if not Finished(T, O, Result, ErrMsg) then Exit;
  { the text itself is not logged: what a person has typed for them can
    be private even when it is not a password }
  LogInfo('computer_use: screen_type %d character(s) into "%s"',
    [Length(Req.Text), Copy(StringReplace(O.Title, #10, ' ', [rfReplaceAll]), 1, 80)]);
  Result := Format('Typed %d character(s).', [Length(Req.Text)]);
  if O.Title <> '' then Result := Result + ' The window with the keyboard was "' + O.Title + '".';
  Result := Result + ' Take a screenshot to see the result.' + WhereNote(T);
end;

function Tool_Key(const ArgsJSON: string; out ErrMsg: string): string;
var
  T: TCUTarget;
  Req: TCURequest;
  O: TCUOutcome;
  Chords: TScreenChordArray;
  Keys: string;
begin
  Result := '';
  ErrMsg := '';
  if not TargetFor(CUToolKey, True, T, Result) then Exit;
  Keys := ArgStr(ArgsJSON, 'keys');
  if Keys = '' then Keys := ArgStr(ArgsJSON, 'key');
  if not ParseKeyChords(Keys, Chords, ErrMsg) then Exit;
  if CUCheckChords(CUToolKey, Chords, Result) then Exit;
  Req := NewRequest(cvKey, CUToolKey, ArgsJSON);
  Req.Keys := PasClaw.ComputerUse.Act.ChordsText(Chords);
  O := Perform(T, Req, '');
  if not Finished(T, O, Result, ErrMsg) then Exit;
  LogInfo('computer_use: screen_key %s', [Req.Keys]);
  Result := 'Pressed ' + Req.Keys + '. Take a screenshot to see the result.' + WhereNote(T);
end;

{ ---- the live source ---- }

procedure AddTool(var L: TToolList; const Name, Description, Schema: string;
  Handler: TToolHandler; Category: TToolCategory);
var
  T: TTool;
begin
  T := Default(TTool);
  T.Name := Name;
  T.Description := Description;
  T.Schema := Schema;
  T.Handler := Handler;
  T.IsCore := False;
  T.Category := Category;
  SetLength(L, Length(L) + 1);
  L[High(L)] := T;
end;

(* The seven tools (or the two that look), described for the computer
   they work. Where: "the computer PasClaw runs on", or the client's. *)
function BuildTools(Control: Boolean; const Where: string): TToolList;
const
  Point =
    '"x":{"type":"integer","description":"Pixels from the left of the last screen_capture image."},' +
    '"y":{"type":"integer","description":"Pixels from the top of the last screen_capture image."}';
begin
  Result := nil;
  AddTool(Result, CUToolCapture,
    'Take a screenshot of the REAL screen of ' + Where + ' (not a PasClaw ' +
    'window) and see it as an image. Returns the image''s pixel size; the other screen_* ' +
    'tools take coordinates in pixels of the most recent screenshot. With no arguments, ' +
    'the whole screen; with x, y, width, height (in screen pixels), that region. The ' +
    'person may be asked first. Refused while the screen is locked.',
    '{"type":"object","properties":{' +
    '"x":{"type":"integer","description":"Left edge of a region, in screen pixels."},' +
    '"y":{"type":"integer","description":"Top edge of a region, in screen pixels."},' +
    '"width":{"type":"integer","description":"Width of a region, in screen pixels."},' +
    '"height":{"type":"integer","description":"Height of a region, in screen pixels."}' +
    '}}',
    Tool_Capture, tcReadOnly);

  if Control then
    AddTool(Result, CUToolWindows,
      'List the open windows on the real screen: id, position, size and title, one per ' +
      'line (in screen pixels). With "raise" set to an id from the list, bring that ' +
      'window to the front instead (the person may be asked first).',
      '{"type":"object","properties":{' +
      '"raise":{"type":"string","description":"A window id from the list, to bring to the front."}' +
      '}}',
      Tool_Windows, tcMutating)
  else
    AddTool(Result, CUToolWindows,
      'List the open windows on the real screen: id, position, size and title, one per ' +
      'line (in screen pixels).',
      '{"type":"object","properties":{}}',
      Tool_Windows, tcReadOnly);

  if not Control then Exit;

  AddTool(Result, CUToolMove,
    'Move the real mouse pointer to a point of the last screenshot. The person is asked ' +
    'first unless they allowed it; if they are using the computer the move is not made ' +
    'and the result says so.',
    '{"type":"object","properties":{' + Point + '},"required":["x","y"]}',
    Tool_Move, tcMutating);

  AddTool(Result, CUToolClick,
    'Click the real mouse at a point of the last screenshot. Take a screenshot first, ' +
    'click, then take another to see what happened. The person is asked first unless ' +
    'they allowed it; if they are using the computer the click is not made and the ' +
    'result says so.',
    '{"type":"object","properties":{' + Point + ',' +
    '"button":{"type":"string","enum":["left","middle","right"],"description":"Default left."},' +
    '"double":{"type":"boolean","description":"True for a double click."}' +
    '},"required":["x","y"]}',
    Tool_Click, tcMutating);

  AddTool(Result, CUToolScroll,
    'Turn the mouse wheel at a point of the last screenshot.',
    '{"type":"object","properties":{' + Point + ',' +
    '"direction":{"type":"string","enum":["up","down","left","right"],"description":"Default down."},' +
    '"amount":{"type":"integer","minimum":1,"maximum":30,"description":"Wheel notches (default 3)."}' +
    '},"required":["x","y"]}',
    Tool_Scroll, tcMutating);

  AddTool(Result, CUToolType,
    'Type text on the real keyboard, into whatever window has the keyboard (click the ' +
    'field first). Never for passwords, PINs or other secrets: that is refused, and the ' +
    'person types those. For keys such as Enter or ctrl+s use screen_key.',
    '{"type":"object","properties":{' +
    '"text":{"type":"string","description":"The text to type. A line break presses Enter."},' +
    '"into":{"type":"string","description":"What you are typing into, e.g. \"the search box\"."}' +
    '},"required":["text"]}',
    Tool_Type, tcMutating);

  AddTool(Result, CUToolKey,
    'Press a key or a chord on the real keyboard: "enter", "tab", "escape", "ctrl+s", ' +
    '"alt+tab", "shift+f10"; a few in a row separated by spaces ("ctrl+a ctrl+c"). ' +
    'Modifiers: ctrl, alt, shift, super (cmd / win). Chords that close or quit things ' +
    '(alt+f4, ctrl+w, ctrl+q, cmd+q, cmd+w and the like) are always refused.',
    '{"type":"object","properties":{' +
    '"keys":{"type":"string","description":"A key or chord, or several separated by spaces."}' +
    '},"required":["keys"]}',
    Tool_Key, tcMutating);
end;

(* Asked on every lookup (TToolRegistry.AddDynamicSource): a client's
   computer when one is offered, else this one's as the switch says,
   else nothing. *)
function ComputerUseTools: TToolList;
var
  Id, Name: string;
  Level: Integer;
  CU: TComputerUseConfig;
begin
  Result := nil;
  if ComputerProvider(Id, Name, Level) then
    Exit(BuildTools(Level >= 2, 'the computer "' + Name + '" -- the one whose PasClaw ' +
      'Studio lets PasClaw use it, where the person sitting at it answers the questions; ' +
      'not the computer PasClaw itself runs on'));
  CU := LocalComputerUse;
  if CU.Enabled then
    Result := BuildTools(CU.Control, 'the computer PasClaw runs on');
end;

procedure RegisterComputerUseTools(R: TToolRegistry; const CU: TComputerUseConfig);
begin
  GLock.Enter;
  try
    GLocalCU := CU;
  finally
    GLock.Leave;
  end;
  if R <> nil then R.AddDynamicSource(ComputerUseTools);
end;

procedure ApplyComputerUseTools(R: TToolRegistry; const CU: TComputerUseConfig);
begin
  RegisterComputerUseTools(R, CU);
end;

initialization
  GLock := TCriticalSection.Create;
  GClientLock := TCriticalSection.Create;
  GAsker := TGatewayAsker.Create;
  CULog := LogLine;

finalization
  CULog := nil;
  FreeAndNil(GAsker);
  FreeAndNil(GClientLock);
  FreeAndNil(GLock);

end.
