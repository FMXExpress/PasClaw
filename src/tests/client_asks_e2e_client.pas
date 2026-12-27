program client_asks_e2e_client;
(*
  A stand-in for PasClaw Studio's question cards against a real gateway:
  PasClaw.Client.Asks -- the unit Studio keeps its cards in -- fed the
  way Studio feeds it. Driven by src/tests/client_asks_e2e.py, which
  reads what it prints.

  usage:
    client_asks_e2e_client turn <gateway-url> <session> <prompt> <action>
      One streamed chat turn, sent as Studio sends it (X-PasClaw-Asks:
      inline when AskWantsInline says so), the stream's pieces handed to
      AskScanChunk as Studio's chunk callback hands them. At each question:
      action allow | session | deny answers it with POST
      /v1/permissions/<id> (AskAnswerPath, AskAnswerBody) as a card's
      button does; none leaves it; stop drops the stream, as Stop does;
      elsewhere prints it and waits for someone else to answer.
      Prints ASK <id> <tool>, ANSWERED <id> <status>, and once the stream
      has ended, for each card: CARD <id> <state> <answer> <byus> |<outcome>
    client_asks_e2e_client feed <gateway-url> <answer>
      Studio's event feed: PasClaw.Client.Computer with the computer off
      and a listener (one passive connection, back on after a drop). On
      connecting it catches up with GET /v1/permissions (ResyncStamp,
      Resync); a job's question on the feed is taken (AddJobAsk) and, with
      answer allow | session | deny, answered as the card's button does;
      none leaves it. Prints LINK up|down, RESYNC <n>, JOBASK <id> <job>
      <tool>, ANSWERED <id> <status>, RESOLVED <id> <answer>, and
      SHOWN <n> (the job questions on the board) after each change. Runs
      until its standard input closes.
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils, Classes, SyncObjs,
  IdHTTP, IdGlobal,
  PasClaw.Client.Api,
  PasClaw.Client.Computer,
  PasClaw.Client.Asks;

var
  OutLock: TCriticalSection;
  Base: string;
  Board: TAskBoard;

procedure Say(const S: string);
begin
  OutLock.Acquire;
  try
    WriteLn(S);
    Flush(Output);
  finally
    OutLock.Release;
  end;
end;

function Choice(const S: string; out C: TAskChoice): Boolean;
begin
  Result := True;
  if S = 'allow' then C := acAllow
  else if S = 'session' then C := acSession
  else if S = 'deny' then C := acDeny
  else Result := False;
end;

(* POST /v1/permissions/<id>, as a card's button: the status, 0 when it
   never got there *)
function PostAnswer(const Id: string; C: TAskChoice; out Err: string): Integer;
var
  H: TIdHTTP;
  Req: TStringStream;
begin
  Err := '';
  Result := 0;
  H := TIdHTTP.Create(nil);
  Req := TStringStream.Create(AskAnswerBody(C));
  try
    H.Request.ContentType := 'application/json';
    try
      H.Post(Base + AskAnswerPath(Id), Req);
      Result := H.ResponseCode;
    except
      on E: EIdHTTPProtocolException do
        Result := E.ErrorCode;
      on E: Exception do
        Err := E.Message;
    end;
  finally
    Req.Free;
    H.Free;
  end;
end;

function GetText(const Path: string; out Status: Integer): string;
var
  H: TIdHTTP;
begin
  Status := 0;
  Result := '';
  H := TIdHTTP.Create(nil);
  try
    try
      Result := H.Get(Base + Path);
      Status := H.ResponseCode;
    except
      on E: EIdHTTPProtocolException do
        Status := E.ErrorCode;
      on E: Exception do
        Status := 0;
    end;
  finally
    H.Free;
  end;
end;

function StateName(S: TAskState): string;
begin
  case S of
    akPending: Result := 'pending';
    akSending: Result := 'sending';
    akAnswered: Result := 'answered';
    akNobody: Result := 'nobody';
    akWithdrawn: Result := 'withdrawn';
  else
    Result := 'gone';
  end;
end;

{ ---- turn ---- }

type
  TTurnSink = class(TStream)
  private
    FPending: string;
    FRun, FAction: string;
    FStopped: Boolean;
  public
    function Write(const Buffer; Count: Longint): Longint; override;
    function Read(var Buffer; Count: Longint): Longint; override;
    function Seek(Offset: Longint; Origin: Word): Longint; override;
  end;

function TTurnSink.Read(var Buffer; Count: Longint): Longint;
begin
  Result := 0;
end;

function TTurnSink.Seek(Offset: Longint; Origin: Word): Longint;
begin
  Result := 0;
end;

function TTurnSink.Write(const Buffer; Count: Longint): Longint;
var
  B: TBytes;
  Chunk, Err: string;
  Asks, Res: TStringList;
  I, St: Integer;
  A: TAskItem;
  C: TAskChoice;
begin
  Result := Count;
  SetLength(B, Count);
  if Count > 0 then
    Move(Buffer, B[0], Count);
  Chunk := TEncoding.UTF8.GetString(B);
  Asks := TStringList.Create;
  Res := TStringList.Create;
  try
    AskScanChunk(FPending, Chunk, Asks, Res);
    for I := 0 to Asks.Count - 1 do
      if Board.AddTurnAsk(FRun, Asks[I]) and ParseAsk(Asks[I], A) then
      begin
        Say('ASK ' + A.Id + ' ' + A.Tool);
        if FAction = 'stop' then
        begin
          FStopped := True;
          raise EAbort.Create('stopped');
        end;
        if Choice(FAction, C) and Board.BeginAnswer(A.Id) then
        begin
          St := PostAnswer(A.Id, C, Err);
          Board.AnswerDone(A.Id, C, St, Err);
          Say('ANSWERED ' + A.Id + ' ' + IntToStr(St));
        end;
      end;
    for I := 0 to Res.Count - 1 do
      Board.TurnResolved(Res[I]);
  finally
    Asks.Free;
    Res.Free;
  end;
end;

procedure RunTurn(const Session, Prompt, Action: string);
var
  H: TIdHTTP;
  Req: TStringStream;
  Sink: TTurnSink;
  Items: TAskItems;
  I: Integer;
  Body: string;
begin
  Sink := TTurnSink.Create;
  Sink.FRun := Session;
  Sink.FAction := Action;
  Body := '{"model":"m","stream":true,"messages":[{"role":"user","content":"' +
    Prompt + '"}]}';
  Req := TStringStream.Create(Body);
  H := TIdHTTP.Create(nil);
  try
    H.Request.ContentType := 'application/json';
    H.Request.Accept := 'text/event-stream';
    H.Request.CustomHeaders.Values['X-PasClaw-Session'] := Session;
    if AskWantsInline('POST', '/v1/chat/completions') then
      H.Request.CustomHeaders.Values[AskInlineHeader] := AskInlineValue;
    H.ReadTimeout := 60000;
    try
      H.Post(Base + '/v1/chat/completions', Req, Sink);
    except
      on E: EAbort do
        H.Disconnect;
      on E: Exception do
        if not Sink.FStopped then
          Say('ERROR ' + E.Message);
    end;
    if Sink.FStopped then
      try
        H.Disconnect;
      except
      end;
    Board.TurnEnded(Session, Sink.FStopped);
    Items := Board.TurnAsks(Session);
    for I := 0 to High(Items) do
      Say('CARD ' + Items[I].Id + ' ' + StateName(Items[I].State) + ' ' +
        Items[I].Answer + ' ' + BoolToStr(Items[I].ByUs, '1', '0') + ' |' +
        AskOutcomeText(Items[I]));
    Say('DONE');
  finally
    H.Free;
    Req.Free;
    Sink.Free;
  end;
end;

{ ---- feed ---- }

type
  TQuietHost = class(TComputerHost)
  public
    procedure ShowAsk(const Question: string); override;
    procedure HideAsk; override;
  end;

  TFeedListener = class
  public
    Answer: string;
    procedure OnEvent(const Ev: TDesktopEvent);
    procedure OnLink(Connected: Boolean);
    procedure Shown;
  end;

procedure TQuietHost.ShowAsk(const Question: string);
begin
end;

procedure TQuietHost.HideAsk;
begin
end;

procedure TFeedListener.Shown;
begin
  Say('SHOWN ' + IntToStr(Length(Board.JobAsks)));
end;

procedure AnswerJob(const Id, Answer: string);
var
  C: TAskChoice;
  St: Integer;
  Err: string;
begin
  if Choice(Answer, C) and Board.BeginAnswer(Id) then
  begin
    St := PostAnswer(Id, C, Err);
    Board.AnswerDone(Id, C, St, Err);
    Say('ANSWERED ' + Id + ' ' + IntToStr(St));
  end;
end;

procedure TFeedListener.OnLink(Connected: Boolean);
var
  Stamp, St, I: Integer;
  Text: string;
  Items: TAskItems;
begin
  if not Connected then
  begin
    Say('LINK down');
    Exit;
  end;
  Say('LINK up');
  Stamp := Board.ResyncStamp;
  Text := GetText('/v1/permissions', St);
  if (St = 200) and Board.Resync(Text, Stamp) then
  begin
    Items := Board.JobAsks;
    Say('RESYNC ' + IntToStr(Length(Items)));
    for I := 0 to High(Items) do
    begin
      Say('JOBASK ' + Items[I].Id + ' ' + Items[I].Job + ' ' + Items[I].Tool);
      AnswerJob(Items[I].Id, Answer);
    end;
    Shown;
  end
  else
    Say('RESYNC failed ' + IntToStr(St));
end;

procedure TFeedListener.OnEvent(const Ev: TDesktopEvent);
var
  Kind: TAskFeedKind;
  J, Id, Ans: string;
  A: TAskItem;
begin
  Kind := AskFeedFrame(Ev.Raw, J, Id, Ans);
  if Kind = afRequest then
  begin
    if Board.AddJobAsk(J) and ParseAsk(J, A) then
    begin
      Say('JOBASK ' + A.Id + ' ' + A.Job + ' ' + A.Tool);
      AnswerJob(A.Id, Answer);
      Shown;
    end;
  end
  else if Kind = afResolved then
  begin
    Board.FeedResolved(Id, Ans);
    Say('RESOLVED ' + Id + ' ' + Ans);
    Shown;
  end;
end;

procedure RunFeed(const Answer: string);
var
  Host: TQuietHost;
  Client: TComputerClient;
  L: TFeedListener;
  Line: string;
begin
  Host := TQuietHost.Create;
  L := TFeedListener.Create;
  L.Answer := Answer;
  Client := TComputerClient.Create(Host);
  try
    Client.OnFeedEvent := L.OnEvent;
    Client.OnFeedLink := L.OnLink;
    Client.Start(Base, '', 'asks-e2e', clOff);
    if not Client.Running then
      Say('ERROR the feed did not start with the computer off');
    while not EOF(Input) do
    begin
      ReadLn(Line);
      if Line = 'shown' then
        L.Shown;
    end;
    Client.Stop;
  finally
    Client.Free;
    L.Free;
    Host.Free;
  end;
  Say('CLOSED');
end;

begin
  OutLock := TCriticalSection.Create;
  Board := TAskBoard.Create;
  try
    if (ParamCount >= 5) and (ParamStr(1) = 'turn') then
    begin
      Base := ParamStr(2);
      RunTurn(ParamStr(3), ParamStr(4), ParamStr(5));
    end
    else if (ParamCount >= 3) and (ParamStr(1) = 'feed') then
    begin
      Base := ParamStr(2);
      RunFeed(ParamStr(3));
    end
    else
    begin
      WriteLn('usage: client_asks_e2e_client turn <url> <session> <prompt> <action> | feed <url> <answer>');
      Halt(2);
    end;
  finally
    Board.Free;
    OutLock.Free;
  end;
end.
