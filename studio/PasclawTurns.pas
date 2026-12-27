unit PasclawTurns;
(*
  PasclawTurns - Studio's turns, one per chat, kept out of MasterDetail.pas
  so FPC can compile and test them (make test-studio-turns); Studio itself
  builds only with Delphi.

  As the web UI does (webui.html, `runs`): a turn belongs to the chat it
  was asked in, not to whichever chat is on screen. It keeps streaming, and
  its reply is recorded and saved into its own chat, while the operator
  reads or writes in another one; several chats can have a turn running at
  once (the gateway's turn locks are per session). Each turn is a TChatRun;
  TChatRuns holds them and knows which one is the open chat's.

  The transcript on screen is the form's own list of turns (the view).
  While a chat with a running turn is open, its turn streams into the view;
  when another chat is opened, the view's turns are copied into the run
  (Leave), the turn streams into that copy, and opening the chat again puts
  the copy back on screen (Enter) -- it is ahead of the gateway's, which is
  written only when the turn ends.

  Rules
    - one turn per chat: Start refuses a chat that has one running, and the
      open chat's composer steers its turn instead (SteerTarget);
    - Send, Stop and steering act on the open chat's turn only;
    - a chat made by its first turn has no id until the gateway gives it
      one: Adopt names the run's chat, and says whether that chat is still
      the one on screen (which then takes the id);
    - a turn's text and tool events go into the view only while its chat is
      open (SetText / SetTools return the row changed, -1 otherwise);
    - a turn whose chat was deleted (Deleted) is stopped and neither shown
      nor saved when it ends (Finish's Discarded);
    - Finish ends the turn: its chat is no longer running, the final text is
      put where the chat is (the view or the copy), and the caller hears
      whether it was on screen. Release frees it; Resume starts the chat's
      next turn (a queued message) in the same run.
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}

interface

uses
  {$IFDEF FPC}SysUtils, Generics.Collections{$ELSE}System.SysUtils,
  System.Generics.Collections{$ENDIF};

type
  TChatTurn = record
    Role: string;
    Text: string;
    ToolDetails: string;
  end;

  TChatTurnList = TList<TChatTurn>;

  (* One turn in flight, and its chat's state while it runs. Abort,
     Discard, UpdateSeq, LiveSeq and ThinkingReplaced are also read or set
     by the turn's own stream thread; everything else only on the UI
     thread. *)
  TChatRun = class
  public
    Id: Integer;
    SessionId: string;        { '' until a new chat is given its id }
    Abort: Boolean;           { Stop: the stream ends at its next chunk }
    Discard: Boolean;         { its chat was deleted }
    Done: Boolean;            { the stream has ended (Finish) }
    Turns: TArray<TChatTurn>; { the chat's turns while it is not on screen }
    Queue: TQueue<string>;    { messages queued to go after this turn }
    { the thinking row and Send to background, for this chat }
    StartTick: UInt64;
    LiveThinking: string;
    UpdateSeq: Integer;
    LiveSeq: Integer;
    ThinkingReplaced: Boolean;
    SpawnOpen: Boolean;
    SpawnAgent: string;
    BgSending: Boolean;
    BgNote: string;
    BgNoteErr: Boolean;
    BgNoteUntil: TDateTime;
    { rows said aside (a Gemini Live turn) were put in this chat while the
      turn ran: the chat is saved again once it ends (AddAside) }
    AsideSave: Boolean;
    AsideRows: TArray<TChatTurn>;  { those rows, for a turn that failed }
    { what the turn was sent with: a queued message goes the same way when
      its chat is not on screen }
    Base, Token, SystemPrompt, Model, Mode, Temperature, MaxTokens,
      Thinking: string;
    constructor Create;
    destructor Destroy; override;
  end;

  TRunEnd = record
    Shown: Boolean;       { its chat was the one on screen }
    Discarded: Boolean;   { its chat was deleted: show and save nothing }
    Row: Integer;         { the view's row given the final text, or -1 }
  end;

  TChatRuns = class
  private
    FRuns: TObjectList<TChatRun>;
    FShown: TChatRun;
    FView: TChatTurnList;
    FNextId: Integer;
  public
    constructor Create(View: TChatTurnList);
    destructor Destroy; override;
    { a turn for the open chat (SessionId '' for a new one); nil when the
      open chat, or that chat, has one running already }
    function Start(const SessionId: string): TChatRun;
    function ById(Id: Integer): TChatRun;
    { the running turn of a chat, or nil }
    function BySession(const SessionId: string): TChatRun;
    function Running(const SessionId: string): Boolean;
    function Count: Integer;
    { the open chat is left: its running turn, if any, goes on off screen }
    procedure Leave;
    { a chat is opened: its running turn, if any, is shown, from its own
      copy of the chat; nil when it has none }
    function Enter(const SessionId: string): TChatRun;
    { the run's new chat has its id; True when it is the one on screen }
    function Adopt(Run: TChatRun; const SessionId: string): Boolean;
    function SetText(Run: TChatRun; const Text: string): Integer;
    function SetTools(Run: TChatRun; const ToolDetails: string): Integer;
    { the chat was deleted: its turn stops, and is neither shown nor saved }
    function Deleted(const SessionId: string): TChatRun;
    { Esc Esc on this computer stopped a conversation: its turn stops }
    function StopBySession(const SessionId: string): Boolean;
    { where steering goes: the open chat's running turn; '' when none }
    function SteerTarget: string;
    function Finish(Run: TChatRun; const Text, ToolDetails: string): TRunEnd;
    { the chat's next turn in the same run (a queued message, its chat not
      on screen): the turns to send, the reply's empty turn added after }
    function Resume(Run: TChatRun; const Prompt: string): TArray<TChatTurn>;
    procedure Release(Run: TChatRun);
    { closing Studio: every turn is told to stop }
    procedure AbortAll;
    (* Rows said aside in the run's chat while its turn runs (a Gemini Live
       turn begun there before this one was sent): put before the turn's
       own question, in the view if the chat is on screen, else in the
       run's copy, and AsideSave set. The view's first row changed, or -1
       (not on screen, or nothing added). *)
    function AddAside(Run: TChatRun; const Rows: array of TChatTurn): Integer;
    property Shown: TChatRun read FShown;
  end;

  (* Where a Gemini Live turn that has ended is kept:
       liveEndOpen    - the chat it began in is still open (the same view):
                        its rows go on screen and the chat is saved;
       liveEndRun     - that chat has a turn running (on screen again or
                        not): its rows go into that run (AddAside), and the
                        chat is saved when the turn ends;
       liveEndRefetch - a saved chat, not open, nothing running: its saved
                        turns are read again and the rows added after them
                        (never the snapshot from when the Live turn began,
                        which a turn since would have outdated);
       liveEndNew     - a new chat never saved: made with the rows. *)
  TLiveEnd = (liveEndOpen, liveEndRun, liveEndRefetch, liveEndNew);

function LiveEndPlace(const SessionId: string; SameView, Running: Boolean): TLiveEnd;

type
  (* The saves of the open chat a Gemini Live turn makes (PUT
     /v1/sessions/<id>, or POST /v1/sessions for a chat not saved yet),
     one at a time per chat: a chat's save asked for while its last one is
     still on its way waits for it, so they reach the gateway in order and
     a new chat is made once, and goes then, with the newest body asked
     for (an older one waiting is replaced). The saves of different chats
     do not wait for each other: a turn said in chat B while A's save is
     on its way is saved at once. A chat is keyed by LiveSaveKey. *)
  TLiveSaves = class
  private
    FBusy: TList<string>;
    FWaiting: TDictionary<string, string>;
  public
    constructor Create;
    destructor Destroy; override;
    { True: send Body now (the chat is now busy). False: it is kept, to
      go once the chat's save on its way ends. }
    function Start(const Key, Body: string): Boolean;
    (* The save of Key's chat ended; NewKey is the chat's key now (its new
       id after a POST made it; '' or Key when it is the same). True with
       the body to send next, the chat busy under NewKey; False: the chat
       is idle. *)
    function Finish(const Key, NewKey: string; out Body: string): Boolean;
    function Busy(const Key: string): Boolean;
  end;

{ A chat's key for TLiveSaves: its session id, or while it has none the
  generation of the chat on screen (a new chat, not saved yet) }
function LiveSaveKey(const SessionId: string; ChatGen: Integer): string;
{ Rows before the last user turn (the question of the turn in flight); at
  the end when there is none. The index of the first row put in, or -1. }
function InsertAside(var Turns: TArray<TChatTurn>;
  const Rows: array of TChatTurn): Integer;
function InsertAsideIn(List: TChatTurnList; const Rows: array of TChatTurn): Integer;
{ Turns, then Rows }
function AppendRows(const Turns: TArray<TChatTurn>;
  const Rows: array of TChatTurn): TArray<TChatTurn>;

{ The chat's last reply given its text (or its tool events); a chat with
  none gets one. The index changed. }
function SetLastAssistant(var Turns: TArray<TChatTurn>;
  const Text: string): Integer;
function SetLastAssistantIn(List: TChatTurnList; const Text: string): Integer;
{ -1 when there is no reply to give them to, or nothing to give }
function SetLastAssistantTools(var Turns: TArray<TChatTurn>;
  const ToolDetails: string): Integer;
function SetLastAssistantToolsIn(List: TChatTurnList;
  const ToolDetails: string): Integer;
function ChatTurn(const Role, Text: string): TChatTurn;

implementation

function ChatTurn(const Role, Text: string): TChatTurn;
begin
  Result.Role := Role;
  Result.Text := Text;
  Result.ToolDetails := '';
end;

function SetLastAssistant(var Turns: TArray<TChatTurn>;
  const Text: string): Integer;
var
  I: Integer;
begin
  for I := High(Turns) downto 0 do
    if SameText(Turns[I].Role, 'assistant') then
    begin
      Turns[I].Text := Text;
      Exit(I);
    end;
  SetLength(Turns, Length(Turns) + 1);
  Turns[High(Turns)] := ChatTurn('assistant', Text);
  Result := High(Turns);
end;

function SetLastAssistantIn(List: TChatTurnList; const Text: string): Integer;
var
  I: Integer;
  T: TChatTurn;
begin
  for I := List.Count - 1 downto 0 do
    if SameText(List[I].Role, 'assistant') then
    begin
      T := List[I];
      T.Text := Text;
      List[I] := T;
      Exit(I);
    end;
  List.Add(ChatTurn('assistant', Text));
  Result := List.Count - 1;
end;

function SetLastAssistantTools(var Turns: TArray<TChatTurn>;
  const ToolDetails: string): Integer;
var
  I: Integer;
begin
  Result := -1;
  if Trim(ToolDetails) = '' then
    Exit;
  for I := High(Turns) downto 0 do
    if SameText(Turns[I].Role, 'assistant') then
    begin
      Turns[I].ToolDetails := ToolDetails;
      Exit(I);
    end;
end;

function SetLastAssistantToolsIn(List: TChatTurnList;
  const ToolDetails: string): Integer;
var
  I: Integer;
  T: TChatTurn;
begin
  Result := -1;
  if Trim(ToolDetails) = '' then
    Exit;
  for I := List.Count - 1 downto 0 do
    if SameText(List[I].Role, 'assistant') then
    begin
      T := List[I];
      T.ToolDetails := ToolDetails;
      List[I] := T;
      Exit(I);
    end;
end;

function LiveEndPlace(const SessionId: string; SameView, Running: Boolean): TLiveEnd;
begin
  if SameView then
    Result := liveEndOpen
  else if SessionId = '' then
    Result := liveEndNew
  else if Running then
    Result := liveEndRun
  else
    Result := liveEndRefetch;
end;

function LastUserAt(const Turns: TArray<TChatTurn>): Integer;
var
  I: Integer;
begin
  for I := High(Turns) downto 0 do
    if SameText(Turns[I].Role, 'user') then
      Exit(I);
  Result := Length(Turns);
end;

function InsertAside(var Turns: TArray<TChatTurn>;
  const Rows: array of TChatTurn): Integer;
var
  At, I, N: Integer;
begin
  Result := -1;
  N := Length(Rows);
  if N = 0 then
    Exit;
  At := LastUserAt(Turns);
  SetLength(Turns, Length(Turns) + N);
  for I := High(Turns) downto At + N do
    Turns[I] := Turns[I - N];
  for I := 0 to N - 1 do
    Turns[At + I] := Rows[I];
  Result := At;
end;

function InsertAsideIn(List: TChatTurnList; const Rows: array of TChatTurn): Integer;
var
  At, I: Integer;
begin
  Result := -1;
  if Length(Rows) = 0 then
    Exit;
  At := List.Count;
  for I := List.Count - 1 downto 0 do
    if SameText(List[I].Role, 'user') then
    begin
      At := I;
      Break;
    end;
  for I := 0 to High(Rows) do
    List.Insert(At + I, Rows[I]);
  Result := At;
end;

function AppendRows(const Turns: TArray<TChatTurn>;
  const Rows: array of TChatTurn): TArray<TChatTurn>;
var
  I, N: Integer;
begin
  Result := Copy(Turns, 0, Length(Turns));
  N := Length(Result);
  SetLength(Result, N + Length(Rows));
  for I := 0 to High(Rows) do
    Result[N + I] := Rows[I];
end;

{ TChatRun }

constructor TChatRun.Create;
begin
  inherited Create;
  Queue := TQueue<string>.Create;
end;

destructor TChatRun.Destroy;
begin
  Queue.Free;
  inherited;
end;

{ TChatRuns }

constructor TChatRuns.Create(View: TChatTurnList);
begin
  inherited Create;
  FView := View;
  FRuns := TObjectList<TChatRun>.Create(True);
end;

destructor TChatRuns.Destroy;
begin
  FShown := nil;
  FRuns.Free;
  inherited;
end;

function TChatRuns.Start(const SessionId: string): TChatRun;
begin
  Result := nil;
  if FShown <> nil then
    Exit;
  if (SessionId <> '') and (BySession(SessionId) <> nil) then
    Exit;
  Inc(FNextId);
  Result := TChatRun.Create;
  Result.Id := FNextId;
  Result.SessionId := SessionId;
  FRuns.Add(Result);
  FShown := Result;
end;

function TChatRuns.ById(Id: Integer): TChatRun;
var
  R: TChatRun;
begin
  for R in FRuns do
    if R.Id = Id then
      Exit(R);
  Result := nil;
end;

function TChatRuns.BySession(const SessionId: string): TChatRun;
var
  R: TChatRun;
begin
  Result := nil;
  if SessionId = '' then
    Exit;
  for R in FRuns do
    if (not R.Done) and (R.SessionId = SessionId) then
      Exit(R);
end;

function TChatRuns.Running(const SessionId: string): Boolean;
begin
  Result := BySession(SessionId) <> nil;
end;

function TChatRuns.Count: Integer;
var
  R: TChatRun;
begin
  Result := 0;
  for R in FRuns do
    if not R.Done then
      Inc(Result);
end;

procedure TChatRuns.Leave;
begin
  if FShown = nil then
    Exit;
  FShown.Turns := FView.ToArray;
  FShown := nil;
end;

function TChatRuns.Enter(const SessionId: string): TChatRun;
var
  I: Integer;
begin
  Result := BySession(SessionId);
  { the chat on screen already: Leave copies the view, the newest }
  Leave;
  if Result = nil then
    Exit;
  FView.Clear;
  for I := 0 to High(Result.Turns) do
    FView.Add(Result.Turns[I]);
  Result.Turns := nil;
  FShown := Result;
end;

function TChatRuns.Adopt(Run: TChatRun; const SessionId: string): Boolean;
begin
  Result := False;
  if (Run = nil) or (SessionId = '') then
    Exit;
  Run.SessionId := SessionId;
  Result := Run = FShown;
end;

function TChatRuns.SetText(Run: TChatRun; const Text: string): Integer;
begin
  Result := -1;
  if (Run = nil) or Run.Discard then
    Exit;
  if Run = FShown then
    Result := SetLastAssistantIn(FView, Text)
  else
    SetLastAssistant(Run.Turns, Text);
end;

function TChatRuns.SetTools(Run: TChatRun; const ToolDetails: string): Integer;
begin
  Result := -1;
  if (Run = nil) or Run.Discard then
    Exit;
  if Run = FShown then
    Result := SetLastAssistantToolsIn(FView, ToolDetails)
  else
    SetLastAssistantTools(Run.Turns, ToolDetails);
end;

function TChatRuns.Deleted(const SessionId: string): TChatRun;
begin
  Result := BySession(SessionId);
  if Result = nil then
    Exit;
  Result.Abort := True;
  Result.Discard := True;
end;

function TChatRuns.StopBySession(const SessionId: string): Boolean;
var
  R: TChatRun;
begin
  R := BySession(SessionId);
  Result := (R <> nil) and not R.Abort;
  if Result then
    R.Abort := True;
end;

function TChatRuns.SteerTarget: string;
begin
  Result := '';
  if (FShown <> nil) and not FShown.Done and not FShown.Abort then
    Result := FShown.SessionId;
end;

function TChatRuns.Finish(Run: TChatRun; const Text,
  ToolDetails: string): TRunEnd;
var
  I: Integer;
begin
  Result.Shown := Run = FShown;
  Result.Discarded := Run.Discard;
  Result.Row := -1;
  Run.Done := True;
  if Result.Shown then
    FShown := nil;
  if Run.Discard then
    Exit;
  if Result.Shown then
  begin
    Result.Row := SetLastAssistantIn(FView, Text);
    I := SetLastAssistantToolsIn(FView, ToolDetails);
    if (I >= 0) and (I < Result.Row) then
      Result.Row := I;
  end
  else
  begin
    SetLastAssistant(Run.Turns, Text);
    SetLastAssistantTools(Run.Turns, ToolDetails);
  end;
end;

function TChatRuns.Resume(Run: TChatRun; const Prompt: string): TArray<TChatTurn>;
begin
  Result := nil;
  if (Run = nil) or Run.Discard or (Run = FShown) then
    Exit;
  { a chat opened meanwhile has a turn of its own: this one waits }
  if (Run.SessionId <> '') and (BySession(Run.SessionId) <> nil) then
    Exit;
  SetLength(Run.Turns, Length(Run.Turns) + 1);
  Run.Turns[High(Run.Turns)] := ChatTurn('user', Prompt);
  Result := Copy(Run.Turns, 0, Length(Run.Turns));
  SetLength(Run.Turns, Length(Run.Turns) + 1);
  Run.Turns[High(Run.Turns)] := ChatTurn('assistant', '');
  Run.Done := False;
  Run.Abort := False;
  Run.ThinkingReplaced := False;
  Run.LiveThinking := '';
end;

procedure TChatRuns.Release(Run: TChatRun);
begin
  if Run = nil then
    Exit;
  if Run = FShown then
    FShown := nil;
  FRuns.Remove(Run);
end;

function TChatRuns.AddAside(Run: TChatRun; const Rows: array of TChatTurn): Integer;
begin
  Result := -1;
  if (Run = nil) or Run.Discard or Run.Done or (Length(Rows) = 0) then
    Exit;
  Run.AsideSave := True;
  Run.AsideRows := AppendRows(Run.AsideRows, Rows);
  if Run = FShown then
    Result := InsertAsideIn(FView, Rows)
  else
    InsertAside(Run.Turns, Rows);
end;

procedure TChatRuns.AbortAll;
var
  R: TChatRun;
begin
  for R in FRuns do
    R.Abort := True;
end;

{ TLiveSaves }

constructor TLiveSaves.Create;
begin
  inherited Create;
  FBusy := TList<string>.Create;
  FWaiting := TDictionary<string, string>.Create;
end;

destructor TLiveSaves.Destroy;
begin
  FWaiting.Free;
  FBusy.Free;
  inherited Destroy;
end;

function TLiveSaves.Busy(const Key: string): Boolean;
begin
  Result := FBusy.IndexOf(Key) >= 0;
end;

function TLiveSaves.Start(const Key, Body: string): Boolean;
begin
  if Busy(Key) then
  begin
    FWaiting.AddOrSetValue(Key, Body);
    Exit(False);
  end;
  FBusy.Add(Key);
  Result := True;
end;

function TLiveSaves.Finish(const Key, NewKey: string; out Body: string): Boolean;
var
  Next: string;
begin
  Body := '';
  FBusy.Remove(Key);
  Next := NewKey;
  if Next = '' then
    Next := Key;
  Result := FWaiting.TryGetValue(Key, Body);
  if Result then
  begin
    FWaiting.Remove(Key);
    FBusy.Add(Next);
  end;
end;

function LiveSaveKey(const SessionId: string; ChatGen: Integer): string;
begin
  if SessionId <> '' then
    Result := SessionId
  else
    Result := '#new:' + IntToStr(ChatGen);
end;

end.
