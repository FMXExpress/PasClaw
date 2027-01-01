(*
  PasClaw.Agent.Suggest - a guess at the user's next message.

  When a turn ends, a client can show a grey guess of what the person will
  type next in the empty composer; Tab takes it. The gateway makes the
  guess (POST /v1/suggest) with one short call to the session's own
  provider and model, no tools run, and this unit holds everything about
  it that needs no provider:

    - what the model is shown. "recent": a short system prompt, the last
      assistant reply (tool lines stripped, the last SuggestReplyCap
      characters) and the user's last few prompts of the session -- not the
      whole session. "session": the history the turn just sent, with one
      more user message asking for the guess, so a provider's prompt cache
      serves the rest (the gateway adds the turn's own system prompt and
      tools);
    - the "auto" choice between the two (ChooseSuggestContext);
    - cleaning what the model answered into one short line;
    - the per-session record the gateway keeps in memory: how the last turn
      ended (cache reads, when), a generation a new turn bumps so a guess
      still being made for the old reply is dropped ("superseded"), and the
      counts /v1/stats reports.

  Nothing here is saved: the guess is never part of the session.
*)
unit PasClaw.Agent.Suggest;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}
{$IFDEF FPC}
  {$CODEPAGE UTF8}
  {$WARN IMPLICIT_STRING_CAST OFF}
  {$WARN IMPLICIT_STRING_CAST_LOSS OFF}
{$ENDIF}

interface

uses
  SysUtils, Classes, SyncObjs,
  PasClaw.Providers.Types;

