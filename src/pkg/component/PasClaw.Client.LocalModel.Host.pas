(*
  PasClaw.Client.LocalModel.Host - one loaded model, and who may use it.

  TLocalEngine is what runs a model: the real one (llama.cpp in-process,
  PasClaw.Client.LocalModel.Llama, switched on in the 64-bit Windows build)
  and a fake one that echoes, which is what lets everything around the
  engine -- this unit, the relay worker, their tests -- run with no model.

  TLocalModelHost owns one engine and does the things that must not happen
  twice at once or on the UI thread: loading and unloading (on a thread of
  its own), one generation at a time whoever asks (the relay worker, the
  benchmark), cutting the conversation to the model's window, and measuring.
  Its Status is a copy taken under a lock: a window polls it on a timer and
  never waits for the model.

  No UI, no HTTP. See docs/local-models.md.
*)
unit PasClaw.Client.LocalModel.Host;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

uses
  SysUtils, Classes, SyncObjs,
  PasClaw.Client.LocalModel;

type
  TLocalLoadOptions = record
    NCtx: Integer;
    NGpuLayers: Integer;
    NThreads: Integer;       { 0 = llama.cpp decides }
    (* '' or LOCAL_FORMAT_AUTO: the model's own template. Else one of the
       named formats, which then replaces it. *)
    ChatFormat: string;
    DllDir: string;          { where the llama.cpp DLLs are }
    EngineLog: Boolean;      { let llama.cpp print its own load log }
  end;

  TLocalGenStats = record
    PromptTokens: Integer;
    (* How many of them the model had to read for this answer: the rest it
       still had in memory from the answer before. 0 = not said, all of them. *)
    PromptRead: Integer;
    ReplyTokens: Integer;
    FirstTokenMs: Int64;
    TotalMs: Int64;
    FinishReason: string;    { stop, length, cancelled }
  end;

  TLocalPieceProc = procedure(const Piece: string) of object;

  ELocalModel = class(Exception);

  TLocalEngine = class
  private
    FCancel: Integer;
  public
    (* Text that ends an answer, besides the model's own end token; the text
       itself is not part of the answer. Empty unless set. An engine that
       streams holds back a piece that could be the start of one of these
       until the next piece settles it. *)
    StopWords: TLocalStrings;
    function EngineName: string; virtual; abstract;
    (* How the loaded model's conversations are written out, for showing:
       "the model's own template", "chatml (chosen in the settings)". ''
       when the engine has nothing to say about it. *)
    function ChatFormatUsed: string; virtual;
    (* The conversation as the loaded model would be given it, markers and
       all, for a test or a bug report; '' from an engine that has no such
       text. *)
    function PromptText(const Msgs: TLocalMsgs): string; virtual;
    (* Raises ELocalModel (or what the library raises) when it cannot. *)
    procedure Load(const ModelPath: string; const Opts: TLocalLoadOptions); virtual; abstract;
    procedure Unload; virtual; abstract;
    function Loaded: Boolean; virtual; abstract;
    function CountTokens(const Text: string): Integer; virtual; abstract;
    (* The reply. OnPiece hears each piece as it is made (may be nil). Stops
       early, with what it has, once Cancel was called. Stats' token counts
       and times are measured here, not taken from the library. *)
    function Generate(const Msgs: TLocalMsgs; MaxTokens: Integer;
      Temperature: Double; OnPiece: TLocalPieceProc;
      out Stats: TLocalGenStats): string; virtual; abstract;
    { From any thread. }
    procedure Cancel;
    procedure ResetCancel;
    function Cancelled: Boolean;
  end;

  (* Echoes the last user message, one word at a time: "You said: ...".
     Tokens are words. For tests and for trying the relay with no model. *)
  TFakeLocalEngine = class(TLocalEngine)
  private
    FLoaded: Boolean;
    FPath: string;
    FOpts: TLocalLoadOptions;
  public
    DelayMs: Integer;          { per word }
    LoadDelayMs: Integer;
    FailLoad: string;          { not '': Load raises this }
    FailGenerate: string;      { not '': Generate raises this }
    CutShort: Boolean;         { every answer ends as "length", as at a token limit }
    Loads, Unloads, Generations: Integer;
    LastMaxTokens: Integer;
    LastPromptCount: Integer;  { messages the last Generate was given }
    function EngineName: string; override;
    procedure Load(const ModelPath: string; const Opts: TLocalLoadOptions); override;
    procedure Unload; override;
    function Loaded: Boolean; override;
    function CountTokens(const Text: string): Integer; override;
    function Generate(const Msgs: TLocalMsgs; MaxTokens: Integer;
      Temperature: Double; OnPiece: TLocalPieceProc;
      out Stats: TLocalGenStats): string; override;
    property LoadedPath: string read FPath;
    property LoadedOptions: TLocalLoadOptions read FOpts;
  end;

  TLocalHostState = (lhEmpty, lhLoading, lhReady, lhBusy, lhUnloading);

  TLocalHostStatus = record
    State: TLocalHostState;
    ModelPath: string;
    ModelId: string;
    ChatFormat: string;
    NCtx: Integer;
    FileBytes: Int64;
    LoadMs: Int64;
    Error: string;            { why the last load or run failed; '' after a good one }
    Activity: string;         { "Generating: 42 tokens" while busy }
    LiveTokens: Integer;
    Runs: Integer;            { generations finished since the load }
    HasLast: Boolean;
    LastWhat: string;         { what the last run was for: "Request", "Benchmark" }
    Last: TLocalGenStats;
    LastPromptPerSec: Double;
    LastReplyPerSec: Double;
    LastDropped: Integer;     { messages the last run left out to fit the window }
    BenchRunning: Boolean;
    HasBench: Boolean;
    BenchPromptPerSec: Double;
    BenchReplyPerSec: Double;
    BenchReplyTokens: Integer;
    BenchError: string;
  end;

  TLocalModelHost = class
  private
    FEngine: TLocalEngine;
    FOwnsEngine: Boolean;
    FLock: TCriticalSection;      { the status }
    FRunLock: TCriticalSection;   { one user of the engine at a time }
    FStatus: TLocalHostStatus;
    FThread: TThread;             { the load, unload or benchmark in hand }
    FStart: TDateTime;
    FFirstMs: Int64;
    procedure Piece(const P: string);
    procedure SetState(S: TLocalHostState);
    procedure JoinThread;
    function CountFor(const Text: string): Integer;
  public
    constructor Create(AEngine: TLocalEngine; OwnsEngine: Boolean = True);
    destructor Destroy; override;
    function Status: TLocalHostStatus;
    function Ready: Boolean;
    (* Load ModelPath on a thread; Status says how it goes. A model already
       loaded is unloaded first. False when a load or unload is still in hand. *)
    function LoadAsync(const ModelPath: string; const Opts: TLocalLoadOptions): Boolean;
    (* Stop what is running and free the model, on a thread. *)
    procedure UnloadAsync;
    (* The same, and waits: for closing down. *)
    procedure Shutdown;
    (* One reply, now, on the caller's thread: waits its turn, cuts Msgs to
       the window, generates. False with Err when there is no model, the run
       was cancelled, or the engine raised. *)
    function Run(const Msgs: TLocalMsgs; MaxTokens: Integer; Temperature: Double;
      const What: string; out Text: string; out Stats: TLocalGenStats;
      out Err: string): Boolean;
    (* 128 tokens of a fixed prompt, on a thread; Status.Bench* has the result. *)
    function BenchmarkAsync: Boolean;
    { Stop the generation in hand, whoever asked for it. }
    procedure Cancel;
    (* Tests: wait until no load, unload or benchmark is in hand. *)
    procedure WaitIdle;
    property Engine: TLocalEngine read FEngine;
  end;

