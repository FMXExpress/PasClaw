(*
  PasClaw.Desktop.Events - the desktop's event bus.

  The clients used to poll: refresh the tree, re-read the app manifest, tail a
  job log on a timer. That is fine for a board that changes when you click it,
  and wrong for one an agent is editing while you watch. This is the push side.

  Shape: an in-process fan-out to N subscribers, each holding a bounded queue.
  A subscriber is one connected SSE reader (GET /v1/desktop/events). Events are
  small JSON objects:

    {"type":"job","project":"spam-filter","task":"T0001","id":"J0001",
     "status":"running","seq":42,"ts":"..."}

  Design decisions worth stating:

  - BOUNDED QUEUES, OLDEST DROPPED. A browser tab that stops reading must not
    grow the server's memory without limit. When a queue overflows the
    subscriber gets a `{"type":"gap"}` marker instead of the lost events, and
    the client's answer to a gap is to refetch what it displays. Losing an
    event must never be able to wedge the gateway.

  - MONOTONIC seq. A client that reconnects sends Last-Event-ID; anything it
    missed while disconnected shows up as a gap, and it refetches. We do not
    keep a replay buffer: the state is on disk and cheap to re-read, so
    replay would be more machinery for less certainty.

  - PUBLISHING IS NON-BLOCKING and safe from any thread. Job progress arrives
    on agent threads, app exits on drain threads, and file changes on request
    threads.
*)
unit PasClaw.Desktop.Events;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

uses
  SysUtils, Classes, SyncObjs;

