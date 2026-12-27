(*
  PasClaw.Client.Asks - the questions a tool call puts to the person
  before it runs ("ask before"), as a client draws them: Allow once /
  Allow for this chat / Deny.

  Two ways a question reaches a client, the web UI's two (webui.html):

    a turn's    the client sends its chat request with
                `X-PasClaw-Asks: inline` (AskInlineHeader), and the
                gateway puts the question in that turn's own stream as an
                SSE comment, `: pasclaw-ask {...}`; once it is decided,
                `: pasclaw-ask-resolved {"id":..,"answer":..}` follows
                (askCardHTML, renderRunAsks, answerAsk).
    a job's     an execute_code script sent to the background has no turn
                to ask through: the question goes on the event feed
                (/v1/desktop/events) as `permission_request` with the
                job's handle in ask.job, and `permission_resolved` takes
                it back; GET /v1/permissions lists what is pending, which
                is how a client that was away catches up (jobAskAdd,
                jobAskGone, jobAskSync).

  Either is answered with POST /v1/permissions/<id> {"answer": allow |
  session | deny}. A 404 there means it was already answered elsewhere,
  or it timed out: the stream (a turn's) or the feed (a job's) says which.

  TAskBoard keeps them all and what became of each: waiting, being
  answered, decided (and whether here or elsewhere), unanswered in time,
  taken back because the turn stopped. The host (Studio) draws its cards
  from it and sends the HTTP; nothing here draws or connects, so it is
  tested under Free Pascal (make test-client-asks) and the gateway round
  trip by test-client-asks-e2e.
*)
unit PasClaw.Client.Asks;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

uses
  SysUtils, Classes;