const
  LOCAL_BENCH_SYSTEM = 'You are a helpful assistant.';
  LOCAL_BENCH_USER = 'Explain in a few sentences why the sky is blue.';
  LOCAL_BENCH_TOKENS = 128;

function LocalHostStateText(const S: TLocalHostStatus): string;
(* The prompt tokens a run really read, which is what its prompt speed is
   worked out from. *)
function LocalPromptRead(const Stats: TLocalGenStats): Integer;

implementation

uses
  DateUtils;

type
  TLoadThread = class(TThread)
  private
    FHost: TLocalModelHost;
    FPath: string;
    FOpts: TLocalLoadOptions;
  protected
    procedure Execute; override;
  end;

  TUnloadThread = class(TThread)
  private
    FHost: TLocalModelHost;
  protected
    procedure Execute; override;
  end;

  TBenchThread = class(TThread)
  private
    FHost: TLocalModelHost;
  protected
    procedure Execute; override;
  end;

function FileSizeOf(const Path: string): Int64;
var
  FS: TFileStream;
begin
  Result := 0;
  try
    FS := TFileStream.Create(Path, fmOpenRead or fmShareDenyNone);
    try
      Result := FS.Size;
    finally
      FS.Free;
    end;
  except
  end;
end;

(* Every part of a sharded model counts towards what it needs. *)
function ModelBytes(const Path: string): Int64;
var
  Parts: TLocalStrings;
  I: Integer;
  Dir: string;
