(*
  PasClaw.MCP.SignIn - OAuth sign-ins to MCP servers, run by a process that
  has no terminal: the gateway, for the web UI's MCP tab, the desktops'
  Needs you, and the agent's mcp_sign_in.

  `pasclaw mcp auth <name>` signs in from a terminal: it prints the
  authorize link, opens a browser and blocks until the browser comes back.
  Nothing else could start that, so a server added in the web UI or the
  desktop that wanted OAuth failed with a 401 and a hint to go and run a
  command -- and the agent, with none of its tools, could only say it did
  not know the server.

  Here a sign-in is started by a request and returns at once with the
  authorize link (TOAuthSignIn.Start: discovery, the client registration,
  the loopback listener). The caller sends a browser there -- the web UI
  opens it in a tab, the desktops in the system browser, the agent shows
  it as a link -- and a thread waits for the redirect (up to SignInWaitMs).
  When the tokens are stored, OnMCPSignedIn hears the server's name and the
  gateway connects it again, so its tools load without a restart.

  A browser on another machine than the gateway cannot reach the loopback
  redirect: its tab ends on an address that will not load. MCPSignInSubmit
  takes that address, pasted, as if the redirect had arrived.

  One sign-in per server at a time. Starting one while one is waiting gives
  back the waiting one (a second click, the agent and the web UI at once):
  its link stays good. A finished one stays listed, done or failed, until
  the next start.
*)
unit PasClaw.MCP.SignIn;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

uses
  SysUtils, Classes;

type
  TMCPSignInState = (msiNone, msiPending, msiDone, msiFailed);

  TMCPSignIn = record
    Name:         string;
    State:        TMCPSignInState;
    AuthorizeURL: string;   { where to send the browser (msiPending) }
    RedirectURI:  string;   { the loopback address the browser comes back to }
    Error:        string;   { msiFailed: why }
  end;

  { Called on the sign-in's own thread once a server's tokens are stored. }
  TMCPSignedInProc = procedure(const Name: string) of object;

const
  { How long a started sign-in waits for the person: long enough to make an
    account on the way. }
  SignInWaitMs = 10 * 60 * 1000;

var
  OnMCPSignedIn: TMCPSignedInProc = nil;

{ Start a sign-in to the MCP server Name at ServerURL, or give back the one
  already waiting for it. False with Err when the server cannot be signed
  in to (no OAuth metadata, no way to get a client id, no free port). }
function MCPSignInStart(const Name, ServerURL, ClientMetadataURL: string;
                        out Info: TMCPSignIn; out Err: string): Boolean;