const
  { the chat request's header that asks for the questions in the stream }
  AskInlineHeader = 'X-PasClaw-Asks';
  AskInlineValue = 'inline';
  { how long a card's resource is shown before it is cut, as the web's }
  AskResourceMax = 160;

type
  TAskState = (
    akPending,     { waiting for an answer }
    akSending,     { an answer is on its way from here }
    akAnswered,    { decided: Answer says how; ByUs whether from here }
    akNobody,      { nobody answered in time: not allowed }
    akWithdrawn,   { the turn stopped or ended first: taken back }
    akGone);       { our answer came too late (404); what happened is not known yet }

  TAskChoice = (acAllow, acSession, acDeny);

  TAskItem = record
    Id, Session, Job, Tool, Resource, Args, Reason, Action: string;
    Run: string;       { the turn's key the host gave it; '' for a job's }
    State: TAskState;
    Answer: string;    { allow | session | deny | nobody, once decided }
    ByUs: Boolean;     { decided by an answer sent from this client }
    Note: string;      { why an answer did not go, under the buttons }
    Seq: Integer;      { when it came, in the board's order }
  end;
  TAskItems = array of TAskItem;

  (* A card's words. From is the job's line ("A script running in the
     background..."), '' for a turn's question; Lines the workflow's
     steps or the exact action, shown as code; Outcome is '' while the
     card can be answered, else what was decided, and the buttons go. *)
  TAskCardText = record
    From: string;
    Title: string;
    Why: string;
    Lines: string;
    Footer: string;
    Buttons: array[TAskChoice] of string;
    Outcome: string;
    Note: string;
    Workflow: Boolean;
  end;

  (* One event off the feed, as far as questions go. *)
  TAskFeedKind = (afNone, afRequest, afResolved);

  TAskBoard = class
  private
    FItems: TAskItems;
    FVersion: Integer;
    FSeq: Integer;
    FGone: TStringList;   { ids resolved lately: a resync does not bring them back }
    procedure Changed;
    procedure Remove(Index: Integer);
    procedure NoteGone(const Id: string);
    function Add(const A: TAskItem): Boolean;
  public
    constructor Create;
    destructor Destroy; override;
    function Count: Integer;
    function Item(Index: Integer): TAskItem;
    function IndexOf(const Id: string): Integer;
    function Find(const Id: string; out A: TAskItem): Boolean;
    { Bumped on every change: a host redraws when it moves. }
    property Version: Integer read FVersion;

    { ---- a turn's, from its stream ---- }
    (* A `: pasclaw-ask` payload of the turn Run. False when it is not one
       (no id) or already here. *)
    function AddTurnAsk(const Run, JSON: string): Boolean;
    (* A `: pasclaw-ask-resolved` payload: the card shows what was decided. *)
    procedure TurnResolved(const JSON: string);
    (* The turn's stream has ended (Stopped: the person stopped it): a
       question still open was taken back by the gateway, and its card
       says so instead of offering buttons nobody waits on. *)
    procedure TurnEnded(const Run: string; Stopped: Boolean);
    { A new turn of Run: the last one's cards go. }
    procedure ClearRun(const Run: string);
    function TurnAsks(const Run: string): TAskItems;
    { Run's questions still waiting for an answer }
    function OpenCount(const Run: string): Integer;

    { ---- a background job's, from the event feed ---- }
    (* A permission_request's ask; only one in a job's name is taken (a
       turn's comes in its stream). False when it is not one or is here. *)
    function AddJobAsk(const JSON: string): Boolean;
    (* permission_resolved: a job's question goes; a turn's shows what was
       decided, which may have been elsewhere. *)
    procedure FeedResolved(const Id, Answer: string);
    (* Catching up (on connecting, and again after a drop): the stamp is
       taken as GET /v1/permissions goes out, and its answer is handed to
       Resync with it. A job's question that is not pending any more goes,
       one that is pending and not here comes -- except what the feed said
       since the stamp: a question that came after the list was made is
       kept, one resolved since is not brought back. False when the body is
       not the list. *)
    function ResyncStamp: Integer;
    function Resync(const PendingJSON: string; Stamp: Integer): Boolean;
    function JobAsks(const Job: string = ''): TAskItems;

    { ---- an answer from here ---- }
    (* The person pressed a button: False when the question can no longer
       be answered (already decided, being answered, or gone). *)
    function BeginAnswer(const Id: string): Boolean;
    (* What POST /v1/permissions/<id> said: Status the HTTP status (0 when
       it never got there), Err why. A job's question goes once the gateway
       has it, or no longer waits (404), as the web's; on a failure to send,
       either kind can be answered again, with the reason under it. *)
    procedure AnswerDone(const Id: string; C: TAskChoice; Status: Integer;
      const Err: string);
  end;

function AskChoiceWire(C: TAskChoice): string;
{ POST /v1/permissions/<id>, the id made safe for a path }
function AskAnswerPath(const Id: string): string;
function AskAnswerBody(C: TAskChoice): string;
{ Does this request get X-PasClaw-Asks: inline? A streamed chat turn. }
function AskWantsInline(const Method, Endpoint: string): Boolean;

function ParseAsk(const JSON: string; out A: TAskItem): Boolean;

(* The question comments in a piece of a chat stream: the JSON of each
   `: pasclaw-ask` into Asks, of each `: pasclaw-ask-resolved` into
   Resolved. Pending carries an incomplete line to the next piece. *)
procedure AskScanChunk(var Pending: string; const Chunk: string;
  Asks, Resolved: TStrings);

(* One feed event: a question (AskJSON the ask) or its resolution (Id,
   Answer). afNone for anything else. *)
function AskFeedFrame(const Raw: string; out AskJSON, Id, Answer: string): TAskFeedKind;

{ "Allowed once", "Denied", ... -- '' while it can be answered }
function AskOutcomeText(const A: TAskItem): string;
(* The card's words, the web's askCardHTML (and jobAskCard's line);
   ChatTitle names the chat a job's question came from, '' when not known. *)
function AskCardText(const A: TAskItem; const ChatTitle: string): TAskCardText;
{ Can the card's buttons be pressed? }
function AskAnswerable(const A: TAskItem): Boolean;

implementation

uses
  PasClaw.JSON;

function AskChoiceWire(C: TAskChoice): string;
begin
  case C of
    acAllow: Result := 'allow';
    acSession: Result := 'session';
  else
    Result := 'deny';
  end;
end;

function AskAnswerPath(const Id: string): string;
const
  Hex = '0123456789ABCDEF';
var
  I: Integer;
  B: Byte;
  U: UTF8String;
begin
  Result := '/v1/permissions/';
  U := UTF8String(Id);
  for I := 1 to Length(U) do
  begin
    B := Ord(U[I]);
    if CharInSet(Char(B), ['A'..'Z', 'a'..'z', '0'..'9', '-', '_', '.', '~']) then
      Result := Result + Char(B)
    else
      Result := Result + '%' + Hex[(B shr 4) + 1] + Hex[(B and 15) + 1];
  end;
end;

function AskAnswerBody(C: TAskChoice): string;
begin
  Result := '{"answer":"' + AskChoiceWire(C) + '"}';
end;

function AskWantsInline(const Method, Endpoint: string): Boolean;
var
  P: string;
  Q: Integer;
begin
  P := Endpoint;
  Q := Pos('?', P);
  if Q > 0 then
    P := Copy(P, 1, Q - 1);
  Result := SameText(Method, 'POST') and (P = '/v1/chat/completions');
end;

function ParseAsk(const JSON: string; out A: TAskItem): Boolean;
var
  O: TJsonObject;
begin
  A := Default(TAskItem);
  Result := False;
  O := JsonTryParse(JSON);
  if O = nil then
    Exit;
  try
    A.Id := O.GetStr('id', '');
    if A.Id = '' then
      Exit;
    A.Session := O.GetStr('session', '');
    A.Job := O.GetStr('job', '');
    A.Tool := O.GetStr('tool', '');
    A.Resource := O.GetStr('resource', '');
    A.Args := O.GetStr('args', '');
    A.Reason := O.GetStr('reason', '');
    A.Action := O.GetStr('action', '');
    { a question shown again (a resync, a reload) that was decided }
    A.Answer := O.GetStr('answer', '');
    if A.Answer = 'nobody' then
      A.State := akNobody
    else if A.Answer <> '' then
      A.State := akAnswered
    else
      A.State := akPending;
    Result := True;
  finally
    O.Free;
  end;
end;

procedure AskScanChunk(var Pending: string; const Chunk: string;
  Asks, Resolved: TStrings);
var
  Buf, Line, Body: string;
  P: Integer;
begin
  Buf := StringReplace(Pending + Chunk, #13, #10, [rfReplaceAll]);
  while True do
  begin
    P := Pos(#10, Buf);
    if P = 0 then
      Break;
    Line := Copy(Buf, 1, P - 1);
    Delete(Buf, 1, P);
    if (Line = '') or (Line[1] <> ':') then
      Continue;
    Body := Trim(Copy(Line, 2, MaxInt));
    if Copy(Body, 1, 21) = 'pasclaw-ask-resolved ' then
    begin
      if Resolved <> nil then
        Resolved.Add(Trim(Copy(Body, 22, MaxInt)));
    end
    else if Copy(Body, 1, 12) = 'pasclaw-ask ' then
    begin
      if Asks <> nil then
        Asks.Add(Trim(Copy(Body, 13, MaxInt)));
    end;
  end;
  { an incomplete line waits for the rest; a runaway one is not a comment
    (an ask carries up to 64000 bytes of arguments, escaped) }
  if Length(Buf) > 262144 then
    Buf := '';
  Pending := Buf;
end;

function AskFeedFrame(const Raw: string; out AskJSON, Id, Answer: string): TAskFeedKind;
var
  O, Ask: TJsonObject;
  T: string;
begin
  Result := afNone;
  AskJSON := '';
  Id := '';
  Answer := '';
  O := JsonTryParse(Raw);
  if O = nil then
    Exit;
  try
    T := O.GetStr('type', '');
    if T = 'permission_request' then
    begin
      Ask := O.ChildObject('ask');
      if Ask = nil then
        Exit;
      AskJSON := Ask.ToJSON;
      Id := Ask.GetStr('id', '');
      if Id <> '' then
        Result := afRequest;
    end
    else if T = 'permission_resolved' then
    begin
      Id := O.GetStr('id', '');
      Answer := O.GetStr('answer', '');
      if Id <> '' then
        Result := afResolved;
    end;
  finally
    O.Free;
  end;
end;

function AskOutcomeText(const A: TAskItem): string;
begin
  case A.State of
    akAnswered:
      begin
        if A.Answer = 'allow' then
          Result := 'Allowed once'
        else if A.Answer = 'session' then
          Result := 'Allowed for this chat'
        else if A.Answer = 'deny' then
          Result := 'Denied'
        else
          Result := A.Answer;
        if not A.ByUs then
          Result := Result + ' (answered elsewhere)';
      end;
    akNobody:
      Result := 'No answer - not allowed';
    akWithdrawn:
      Result := 'Not answered: the turn stopped first, so the tool did not run';
    akGone:
      Result := 'Already answered elsewhere, or it timed out';
  else
    Result := '';
  end;
end;

function AskAnswerable(const A: TAskItem): Boolean;
begin
  Result := A.State = akPending;
end;

(* JSON as JSON.stringify writes it, with no space between its tokens:
   one parser puts "{ "a" : 1 }" where the other puts {"a":1}. *)
function CompactJSON(const S: string): string;
var
  I: Integer;
  InStr, Esc: Boolean;
  C: Char;
begin
  Result := '';
  InStr := False;
  Esc := False;
  for I := 1 to Length(S) do
  begin
    C := S[I];
    if InStr then
    begin
      Result := Result + C;
      if Esc then
        Esc := False
      else if C = '\' then
        Esc := True
      else if C = '"' then
        InStr := False;
    end
    else if C = '"' then
    begin
      InStr := True;
      Result := Result + C;
    end
    else if not CharInSet(C, [' ', #9, #10, #13]) then
      Result := Result + C;
  end;
end;

function Cut(const S: string; Max: Integer): string;
begin
  if Length(S) > Max then
    Result := Copy(S, 1, Max - 3) + '...'
  else
    Result := S;
end;

function AskCardText(const A: TAskItem; const ChatTitle: string): TAskCardText;
var
  Spec, Node: TJsonObject;
  Nodes, Inputs: TJsonArray;
  I: Integer;
  Names, Line, Name: string;
begin
  Result := Default(TAskCardText);
  if A.Job <> '' then
  begin
    Result.From := 'A script running in the background (job ' + A.Job;
    if ChatTitle <> '' then
      Result.From := Result.From + ', from ' + ChatTitle;
    Result.From := Result.From + ') wants to use a tool. No answer means no.';
  end;
  Spec := nil;
  if A.Tool = 'workflow_save' then
  begin
    Spec := JsonTryParse(A.Args);
    if (Spec <> nil) and (Spec.ChildArray('nodes') = nil) then
      FreeAndNil(Spec);
  end;
  try
    Result.Workflow := Spec <> nil;
    if Spec <> nil then
    begin
      (* A workflow save lists every step the workflow would run, from
         the spec in the call's arguments. *)
      Name := Spec.GetStr('name', '');
      if Name = '' then
        Name := A.Resource;
      Result.Title := 'Save the workflow ' + Name + ' as a tool?';
      Result.Why := Spec.GetStr('description', '');
      Inputs := Spec.ChildArray('inputs');
      Names := '';
      if Inputs <> nil then
        for I := 0 to Inputs.Count - 1 do
          if (Inputs.ItemObject(I) <> nil) and
            (Inputs.ItemObject(I).GetStr('name', '') <> '') then
          begin
            if Names <> '' then
              Names := Names + ', ';
            Names := Names + Inputs.ItemObject(I).GetStr('name', '');
          end;
      if Names <> '' then
      begin
        if Result.Why <> '' then
          Result.Why := Result.Why + sLineBreak;
        Result.Why := Result.Why + 'Inputs: ' + Names;
      end;
      Nodes := Spec.ChildArray('nodes');
      for I := 0 to Nodes.Count - 1 do
      begin
        Node := Nodes.ItemObject(I);
        if Node = nil then
          Continue;
        Line := IntToStr(I + 1) + '. ' + Node.GetStr('id', '') + ' - ' +
          Node.GetStr('tool', '') + ' ' + CompactJSON(Node.GetRaw('args', '{}'));
        if Result.Lines <> '' then
          Result.Lines := Result.Lines + sLineBreak;
        Result.Lines := Result.Lines + Line;
      end;
      Result.Footer := 'Once saved it runs, and agents can call it as wf_' +
        A.Resource + '.';
      Result.Buttons[acAllow] := 'Save';
      Result.Buttons[acSession] := 'Save, and don''t ask again for it in this chat';
      Result.Buttons[acDeny] := 'Don''t save';
    end
    else
    begin
      Result.Title := 'Allow ' + A.Tool;
      if A.Resource <> '' then
        Result.Title := Result.Title + ' on ' + Cut(A.Resource, AskResourceMax);
      Result.Title := Result.Title + '?';
      Result.Why := A.Reason;
      { the exact action: the tool and every argument it was called with
        (an older gateway sends only the arguments) }
      if A.Action <> '' then
        Result.Lines := A.Action
      else
        Result.Lines := A.Tool + sLineBreak + '  ' + A.Args;
      Result.Buttons[acAllow] := 'Allow once';
      Result.Buttons[acSession] := 'Allow for this chat';
      Result.Buttons[acDeny] := 'Deny';
    end;
  finally
    Spec.Free;
  end;
  Result.Outcome := AskOutcomeText(A);
  Result.Note := A.Note;
end;

{ ---- TAskBoard ---- }

constructor TAskBoard.Create;
begin
  inherited Create;
  FGone := TStringList.Create;
end;

destructor TAskBoard.Destroy;
begin
  FGone.Free;
  inherited Destroy;
end;

procedure TAskBoard.Changed;
begin
  Inc(FVersion);
end;

function TAskBoard.Count: Integer;
begin
  Result := Length(FItems);
end;

function TAskBoard.Item(Index: Integer): TAskItem;
begin
  Result := FItems[Index];
end;

function TAskBoard.IndexOf(const Id: string): Integer;
var
  I: Integer;
begin
  for I := 0 to High(FItems) do
    if FItems[I].Id = Id then
      Exit(I);
  Result := -1;
end;

function TAskBoard.Find(const Id: string; out A: TAskItem): Boolean;
var
  I: Integer;
begin
  I := IndexOf(Id);
  Result := I >= 0;
  if Result then
    A := FItems[I]
  else
    A := Default(TAskItem);
end;

procedure TAskBoard.Remove(Index: Integer);
var
  I: Integer;
begin
  for I := Index to High(FItems) - 1 do
    FItems[I] := FItems[I + 1];
  SetLength(FItems, Length(FItems) - 1);
  Changed;
end;

procedure TAskBoard.NoteGone(const Id: string);
begin
  if FGone.IndexOf(Id) >= 0 then
    Exit;
  FGone.Add(Id);
  while FGone.Count > 256 do
    FGone.Delete(0);
end;

function TAskBoard.Add(const A: TAskItem): Boolean;
var
  N: Integer;
begin
  Result := (A.Id <> '') and (IndexOf(A.Id) < 0);
  if not Result then
    Exit;
  N := Length(FItems);
  SetLength(FItems, N + 1);
  FItems[N] := A;
  Inc(FSeq);
  FItems[N].Seq := FSeq;
  Changed;
end;

function TAskBoard.AddTurnAsk(const Run, JSON: string): Boolean;
var
  A: TAskItem;
begin
  Result := ParseAsk(JSON, A);
  if not Result then
    Exit;
  A.Run := Run;
  { a turn's question is answered in its card, whatever the ask says of a job }
  Result := Add(A);
end;

procedure TAskBoard.TurnResolved(const JSON: string);
var
  O: TJsonObject;
  Id, Answer: string;
begin
  O := JsonTryParse(JSON);
  if O = nil then
    Exit;
  try
    Id := O.GetStr('id', '');
    Answer := O.GetStr('answer', '');
  finally
    O.Free;
  end;
  if Id <> '' then
    FeedResolved(Id, Answer);
end;

procedure TAskBoard.TurnEnded(const Run: string; Stopped: Boolean);
var
  I: Integer;
begin
  for I := 0 to High(FItems) do
    if (FItems[I].Job = '') and (FItems[I].Run = Run) and
      (FItems[I].State in [akPending, akSending, akGone]) then
    begin
      FItems[I].State := akWithdrawn;
      FItems[I].Note := '';
      Changed;
    end;
end;

procedure TAskBoard.ClearRun(const Run: string);
var
  I: Integer;
begin
  for I := High(FItems) downto 0 do
    if (FItems[I].Job = '') and (FItems[I].Run = Run) then
      Remove(I);
end;

function TAskBoard.TurnAsks(const Run: string): TAskItems;
var
  I, N: Integer;
begin
  Result := nil;
  N := 0;
  for I := 0 to High(FItems) do
    if (FItems[I].Job = '') and (FItems[I].Run = Run) then
    begin
      SetLength(Result, N + 1);
      Result[N] := FItems[I];
      Inc(N);
    end;
end;

function TAskBoard.OpenCount(const Run: string): Integer;
var
  I: Integer;
begin
  Result := 0;
  for I := 0 to High(FItems) do
    if (FItems[I].Job = '') and (FItems[I].Run = Run) and
      (FItems[I].State in [akPending, akSending]) then
      Inc(Result);
end;

function TAskBoard.AddJobAsk(const JSON: string): Boolean;
var
  A: TAskItem;
begin
  Result := ParseAsk(JSON, A) and (A.Job <> '') and (FGone.IndexOf(A.Id) < 0);
  if Result then
  begin
    A.Run := '';
    A.State := akPending;
    Result := Add(A);
  end;
end;

procedure TAskBoard.FeedResolved(const Id, Answer: string);
var
  I: Integer;
begin
  NoteGone(Id);
  I := IndexOf(Id);
  if I < 0 then
    Exit;
  if FItems[I].Job <> '' then
  begin
    Remove(I);
    Exit;
  end;
  { a turn's: what was decided, here or elsewhere; a card that already
    shows our answer keeps it }
  if (FItems[I].State = akAnswered) and (FItems[I].Answer = Answer) then
    Exit;
  if Answer = 'nobody' then
  begin
    { a stopped turn's question goes as nobody's: it says it was taken back }
    if FItems[I].State <> akWithdrawn then
      FItems[I].State := akNobody;
  end
  else
  begin
    FItems[I].ByUs := (FItems[I].State = akSending) or
      ((FItems[I].State = akAnswered) and FItems[I].ByUs);
    FItems[I].State := akAnswered;
  end;
  FItems[I].Answer := Answer;
  FItems[I].Note := '';
  Changed;
end;

function TAskBoard.ResyncStamp: Integer;
begin
  Result := FSeq;
end;

function TAskBoard.Resync(const PendingJSON: string; Stamp: Integer): Boolean;
var
  O, Obj: TJsonObject;
  Arr: TJsonArray;
  Live: TStringList;
  I: Integer;
  A: TAskItem;
begin
  Result := False;
  O := JsonTryParse(PendingJSON);
  if O = nil then
    Exit;
  Live := TStringList.Create;
  try
    Arr := O.ChildArray('pending');
    if Arr = nil then
      Exit;
    Result := True;
    for I := 0 to Arr.Count - 1 do
    begin
      Obj := Arr.ItemObject(I);
      if (Obj = nil) or not ParseAsk(Obj.ToJSON, A) or (A.Job = '') then
        Continue;
      Live.Add(A.Id);
      (* resolved since the list was made: it is not pending any more *)
      if FGone.IndexOf(A.Id) >= 0 then
        Continue;
      A.State := akPending;
      Add(A);
    end;
    for I := High(FItems) downto 0 do
      if (FItems[I].Job <> '') and (Live.IndexOf(FItems[I].Id) < 0) and
        (FItems[I].Seq <= Stamp) then
        Remove(I);
  finally
    Live.Free;
    O.Free;
  end;
end;

function TAskBoard.JobAsks(const Job: string): TAskItems;
var
  I, N: Integer;
begin
  Result := nil;
  N := 0;
  for I := 0 to High(FItems) do
    if (FItems[I].Job <> '') and ((Job = '') or (FItems[I].Job = Job)) then
    begin
      SetLength(Result, N + 1);
      Result[N] := FItems[I];
      Inc(N);
    end;
end;

function TAskBoard.BeginAnswer(const Id: string): Boolean;
var
  I: Integer;
begin
  I := IndexOf(Id);
  Result := (I >= 0) and (FItems[I].State = akPending);
  if Result then
  begin
    FItems[I].State := akSending;
    FItems[I].Note := '';
    Changed;
  end;
end;

procedure TAskBoard.AnswerDone(const Id: string; C: TAskChoice; Status: Integer;
  const Err: string);
var
  I: Integer;
begin
  I := IndexOf(Id);
  if I < 0 then
    Exit;
  if (Status >= 200) and (Status < 300) then
  begin
    if FItems[I].Job <> '' then
    begin
      NoteGone(Id);
      Remove(I);
      Exit;
    end;
    { the stream may have said it first }
    if FItems[I].State in [akSending, akPending, akGone] then
    begin
      FItems[I].State := akAnswered;
      FItems[I].Answer := AskChoiceWire(C);
      FItems[I].ByUs := True;
      FItems[I].Note := '';
      Changed;
    end;
  end
  else if Status = 404 then
  begin
    { answered elsewhere, or it timed out: the stream or the feed says which }
    if FItems[I].Job <> '' then
    begin
      NoteGone(Id);
      Remove(I);
      Exit;
    end;
    if FItems[I].State = akSending then
    begin
      FItems[I].State := akGone;
      Changed;
    end;
  end
  else if FItems[I].State = akSending then
  begin
    FItems[I].State := akPending;
    if Err <> '' then
      FItems[I].Note := 'The answer was not sent: ' + Err
    else
      FItems[I].Note := 'The answer was not sent: the gateway answered ' +
        IntToStr(Status) + '.';
    Changed;
  end;
end;

end.
