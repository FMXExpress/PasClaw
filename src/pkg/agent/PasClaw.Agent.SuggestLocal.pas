(*
  PasClaw.Agent.SuggestLocal - the next-prompt guess in the terminal.

  The gateway makes the guess for its clients (POST /v1/suggest,
  PasClaw.Gateway.Server); `pasclaw agent` and `pasclaw tui` in line mode,
  running their own loop with no gateway, make it here, the same way the
  route's "recent" context does: SuggestInstruction as the system prompt,
  BuildRecentSuggestMessages (the last reply and the user's recent prompts,
  not the whole session), thinking off, SuggestMaxOutputTokens out, no
  tools, the answer through CleanSuggestion. Never on the relay: a worker
  would be handed a job for a grey hint. Nothing is saved.

  The terminal waits for it before the next prompt, on a thread of its
  own, at most SuggestTerminalWaitMs -- and not at all once a key is
  waiting (the person has started typing). A call still running then is
  left to finish by itself and thrown away. An attached terminal
  (`pasclaw agent --attach`, PasClaw.Cmd.Attach) asks the gateway's route
  instead, through the same wait (SuggestWithin). Synchronous rather than
  filling the ghost in while the line is being edited: the line editor
  reads keys with a blocking read and would need a second input source to
  redraw on.
*)
unit PasClaw.Agent.SuggestLocal;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

uses
  SysUtils, Classes, SyncObjs,
  PasClaw.Providers.Types,
  PasClaw.Providers.Intf;