{ Where Name's sign-in is; State = msiNone when none was started. }
function MCPSignInInfo(const Name: string): TMCPSignIn;

{ A pasted address the browser ended on, for Name's waiting sign-in. False
  with Err when none is waiting, or the address is not this sign-in's
  answer (it keeps waiting then). }
function MCPSignInSubmit(const Name, Address: string; out Err: string): Boolean;

{ Stop every waiting sign-in and wait for their threads; at shutdown. }
procedure MCPSignInShutdown;

function MCPSignInStateName(S: TMCPSignInState): string;

(* The system text for a chat while servers wait for a sign-in: their names,
   that their tools load once the person signs in, and how to get the link
   (mcp_sign_in when HaveTool). '' when Waiting is empty. Pure. *)
function MCPSignInNote(const Waiting: array of string; HaveTool: Boolean): string;

implementation

uses
  SyncObjs,
  PasClaw.Logger,
  PasClaw.MCP.OAuth;

type
  TSignInJob = class(TThread)
  public
    Name: string;
    Flow: TOAuthSignIn;
    State: TMCPSignInState;
    Error: string;
    constructor Create(AFlow: TOAuthSignIn);
    destructor Destroy; override;
  protected
    procedure Execute; override;
  end;

var
  GJobs: TList = nil;           { TSignInJob, owned }
  GLock: TCriticalSection = nil;

constructor TSignInJob.Create(AFlow: TOAuthSignIn);
begin
  inherited Create(True);
  FreeOnTerminate := False;
  Flow := AFlow;
  Name := AFlow.ServerName;
  State := msiPending;
end;

destructor TSignInJob.Destroy;
begin
  Flow.Free;
  inherited Destroy;
end;

procedure TSignInJob.Execute;
var
  Ok: Boolean;
  Err: string;
  Hook: TMCPSignedInProc;
begin
  Ok := False;
  Err := '';
  try
    if not Flow.WaitForRedirect(SignInWaitMs) then
    begin
      if Flow.Cancelled then Err := 'the sign-in was stopped'
      else Err := 'nobody signed in within ' + IntToStr(SignInWaitMs div 60000) +
                  ' minutes -- start it again';
    end
    else
      Ok := Flow.Finish(Err);
  except
    on E: Exception do
    begin
      Ok := False;
      Err := E.Message;
    end;
  end;
  GLock.Acquire;
  try
    if Ok then State := msiDone else State := msiFailed;
    Error := Err;
  finally
    GLock.Release;
  end;
  if Ok then
  begin
    LogInfo('mcp[%s] signed in', [Name]);
    try
      { read once: the gateway clears it as it stops, then waits for this
        thread (MCPSignInShutdown) before freeing what the hook uses }
      Hook := OnMCPSignedIn;
      if Assigned(Hook) and not Flow.Cancelled then Hook(Name);
    except
      on E: Exception do LogWarn('mcp[%s] after sign-in: %s', [Name, E.Message]);
    end;
  end
  else
    LogWarn('mcp[%s] sign-in failed: %s', [Name, Err]);
end;

function InfoOf(J: TSignInJob): TMCPSignIn;
begin
  Result := Default(TMCPSignIn);
  Result.Name := J.Name;
  Result.State := J.State;
  Result.Error := J.Error;
  if J.State = msiPending then
  begin
    Result.AuthorizeURL := J.Flow.AuthorizeURL;
    Result.RedirectURI := J.Flow.RedirectURI;
  end;
end;

{ Under GLock. }
function FindJob(const Name: string): TSignInJob;
var
  i: Integer;
begin
  Result := nil;
  if GJobs = nil then Exit;
  for i := 0 to GJobs.Count - 1 do
    if SameText(TSignInJob(GJobs[i]).Name, Name) then
      Exit(TSignInJob(GJobs[i]));
end;

function MCPSignInStart(const Name, ServerURL, ClientMetadataURL: string;
                        out Info: TMCPSignIn; out Err: string): Boolean;
var
  Flow: TOAuthSignIn;
  Old, Job: TSignInJob;
begin
  Result := False;
  Err := '';
  Info := Default(TMCPSignIn);
  Info.Name := Name;
  GLock.Acquire;
  try
    Old := FindJob(Name);
    if (Old <> nil) and (Old.State = msiPending) then
    begin
      Info := InfoOf(Old);
      Exit(True);
    end;
  finally
    GLock.Release;
  end;

  { Discovery and the registration are network round trips: not under the
    lock, so a status read does not wait on them. }
  Flow := TOAuthSignIn.Create(Name, ServerURL);
  if not Flow.Start(ClientMetadataURL, Err) then
  begin
    Flow.Free;
    Exit;
  end;

  Job := nil;
  GLock.Acquire;
  try
    Old := FindJob(Name);
    if (Old <> nil) and (Old.State = msiPending) then
    begin
      { another start got there while this one was registering }
      Info := InfoOf(Old);
      Result := True;
    end
    else
    begin
      if Old <> nil then GJobs.Remove(Old);
      Job := TSignInJob.Create(Flow);
      Flow := nil;
      GJobs.Add(Job);
      Info := InfoOf(Job);
      Result := True;
    end;
  finally
    GLock.Release;
  end;
  if Flow <> nil then Flow.Free;     { lost the race: its listener goes }
  if Job <> nil then
  begin
    { a finished one, replaced: its thread has returned }
    if Old <> nil then
    begin
      Old.WaitFor;
      Old.Free;
    end;
    LogInfo('mcp[%s] sign-in started; waiting on %s', [Name, Info.RedirectURI]);
    Job.Start;
  end;
end;

function MCPSignInInfo(const Name: string): TMCPSignIn;
var
  J: TSignInJob;
begin
  Result := Default(TMCPSignIn);
  Result.Name := Name;
  GLock.Acquire;
  try
    J := FindJob(Name);
    if J <> nil then Result := InfoOf(J);
  finally
    GLock.Release;
  end;
end;

function MCPSignInSubmit(const Name, Address: string; out Err: string): Boolean;
var
  J: TSignInJob;
begin
  Result := False;
  Err := '';
  GLock.Acquire;
  try
    J := FindJob(Name);
    if (J = nil) or (J.State <> msiPending) then
    begin
      Err := 'no sign-in to ' + Name + ' is waiting -- start it again';
      Exit;
    end;
    { under the lock: the job cannot finish and be replaced meanwhile }
    Result := J.Flow.SubmitRedirect(Address, Err);
  finally
    GLock.Release;
  end;
end;

procedure MCPSignInShutdown;
var
  L: TList;
  i: Integer;
begin
  if GLock = nil then Exit;
  GLock.Acquire;
  try
    L := GJobs;
    GJobs := TList.Create;
    for i := 0 to L.Count - 1 do TSignInJob(L[i]).Flow.Cancel;
  finally
    GLock.Release;
  end;
  for i := 0 to L.Count - 1 do
  begin
    TSignInJob(L[i]).WaitFor;
    TSignInJob(L[i]).Free;
  end;
  L.Free;
end;

function MCPSignInStateName(S: TMCPSignInState): string;
begin
  case S of
    msiPending: Result := 'pending';
    msiDone:    Result := 'done';
    msiFailed:  Result := 'failed';
  else
    Result := 'none';
  end;
end;

function MCPSignInNote(const Waiting: array of string; HaveTool: Boolean): string;
var
  i: Integer;
  Names: string;
begin
  Result := '';
  if Length(Waiting) = 0 then Exit;
  Names := '';
  for i := 0 to High(Waiting) do
  begin
    if Names <> '' then Names := Names + ', ';
    Names := Names + Waiting[i];
  end;
  Result := #10#10'## MCP servers waiting for a sign-in'#10 +
    'These MCP servers are configured but need the user to sign in (OAuth) ' +
    'before their tools load: ' + Names + '. You cannot sign in for the user. ';
  if HaveTool then
    Result := Result +
      'When the user wants one of them, call mcp_sign_in with its name and give ' +
      'the user the link it returns; once they have signed in, the server''s ' +
      'tools load by themselves (find them with tool_search if they are deferred).'
  else
    Result := Result +
      'When the user wants one of them, tell them to sign in from the MCP tab ' +
      'of the web UI''s Settings, or Needs you on the desktop.';
end;

initialization
  GLock := TCriticalSection.Create;
  GJobs := TList.Create;

finalization
  MCPSignInShutdown;
  FreeAndNil(GJobs);
  FreeAndNil(GLock);

end.
