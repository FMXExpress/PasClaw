unit PasClaw.Relay.FileWorker;

(* The file side of `pasclaw relay --dir DIR`: an outside agent, or a person,
   answers the gateway's inference requests by reading and writing files, so
   PasClaw can run its tools with no API key at all.

   For each request the worker numbers it N (one more than the highest
   req-N.json already in DIR) and writes:

     req-N.json       the request envelope exactly as the gateway sent it
     req-N.delta.md   what is new since the previous request: the new
                      messages (tool results cut to FileWorkerDeltaCap
                      characters, with their full length), and the tool
                      names the request offers
     LATEST           the number N

   Then it waits for an answer under one of two final names:

     resp-N.json      the respond envelope (content and/or tool_calls)
     resp-N.txt       the marker format (@@@content, @@@call, @@@arg, ...)

   Writers must put the file in place in one step: write resp-N.json.tmp (or
   any name the worker does not look at) and rename it. The worker reads only
   the two final names, so it never sees half a file.

   A response that does not pass validation is renamed to
   resp-N.<ext>.rejected and resp-N.error.txt says what is wrong; the worker
   keeps waiting for a fixed resp-N file. An accepted response removes any
   resp-N.error.txt and stays in DIR as the record.

   ParseFileResponse and BuildRelayDelta are pure (no file system) so the
   unit tests can drive them; TRelayFileWorker does the files. *)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

uses
  SysUtils, Classes;

const
  FileWorkerDeltaCap = 12000;   { characters of one message body in the delta }

(* Validate an answer and turn it into the JSON body for
   POST /v1/relay/respond/<id>. IsJSON picks the format (resp-N.json versus
   resp-N.txt). ToolNames are the tools the request offers: a call to any
   other name is refused, as is any call when the request offers none.
   CallIdPrefix makes the ids of calls that do not carry one ("<prefix>_0",
   "<prefix>_1", ...). False with ErrMsg saying what is wrong (with a line
   number for the marker format). *)
function ParseFileResponse(const Text: string; IsJSON: Boolean;
  ToolNames: TStrings; const CallIdPrefix: string;
  out BodyJSON, ErrMsg: string): Boolean;

