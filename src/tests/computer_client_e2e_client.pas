program computer_client_e2e_client;
(*
  A stand-in for PasClaw Studio with "Let PasClaw use this computer" on:
  PasClaw.Client.Computer -- the very unit Studio runs -- with a host that
  has no window. Driven by src/tests/computer_client_e2e.py, which reads
  what it prints and answers its questions through a file.

  usage: computer_client_e2e_client <gateway-url> <name> look|act <answer-file>

  Prints, one per line, flushed:
    STATE <text>         the connection's state
    BUSY <doing> / IDLE  a request started / finished
    ASK <question>       a question for the person; the answer is the
                         answer file's first word when it appears: once,
                         session or deny (the file is then deleted); none
                         leaves the question unanswered
  Reads its standard input: a line "stop" is Studio's Esc pressed twice
  (StopCurrentRun); a line "look" is the person switching the mouse and
  keyboard off (the offer made again at look). Runs until its standard
  input closes, which is Studio closing: it prints CLOSED once the client
  has been stopped and freed.
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils, Classes, SyncObjs,
  PasClaw.Client.Computer;

var
  OutLock: TCriticalSection;
  AnswerFile: string;
  Client: TComputerClient;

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

type
  TAnswerer = class(TThread)
  protected
    procedure Execute; override;
  end;

  TPrintHost = class(TComputerHost)
  public
    procedure ShowAsk(const Question: string); override;
    procedure HideAsk; override;
    procedure Busy(Active: Boolean; const Doing: string); override;
    procedure State(const Text: string; Connected: Boolean); override;
  end;

var
  Answering: TAnswerer = nil;

procedure TAnswerer.Execute;
var
  L: TStringList;
  W: string;
  i: Integer;
begin
  for i := 1 to 600 do
  begin
    if Terminated then Exit;
    if FileExists(AnswerFile) then
    begin
      L := TStringList.Create;
      try
        L.LoadFromFile(AnswerFile);
        W := LowerCase(Trim(L.Text));
      finally
        L.Free;
      end;
      DeleteFile(AnswerFile);
      if W = 'none' then Exit;
      if W = 'once' then Client.Answer(caOnce)
      else if W = 'session' then Client.Answer(caSession)
      else Client.Answer(caDeny);
      Say('ANSWERED ' + W);
      Exit;
    end;
    Sleep(50);
  end;
end;

procedure TPrintHost.ShowAsk(const Question: string);
begin
  if Answering <> nil then
  begin
    Answering.Terminate;
    Answering.WaitFor;
    FreeAndNil(Answering);
  end;
  { an answer left from an earlier question is not this one's }
  DeleteFile(AnswerFile);
  Say('ASK ' + Question);
  Answering := TAnswerer.Create(False);
end;

procedure TPrintHost.HideAsk;
begin
  Say('ASKDONE');
end;

procedure TPrintHost.Busy(Active: Boolean; const Doing: string);
begin
  if Active then Say('BUSY ' + Doing) else Say('IDLE');
end;

procedure TPrintHost.State(const Text: string; Connected: Boolean);
begin
  Say('STATE ' + Text);
end;

var
  Host: TPrintHost;
  Level: TComputerLevel;
  Line: string;
begin
  if ParamCount < 4 then
  begin
    WriteLn('usage: computer_client_e2e_client <gateway-url> <name> look|act <answer-file>');
    Halt(2);
  end;
  OutLock := TCriticalSection.Create;
  AnswerFile := ParamStr(4);
  if ParamStr(3) = 'act' then Level := clAct else Level := clLook;
  Host := TPrintHost.Create;
  Client := TComputerClient.Create(Host);
  Client.AskTimeoutMs := 4000;
  Client.Start(ParamStr(1), GetEnvironmentVariable('PASCLAW_TOKEN'), ParamStr(2), Level);
  while not EOF(Input) do
  begin
    ReadLn(Line);
    if Trim(Line) = 'stop' then
    begin
      Client.StopCurrentRun;
      Say('STOPPED');
    end
    else if Trim(Line) = 'look' then
    begin
      { the person turns "use the mouse and keyboard" off, as Studio's
        switch does: the offer is made again, at look }
      Client.Start(ParamStr(1), GetEnvironmentVariable('PASCLAW_TOKEN'), ParamStr(2), clLook);
      Say('LOOKONLY');
    end;
  end;
  Client.Free;
  Say('CLOSED');
  if Answering <> nil then
  begin
    Answering.Terminate;
    Answering.WaitFor;
    Answering.Free;
  end;
  Host.Free;
end.