begin
  Result := 0;
  Parts := ShardPaths(ExtractFileName(Path));
  Dir := ExtractFilePath(Path);
  for I := 0 to High(Parts) do
    Result := Result + FileSizeOf(Dir + Parts[I]);
  if Result = 0 then Result := FileSizeOf(Path);
end;

function LocalPromptRead(const Stats: TLocalGenStats): Integer;
begin
  if (Stats.PromptRead > 0) and (Stats.PromptRead <= Stats.PromptTokens) then
    Result := Stats.PromptRead
  else
    Result := Stats.PromptTokens;
end;

function LocalHostStateText(const S: TLocalHostStatus): string;
begin
  case S.State of
    lhEmpty:
      if S.Error <> '' then Result := 'Not loaded: ' + S.Error
      else Result := 'No model loaded';
    lhLoading: Result := 'Loading ' + ExtractFileName(S.ModelPath) + '...';
    lhReady: Result := 'Ready: ' + S.ModelId;
    lhBusy:
      if S.Activity <> '' then Result := S.Activity else Result := 'Working...';
  else
    Result := 'Unloading...';
  end;
end;

{ TLocalEngine }

function TLocalEngine.PromptText(const Msgs: TLocalMsgs): string;
begin
  Result := '';
end;

function TLocalEngine.ChatFormatUsed: string;
begin
  Result := '';
end;

procedure TLocalEngine.Cancel;
begin
  {$IFDEF FPC}InterlockedExchange(FCancel, 1);{$ELSE}TInterlocked.Exchange(FCancel, 1);{$ENDIF}
end;

procedure TLocalEngine.ResetCancel;
begin
  {$IFDEF FPC}InterlockedExchange(FCancel, 0);{$ELSE}TInterlocked.Exchange(FCancel, 0);{$ENDIF}
end;

function TLocalEngine.Cancelled: Boolean;
begin
  Result := FCancel <> 0;
end;

{ TFakeLocalEngine }

function TFakeLocalEngine.EngineName: string;
begin
  Result := 'echo';
end;

procedure TFakeLocalEngine.Load(const ModelPath: string; const Opts: TLocalLoadOptions);
begin
  if LoadDelayMs > 0 then Sleep(LoadDelayMs);
  if FailLoad <> '' then raise ELocalModel.Create(FailLoad);
  FPath := ModelPath;
  FOpts := Opts;
  FLoaded := True;
  Inc(Loads);
end;

procedure TFakeLocalEngine.Unload;
begin
  if FLoaded then Inc(Unloads);
  FLoaded := False;
  FPath := '';
end;

function TFakeLocalEngine.Loaded: Boolean;
begin
  Result := FLoaded;
end;

function TFakeLocalEngine.CountTokens(const Text: string): Integer;
var
  I: Integer;
  InWord: Boolean;
begin
  Result := 0;
  InWord := False;
  for I := 1 to Length(Text) do
    if Text[I] <= ' ' then
      InWord := False
    else if not InWord then
    begin
      InWord := True;
      Inc(Result);
    end;
end;

function TFakeLocalEngine.Generate(const Msgs: TLocalMsgs; MaxTokens: Integer;
  Temperature: Double; OnPiece: TLocalPieceProc; out Stats: TLocalGenStats): string;
var
  Said, Reply, Word_: string;
  I, P: Integer;
  T0: TDateTime;