(* The req-N.delta.md text for request N. PrevMessages holds the JSON of each
   message of the previous request (empty for the first); when the new
   request's messages start with exactly those, only the rest is shown,
   otherwise (the first request, or a history that compaction rewrote) all of
   them are. PrevMessages is replaced with this request's messages. *)
function BuildRelayDelta(const EnvelopeJSON: string; N: Integer;
  PrevMessages: TStrings): string;

(* The envelope is a next-prompt suggestion: "kind":"suggestion" in its
   options (POST /v1/suggest; docs/providers-relay.md). *)
function IsSuggestionEnvelope(const EnvelopeJSON: string): Boolean;

const
  { What the file worker answers a suggestion with when it was not started
    with --suggestions: an empty reply, at once, so nobody is asked to guess
    what they will type next and the request does not sit in the queue. }
  FileWorkerSkippedSuggestionBody = '{"content":"","finish_reason":"stop"}';

type
  TRelayFileWorker = class
  private
    FDir: string;
    FNext: Integer;
    FPrev: TStringList;
    FIds: TStringList;      { request id=N, so a redelivered request keeps its N }
    FPollMs: Integer;
    FTimeoutMs: Integer;
    FSuggestions: Boolean;
    function PathOf(const Name: string): string;
    function FindHighestRequest: Integer;
  public
    constructor Create(const ADir: string);
    destructor Destroy; override;
    (* Write req-N.json and req-N.delta.md for this envelope, wait until a
       valid response is in place, and return its respond body. Blocks;
       Aborted (when given) is checked between polls, and it or TimeoutMs
       ends the wait with False. N is the request's number. *)
    function Handle(const EnvelopeJSON: string; out ReqId: string;
      out N: Integer; out BodyJSON: string;
      Aborted: PBoolean = nil): Boolean;
    property Dir: string read FDir;
    property PollMs: Integer read FPollMs write FPollMs;
    { Give up waiting after this long (Handle returns False); 0, the
      default, waits for as long as it takes. }
    property TimeoutMs: Integer read FTimeoutMs write FTimeoutMs;
    (* `pasclaw relay --dir DIR --suggestions`: write next-prompt
       suggestion requests to files like any other request. Off (the
       default), Handle answers one at once with
       FileWorkerSkippedSuggestionBody and writes nothing (N is 0). *)
    property Suggestions: Boolean read FSuggestions write FSuggestions;
  end;

implementation

uses
  PasClaw.JSON, PasClaw.Utils;

const
  LF = #10;

{ ----- helpers ----- }

function IsJsonStringRaw(const Raw: string): Boolean;
begin
  Result := (Raw <> '') and (Raw[1] = '"');
end;

(* The JSON text of a value, or '' when it is not exactly one valid JSON
   value. Wrapped in an array so a bare number, string or object parses too,
   and the array must hold exactly one item: trailing text such as
   `{"path":"a"},"extra":0` or `{"path":"a"},1` is refused, never cut down
   to its first value. *)
function NormalizeJsonValue(const Raw: string): string;
var
  A: TJsonArray;
begin
  Result := '';
  if Trim(Raw) = '' then Exit;
  try
    A := TJsonArray.Parse('[' + Raw + LF + ']');
  except
    Exit;
  end;
  if A = nil then Exit;
  try
    if A.Count = 1 then Result := A.ItemRaw(0, '');
  finally
    A.Free;
  end;
end;

function ToolOffered(ToolNames: TStrings; const Name: string): Boolean;
begin
  Result := (ToolNames <> nil) and (ToolNames.IndexOf(Name) >= 0);
end;

function ToolListText(ToolNames: TStrings): string;
var
  i: Integer;
begin
  Result := '';
  if ToolNames = nil then Exit;
  for i := 0 to ToolNames.Count - 1 do
  begin
    if Result <> '' then Result := Result + ', ';
    Result := Result + ToolNames[i];
  end;
end;

function UnknownToolError(ToolNames: TStrings; const Name: string): string;
begin
  if (ToolNames = nil) or (ToolNames.Count = 0) then
    Result := Format('tool "%s" called, but this request offers no tools; ' +
                     'answer with text only', [Name])
  else
    Result := Format('tool "%s" is not offered by this request; it offers: %s',
                     [Name, ToolListText(ToolNames)]);
end;

(* One tool call, OpenAI shape, into Arr. ArgsJSON must be a JSON object. *)
procedure AddCall(Arr: TJsonArray; const Id, Name, ArgsJSON: string);
var
  Obj, FObj: TJsonObject;
begin
  Obj := TJsonObject.Create;
  Obj.PutStr('id', Id);
  Obj.PutStr('type', 'function');
  FObj := TJsonObject.Create;
  FObj.PutStr('name', Name);
  FObj.PutStr('arguments', ArgsJSON);
  Obj.PutObject('function', FObj);
  Arr.AddObject(Obj);
end;

function BuildBody(const Content: string; Calls: TJsonArray;
  const UsageRaw: string): string;
var
  Root: TJsonObject;
  HasCalls: Boolean;
begin
  HasCalls := (Calls <> nil) and (Calls.Count > 0);
  Root := TJsonObject.Create;
  try
    Root.PutStr('content', Content);
    if HasCalls then
    begin
      Root.PutStr('finish_reason', 'tool_calls');
      Root.PutArray('tool_calls', Calls);
    end
    else
      Root.PutStr('finish_reason', 'stop');
    if UsageRaw <> '' then Root.PutRaw('usage', UsageRaw);
    Result := Root.ToJSON;
  finally
    Root.Free;
    Calls.Free;   { nil when PutArray took it }
  end;
end;

{ ----- resp-N.json ----- }

function ParseJsonResponse(const Text: string; ToolNames: TStrings;
  const CallIdPrefix: string; out BodyJSON, ErrMsg: string): Boolean;
var
  Root, CObj, FObj, Src, ErrObj: TJsonObject;
  TC, Calls: TJsonArray;
  Content, Raw, Name, Args, Id, UsageRaw: string;
  i: Integer;
begin
  Result := False;
  BodyJSON := '';
  ErrMsg := '';
  Root := JsonTryParse(Text);
  if Root = nil then
  begin
    ErrMsg := 'not a JSON object (check quotes, commas and escapes; a ' +
              'resp-N.txt in the marker format needs no escaping)';
    Exit;
  end;
  Calls := nil;
  try
    { A worker-side failure, passed on as is: the gateway treats it as a
      provider error and walks its fallbacks. }
    if Root.Has('error') then
    begin
      Raw := Root.GetRaw('error', '');
      ErrObj := TJsonObject.Create;
      try
        if IsJsonStringRaw(Raw) then ErrObj.PutStr('error', Root.GetStr('error', ''))
        else ErrObj.PutRaw('error', Raw);
        BodyJSON := ErrObj.ToJSON;
      finally
        ErrObj.Free;
      end;
      Exit(True);
    end;

    Content := '';
    if Root.Has('content') then
    begin
      Raw := Root.GetRaw('content', '');
      if Raw = 'null' then
        Content := ''
      else if IsJsonStringRaw(Raw) then
        Content := Root.GetStr('content', '')
      else
      begin
        ErrMsg := '"content" must be a string';
        Exit;
      end;
    end;

    UsageRaw := Root.GetRaw('usage', '');
    if (UsageRaw = '') or (UsageRaw[1] <> '{') then UsageRaw := '';

    Calls := TJsonArray.Create;
    if Root.Has('tool_calls') then
    begin
      TC := Root.ChildArray('tool_calls');
      if TC = nil then
      begin
        ErrMsg := '"tool_calls" must be an array';
        Exit;
      end;
      try
        for i := 0 to TC.Count - 1 do
        begin
          CObj := TC.ItemObject(i);
          if CObj = nil then
          begin
            ErrMsg := Format('tool_calls[%d] must be an object', [i]);
            Exit;
          end;
          FObj := nil;
          try
            (* OpenAI shape {id, type, function: {name, arguments}}, or the
               short {name, arguments}. *)
            FObj := CObj.ChildObject('function');
            if FObj <> nil then Src := FObj else Src := CObj;
            Name := Trim(Src.GetStr('name', ''));
            if Name = '' then
            begin
              ErrMsg := Format('tool_calls[%d] has no function name', [i]);
              Exit;
            end;
            if not ToolOffered(ToolNames, Name) then
            begin
              ErrMsg := Format('tool_calls[%d]: %s', [i, UnknownToolError(ToolNames, Name)]);
              Exit;
            end;
            if not Src.Has('arguments') then
              Args := '{}'
            else
            begin
              Raw := Src.GetRaw('arguments', '');
              if IsJsonStringRaw(Raw) then Raw := Src.GetStr('arguments', '');
              Args := NormalizeJsonValue(Raw);
              if (Args = '') or (Args[1] <> '{') then
              begin
                ErrMsg := Format('tool_calls[%d] (%s): arguments must be a JSON ' +
                                 'object, or a string holding one', [i, Name]);
                Exit;
              end;
            end;
            Id := Trim(CObj.GetStr('id', ''));
            if Id = '' then Id := Format('%s_%d', [CallIdPrefix, i]);
            AddCall(Calls, Id, Name, Args);
          finally
            FObj.Free;
            CObj.Free;
          end;
        end;
      finally
        TC.Free;
      end;
    end;

    if (Trim(Content) = '') and (Calls.Count = 0) then
    begin
      ErrMsg := 'empty response: give "content" text, "tool_calls", or both';
      Exit;
    end;

    BodyJSON := BuildBody(Content, Calls, UsageRaw);
    Calls := nil;   { BuildBody freed it }
    Result := True;
  finally
    Calls.Free;
    Root.Free;
  end;
end;

{ ----- resp-N.txt (the marker format) ----- }

type
  TMarkerTarget = (mtNone, mtContent, mtArg, mtArgJSON);

function ParseMarkerResponse(const Text: string; ToolNames: TStrings;
  const CallIdPrefix: string; out BodyJSON, ErrMsg: string): Boolean;
var
  Lines: TStringList;
  Content, Buf, Line, Kw, Arg, CallName, Val, Norm: string;
  Target: TMarkerTarget;
  TargetName: string;
  TargetLine, BufLine, i, CallCount, Sp: Integer;
  Args: TJsonObject;
  Calls: TJsonArray;
  BufStarted, Failed: Boolean;

  procedure Fail(LineNo: Integer; const Msg: string);
  begin
    ErrMsg := Format('line %d: %s', [LineNo, Msg]);
    Failed := True;
  end;

  procedure FinishCall;
  begin
    if CallName = '' then Exit;
    AddCall(Calls, Format('%s_%d', [CallIdPrefix, CallCount]), CallName, Args.ToJSON);
    Inc(CallCount);
    Args.Free;
    Args := nil;
    CallName := '';
  end;

  { Store the text collected since the last marker. }
  procedure Flush;
  begin
    case Target of
      mtNone:
        if (Trim(Buf) <> '') and (CallName <> '') then
          Fail(BufLine, Format('text inside the @@@call %s block that belongs to ' +
               'no argument; put an @@@arg <name> line above it, or @@@content ' +
               'for reply text', [CallName]))
        else if Trim(Buf) <> '' then
        begin
          if (Content <> '') then Content := Content + LF;
          Content := Content + Buf;
        end;
      mtContent:
        begin
          if (Content <> '') then Content := Content + LF;
          Content := Content + Buf;
        end;
      mtArg:
        Args.PutStr(TargetName, Buf);
      mtArgJSON:
        begin
          Norm := NormalizeJsonValue(Buf);
          if Norm = '' then
            Fail(TargetLine, Format('@@@argj %s: not valid JSON (a number, ' +
                 'true/false, null, "string", [array] or {object}); use @@@arg ' +
                 'for plain text', [TargetName]))
          else
            Args.PutRaw(TargetName, Norm);
        end;
    end;
    Buf := '';
    BufStarted := False;
  end;

begin
  Result := False;
  BodyJSON := '';
  ErrMsg := '';
  Content := '';
  Buf := '';
  BufStarted := False;
  Target := mtNone;
  TargetName := '';
  TargetLine := 0;
  BufLine := 0;
  CallName := '';
  CallCount := 0;
  Failed := False;
  Args := nil;
  Calls := TJsonArray.Create;
  Lines := TStringList.Create;
  try
    Lines.Text := Text;   { splits on LF and CRLF; a final newline adds no line }
    for i := 0 to Lines.Count - 1 do
    begin
      Line := Lines[i];
      if Copy(Line, 1, 3) <> '@@@' then
      begin
        if BufStarted then Buf := Buf + LF + Line
        else begin Buf := Line; BufStarted := True; BufLine := i + 1; end;
        Continue;
      end;

      Flush;
      if Failed then Exit;
      Target := mtNone;
      Kw := Trim(Copy(Line, 4, MaxInt));
      Sp := Pos(' ', Kw);
      if Sp > 0 then
      begin
        Arg := Trim(Copy(Kw, Sp + 1, MaxInt));
        Kw := Copy(Kw, 1, Sp - 1);
      end
      else
        Arg := '';

      if Kw = 'content' then
      begin
        FinishCall;
        Target := mtContent;
      end
      else if Kw = 'call' then
      begin
        FinishCall;
        if Arg = '' then begin Fail(i + 1, '@@@call needs a tool name'); Exit; end;
        if not ToolOffered(ToolNames, Arg) then
        begin
          Fail(i + 1, UnknownToolError(ToolNames, Arg));
          Exit;
        end;
        CallName := Arg;
        Args := TJsonObject.Create;
      end
      else if (Kw = 'arg') or (Kw = 'argj') then
      begin
        if CallName = '' then
        begin
          Fail(i + 1, '@@@' + Kw + ' before any @@@call');
          Exit;
        end;
        if Arg = '' then begin Fail(i + 1, '@@@' + Kw + ' needs an argument name'); Exit; end;
        if Args.Has(Arg) then
        begin
          Fail(i + 1, Format('argument "%s" given twice in this call', [Arg]));
          Exit;
        end;
        TargetName := Arg;
        TargetLine := i + 1;
        if Kw = 'arg' then Target := mtArg else Target := mtArgJSON;
      end
      else if Kw = 'end' then
        FinishCall
      else
      begin
        Fail(i + 1, Format('unknown marker "%s" (known: @@@content, @@@call, ' +
             '@@@arg, @@@argj, @@@end)', [Line]));
        Exit;
      end;
    end;
    Flush;
    if Failed then Exit;
    FinishCall;

    Val := Trim(Content);
    if (Val = '') and (Calls.Count = 0) then
    begin
      ErrMsg := 'empty response: write reply text, or @@@call blocks, or both';
      Exit;
    end;
    BodyJSON := BuildBody(Val, Calls, '');
    Calls := nil;
    Result := True;
  finally
    Args.Free;
    Calls.Free;
    Lines.Free;
  end;
end;

function ParseFileResponse(const Text: string; IsJSON: Boolean;
  ToolNames: TStrings; const CallIdPrefix: string;
  out BodyJSON, ErrMsg: string): Boolean;
begin
  if IsJSON then
    Result := ParseJsonResponse(Text, ToolNames, CallIdPrefix, BodyJSON, ErrMsg)
  else
    Result := ParseMarkerResponse(Text, ToolNames, CallIdPrefix, BodyJSON, ErrMsg);
end;

{ ----- req-N.delta.md ----- }

function CapText(const S: string; out FullLen: Integer): string;
var
  HeadLen, TailLen: Integer;
begin
  FullLen := Length(S);
  if FullLen <= FileWorkerDeltaCap then Exit(S);
  HeadLen := FileWorkerDeltaCap * 2 div 3;
  TailLen := FileWorkerDeltaCap - HeadLen;
  Result := Utf8SafeTruncate(S, HeadLen) +
            Format(LF + LF + '[... %d chars cut here; the full text is in req-N.json ...]' +
                   LF + LF, [FullLen - FileWorkerDeltaCap]) +
            Utf8SafeTail(S, TailLen);
end;

function MessageText(M: TJsonObject): string;
var
  Raw: string;
begin
  Raw := M.GetRaw('content', '');
  if (Raw = '') or (Raw = 'null') then Result := ''
  else if IsJsonStringRaw(Raw) then Result := M.GetStr('content', '')
  else Result := Raw;
end;

(* The names of the calls an assistant message makes, comma-separated, and
   each call's id=name into Names (when given). *)
function CallNames(M: TJsonObject; Names: TStrings): string;
var
  TC: TJsonArray;
  TCObj, FObj: TJsonObject;
  j: Integer;
  Nm: string;
begin
  Result := '';
  TC := M.ChildArray('tool_calls');
  if TC = nil then Exit;
  try
    for j := 0 to TC.Count - 1 do
    begin
      TCObj := TC.ItemObject(j);
      if TCObj = nil then Continue;
      FObj := nil;
      try
        FObj := TCObj.ChildObject('function');
        if FObj = nil then Continue;
        Nm := FObj.GetStr('name', '?');
        if Result <> '' then Result := Result + ', ';
        Result := Result + Nm;
        if (Names <> nil) and (TCObj.GetStr('id', '') <> '') then
          Names.Values[TCObj.GetStr('id', '')] := Nm;
      finally
        FObj.Free;
        TCObj.Free;
      end;
    end;
  finally
    TC.Free;
  end;
end;

function ToolNamesLine(Env: TJsonObject): string;
var
  Tools: TJsonArray;
  TObj: TJsonObject;
  i: Integer;
begin
  Result := '';
  Tools := Env.ChildArray('tools');
  if Tools = nil then Exit;
  try
    for i := 0 to Tools.Count - 1 do
    begin
      TObj := Tools.ItemObject(i);
      if TObj = nil then Continue;
      try
        if Result <> '' then Result := Result + ', ';
        Result := Result + TObj.GetStr('name', '?');
      finally
        TObj.Free;
      end;
    end;
  finally
    Tools.Free;
  end;
end;

function BuildRelayDelta(const EnvelopeJSON: string; N: Integer;
  PrevMessages: TStrings): string;
var
  Env, M, Opts: TJsonObject;
  Msgs: TJsonArray;
  Names, SB: TStringList;
  i, Start, FullLen, MsgCount: Integer;
  Role, Body, Calls, CallName, ToolLine: string;
  Prefix: Boolean;
begin
  Env := JsonTryParse(EnvelopeJSON);
  if Env = nil then
  begin
    Result := Format('# req-%d' + LF + LF + '(the request was not valid JSON; see req-%d.json)' + LF, [N, N]);
    Exit;
  end;
  Msgs := nil;
  SB := TStringList.Create;
  Names := TStringList.Create;   { tool_call_id=tool name }
  try
    Msgs := Env.ChildArray('messages');
    if Msgs <> nil then MsgCount := Msgs.Count else MsgCount := 0;
    ToolLine := ToolNamesLine(Env);

    Start := 0;
    Prefix := False;
    if (PrevMessages <> nil) and (PrevMessages.Count > 0) and
       (MsgCount >= PrevMessages.Count) then
    begin
      Prefix := True;
      for i := 0 to PrevMessages.Count - 1 do
        if Msgs.ItemRaw(i, '') <> PrevMessages[i] then
        begin
          Prefix := False;
          Break;
        end;
      if Prefix then Start := PrevMessages.Count;
    end;

    { Every call's name by id first: a tool result names its call. }
    for i := 0 to MsgCount - 1 do
    begin
      M := Msgs.ItemObject(i);
      if M = nil then Continue;
      try
        CallNames(M, Names);
      finally
        M.Free;
      end;
    end;

    SB.Add(Format('# req-%d', [N]));
    SB.Add('');
    SB.Add(Format('id %s, model %s, %d messages', [Env.GetStr('id', ''),
                  Env.GetStr('model', ''), MsgCount]));
    if ToolLine <> '' then SB.Add('tools: ' + ToolLine)
    else SB.Add('tools: (none; answer with text only)');
    if not Prefix then
    begin
      SB.Add('');
      if (PrevMessages <> nil) and (PrevMessages.Count > 0) then
        SB.Add('(the history was rewritten, e.g. compacted: all messages follow)')
      else
        SB.Add('(first request: all messages follow)');
      Opts := Env.ChildObject('options');
      if Opts <> nil then
      try
        SB.Add(Format('system prompt: %d chars (in req-%d.json, options.system_prompt)',
                      [Length(Opts.GetStr('system_prompt', '')), N]));
      finally
        Opts.Free;
      end;
    end;

    for i := Start to MsgCount - 1 do
    begin
      M := Msgs.ItemObject(i);
      if M = nil then Continue;
      try
        Role := M.GetStr('role', '?');
        Body := MessageText(M);
        SB.Add('');
        if Role = 'system' then
          SB.Add(Format('### system (%d chars; in req-%d.json)', [Length(Body), N]))
        else if Role = 'assistant' then
        begin
          Calls := CallNames(M, nil);
          if Calls = '' then Calls := 'none';
          SB.Add(Format('### assistant (%d chars, calls: %s)', [Length(Body), Calls]));
        end
        else if Role = 'tool' then
        begin
          CallName := Names.Values[M.GetStr('tool_call_id', '')];
          if CallName = '' then CallName := '?';
          Body := CapText(Body, FullLen);
          SB.Add(Format('### tool %s [%s] (%d chars)', [CallName,
                        M.GetStr('tool_call_id', ''), FullLen]));
          SB.Add(Body);
        end
        else
        begin
          Body := CapText(Body, FullLen);
          SB.Add(Format('### %s (%d chars)', [Role, FullLen]));
          SB.Add(Body);
        end;
      finally
        M.Free;
      end;
    end;

    SB.Add('');
    SB.Add('---');
    SB.Add(Format('Answer in resp-%d.json or resp-%d.txt: write it under another ' +
                  'name (resp-%d.txt.tmp) and rename it into place. Formats: ' +
                  'docs/providers-relay.md, "File worker".', [N, N, N]));

    if PrevMessages <> nil then
    begin
      PrevMessages.Clear;
      for i := 0 to MsgCount - 1 do
        PrevMessages.Add(Msgs.ItemRaw(i, ''));
    end;
    Result := StringReplace(SB.Text, #13#10, LF, [rfReplaceAll]);
  finally
    Msgs.Free;
    Names.Free;
    SB.Free;
    Env.Free;
  end;
end;

{ ----- TRelayFileWorker ----- }

constructor TRelayFileWorker.Create(const ADir: string);
begin
  inherited Create;
  FDir := ExcludeTrailingPathDelimiter(ADir);
  FPrev := TStringList.Create;
  FIds := TStringList.Create;
  FPollMs := 250;
  ForceDirectories(FDir);
  FNext := FindHighestRequest + 1;
end;

destructor TRelayFileWorker.Destroy;
begin
  FIds.Free;
  FPrev.Free;
  inherited;
end;

function TRelayFileWorker.PathOf(const Name: string): string;
begin
  Result := IncludeTrailingPathDelimiter(FDir) + Name;
end;

function TRelayFileWorker.FindHighestRequest: Integer;
var
  SR: TSearchRec;
  S: string;
  K: Integer;
begin
  Result := 0;
  if FindFirst(PathOf('req-*.json'), faAnyFile, SR) = 0 then
  try
    repeat
      S := SR.Name;
      { req-<digits>.json only }
      if (Length(S) > 9) and SameText(Copy(S, Length(S) - 4, 5), '.json') then
      begin
        K := StrToIntDef(Copy(S, 5, Length(S) - 9), -1);
        if K > Result then Result := K;
      end;
    until FindNext(SR) <> 0;
  finally
    FindClose(SR);
  end;
end;

function IsSuggestionEnvelope(const EnvelopeJSON: string): Boolean;
var
  Env, Opts: TJsonObject;
begin
  Result := False;
  Env := JsonTryParse(EnvelopeJSON);
  if Env = nil then Exit;
  try
    Opts := Env.ChildObject('options');
    if Opts = nil then Exit;
    try
      Result := Opts.GetStr('kind', '') = 'suggestion';
    finally
      Opts.Free;
    end;
  finally
    Env.Free;
  end;
end;

function TRelayFileWorker.Handle(const EnvelopeJSON: string; out ReqId: string;
  out N: Integer; out BodyJSON: string; Aborted: PBoolean): Boolean;
var
  Env, TObj: TJsonObject;
  Suggestion: Boolean;
  NoPrev: TStringList;
  Tools: TJsonArray;
  ToolNames: TStringList;
  i: Integer;
  Names: array[0..1] of string;
  RespPath, ErrPath, Text, ErrMsg, Prefix: string;
  K, Waited: Integer;
begin
  Result := False;
  BodyJSON := '';
  ReqId := '';
  Waited := 0;
  N := 0;
  ToolNames := TStringList.Create;
  ToolNames.CaseSensitive := True;   { tool names are matched exactly }
  try
    Env := JsonTryParse(EnvelopeJSON);
    if Env = nil then Exit;
    try
      ReqId := Env.GetStr('id', '');
      Tools := Env.ChildArray('tools');
      if Tools <> nil then
      try
        for i := 0 to Tools.Count - 1 do
        begin
          TObj := Tools.ItemObject(i);
          if TObj = nil then Continue;
          try
            if TObj.GetStr('name', '') <> '' then
              ToolNames.Add(TObj.GetStr('name', ''));
          finally
            TObj.Free;
          end;
        end;
      finally
        Tools.Free;
      end;
    finally
      Env.Free;
    end;
    if ReqId = '' then Exit;

    Suggestion := IsSuggestionEnvelope(EnvelopeJSON);
    if Suggestion and not FSuggestions then
    begin
      BodyJSON := FileWorkerSkippedSuggestionBody;
      Exit(True);
    end;

    K := FIds.IndexOfName(ReqId);
    if K >= 0 then
      N := StrToIntDef(FIds.ValueFromIndex[K], 0)   { redelivered: same files }
    else
    begin
      N := FNext;
      Inc(FNext);
      FIds.Add(ReqId + '=' + IntToStr(N));
      WriteFileTextAtomic(PathOf(Format('req-%d.json', [N])), EnvelopeJSON);
      if Suggestion then
      begin
        (* A suggestion is a side call with its own short messages: its
           delta shows them all, and the next turn's delta is still taken
           against that turn's previous request. *)
        NoPrev := TStringList.Create;
        try
          WriteFileTextAtomic(PathOf(Format('req-%d.delta.md', [N])),
                              BuildRelayDelta(EnvelopeJSON, N, NoPrev));
        finally
          NoPrev.Free;
        end;
      end
      else
        WriteFileTextAtomic(PathOf(Format('req-%d.delta.md', [N])),
                            BuildRelayDelta(EnvelopeJSON, N, FPrev));
      WriteFileTextAtomic(PathOf('LATEST'), IntToStr(N) + LF);
    end;

    Names[0] := Format('resp-%d.json', [N]);
    Names[1] := Format('resp-%d.txt', [N]);
    ErrPath := PathOf(Format('resp-%d.error.txt', [N]));
    Prefix := Format('call_f%d', [N]);
    while True do
    begin
      for i := 0 to 1 do
      begin
        RespPath := PathOf(Names[i]);
        if not FileExists(RespPath) then Continue;
        Text := ReadFileText(RespPath);
        if ParseFileResponse(Text, i = 0, ToolNames, Prefix, BodyJSON, ErrMsg) then
        begin
          if FileExists(ErrPath) then DeleteFile(ErrPath);
          Exit(True);
        end;
        { Out of the way, so the next look waits for a fixed file. }
        if FileExists(RespPath + '.rejected') then DeleteFile(RespPath + '.rejected');
        RenameFile(RespPath, RespPath + '.rejected');
        WriteFileTextAtomic(ErrPath,
          Names[i] + ' was not accepted: ' + ErrMsg + LF + LF +
          'It was renamed to ' + Names[i] + '.rejected. Write a fixed ' +
          Names[i] + ' (or the other format) the same way: under another name ' +
          'first, then rename it into place.' + LF);
        BodyJSON := '';
      end;
      if (Aborted <> nil) and Aborted^ then Exit(False);
      if (FTimeoutMs > 0) and (Waited >= FTimeoutMs) then Exit(False);
      Sleep(FPollMs);
      Inc(Waited, FPollMs);
    end;
  finally
    ToolNames.Free;
  end;
end;

end.