const
  { how long the terminal's next prompt waits for a guess }
  SuggestTerminalWaitMs = 8000;

type
  { True: stop waiting now (a key is waiting). }
  TSuggestStopFunc = function: Boolean;

  (* Where a guess comes from: Make runs on a thread of its own, so it
     must not touch anything the caller goes on using -- an attached
     terminal's source makes its own gateway client. *)
  TSuggestSource = class
  public
    function Make: string; virtual; abstract;
  end;

(* Source.Make on its own thread, waited for at most WaitMs; Stop (nil:
   none) is asked every 50 ms and True gives up at once. '' when it gave
   up, or Make raised. Takes Source: it is freed when Make is done, by
   this call or -- given up on -- by the thread. *)
function SuggestWithin(Source: TSuggestSource; WaitMs: Integer;
  Stop: TSuggestStopFunc): string;

{ Stop for SuggestWithin at a terminal: a key is waiting. }
function SuggestKeyWaiting: Boolean;

(* The guess after Msgs' last reply, made on Prov / Model as the gateway's
   "recent" context makes it. '' when Prov is nil or the relay, the
   history does not end in a reply, the call fails, raises or asks for a
   tool, or nothing is left after cleaning. *)
function LocalSuggestion(const Prov: ILLMProvider; const Model: string;
  const Msgs: array of TMessage; History: Integer): string;

(* LocalSuggestion on its own thread, waited for at most WaitMs; Stop
   (nil: none) is asked every 50 ms and True gives up at once. '' when it
   gave up. *)
function LocalSuggestionWithin(const Prov: ILLMProvider; const Model: string;
  const Msgs: array of TMessage; History, WaitMs: Integer;
  Stop: TSuggestStopFunc): string;

(* What the REPL's next prompt shows after a turn that answered: '' unless
   Enabled (prompt_suggestions.enabled) and stdin is a terminal -- never a
   call for a piped or scripted run. Waits SuggestTerminalWaitMs at most,
   and not once a key is waiting. *)
function TerminalSuggestion(Enabled: Boolean; const Prov: ILLMProvider;
  const Model: string; const Msgs: array of TMessage; History: Integer): string;

implementation

uses
  PasClaw.Agent.Suggest,
  PasClaw.Providers.Relay,   { IsRelayProvider }
  PasClaw.LineEdit;          { InputIsTerminal, InputWaiting, KeyWatchBegin/End }

function LocalSuggestion(const Prov: ILLMProvider; const Model: string;
  const Msgs: array of TMessage; History: Integer): string;
var
  Opts: TChatOptions;
  Resp: TLLMResponse;
  CallMsgs: TMessageArray;
  NoTools: array of TToolDefinition;
begin
  Result := '';
  if (Prov = nil) or IsRelayProvider(Prov) then Exit;
  if not SuggestEligible(Msgs) then Exit;
  Opts := DefaultChatOptions;
  Opts.MaxTokens     := SuggestMaxOutputTokens;
  Opts.ThinkingLevel := 'off';
  Opts.Kind          := SuggestKind;
  Opts.SystemPrompt  := SuggestInstruction;
  CallMsgs := BuildRecentSuggestMessages(Msgs, History);
  SetLength(NoTools, 0);
  try
    Resp := Prov.Chat(CallMsgs, NoTools, Model, Opts);
  except
    Exit;
  end;
  if (Resp.StatusCode <> 0) and ((Resp.StatusCode < 200) or (Resp.StatusCode > 299)) then
    Exit;
  if Length(Resp.ToolCalls) > 0 then Exit;   { a reply that wants a tool is not a guess }
  Result := CleanSuggestion(Resp.Content);
end;

type
  (* What the caller and the thread share. Whichever lets go last frees
     it, and the source with it: the caller once it has the answer, the
     thread when the caller gave up first. *)
  TSuggestJob = class
    Lock: TCriticalSection;
    Done, Abandoned: Boolean;
    Answer: string;
    Source: TSuggestSource;
    constructor Create(ASource: TSuggestSource);
    destructor Destroy; override;
  end;

  TSuggestThread = class(TThread)
  private
    FJob: TSuggestJob;
  protected
    procedure Execute; override;
  public
    constructor Create(Job: TSuggestJob);
  end;

  { LocalSuggestion's arguments, copied for the thread }
  TLocalSource = class(TSuggestSource)
  private
    FProv: ILLMProvider;
    FModel: string;
    FMsgs: TMessageArray;
    FHistory: Integer;
  public
    constructor Create(const Prov: ILLMProvider; const Model: string;
      const Msgs: array of TMessage; History: Integer);
    function Make: string; override;
  end;

constructor TSuggestJob.Create(ASource: TSuggestSource);
begin
  inherited Create;
  Lock := TCriticalSection.Create;
  Source := ASource;
end;

destructor TSuggestJob.Destroy;
begin
  Source.Free;
  Lock.Free;
  inherited;
end;

constructor TSuggestThread.Create(Job: TSuggestJob);
begin
  FJob := Job;
  FreeOnTerminate := True;
  inherited Create(False);
end;

procedure TSuggestThread.Execute;
var
  S: string;
  FreeIt: Boolean;
begin
  S := '';
  try
    S := FJob.Source.Make;
  except
    S := '';
  end;
  FJob.Lock.Acquire;
  try
    FJob.Answer := S;
    FJob.Done := True;
    FreeIt := FJob.Abandoned;
  finally
    FJob.Lock.Release;
  end;
  if FreeIt then FJob.Free;
end;

constructor TLocalSource.Create(const Prov: ILLMProvider; const Model: string;
  const Msgs: array of TMessage; History: Integer);
var
  i: Integer;
begin
  inherited Create;
  FProv := Prov;
  FModel := Model;
  SetLength(FMsgs, Length(Msgs));
  for i := 0 to High(Msgs) do FMsgs[i] := Msgs[i];
  FHistory := History;
end;

function TLocalSource.Make: string;
begin
  Result := LocalSuggestion(FProv, FModel, FMsgs, FHistory);
end;

function SuggestWithin(Source: TSuggestSource; WaitMs: Integer;
  Stop: TSuggestStopFunc): string;
var
  Job: TSuggestJob;
  Waited: Integer;
  Finished: Boolean;
begin
  Result := '';
  if Source = nil then Exit;
  Job := TSuggestJob.Create(Source);
  try
    TSuggestThread.Create(Job);
  except
    Job.Free;
    Exit;
  end;
  Waited := 0;
  { a key typed while we wait must be seen at once, not at Enter }
  KeyWatchBegin;
  try
  while True do
  begin
    Job.Lock.Acquire;
    try
      Finished := Job.Done;
      if Finished then Result := Job.Answer
      else if (Waited >= WaitMs) or (Assigned(Stop) and Stop()) then
        Job.Abandoned := True;
      if Finished or Job.Abandoned then Break;
    finally
      Job.Lock.Release;
    end;
    Sleep(50);
    Inc(Waited, 50);
  end;
  finally
    KeyWatchEnd;
  end;
  { given up: the thread frees the job when Make returns }
  if Finished then Job.Free;
end;

function LocalSuggestionWithin(const Prov: ILLMProvider; const Model: string;
  const Msgs: array of TMessage; History, WaitMs: Integer;
  Stop: TSuggestStopFunc): string;
begin
  Result := '';
  if (Prov = nil) or IsRelayProvider(Prov) or not SuggestEligible(Msgs) then Exit;
  Result := SuggestWithin(TLocalSource.Create(Prov, Model, Msgs, History), WaitMs, Stop);
end;

function SuggestKeyWaiting: Boolean;
begin
  Result := InputWaiting;
end;

function TerminalSuggestion(Enabled: Boolean; const Prov: ILLMProvider;
  const Model: string; const Msgs: array of TMessage; History: Integer): string;
begin
  Result := '';
  if not Enabled or not InputIsTerminal then Exit;
  Result := LocalSuggestionWithin(Prov, Model, Msgs, History,
                                  SuggestTerminalWaitMs, SuggestKeyWaiting);
end;

end.