type
  { A subscriber handle. Created by DesktopSubscribe, freed by
    DesktopUnsubscribe. }
  TEventSubscriber = class
  private
    FQueue: TStringList;
    FLock: TCriticalSection;
    FDropped: Boolean;
    FSignal: TEvent;
  public
    (* Who this reader is, as the browser names itself on connect.

       A desktop command reaches EVERY connected screen, which is what
       you want for "tile the windows" -- every screen tidies. It is not
       what you want for "build me an app": two tabs open meant two
       build turns for the same project, racing on the same app
       directory and the same session file (reproduced: one command,
       two identical turns, and one turn's history lost). Side-effecting
       actions need exactly one executor, so the server names one and
       the clients compare. *)
    ClientId: string;
    (* This reader can show the agent its screen and act on it for it
       (the screen tools, PasClaw.Desktop.Screen): it said so on connect
       (GET /v1/desktop/events?ui=1). The native desktop and the browser
       desktop do; Studio does not. *)
    Screen: Boolean;
    { Its "Agent clicks and typing" switch, set to allowed: a click or
      typing on this screen needs nobody's say-so while it is on. Set by
      the desktop (POST /v1/desktop/screen-auto); read under the lock. }
    ScreenAuto: Boolean;
    (* What this screen does beyond the three tools, as it said on connect
       (&uicaps=point,numbers,takeover,changed), lower case with a comma
       at each end: ",point,numbers,". A desktop from before these says
       nothing, and the tools then say what it cannot do rather than
       pretend. *)
    ScreenCaps: string;
    (* This reader offers the computer it runs on to the screen_* tools
       (PasClaw.Desktop.Computer): 1 to look (screenshots, the window
       list), 2 to look and act. Said on connect (?computer=look|act);
       Studio's "Let PasClaw use this computer". 0 for every other
       reader. ComputerId names it in a computer_request (a passive
       reader has no ClientId), ComputerName is the name it gave
       (&computer_name=), shown to the model and in the tools' results. *)
    Computer: Integer;
    ComputerId: string;
    ComputerName: string;
    constructor Create;
    destructor Destroy; override;
    { Take up to Max queued events. Returns '' when there is nothing. Each
      returned line is one complete JSON object. }
    function Drain(Max: Integer = 64): TStringList;   { caller frees }
    { Block until an event arrives or the timeout expires. Lets an SSE
      handler sleep instead of spinning. }
    function WaitFor(TimeoutMs: Cardinal): Boolean;
  end;

(* Passive: a reader that only watches -- the web UI's chat, which reloads
   an app pane on app-updated. It receives every event, but it is not a
   desktop: it gets no client id, so it is never the one screen a desktop
   command names to carry out its side effects (DesktopPrimaryClient), and
   it is not counted by DesktopSubscriberCount, so a permission question
   with nobody to show it to is still refused at once rather than left
   waiting on a reader that does not draw questions. *)
function DesktopSubscribe(Passive: Boolean = False;
  Screen: Boolean = False; const ScreenCaps: string = '';
  Computer: Integer = 0; const ComputerName: string = ''): TEventSubscriber;
procedure DesktopUnsubscribe(Sub: TEventSubscriber);

(* The desktop the screen tools act on: the oldest connected reader that
   offered its screen (Screen above). '' when none is connected -- the
   tools are not offered then. *)
function DesktopScreenClient: string;
{ Set the screen's ask-first switch; False when no such reader. }
function DesktopSetScreenAuto(const ClientId: string; On: Boolean): Boolean;
{ Is that screen's switch on? False for an unknown reader. }
function DesktopScreenAuto(const ClientId: string): Boolean;
(* Did that screen say it can do Cap -- point (highlight a control),
   numbers (numbered badges, click by number), takeover (pause when the
   person uses the mouse or keyboard), changed (say whether a click
   changed anything)? False for an unknown reader. *)
function DesktopScreenCan(const ClientId, Cap: string): Boolean;

(* The computer the screen_* tools act on when a client offers one: the
   reader that offered it most recently (the last to connect, or to turn
   the switch on, which reconnects). '' when none does. Level: 1 look,
   2 look and act. *)
function DesktopComputerClient(out Name: string; out Level: Integer): string;
{ Is the reader that offered computer Id still connected? }
function DesktopComputerConnected(const Id: string): Boolean;
(* Every reader of the feed, the passive ones (the web UI's chat) too. *)
function EventReaderCount: Integer;
{ Connected desktops -- passive readers are not counted. }
function DesktopSubscriberCount: Integer;
(* The "seq" of the last event published. A snapshot stamped with it lets a
   reader tell which of its events came after the snapshot was taken. *)
function EventSeqNow: Int64;

{ Publish a raw JSON object (without the trailing newline). Adds seq + ts. }
procedure PublishRaw(const JSONObj: string);

{ Typed helpers -- every caller in the tree uses one of these rather than
  hand-building JSON, so the event vocabulary stays discoverable. }
procedure PublishProjects;                                  { the board changed }
procedure PublishProject(const Project: string);

(* Ask the connected desktops to DO something -- tile the windows, open an
   app, change the theme.

   The other events report that something happened; this one asks. It
   exists because a tool runs in the gateway and the windows live in a
   browser: the agent cannot touch them directly, but the desktop is
   already listening here, so a command on the same feed reaches it.

   Any session can send one -- the shell chat, the Agent Console, a cron
   job that tidies the screen at nine every morning -- rather than only
   the one window that happens to own a conversation.

   ActionsJSON is a JSON array of {"do":...} objects, forwarded verbatim
   for the client to interpret: the vocabulary belongs to the desktop
   that executes it, and duplicating it here would create two lists to
   keep in step. *)
procedure PublishDesktopCommand(const ActionsJSON: string);

(* Which connected desktop should carry out the side-effecting half of a
   command. The oldest live subscriber -- arbitrary but STABLE, which is
   the property that matters: every command in a session lands on the
   same screen rather than scattering builds across tabs. '' when
   nothing is connected. *)
function DesktopPrimaryClient: string;

procedure PublishTask(const Project, TaskId, Status: string);
procedure PublishJob(const Project, TaskId, JobId, Status: string);
procedure PublishJobLog(const Project, TaskId, JobId, Line: string);
procedure PublishApp(const Project, State: string; Port: Integer);
procedure PublishPage(const PageId, Title: string; Sources: Integer);
procedure PublishWorkspace(const Name: string);

(* Progress while a research page is being built.

   A deep-research turn runs for minutes across many searches and fetches,
   and a spinner that says nothing for that long is indistinguishable from a
   hang. This carries what the agent is doing RIGHT NOW -- which tool, on
   what -- so the progress dialog shows work rather than patience. *)
procedure PublishPageProgress(const Phase, Detail: string);

(* A turn that is WAITING, not running.

   Same-session turns serialize on the session turn lock, and the queued
   tab's POST simply blocks -- which the browser paints exactly like a
   running turn. Nine silent seconds of "Stop" with no output reads as a
   hang. This names the one client whose turn is parked (as the browser
   named itself on connect) so that screen -- and only that screen -- can
   say "waiting for another turn on this conversation" instead. *)
procedure PublishTurnQueued(const SessionId, ClientId: string);

(* A standing agent's state changed -- it started a turn, finished one,
   or was messaged. Carries only the NAME: run state and pending count
   are read live, so an event that carried them would be stale the
   moment it was queued. The roster re-reads the agent instead. *)
procedure PublishAgent(const Name: string);

(* One line of live narration from inside an agent's run -- the tool it
   is calling and a short detail. This is what keeps an agent's chat
   window alive WHILE it works: the session is only persisted when the
   turn ends, so without these frames a watching window re-reads an
   unchanged file until the run is over and appears frozen. Same
   pattern as page-progress, same bus. *)
procedure PublishAgentActivity(const Name, Tool, Detail: string);

(* A project's app changed through the agent -- the `project` tool's
   action="app", or a file tool writing into projects/<p>/app/ -- in the
   conversation Session ('' when the turn named none). A window or pane
   showing that app reloads it. *)
procedure PublishAppUpdated(const Project, Session: string);

(* An app that is not in a frame has unsaved work in it, or no longer has
   (PUT /v1/apps/<p>/dirty, from its SDK). A desktop showing the app holds
   a reload over unsaved work and offers it instead. *)
procedure PublishAppDirty(const Project: string; Dirty: Boolean);

(* Conversation Session is now linked to Project (TSessionMeta.Project): a
   client showing that conversation shows the project's app beside it. *)
procedure PublishSessionProject(const Project, Session: string);

implementation

uses
  PasClaw.Utils,
  PasClaw.JSON;

const
  MaxQueued = 256;   { per subscriber, then oldest-dropped + gap marker }

var
  GLock: TCriticalSection = nil;
  GSubs: TList = nil;
  GSeq: Int64 = 0;
  { Names for connected desktops. Server-assigned rather than
    browser-chosen, so two tabs cannot claim the same one. }
  GClientSeq: Int64 = 0;
  { Names for readers that offer their computer: "c1", "c2"... }
  GComputerSeq: Int64 = 0;

{ ------------------------------------------------------------ subscriber -- }

constructor TEventSubscriber.Create;
begin
  inherited Create;
  FQueue := TStringList.Create;
  FLock := TCriticalSection.Create;
  FSignal := TEvent.Create(nil, False, False, '');
end;

destructor TEventSubscriber.Destroy;
begin
  FreeAndNil(FSignal);
  FreeAndNil(FQueue);
  FreeAndNil(FLock);
  inherited;
end;

function TEventSubscriber.Drain(Max: Integer): TStringList;
var
  I, N: Integer;
begin
  Result := TStringList.Create;
  FLock.Acquire;
  try
    if FDropped then
    begin
      { Tell the client it missed something BEFORE handing it the events it
        did get, so it refetches and then applies the newer ones. }
      Result.Add('{"type":"gap"}');
      FDropped := False;
    end;
    N := FQueue.Count;
    if N > Max then N := Max;
    for I := 0 to N - 1 do
      Result.Add(FQueue[I]);
    for I := N - 1 downto 0 do
      FQueue.Delete(I);
  finally
    FLock.Release;
  end;
end;

function TEventSubscriber.WaitFor(TimeoutMs: Cardinal): Boolean;
begin
  Result := FSignal.WaitFor(TimeoutMs) = wrSignaled;
end;

{ --------------------------------------------------------------- fan-out -- }

function DesktopSubscribe(Passive: Boolean; Screen: Boolean;
  const ScreenCaps: string; Computer: Integer;
  const ComputerName: string): TEventSubscriber;
var
  N: string;
  I: Integer;
begin
  Result := TEventSubscriber.Create;
  if (Computer = 1) or (Computer = 2) then
  begin
    Result.Computer := Computer;
    { a name to show, not to trust: printable, short }
    N := '';
    for I := 1 to Length(ComputerName) do
      if ComputerName[I] >= ' ' then N := N + ComputerName[I];
    N := Trim(Copy(N, 1, 64));
    if N = '' then N := 'this computer';
    Result.ComputerName := N;
  end;
  { a passive reader is not a desktop, so it has no screen to offer }
  Result.Screen := Screen and not Passive;
  if Result.Screen then
    Result.ScreenCaps := ',' + LowerCase(StringReplace(Trim(ScreenCaps), ' ', '',
                                                       [rfReplaceAll])) + ',';
  GLock.Acquire;
  try
    if not Passive then
    begin
      Inc(GClientSeq);
      Result.ClientId := 'd' + IntToStr(GClientSeq);
    end;
    if Result.Computer > 0 then
    begin
      Inc(GComputerSeq);
      Result.ComputerId := 'c' + IntToStr(GComputerSeq);
    end;
    GSubs.Add(Result);
  finally
    GLock.Release;
  end;
end;

procedure DesktopUnsubscribe(Sub: TEventSubscriber);
var
  I: Integer;
begin
  if Sub = nil then Exit;
  GLock.Acquire;
  try
    I := GSubs.IndexOf(Sub);
    if I >= 0 then GSubs.Delete(I);
  finally
    GLock.Release;
  end;
  Sub.Free;
end;

function EventReaderCount: Integer;
begin
  Result := 0;
  if GSubs = nil then Exit;
  GLock.Acquire;
  try
    Result := GSubs.Count;
  finally
    GLock.Release;
  end;
end;

function EventSeqNow: Int64;
begin
  Result := 0;
  if GSubs = nil then Exit;
  GLock.Acquire;
  try
    Result := GSeq;
  finally
    GLock.Release;
  end;
end;

function DesktopSubscriberCount: Integer;
var
  I: Integer;
begin
  Result := 0;
  GLock.Acquire;
  try
    for I := 0 to GSubs.Count - 1 do
      if TEventSubscriber(GSubs[I]).ClientId <> '' then Inc(Result);
  finally
    GLock.Release;
  end;
end;

procedure PublishRaw(const JSONObj: string);
var
  I: Integer;
  Sub: TEventSubscriber;
  Line, Body: string;
  Seq: Int64;
begin
  if GSubs = nil then Exit;
  { Nobody listening is the common case (a headless gateway); do no work. }
  GLock.Acquire;
  try
    if GSubs.Count = 0 then Exit;
    Inc(GSeq);
    Seq := GSeq;
  finally
    GLock.Release;
  end;

  Body := Trim(JSONObj);
  if (Body = '') or (Body[1] <> '{') then Exit;
  { Splice seq + ts in rather than reparsing: these events are emitted on hot
    paths (a job log line at a time) and a parse per event per subscriber is
    a cost with no upside. }
  Line := '{"seq":' + IntToStr(Seq) + ',"ts":"' + NowIsoUtc + '",' +
          Copy(Body, 2, MaxInt);

  GLock.Acquire;
  try
    for I := 0 to GSubs.Count - 1 do
    begin
      Sub := TEventSubscriber(GSubs[I]);
      Sub.FLock.Acquire;
      try
        if Sub.FQueue.Count >= MaxQueued then
        begin
          { Drop the OLDEST: a slow reader should still receive the newest
            state, which is what it will render. }
          Sub.FQueue.Delete(0);
          Sub.FDropped := True;
        end;
        Sub.FQueue.Add(Line);
      finally
        Sub.FLock.Release;
      end;
      Sub.FSignal.SetEvent;
    end;
  finally
    GLock.Release;
  end;
end;

{ ---------------------------------------------------------------- typed -- }

function Esc(const S: string): string;
begin
  Result := JsonEscape(S);
end;

procedure PublishProjects;
begin
  PublishRaw('{"type":"projects"}');
end;

procedure PublishProject(const Project: string);
begin
  PublishRaw('{"type":"project","project":"' + Esc(Project) + '"}');
end;

function DesktopPrimaryClient: string;
var
  I: Integer;
  Sub: TEventSubscriber;
begin
  Result := '';
  GLock.Acquire;
  try
    for I := 0 to GSubs.Count - 1 do
    begin
      Sub := TEventSubscriber(GSubs[I]);
      if (Sub <> nil) and (Sub.ClientId <> '') then
      begin
        Result := Sub.ClientId;
        Exit;
      end;
    end;
  finally
    GLock.Release;
  end;
end;

function DesktopScreenClient: string;
var
  I: Integer;
  Sub: TEventSubscriber;
begin
  Result := '';
  GLock.Acquire;
  try
    for I := 0 to GSubs.Count - 1 do
    begin
      Sub := TEventSubscriber(GSubs[I]);
      if (Sub <> nil) and Sub.Screen and (Sub.ClientId <> '') then
      begin
        Result := Sub.ClientId;
        Exit;
      end;
    end;
  finally
    GLock.Release;
  end;
end;

function DesktopSetScreenAuto(const ClientId: string; On: Boolean): Boolean;
var
  I: Integer;
  Sub: TEventSubscriber;
begin
  Result := False;
  if ClientId = '' then Exit;
  GLock.Acquire;
  try
    for I := 0 to GSubs.Count - 1 do
    begin
      Sub := TEventSubscriber(GSubs[I]);
      if (Sub <> nil) and Sub.Screen and (Sub.ClientId = ClientId) then
      begin
        Sub.ScreenAuto := On;
        Exit(True);
      end;
    end;
  finally
    GLock.Release;
  end;
end;

function DesktopScreenAuto(const ClientId: string): Boolean;
var
  I: Integer;
  Sub: TEventSubscriber;
begin
  Result := False;
  if ClientId = '' then Exit;
  GLock.Acquire;
  try
    for I := 0 to GSubs.Count - 1 do
    begin
      Sub := TEventSubscriber(GSubs[I]);
      if (Sub <> nil) and (Sub.ClientId = ClientId) then
        Exit(Sub.Screen and Sub.ScreenAuto);
    end;
  finally
    GLock.Release;
  end;
end;

function DesktopScreenCan(const ClientId, Cap: string): Boolean;
var
  I: Integer;
  Sub: TEventSubscriber;
begin
  Result := False;
  if (ClientId = '') or (Cap = '') then Exit;
  GLock.Acquire;
  try
    for I := 0 to GSubs.Count - 1 do
    begin
      Sub := TEventSubscriber(GSubs[I]);
      if (Sub <> nil) and (Sub.ClientId = ClientId) then
        Exit(Sub.Screen and (Pos(',' + LowerCase(Cap) + ',', Sub.ScreenCaps) > 0));
    end;
  finally
    GLock.Release;
  end;
end;

function DesktopComputerClient(out Name: string; out Level: Integer): string;
var
  I: Integer;
  Sub: TEventSubscriber;
begin
  Result := '';
  Name := '';
  Level := 0;
  GLock.Acquire;
  try
    { newest first: the one that offered most recently wins }
    for I := GSubs.Count - 1 downto 0 do
    begin
      Sub := TEventSubscriber(GSubs[I]);
      if (Sub <> nil) and (Sub.Computer > 0) and (Sub.ComputerId <> '') then
      begin
        Result := Sub.ComputerId;
        Name := Sub.ComputerName;
        Level := Sub.Computer;
        Exit;
      end;
    end;
  finally
    GLock.Release;
  end;
end;

function DesktopComputerConnected(const Id: string): Boolean;
var
  I: Integer;
begin
  Result := False;
  if Id = '' then Exit;
  GLock.Acquire;
  try
    for I := 0 to GSubs.Count - 1 do
      if TEventSubscriber(GSubs[I]).ComputerId = Id then Exit(True);
  finally
    GLock.Release;
  end;
end;

procedure PublishDesktopCommand(const ActionsJSON: string);
var
  Body, Target: string;
begin
  Body := Trim(ActionsJSON);
  { An empty or non-array payload would reach the client as a command it
    cannot read; refuse it here rather than make every desktop defend. }
  if (Body = '') or (Body[1] <> '[') then Exit;
  (* Every screen gets the command -- "tile the windows" should tidy all
     of them. "target" names the ONE screen allowed to run the actions
     that have consequences beyond the glass: starting a build, opening
     a page. Without it, two tabs meant two builds of the same project,
     racing on one app directory and one session file. *)
  Target := DesktopPrimaryClient;
  PublishRaw('{"type":"desktop-command","target":"' + Esc(Target) +
             '","actions":' + Body + '}');
end;

procedure PublishTask(const Project, TaskId, Status: string);
begin
  PublishRaw('{"type":"task","project":"' + Esc(Project) +
             '","task":"' + Esc(TaskId) +
             '","status":"' + Esc(Status) + '"}');
end;

procedure PublishJob(const Project, TaskId, JobId, Status: string);
begin
  PublishRaw('{"type":"job","project":"' + Esc(Project) +
             '","task":"' + Esc(TaskId) +
             '","id":"' + Esc(JobId) +
             '","status":"' + Esc(Status) + '"}');
end;

procedure PublishJobLog(const Project, TaskId, JobId, Line: string);
begin
  PublishRaw('{"type":"joblog","project":"' + Esc(Project) +
             '","task":"' + Esc(TaskId) +
             '","id":"' + Esc(JobId) +
             '","line":"' + Esc(Line) + '"}');
end;

procedure PublishApp(const Project, State: string; Port: Integer);
begin
  PublishRaw('{"type":"app","project":"' + Esc(Project) +
             '","state":"' + Esc(State) +
             '","port":' + IntToStr(Port) + '}');
end;

procedure PublishPage(const PageId, Title: string; Sources: Integer);
begin
  PublishRaw('{"type":"page","id":"' + Esc(PageId) +
             '","title":"' + Esc(Title) +
             '","sources":' + IntToStr(Sources) + '}');
end;

procedure PublishWorkspace(const Name: string);
begin
  PublishRaw('{"type":"workspace","name":"' + Esc(Name) + '"}');
end;

procedure PublishPageProgress(const Phase, Detail: string);
begin
  { Detail is bounded here rather than at the call site: a tool argument can
    be a whole document, and this is a status line, not a log. }
  PublishRaw('{"type":"page-progress","phase":"' + Esc(Phase) +
             '","detail":"' + Esc(Copy(Detail, 1, 200)) + '"}');
end;

procedure PublishTurnQueued(const SessionId, ClientId: string);
begin
  PublishRaw('{"type":"turn-queued","session":"' + Esc(SessionId) +
             '","client":"' + Esc(ClientId) + '"}');
end;

procedure PublishAgent(const Name: string);
begin
  PublishRaw('{"type":"agent","name":"' + Esc(Name) + '"}');
end;

procedure PublishAppUpdated(const Project, Session: string);
begin
  PublishRaw('{"type":"app-updated","project":"' + Esc(Project) +
             '","session":"' + Esc(Session) + '"}');
end;

procedure PublishAppDirty(const Project: string; Dirty: Boolean);
const
  Flag: array[Boolean] of string = ('false', 'true');
begin
  PublishRaw('{"type":"app-dirty","project":"' + Esc(Project) +
             '","dirty":' + Flag[Dirty] + '}');
end;

procedure PublishSessionProject(const Project, Session: string);
begin
  PublishRaw('{"type":"session-project","project":"' + Esc(Project) +
             '","session":"' + Esc(Session) + '"}');
end;

procedure PublishAgentActivity(const Name, Tool, Detail: string);
begin
  PublishRaw('{"type":"agent-activity","name":"' + Esc(Name) +
             '","tool":"' + Esc(Tool) +
             '","detail":"' + Esc(Copy(Detail, 1, 160)) + '"}');
end;

initialization
  GLock := TCriticalSection.Create;
  GSubs := TList.Create;

finalization
  { Subscribers are owned by their SSE handlers; by the time the unit is
    finalized those connections are gone. Free the list, not the items. }
  FreeAndNil(GSubs);
  FreeAndNil(GLock);


end.