const
  SuggestKind                    = 'suggestion';   { TChatOptions.Kind }
  SuggestDefaultHistory          = 10;
  SuggestDefaultMaxSessionTokens = 50000;
  SuggestReplyCap                = 3000;   { chars of the last reply, its end }
  SuggestPromptCap               = 300;    { chars of each earlier prompt }
  SuggestResultCap               = 160;    { chars of the cleaned guess }
  SuggestMaxOutputTokens         = 60;
  SuggestCacheFreshSeconds       = 300;    { "auto": the cache is still warm }

  { The first line of the message that asks for the guess: says what it is
    to a model, and to anyone reading a relay worker's files. }
  SuggestRequestMark = '[next-prompt suggestion request: not part of the conversation]';

  { Why there is no suggestion ("skipped"). }
  SuggestSkipDisabled     = 'disabled';
  SuggestSkipNoSession    = 'no session';
  SuggestSkipNotAssistant = 'last message not an assistant reply';
  SuggestSkipNothing      = 'model gave nothing';
  SuggestSkipTimeout      = 'timeout';
  SuggestSkipSuperseded   = 'superseded';

type
  TSuggestContext = (scRecent, scSession);

  { How a session's last turn ended, as the gateway saw it persist. }
  TSuggestTurn = record
    Known:     Boolean;
    CacheRead: Int64;       { cache read tokens the turn reported }
    EndedAt:   TDateTime;
    (* The system prompt the last turn started with, exactly as it went to
       the tool loop. A "session" guess sends this one rather than one
       composed again afterwards: the turn's own edits and commands change
       the working state composing reads, and a prompt that differs from
       the turn's own misses the provider's cache from its first byte.
       PromptKnown False (the gateway restarted since) = compose it. *)
    PromptKnown:  Boolean;
    SystemPrompt: string;
  end;

{ The instruction: the system prompt of a "recent" request, and the text of
  the last user message of a "session" one. }
function SuggestInstruction: string;

function SuggestContextName(C: TSuggestContext): string;

{ "auto", "recent" or "session", any case; '' is "auto". False for anything
  else. Mode is the lower-case name. }
function ParseSuggestContextMode(const S: string; out Mode: string): Boolean;

(* Which context to use. Mode "recent" is recent; "session" is session,
   except on the relay; "auto" is session only when the last turn read from
   the cache (CacheRead > 0), ended less than SuggestCacheFreshSeconds
   before NowT, the history is under MaxSessionTokens and the provider is
   not the relay -- recent otherwise. *)
function ChooseSuggestContext(const Mode: string; const Turn: TSuggestTurn;
  NowT: TDateTime; HistoryTokens, MaxSessionTokens: Int64;
  IsRelay: Boolean): TSuggestContext;

{ The history's size the way compaction measures it (chars/4 per message). }
function SuggestHistoryTokens(const Msgs: array of TMessage): Int64;

{ The last message is an assistant reply with text and no tool calls. }
function SuggestEligible(const Msgs: array of TMessage): Boolean;

{ S without the tool lines the gateway streams into a reply (a line that
  starts with the call or result glyph), blank runs folded. }
function StripToolLines(const S: string): string;

{ The last assistant reply, tool lines stripped, its last SuggestReplyCap
  characters. '' when the history does not end in one. }
function SuggestLastReply(const Msgs: array of TMessage): string;

{ The user's last N prompts, oldest first, each on one line and cut to
  SuggestPromptCap characters. Earlier suggestion requests are left out. }
function SuggestRecentPrompts(const Msgs: array of TMessage; N: Integer): TArray<string>;

{ The "recent" request: one user message with the recent prompts and the
  last reply. Its system prompt is SuggestInstruction. }
function BuildRecentSuggestMessages(const Msgs: array of TMessage;
  History: Integer): TMessageArray;

{ The "session" request: Msgs as they are, then the instruction as a last
  user message (SuggestRequestMark first). Msgs are not changed. }
function BuildSessionSuggestMessages(const Msgs: array of TMessage): TMessageArray;

(* What the model answered, as the guess: the first line, without
   surrounding quotes or a leading "User:" / "You:", at most
   SuggestResultCap characters. '' when nothing is left but punctuation. *)
function CleanSuggestion(const Raw: string): string;

{ ----- the gateway's in-memory record, per session (thread-safe) ----- }

{ A turn on SessionId was persisted: it read CacheRead tokens from the
  provider's cache. }
procedure SuggestNoteTurnEnded(const SessionId: string; CacheRead: Int64);
function  SuggestTurnInfo(const SessionId: string): TSuggestTurn;
{ A turn is starting on SessionId: every guess begun before now is
  superseded. }
procedure SuggestNoteTurnStarting(const SessionId: string);
{ The system prompt a turn on SessionId is starting with. }
procedure SuggestNoteTurnPrompt(const SessionId, SystemPrompt: string);
function  SuggestGeneration(const SessionId: string): Int64;

{ Counting for /v1/stats. Requested: a model call was made. Made: it gave a
  guess, which SessionId's feedback then answers for. }
procedure SuggestCountRequested(C: TSuggestContext);
procedure SuggestCountMade(const SessionId: string; C: TSuggestContext);
{ The client says whether the person took SessionId's last guess. False
  when there is none waiting for an answer (none made, or answered already). }
function  SuggestFeedback(const SessionId: string; Accepted: Boolean): Boolean;
(* {"requested","made","accepted","ignored","by_context":{"recent":{...},
   "session":{...}}} *)
function  SuggestStatsJSON: string;
procedure SuggestStatsReset;
{ Forget every session (tests). }
procedure SuggestResetState;

implementation

uses
  PasClaw.Utils,          { Utf8SafeTruncate / Utf8SafeTail }
  PasClaw.JSON,
  PasClaw.Agent.Compact;  { MessageTokens -- compaction's own measure }

const
  LF = #10;
  MaxTrackedSessions = 1000;
  {$IFDEF FPC}
  CallGlyph   = #$E2#$8F#$BA;    { U+23FA, PasClaw.Gateway.ToolView }
  ResultGlyph = #$E2#$8E#$BF;    { U+23BF }
  LDQuo = #$E2#$80#$9C; RDQuo = #$E2#$80#$9D;
  LSQuo = #$E2#$80#$98; RSQuo = #$E2#$80#$99;
  {$ELSE}
  CallGlyph   = #$23FA;
  ResultGlyph = #$23BF;
  LDQuo = #$201C; RDQuo = #$201D;
  LSQuo = #$2018; RSQuo = #$2019;
  {$ENDIF}

type
  TSuggestSessionRec = class
    Gen:        Int64;
    Turn:       TSuggestTurn;
    Pending:    Boolean;           { a guess made, no feedback yet }
    PendingCtx: TSuggestContext;
    Touched:    TDateTime;
  end;

  TSuggestCounts = record
    Requested, Made, Accepted, Ignored: Int64;
  end;

var
  GLock:     TCriticalSection = nil;
  GSessions: TStringList = nil;    { id -> TSuggestSessionRec }
  GCounts:   array[TSuggestContext] of TSuggestCounts;

function SuggestInstruction: string;
begin
  Result := 'Predict the user''s next message to the assistant. Reply with ' +
            'only that message, one line, under 100 characters, written as ' +
            'the user would write it (match their style from their earlier ' +
            'messages). Reply with nothing if you cannot tell. ' +
            'Never approve, confirm or authorise anything destructive or ' +
            'irreversible on the user''s behalf.';
end;

function SuggestContextName(C: TSuggestContext): string;
begin
  if C = scSession then Result := 'session' else Result := 'recent';
end;

function ParseSuggestContextMode(const S: string; out Mode: string): Boolean;
begin
  Mode := LowerCase(Trim(S));
  if Mode = '' then Mode := 'auto';
  Result := (Mode = 'auto') or (Mode = 'recent') or (Mode = 'session');
end;

function ChooseSuggestContext(const Mode: string; const Turn: TSuggestTurn;
  NowT: TDateTime; HistoryTokens, MaxSessionTokens: Int64;
  IsRelay: Boolean): TSuggestContext;
var
  AgeSec: Double;
begin
  Result := scRecent;
  { The relay's workers get only what is new and short: a whole session
    through it costs a worker a full prefill for a guess. }
  if IsRelay then Exit;
  if Mode = 'session' then Exit(scSession);
  if Mode <> 'auto' then Exit;
  if not Turn.Known or (Turn.CacheRead <= 0) then Exit;
  { without the turn's own prompt the request would not match its cache }
  if not Turn.PromptKnown then Exit;
  AgeSec := (NowT - Turn.EndedAt) * 86400.0;
  if (AgeSec < 0) or (AgeSec >= SuggestCacheFreshSeconds) then Exit;
  if HistoryTokens >= MaxSessionTokens then Exit;
  Result := scSession;
end;

function SuggestHistoryTokens(const Msgs: array of TMessage): Int64;
var
  i: Integer;
begin
  Result := 0;
  for i := 0 to High(Msgs) do
    Result := Result + MessageTokens(Msgs[i]);
end;

function StripToolLines(const S: string): string;
var
  L: TStringList;
  i: Integer;
  T, Line: string;
  Blank: Boolean;
begin
  Result := '';
  L := TStringList.Create;
  try
    L.Text := S;
    Blank := False;
    for i := 0 to L.Count - 1 do
    begin
      Line := L[i];
      T := TrimLeft(Line);
      if (Copy(T, 1, Length(CallGlyph)) = CallGlyph) or
         (Copy(T, 1, Length(ResultGlyph)) = ResultGlyph) then
        Continue;
      if Trim(Line) = '' then
      begin
        Blank := Result <> '';
        Continue;
      end;
      if Result <> '' then
      begin
        Result := Result + LF;
        if Blank then Result := Result + LF;
      end;
      Result := Result + TrimRight(Line);
      Blank := False;
    end;
  finally
    L.Free;
  end;
end;

function SuggestEligible(const Msgs: array of TMessage): Boolean;
var
  M: TMessage;
begin
  Result := False;
  if Length(Msgs) = 0 then Exit;
  M := Msgs[High(Msgs)];
  Result := (M.Role = mrAssistant) and (Length(M.ToolCalls) = 0) and
            (Trim(StripToolLines(M.Content)) <> '');
end;

function SuggestLastReply(const Msgs: array of TMessage): string;
begin
  Result := '';
  if not SuggestEligible(Msgs) then Exit;
  Result := Trim(Utf8SafeTail(Trim(StripToolLines(Msgs[High(Msgs)].Content)),
                              SuggestReplyCap));
end;

function OneLine(const S: string): string;
var
  i: Integer;
begin
  Result := S;
  for i := 1 to Length(Result) do
    if (Result[i] = #10) or (Result[i] = #13) or (Result[i] = #9) then
      Result[i] := ' ';
  Result := Trim(Result);
  while Pos('  ', Result) > 0 do
    Result := StringReplace(Result, '  ', ' ', [rfReplaceAll]);
end;

function SuggestRecentPrompts(const Msgs: array of TMessage; N: Integer): TArray<string>;
var
  i, Cnt: Integer;
  Picked: TStringList;
  T: string;
begin
  SetLength(Result, 0);
  if N <= 0 then Exit;
  Picked := TStringList.Create;
  try
    for i := High(Msgs) downto 0 do
    begin
      if Picked.Count >= N then Break;
      if Msgs[i].Role <> mrUser then Continue;
      T := Trim(Msgs[i].Content);
      if (T = '') or (Copy(T, 1, Length(SuggestRequestMark)) = SuggestRequestMark) then
        Continue;
      T := OneLine(T);
      if Length(T) > SuggestPromptCap then
        T := TrimRight(Utf8SafeTruncate(T, SuggestPromptCap)) + '...';
      Picked.Insert(0, T);
    end;
    Cnt := Picked.Count;
    SetLength(Result, Cnt);
    for i := 0 to Cnt - 1 do Result[i] := Picked[i];
  finally
    Picked.Free;
  end;
end;

function BuildRecentSuggestMessages(const Msgs: array of TMessage;
  History: Integer): TMessageArray;
var
  Prompts: TArray<string>;
  Text: string;
  i: Integer;
begin
  Prompts := SuggestRecentPrompts(Msgs, History);
  Text := SuggestRequestMark + LF + LF +
          'The user''s earlier messages in this conversation, oldest first:' + LF;
  if Length(Prompts) = 0 then
    Text := Text + '(none)' + LF
  else
    for i := 0 to High(Prompts) do
      Text := Text + '- ' + Prompts[i] + LF;
  Text := Text + LF + 'The assistant''s latest reply:' + LF + '"""' + LF +
          SuggestLastReply(Msgs) + LF + '"""' + LF + LF +
          'Write the user''s next message.';
  SetLength(Result, 1);
  Result[0] := MakeMessage(mrUser, Text);
end;

function BuildSessionSuggestMessages(const Msgs: array of TMessage): TMessageArray;
var
  i: Integer;
begin
  SetLength(Result, Length(Msgs) + 1);
  for i := 0 to High(Msgs) do Result[i] := Msgs[i];
  Result[High(Result)] := MakeMessage(mrUser,
    SuggestRequestMark + LF + LF + SuggestInstruction);
end;

function HasWordChar(const S: string): Boolean;
var
  i: Integer;
  C: Char;
begin
  Result := False;
  for i := 1 to Length(S) do
  begin
    C := S[i];
    if ((C >= 'a') and (C <= 'z')) or ((C >= 'A') and (C <= 'Z')) or
       ((C >= '0') and (C <= '9')) or (Ord(C) >= 128) then
      Exit(True);
  end;
end;

function StripPair(var S: string; const L, R: string): Boolean;
begin
  Result := (Length(S) >= Length(L) + Length(R)) and
            (Copy(S, 1, Length(L)) = L) and
            (Copy(S, Length(S) - Length(R) + 1, Length(R)) = R);
  if Result then
    S := Trim(Copy(S, Length(L) + 1, Length(S) - Length(L) - Length(R)));
end;

function StripLabel(var S: string; const L: string): Boolean;
begin
  Result := SameText(Copy(S, 1, Length(L)), L);
  if Result then S := Trim(Copy(S, Length(L) + 1, MaxInt));
end;

function CleanSuggestion(const Raw: string): string;
var
  S: string;
  P: Integer;
  Changed: Boolean;
begin
  S := Trim(Raw);
  P := Pos(#10, S);
  if P > 0 then S := Copy(S, 1, P - 1);
  S := Trim(S);
  repeat
    Changed := StripLabel(S, 'User:') or StripLabel(S, 'You:') or
               StripPair(S, '"', '"') or StripPair(S, '''', '''') or
               StripPair(S, '`', '`') or StripPair(S, LDQuo, RDQuo) or
               StripPair(S, LSQuo, RSQuo);
  until not Changed;
  if Length(S) > SuggestResultCap then
    S := TrimRight(Utf8SafeTruncate(S, SuggestResultCap));
  if not HasWordChar(S) then S := '';
  Result := S;
end;

{ ----- per-session record ----- }

procedure EnsureState;
begin
  { created in initialization; kept for a unit used before it ran }
  if GLock = nil then GLock := TCriticalSection.Create;
  if GSessions = nil then
  begin
    GSessions := TStringList.Create;
    GSessions.Sorted := True;
    GSessions.CaseSensitive := True;
    GSessions.OwnsObjects := True;
  end;
end;

{ Under GLock. Nil when SessionId is '' (and not Create). }
function RecLocked(const SessionId: string; Create: Boolean): TSuggestSessionRec;
var
  Idx, i, Oldest: Integer;
begin
  Result := nil;
  if SessionId = '' then Exit;
  if GSessions.Find(SessionId, Idx) then
    Result := TSuggestSessionRec(GSessions.Objects[Idx])
  else if Create then
  begin
    { bounded: the session touched longest ago goes first }
    if GSessions.Count >= MaxTrackedSessions then
    begin
      Oldest := 0;
      for i := 1 to GSessions.Count - 1 do
        if TSuggestSessionRec(GSessions.Objects[i]).Touched <
           TSuggestSessionRec(GSessions.Objects[Oldest]).Touched then
          Oldest := i;
      GSessions.Delete(Oldest);
    end;
    Result := TSuggestSessionRec.Create;
    GSessions.AddObject(SessionId, Result);
  end;
  if Result <> nil then Result.Touched := Now;
end;

procedure SuggestNoteTurnEnded(const SessionId: string; CacheRead: Int64);
var
  R: TSuggestSessionRec;
begin
  if SessionId = '' then Exit;
  GLock.Acquire;
  try
    R := RecLocked(SessionId, True);
    R.Turn.Known := True;
    R.Turn.CacheRead := CacheRead;
    R.Turn.EndedAt := Now;
  finally
    GLock.Release;
  end;
end;

function SuggestTurnInfo(const SessionId: string): TSuggestTurn;
var
  R: TSuggestSessionRec;
begin
  Result := Default(TSuggestTurn);
  GLock.Acquire;
  try
    R := RecLocked(SessionId, False);
    if R <> nil then Result := R.Turn;
  finally
    GLock.Release;
  end;
end;

procedure SuggestNoteTurnStarting(const SessionId: string);
var
  R: TSuggestSessionRec;
begin
  if SessionId = '' then Exit;
  GLock.Acquire;
  try
    R := RecLocked(SessionId, True);
    Inc(R.Gen);
    { a guess left unanswered when the person sent something else was
      not taken }
    if R.Pending then
    begin
      R.Pending := False;
      Inc(GCounts[R.PendingCtx].Ignored);
    end;
  finally
    GLock.Release;
  end;
end;

procedure SuggestNoteTurnPrompt(const SessionId, SystemPrompt: string);
var
  R: TSuggestSessionRec;
begin
  if SessionId = '' then Exit;
  GLock.Acquire;
  try
    R := RecLocked(SessionId, True);
    R.Turn.PromptKnown := True;
    R.Turn.SystemPrompt := SystemPrompt;
  finally
    GLock.Release;
  end;
end;

function SuggestGeneration(const SessionId: string): Int64;
var
  R: TSuggestSessionRec;
begin
  Result := 0;
  GLock.Acquire;
  try
    R := RecLocked(SessionId, False);
    if R <> nil then Result := R.Gen;
  finally
    GLock.Release;
  end;
end;

procedure SuggestCountRequested(C: TSuggestContext);
begin
  GLock.Acquire;
  try
    Inc(GCounts[C].Requested);
  finally
    GLock.Release;
  end;
end;

procedure SuggestCountMade(const SessionId: string; C: TSuggestContext);
var
  R: TSuggestSessionRec;
begin
  GLock.Acquire;
  try
    Inc(GCounts[C].Made);
    R := RecLocked(SessionId, True);
    if R <> nil then
    begin
      { an earlier guess nobody answered for was not taken }
      if R.Pending then Inc(GCounts[R.PendingCtx].Ignored);
      R.Pending := True;
      R.PendingCtx := C;
    end;
  finally
    GLock.Release;
  end;
end;

function SuggestFeedback(const SessionId: string; Accepted: Boolean): Boolean;
var
  R: TSuggestSessionRec;
begin
  Result := False;
  GLock.Acquire;
  try
    R := RecLocked(SessionId, False);
    if (R = nil) or not R.Pending then Exit;
    R.Pending := False;
    if Accepted then Inc(GCounts[R.PendingCtx].Accepted)
    else Inc(GCounts[R.PendingCtx].Ignored);
    Result := True;
  finally
    GLock.Release;
  end;
end;

function SuggestStatsJSON: string;
var
  Root, By, One: TJsonObject;
  C: TSuggestContext;
  Tot: TSuggestCounts;
begin
  Tot := Default(TSuggestCounts);
  Root := TJsonObject.Create;
  try
    By := TJsonObject.Create;
    GLock.Acquire;
    try
      for C := Low(TSuggestContext) to High(TSuggestContext) do
      begin
        One := TJsonObject.Create;
        One.PutInt('requested', GCounts[C].Requested);
        One.PutInt('made',      GCounts[C].Made);
        One.PutInt('accepted',  GCounts[C].Accepted);
        One.PutInt('ignored',   GCounts[C].Ignored);
        By.PutObject(SuggestContextName(C), One);
        Inc(Tot.Requested, GCounts[C].Requested);
        Inc(Tot.Made,      GCounts[C].Made);
        Inc(Tot.Accepted,  GCounts[C].Accepted);
        Inc(Tot.Ignored,   GCounts[C].Ignored);
      end;
    finally
      GLock.Release;
    end;
    Root.PutInt('requested', Tot.Requested);
    Root.PutInt('made',      Tot.Made);
    Root.PutInt('accepted',  Tot.Accepted);
    Root.PutInt('ignored',   Tot.Ignored);
    Root.PutObject('by_context', By);
    Result := Root.ToJSON;
  finally
    Root.Free;
  end;
end;

procedure SuggestStatsReset;
var
  C: TSuggestContext;
begin
  GLock.Acquire;
  try
    for C := Low(TSuggestContext) to High(TSuggestContext) do
      GCounts[C] := Default(TSuggestCounts);
  finally
    GLock.Release;
  end;
end;

procedure SuggestResetState;
begin
  GLock.Acquire;
  try
    GSessions.Clear;
  finally
    GLock.Release;
  end;
  SuggestStatsReset;
end;

initialization
  EnsureState;
finalization
  FreeAndNil(GSessions);
  FreeAndNil(GLock);
end.