begin
  if not FLoaded then raise ELocalModel.Create('no model loaded');
  if FailGenerate <> '' then raise ELocalModel.Create(FailGenerate);
  Inc(Generations);
  LastMaxTokens := MaxTokens;
  LastPromptCount := Length(Msgs);
  T0 := Now;
  Stats.PromptTokens := 0;
  Stats.PromptRead := 0;
  Stats.ReplyTokens := 0;
  Stats.FirstTokenMs := 0;
  Stats.FinishReason := 'stop';
  Said := '';
  for I := 0 to High(Msgs) do
  begin
    Stats.PromptTokens := Stats.PromptTokens + CountTokens(Msgs[I].Content);
    if SameText(Msgs[I].Role, 'user') then Said := Msgs[I].Content;
  end;
  Reply := 'You said: ' + Trim(Said);
  Result := '';
  while Reply <> '' do
  begin
    if Cancelled then
    begin
      Stats.FinishReason := 'cancelled';
      Break;
    end;
    if (MaxTokens > 0) and (Stats.ReplyTokens >= MaxTokens) then
    begin
      Stats.FinishReason := 'length';
      Break;
    end;
    P := Pos(' ', Reply);
    if P = 0 then P := Length(Reply);
    Word_ := Copy(Reply, 1, P);
    Delete(Reply, 1, P);
    if DelayMs > 0 then Sleep(DelayMs);
    Result := Result + Word_;
    Inc(Stats.ReplyTokens);
    if Stats.ReplyTokens = 1 then Stats.FirstTokenMs := MilliSecondsBetween(Now, T0);
    if Assigned(OnPiece) then OnPiece(Word_);
  end;
  if CutShort and (Stats.FinishReason = 'stop') then Stats.FinishReason := 'length';
  Stats.TotalMs := MilliSecondsBetween(Now, T0);
end;

{ threads }

procedure TLoadThread.Execute;
var
  T0: TDateTime;
  Err, Used: string;
begin
  T0 := Now;
  Err := '';
  Used := '';
  FHost.FRunLock.Acquire;
  try
    try
      if FHost.FEngine.Loaded then FHost.FEngine.Unload;
      FHost.FEngine.ResetCancel;
      FHost.FEngine.Load(FPath, FOpts);
      Used := FHost.FEngine.ChatFormatUsed;
    except
      on E: Exception do
      begin
        Err := E.Message;
        if Err = '' then Err := E.ClassName;
        try
          FHost.FEngine.Unload;
        except
        end;
      end;
    end;
  finally
    FHost.FRunLock.Release;
  end;
  FHost.FLock.Acquire;
  try
    FHost.FStatus.LoadMs := MilliSecondsBetween(Now, T0);
    if (Err = '') and (Used <> '') then FHost.FStatus.ChatFormat := Used;
    FHost.FStatus.Error := Err;
    FHost.FStatus.Activity := '';
    if Err = '' then
      FHost.FStatus.State := lhReady
    else
    begin
      FHost.FStatus.State := lhEmpty;
      FHost.FStatus.ModelId := '';
    end;
  finally
    FHost.FLock.Release;
  end;
end;

procedure TUnloadThread.Execute;
begin
  FHost.FEngine.Cancel;
  FHost.FRunLock.Acquire;
  try
    try
      FHost.FEngine.Unload;
    except
    end;
  finally
    FHost.FRunLock.Release;
  end;
  FHost.FLock.Acquire;
  try
    FHost.FStatus.State := lhEmpty;
    FHost.FStatus.ModelPath := '';
    FHost.FStatus.ModelId := '';
    FHost.FStatus.Activity := '';
    FHost.FStatus.HasLast := False;
    FHost.FStatus.HasBench := False;
    FHost.FStatus.Runs := 0;
  finally
    FHost.FLock.Release;
  end;
end;

procedure TBenchThread.Execute;
var
  Msgs: TLocalMsgs;
  Text, Err: string;
  Stats: TLocalGenStats;
  Ok: Boolean;
  PP, TG: Double;
begin
  SetLength(Msgs, 2);
  Msgs[0] := LocalMsg('system', LOCAL_BENCH_SYSTEM);
  Msgs[1] := LocalMsg('user', LOCAL_BENCH_USER);
  Ok := FHost.Run(Msgs, LOCAL_BENCH_TOKENS, 0.1, 'Benchmark', Text, Stats, Err);
  LocalSpeeds(LocalPromptRead(Stats), Stats.ReplyTokens, Stats.FirstTokenMs,
    Stats.TotalMs, PP, TG);
  FHost.FLock.Acquire;
  try
    FHost.FStatus.BenchRunning := False;
    FHost.FStatus.HasBench := Ok and (Stats.ReplyTokens > 0);
    FHost.FStatus.BenchPromptPerSec := PP;
    FHost.FStatus.BenchReplyPerSec := TG;
    FHost.FStatus.BenchReplyTokens := Stats.ReplyTokens;
    if Ok and (Stats.ReplyTokens = 0) then
      FHost.FStatus.BenchError := 'the model produced no tokens'
    else
      FHost.FStatus.BenchError := Err;
  finally
    FHost.FLock.Release;
  end;
end;

{ TLocalModelHost }

constructor TLocalModelHost.Create(AEngine: TLocalEngine; OwnsEngine: Boolean);
begin
  inherited Create;
  FEngine := AEngine;
  FOwnsEngine := OwnsEngine;
  FLock := TCriticalSection.Create;
  FRunLock := TCriticalSection.Create;
  FStatus.State := lhEmpty;
end;

destructor TLocalModelHost.Destroy;
begin
  Shutdown;
  if FOwnsEngine then FreeAndNil(FEngine);
  FreeAndNil(FRunLock);
  FreeAndNil(FLock);
  inherited;
end;

procedure TLocalModelHost.JoinThread;
begin
  if FThread = nil then Exit;
  FThread.WaitFor;
  FreeAndNil(FThread);
end;

procedure TLocalModelHost.WaitIdle;
begin
  JoinThread;
end;

procedure TLocalModelHost.SetState(S: TLocalHostState);
begin
  FLock.Acquire;
  try
    FStatus.State := S;
  finally
    FLock.Release;
  end;
end;

function TLocalModelHost.Status: TLocalHostStatus;
begin
  FLock.Acquire;
  try
    Result := FStatus;
  finally
    FLock.Release;
  end;
end;

function TLocalModelHost.Ready: Boolean;
var
  S: TLocalHostState;
begin
  S := Status.State;
  Result := (S = lhReady) or (S = lhBusy);
end;

function TLocalModelHost.LoadAsync(const ModelPath: string;
  const Opts: TLocalLoadOptions): Boolean;
var
  S: TLocalHostState;
  T: TLoadThread;
  O: TLocalLoadOptions;
begin
  Result := False;
  S := Status.State;
  if (S = lhLoading) or (S = lhUnloading) then Exit;
  if (FThread <> nil) and not FThread.Finished then
  begin
    { a benchmark: stop it, it has no use any more }
    FEngine.Cancel;
  end;
  JoinThread;
  O := Opts;
  O.NCtx := ClampCtx(O.NCtx);
  O.NGpuLayers := ClampGpuLayers(O.NGpuLayers);
  if O.NThreads < 0 then O.NThreads := 0;
  if not LocalChatFormatKnown(O.ChatFormat) then O.ChatFormat := LOCAL_FORMAT_AUTO;
  FEngine.Cancel;   { a generation for the model being replaced ends now }
  FLock.Acquire;
  try
    FStatus.State := lhLoading;
    FStatus.ModelPath := ModelPath;
    FStatus.ModelId := LocalModelId(ModelPath);
    FStatus.ChatFormat := O.ChatFormat;
    FStatus.NCtx := O.NCtx;
    FStatus.FileBytes := ModelBytes(ModelPath);
    FStatus.Error := '';
    FStatus.Activity := '';
    FStatus.HasLast := False;
    FStatus.HasBench := False;
    FStatus.BenchError := '';
    FStatus.Runs := 0;
    FStatus.LoadMs := 0;
  finally
    FLock.Release;
  end;
  T := TLoadThread.Create(True);
  T.FHost := Self;
  T.FPath := ModelPath;
  T.FOpts := O;
  FThread := T;
  T.Start;
  Result := True;
end;

procedure TLocalModelHost.UnloadAsync;
var
  T: TUnloadThread;
begin
  FEngine.Cancel;
  JoinThread;
  if Status.State = lhEmpty then Exit;
  SetState(lhUnloading);
  T := TUnloadThread.Create(True);
  T.FHost := Self;
  FThread := T;
  T.Start;
end;

procedure TLocalModelHost.Shutdown;
begin
  if FEngine = nil then Exit;
  UnloadAsync;
  JoinThread;
end;

procedure TLocalModelHost.Cancel;
begin
  FEngine.Cancel;
end;

function TLocalModelHost.CountFor(const Text: string): Integer;
begin
  Result := FEngine.CountTokens(Text);
  if Result <= 0 then Result := EstimateTokens(Text);
end;

procedure TLocalModelHost.Piece(const P: string);
begin
  FLock.Acquire;
  try
    Inc(FStatus.LiveTokens);
    if FStatus.LiveTokens = 1 then FFirstMs := MilliSecondsBetween(Now, FStart);
    FStatus.Activity := 'Generating: ' + IntToStr(FStatus.LiveTokens) + ' tokens';
  finally
    FLock.Release;
  end;
end;

function TLocalModelHost.Run(const Msgs: TLocalMsgs; MaxTokens: Integer;
  Temperature: Double; const What: string; out Text: string;
  out Stats: TLocalGenStats; out Err: string): Boolean;
var
  Fit: TLocalMsgs;
  Dropped, I, Prompt, Budget, NCtx: Integer;
  SysCut: Boolean;
  PP, TG: Double;
  Label_: string;
begin
  Result := False;
  Text := '';
  Err := '';
  Dropped := 0;
  Stats.PromptTokens := 0;
  Stats.PromptRead := 0;
  Stats.ReplyTokens := 0;
  Stats.FirstTokenMs := 0;
  Stats.TotalMs := 0;
  Stats.FinishReason := '';
  if Length(Msgs) = 0 then
  begin
    Err := 'the request has no messages';
    Exit;
  end;
  FRunLock.Acquire;
  try
    if (Status.State <> lhReady) or not FEngine.Loaded then
    begin
      Err := 'no model is loaded';
      Exit;
    end;
    FEngine.ResetCancel;
    NCtx := Status.NCtx;
    if What <> '' then Label_ := What else Label_ := 'Request';
    FLock.Acquire;
    try
      FStatus.State := lhBusy;
      FStatus.LiveTokens := 0;
      FStatus.Activity := Label_ + ': reading the prompt';
    finally
      FLock.Release;
    end;
    try
      try
        { leave room for an answer: the request's, when that is less than
          half the window, else the reserve }
        Budget := MaxTokens;
        if (Budget <= 0) or (Budget > NCtx div 2) then Budget := LOCAL_REPLY_RESERVE;
        if Budget > NCtx div 2 then Budget := NCtx div 2;
        Fit := FitMessages(Msgs, NCtx - Budget - 16, 8, CountFor, Dropped, SysCut);
        Prompt := 0;
        for I := 0 to High(Fit) do
          Prompt := Prompt + CountFor(Fit[I].Content) + 8;
        FStart := Now;
        FFirstMs := 0;
        Text := FEngine.Generate(Fit, ReplyBudget(NCtx, Prompt, MaxTokens),
          Temperature, Piece, Stats);
        { the host's own count and clock, whatever the engine filled in }
        if Stats.PromptTokens <= 0 then Stats.PromptTokens := Prompt;
        if Stats.TotalMs <= 0 then Stats.TotalMs := MilliSecondsBetween(Now, FStart);
        if Stats.FirstTokenMs <= 0 then Stats.FirstTokenMs := FFirstMs;
        if Stats.ReplyTokens <= 0 then Stats.ReplyTokens := Status.LiveTokens;
        if FEngine.Cancelled then
        begin
          Stats.FinishReason := 'cancelled';
          Err := 'cancelled';
        end
        else
          Result := True;
      except
        on E: Exception do
        begin
          Err := E.Message;
          if Err = '' then Err := E.ClassName;
        end;
      end;
    finally
      LocalSpeeds(LocalPromptRead(Stats), Stats.ReplyTokens, Stats.FirstTokenMs,
        Stats.TotalMs, PP, TG);
      FLock.Acquire;
      try
        if FStatus.State = lhBusy then FStatus.State := lhReady;
        FStatus.Activity := '';
        if Result then
        begin
          Inc(FStatus.Runs);
          FStatus.HasLast := True;
          FStatus.LastWhat := What;
          FStatus.Last := Stats;
          FStatus.LastPromptPerSec := PP;
          FStatus.LastReplyPerSec := TG;
          FStatus.LastDropped := Dropped;
          FStatus.Error := '';
        end
        else if Err <> 'cancelled' then
          FStatus.Error := Err;
      finally
        FLock.Release;
      end;
    end;
  finally
    FRunLock.Release;
  end;
end;

function TLocalModelHost.BenchmarkAsync: Boolean;
var
  T: TBenchThread;
begin
  Result := False;
  if not Ready then Exit;
  if (FThread <> nil) and not FThread.Finished then Exit;
  JoinThread;
  FLock.Acquire;
  try
    FStatus.BenchRunning := True;
    FStatus.BenchError := '';
  finally
    FLock.Release;
  end;
  T := TBenchThread.Create(True);
  T.FHost := Self;
  FThread := T;
  T.Start;
  Result := True;
end;

end.
