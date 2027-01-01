(*
  PasClaw.Client.Api - a plain client for a running PasClaw gateway.

  Shared by the two native clients: PasclawStudio (studio/) and PasclawDesktop
  (desktop/). Neither should carry its own copy of the HTTP + JSON plumbing --
  when a route changes, it should change once.

  Deliberately UI-free: no FMX, no VCL, no forms. It speaks the desktop
  surface (PasClaw.Gateway.Desktop) plus the bits of /v1/* a client needs,
  and hands back records the caller renders however it likes. That is also
  what lets it compile and be tested under FPC even though the FireMonkey
  client it serves needs Delphi.

  Transport, split by compiler:
    FPC     Indy (TIdHTTP), exactly as the FPC builds have always used it --
            TaurusTLS on OpenSSL 3/4 or Indy's 1.0.2 handler for https on
            Linux, http only on FreePascalOS.
    Delphi  System.Net.HttpClient (THTTPClient): the platform's own HTTP and
            TLS -- WinHTTP and SChannel on Windows -- so Studio and Desktop
            reach an https gateway with no OpenSSL DLLs beside the exe, and
            no Indy is linked into them at all.
  The split is {$IFDEF FPC} around each call that touches the wire; the
  Delphi side shares one small request runner, TNetCall, further down.
  Callers see the same results and errors either way.
*)
unit PasClaw.Client.Api;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

uses
  SysUtils, Classes, SyncObjs;

type
  EPasClawClient = class(Exception)
  public
    Status: Integer;
    (* The whole response body, not just the "error" field.

       A 409 from the run route is the clearest case: refusing to start
       without consent, it hands back the exact command the caller must show
       the user. Reducing that to its error string would throw away the only
       part that matters. *)
    Body: string;
  end;

  TWorkspaceRow = record
    Name, Label_: string;
    Slot, Projects: Integer;
    Active: Boolean;
  end;
  TWorkspaceRows = array of TWorkspaceRow;

  (* One job from GET /v1/background/<handle>: what a client needs to know
     about a subagent it sent to the background, to carry its chat on when
     the subagent is done. *)
  TBackgroundJobRow = record
    Handle, Agent, State, Session: string;
    Finished:   Boolean;   { finished_at is set: done, failed or cancelled }
    Delivered:  Boolean;   { its result reached the chat's model }
    Foreground: Boolean;   { a `spawn` its turn is still waiting on }
  end;

  TProjectRow = record
    Name, Title, Description, Icon, Created: string;
    HasApp, AppReady: Boolean;
    AppKind: string;
    AppWidth, AppHeight: Integer;
    Tasks, OpenTasks: Integer;
    { Filed away: it stays on disk and leaves the default list. }
    Archived: Boolean;
  end;
  TProjectRows = array of TProjectRow;

  TClientStrings = array of string;

  TTaskRow = record
    Id, Project, Title, Status, Notes: string;
    Jobs: Integer;
    { Who owns it, and what the verdict is given against. }
    Assignee, Criteria: string;
    { What it waits on, and which of those are not done yet. }
    WaitsOn, WaitingOn: TClientStrings;
    { A submission for review, and the verdict on it. }
    SubmittedBy, SubmittedAt, SubmittedJob, Evidence: string;
    Verdict, VerdictBy, VerdictAt, VerdictNote: string;
    { A finding: the cause it was filed against. }
    FindingCause: string;
  end;
  TTaskRows = array of TTaskRow;

  (* An edit to a task, or a new one. Only the fields whose Set flag is on
     are sent: an unchanged field sent anyway is an edit in the board's
     record, and criteria, once work starts, are frozen to everyone but the
     operator. TaskEditFrom works the flags out. *)
  TTaskEdit = record
    Title, Notes, Assignee, Criteria: string;
    WaitsOn: TClientStrings;
    SetTitle, SetNotes, SetAssignee, SetCriteria, SetWaitsOn: Boolean;
  end;

  { One line of a board's activity log: who did what to which task. Detail
    is the reason, the note, or what moved, as the web desktop shows it. }
  TActivityRow = record
    At, By, Event, Task, Detail: string;
  end;
  TActivityRows = array of TActivityRow;

  TJobRow = record
    Id, Project, Task, Status, SessionId, Started, Ended, Summary: string;
  end;
  TJobRows = array of TJobRow;

  { ---- Needs you: what waits on a person ----
    Three things: a decision a team asked for, a submitted task no agent
    can give the verdict on (both /v1/needs-you), and a tool call the
    gateway is holding until someone allows or denies it (/v1/permissions). }
  TDecisionRow = record
    Id, Kind, AskedBy, Question, Project, Task: string;
    Choices: TClientStrings;   { empty: the answer is free text }
    { A proposed rule's check (kind 'rule'): approving it holds every
      future submit to this script, so it is shown before it is approved. }
    Script: string;
  end;
  TDecisionRows = array of TDecisionRow;

  TReviewRow = record
    Id, Project, Title, SubmittedBy, Evidence, Criteria: string;
  end;
  TReviewRows = array of TReviewRow;

  TAskRow = record
    Id, Session, Tool, Resource, Reason: string;
    Args: string;   { the call's arguments as JSON, cut to a preview }
    { The exact action as text for a person: the tool's name, then one
      line per argument. '' from a gateway older than the field. }
    Action: string;
  end;
  TAskRows = array of TAskRow;

  { An MCP server waiting for the person to sign in (OAuth). State is
    where its sign-in is: none, pending, failed. }
  TSignInRow = record
    Name, State, Error: string;
  end;
  TSignInRows = array of TSignInRow;

  TNeedsYou = record
    Decisions: TDecisionRows;
    Reviews: TReviewRows;
    Asks: TAskRows;
    SignIns: TSignInRows;
  end;

  { ---- standing agents (/v1/agents) ---- }
  TAgentRow = record
    Name, Title, Role, Parent, Model, RunState, RunNote: string;
    Busy: Boolean;
    Pending: Integer;   { messages waiting in its mailbox }
  end;
  TAgentRows = array of TAgentRow;

  { One message an agent was sent (its record). }
  TAgentMessageRow = record
    At, From, Text, Delivered: string;
  end;
  TAgentMessageRows = array of TAgentMessageRow;

  { ---- teams (/v1/teams): the Software Factory ---- }
  TTeamTemplateRow = record
    Name, Title, Description, Project: string;
    Agents: Integer;
    Up, Enabled: Boolean;
  end;
  TTeamTemplateRows = array of TTeamTemplateRow;

  TTeamStatusRow = record
    Name, Title, Project, Goal: string;
    Enabled, AutoParked: Boolean;
    Leads: TClientStrings;
    Tasks, OpenTasks: Integer;
  end;
  TTeamStatusRows = array of TTeamStatusRow;

  { What POST /v1/teams/up answered: the team, on which project, and the
    lead(s) it planned with -- the agent the shell talks to next. }
  TTeamUpResult = record
    Team, Title, Project: string;
    Leads: TClientStrings;
  end;

  TTeamMember = record
    Name, Title, RunState: string;
    Busy: Boolean;
    Pending: Integer;
  end;
  TTeamMembers = array of TTeamMember;

  { One line of a team's timeline: kind 'you' (the operator told the lead),
    'lead' (what a finished turn said) or 'board' (a task event). }
  TTeamFeedItem = record
    At, Kind, Who, Task, Event, Text: string;
  end;
  TTeamFeedItems = array of TTeamFeedItem;

  TTeamFeed = record
    Team, Title, Project, Goal: string;
    Enabled, AutoParked, Paused: Boolean;
    Leads: TClientStrings;
    Members: TTeamMembers;
    Asks: TDecisionRows;      { its open questions to the operator }
    Feed: TTeamFeedItems;     { oldest first }
  end;

  TAppRow = record
    { Runnable is "the runner would start something", not "this is a
      process kind": an app with no run command must never be offered a Run
      button, because the runner refuses it with a 400. }
    Exists, Ready, Servable, Runnable: Boolean;
    Name, Kind, Entry, Icon, Network, Env, URL: string;
    Width, Height: Integer;
  end;

  TPageRow = record
    Id, Title, Query, Kind, Created, URL: string;
    SourceCount: Integer;
  end;
  TPageRows = array of TPageRow;

  { One saved conversation. The Library lists these beside pages, and
    opening one is how you get back into a chat you left. }
  TSessionRow = record
    Id, Title, Model, Provider: string;
    Updated: Int64;
    { When it was pinned to the top of the chat lists (unix seconds); 0
      when it is not. Lists show the pinned ones first, newest pin first:
      see PinnedFirst. }
    Pinned: Int64;
  end;
  TSessionRows = array of TSessionRow;

  { One turn of a conversation, decoded. }
  TChatMessage = record
    Role:    string;   { user | assistant | system | tool }
    Content: string;
  end;
  TChatMessages = array of TChatMessage;

  { What a running process app is doing. Backend is 'host', 'docker' or
    'docker-remote' -- three genuinely different places, and the user should
    never have to guess which one their app is in. }
  TRunRow = record
    Project, State, Started, Command, Backend, Error, URL: string;
    Port, ExitCode: Integer;
  end;

  { One row of a directory listing from /v1/fs. }
  TFileRow = record
    Name: string;
    Size: Int64;
    IsDir: Boolean;
  end;
  TFileRows = array of TFileRow;

  { A directory: its path, its rows, and the two roots the gateway offers as
    quick-switch destinations. }
  TDirListing = record
    Path:          string;
    WorkspaceRoot: string;
    CwdRoot:       string;
    Rows:          TFileRows;
  end;

  { The kinds of answer page. Research is the multi-step mode -- plan, read
    several independent sources, synthesise -- and the one that narrates. }
  TPageKindSel = (pkeSearch, pkeData, pkeReport, pkeResearch);

  (* Called for each streamed chunk of an assistant reply. Set Abort to stop.

     It is also called with an EMPTY chunk at each comment line of the
     stream -- a tool's call or result, a keepalive -- so a caller can stop
     a turn that is running tools and writing nothing. Without that a stop
     waits for the next words of the reply, and a turn of tool calls only
     goes on to its end. A caller that shows the chunk skips the empty one. *)
  TChatChunkProc = procedure(const Chunk: string; var Abort: Boolean) of object;

  { Called as an upload's bytes go out: Sent of Total so far. Set Cancel to
    stop it. Called on the thread doing the upload. }
  TUploadProgressProc = procedure(Sent, Total: Int64; var Cancel: Boolean) of object;

  (* Called as the model uses a tool, if the caller wants to watch.

     The gateway already narrates tool use as SSE comments beside the text
     stream; without somewhere to send them a client shows prose only, so
     "build me an app" looks like a long silence followed by an answer, with
     no sign of the dozen file writes that actually did the work.

     Kind is 'call' or 'result'. For a call, Detail is the (capped) argument
     summary; for a result it is the result text, or the error when Err is
     True. *)
  TToolTraceProc = procedure(const Kind, Name, Detail: string;
    IsErr: Boolean) of object;

  (* The model's thinking as a turn streams it (the gateway's
     ": pasclaw-thinking" comments): Text is a piece of round Round's
     thinking; First marks the round's first piece, and an empty first
     piece means what was shown for that round starts over. *)
  TChatThinkingProc = procedure(const Text: string; First: Boolean;
    Round: Integer) of object;

  { What a turn cost, summed over all its provider calls, and how many
    rounds it took: the gateway's ": pasclaw-usage" comment at its end. }
  TChatUsage = record
    InputTokens, OutputTokens, CacheReadTokens, CacheWriteTokens: Int64;
    Iterations: Integer;
  end;
  TChatUsageProc = procedure(const U: TChatUsage) of object;

  (* ---- request tracing ----

     Every call this client makes to the gateway, reported as it completes.

     This is the half of the picture the gateway's own log cannot give you.
     Its log is filtered server-side by log level before anything is
     recorded, so a client asking for more detail cannot get it; and even at
     debug it says what the SERVER did, never what a particular window
     asked for. Tracing here is unconditional, costs a callback, and answers
     the question a desktop actually raises -- "what did this window just
     do, and what came back".

     Origin is the context the call was made under (see SetClientContext):
     which window, which conversation. Without it a busy desktop's traffic
     is one undifferentiated stream, because a single shared client serves
     every window.

     Millis is wall time for the whole call. Status is the HTTP status, or 0
     when the request never got an answer -- in which case Note carries the
     reason. *)
  TRequestTraceProc = procedure(const Origin, Method, Path: string;
    Status, Millis: Integer; const Note: string) of object;

  (* ---- period-native output ----

     The web desktop renders structured agent output as real UI: a plan
     becomes a wizard, a question becomes a message box. The CONVENTION is a
     fenced ```pasclaw-ui block carrying one JSON object; recognising it is
     pure string work, so it lives here rather than in either client. That
     way the FMX desktop renders the same furniture from the same rules, and
     the rules are testable without a UI toolkit.

     Fail-safe by construction: text outside a block is untouched, and a
     block that does not parse is LEFT IN the visible text rather than
     silently swallowed. An answer must never disappear. *)
  TUIBlockKind = (ubNone, ubWizard, ubMessage, ubAsk);

  TUIStep = record
    Title: string;
    Body:  string;
  end;
  TUISteps = array of TUIStep;

  TUIButton = record
    Caption: string;
    Value:   string;
  end;
  TUIButtons = array of TUIButton;

  TUIBlock = record
    Kind:    TUIBlockKind;
    Title:   string;
    Text:    string;
    Kind_:   string;      { info | ask | warn | stop, for message boxes }
    Steps:   TUISteps;
    Buttons: TUIButtons;
  end;
  TUIBlocks = array of TUIBlock;

  { One desktop event off /v1/desktop/events. }
  (* One event off /v1/desktop/events, flattened.

     Status and Line are the two general slots, filled from whichever field
     the event type happens to use: `app` states, `page-progress` phases and
     job statuses all land in Status; a job log line, a page title and a
     progress detail all land in Line. Raw is the untouched JSON for anything
     this record does not model. *)
  TDesktopEvent = record
    Seq:     Int64;
    EvType:  string;   { projects | project | task | job | joblog | app | page |
                         page-progress | workspace | hello | gap | decision |
                         permission_request | permission_resolved |
                         desktop-command | agent | agent-activity |
                         app-updated | app-dirty | background_done |
                         background_wait |
                         screen_request (Id; the rest via
                         PasClaw.Client.Screen.ParseScreenRequest of Raw) }
    Project: string;
    Task:    string;
    Id:      string;
    Status:  string;   { job/task status, app run state, progress phase;
                         app-dirty: 'dirty' or 'clean' }
    Line:    string;   { job log line, page title, progress detail }
    Session: string;   { background_done: the chat the job reports to }
    (* background_wait: a chat's turn started (True) or stopped (False)
       waiting on job Id of chat Session; Status is its kind ('subagent' or
       'shell'), Line the agent. "Send to background" works for a chat
       exactly while it has such a job -- see TPasClawClient.DetachBackground. *)
    Waiting: Boolean;
    Raw:     string;
  end;

  { Called for each event as it arrives. Set Stop to end the subscription. }
  TDesktopEventProc = procedure(const Ev: TDesktopEvent; var Stop: Boolean) of object;

  (* One action of a desktop command: what the `desktop` tool asked a
     screen to do ({"do":"place","key":"app:notes","at":"right",...}). The
     gateway sends the command to every desktop on its event feed. *)
  TDesktopAction = record
    Do_: string;
    Key, Project, Brief, Title, At, Size, Id, Query, Kind, Template, Agent: string;
    HasX, HasY, HasW, HasH: Boolean;
    X, Y, W, H: Double;
  end;
  TDesktopActions = array of TDesktopAction;

  TDeskRect = record
    X, Y, W, H: Double;
  end;
  TDeskRects = array of TDeskRect;

  { One line off the gateway's log stream, already split into its level tag
    and body so a viewer can colour or filter without re-parsing. }
  TLogLineProc = procedure(const Level, Text_: string;
    var Stop: Boolean) of object;

  { What a relay worker's poll stream delivers, as text: frames of SSE,
    cut wherever the network cut them. Set Stop to leave the stream. }
  TRelayDataProc = procedure(const Text_: string; var Stop: Boolean) of object;
  { Asked while a download waits and as it arrives: True stops it. }
  TClientStopFunc = function: Boolean of object;

  (* What a turn asks the gateway for beyond its messages -- the request
     fields /v1/chat/completions reads. Empty / zero / False leaves each to
     the gateway's own default, which is the shape every existing caller
     gets. *)
  (* One turn of a conversation the GATEWAY keeps -- the web desktop's
     shape. Only what the person just typed goes up, with session_context:
     the gateway loads the stored turns under the session's turn lock,
     answers, and files the result back. Steering (/v1/steer) reaches the
     turn through the same session. *)
  TSessionTurn = record
    Session: string;   { X-PasClaw-Session: whose conversation }
    Title:   string;   { session_title: its name the first time it is filed }
    Text:    string;   { the new message -- the only one sent }
    (* Composed INTO the gateway's own prompt (the "system" field). Sent as
       a system message it would be a third party's persona, and the
       gateway would skip its prompt -- workspace, memory, AGENTS rules,
       skills -- entirely. *)
    System:  string;
    Mode:    string;   { '' | 'plan' | 'build' }
  end;

  TChatTurnOptions = record
    Mode:      string;    { 'plan' | 'build' | 'space'; '' = the gateway's (build) }
    Model:     string;    { '' = the gateway's default model }
    System:    string;    { composed INTO the gateway's prompt, like --system locally }
    MaxTokens: Integer;   { 0 = the gateway's default }
    NoTools:   Boolean;   { True = a plain chat turn, no tool registry }
  end;

  TPasClawClient = class
  private
    FBaseURL: string;
    FToken: string;
    FSessionId: string;
    FSessionContext: Boolean;
    FTurn: TChatTurnOptions;
    FOnThinking: TChatThinkingProc;
    FOnUsage: TChatUsageProc;
    FTimeoutMs: Integer;
    FModelTimeoutMs: Integer;
    FLastError: string;
    FOnTrace: TRequestTraceProc;
    (* The live /v1/logs connection, so it can be cut from another thread.

       /v1/logs parks until something is logged and sends no keepalive
       (unlike /v1/desktop/events). With no read timeout -- correct for a
       tail -- a quiet gateway leaves the watcher blocked inside Indy with
       nothing to wake it, so a flag the callback checks is never reached
       and joining that thread hangs the UI for as long as the gateway
       stays quiet. Cancellation has to reach the SOCKET. *)
    { TIdHTTP, held as TObject: this unit keeps the transport out of its
      interface deliberately, and a cancel only needs to call Disconnect. }
    FLogHttp: TObject;
    FLogLock: TCriticalSection;
    FLogCancelled: Boolean;
    { The relay worker's poll stream: quiet until there is work, so it is
      cut the way the log stream is. }
    FRelayHttp: TObject;
    FRelayLock: TCriticalSection;
    FRelayCancelled: Boolean;
    (* Every request currently on the wire, for the same reason as above but
       for ALL of them: a client cannot be freed while a thread is inside
       one, and a caller waiting for that to happen needs a way to make it
       happen NOW rather than at the mercy of a gateway that may take
       minutes -- a research turn is minutes by design.

       TIdHTTP handles, held as TObject: this unit keeps the transport out
       of its interface deliberately, and a cancel only needs Disconnect. *)
    FLive: TList;
    FLiveLock: TCriticalSection;
    (* And the same for /v1/desktop/events, which needs it MORE, not less.

       The reasoning that left this one out was that the event stream sends
       a keepalive every ~15s, so a reader is never parked indefinitely. That
       is true of the socket and false of the caller: a keepalive is a
       comment line, and Consume drops comment lines BEFORE calling
       FOnEvent -- so the Stop flag the callback sets is never consulted on
       one. Stop is only read when a real `data:` event arrives, and an idle
       board produces none.

       So a client watching a healthy, quiet gateway blocks in Get until
       something happens on the board. Measured: a join after Terminate was
       still waiting 45 seconds later, against a gateway that was up and
       sending keepalives the whole time. Not "fifteen seconds sometimes" --
       indefinite, in the state the desktop spends most of its life in. *)
    FEventHttp: TObject;
    FEventLock: TCriticalSection;
    FEventCancelled: Boolean;
    FScreenAccess: Boolean;
    FScreenCaps: string;
    FComputerOffer: string;
    FComputerName: string;
    FPassive: Boolean;
    procedure TrackHttp(H: TObject);
    procedure UntrackHttp(H: TObject);
    procedure Trace(const Method, Path: string; Status, Millis: Integer;
      const Note: string);
    function Request(const Method, Path, Body: string): string;
    function RequestT(const Method, Path, Body: string;
      TimeoutMs: Integer): string;
    function GetJSON(const Path: string): string;
  public
    constructor Create(const ABaseURL: string = 'http://127.0.0.1:8088');
    destructor Destroy; override;
    { Base URL without a trailing slash; setting it normalises. }
    property BaseURL: string read FBaseURL write FBaseURL;
    property Token: string read FToken write FToken;
    (* The gateway session a Chat belongs to. Sent as X-PasClaw-Session so
       the server files the turn, its stats and its checkpoints under that
       session instead of a bucket. With SessionContext the server also
       merges its stored transcript under the session's turn lock, so the
       client can send just the new message and still get a conversation
       -- which is what makes attaching a second surface to a running
       session possible. Both empty/false keep the old stateless shape. *)
    property SessionId: string read FSessionId write FSessionId;
    property SessionContext: Boolean read FSessionContext write FSessionContext;
    (* Sent with every Chat. The terminal's `--attach` sets it from the
       flags it was given, so a turn sent to a gateway means what the same
       flags mean locally -- before this, `pasclaw agent --attach --plan`
       went out with no mode at all and the gateway ran it in BUILD mode,
       mutating tools and all. *)
    property TurnOptions: TChatTurnOptions read FTurn write FTurn;
    (* Called, on the thread making the turn, as the turn's thinking
       streams and when its usage arrives at the end; nil = not wanted.
       The terminal's `--attach` shows them as a local turn does. *)
    property OnThinking: TChatThinkingProc read FOnThinking write FOnThinking;
    property OnUsage: TChatUsageProc read FOnUsage write FOnUsage;
    (* The JSON body Chat posts. Separate so what a turn asks for can be
       read without a gateway on the other end. *)
    function ChatRequestBody(const HistoryJSON, System_: string): string;
    { The streamed POST both kinds of turn share. Err is this call's own
      error ('' when none); LastError gets it too. }
    function PostChat(const Body, Session: string; OnChunk: TChatChunkProc;
      OnTool: TToolTraceProc; out Err: string): string;
    (* Two clocks, because there are two kinds of call.

       A board read is a database hit: if it has not answered in seconds,
       something is wrong and failing fast is the useful behaviour. A call
       that goes through the MODEL is a different animal -- deep research
       plans, reads several sources and synthesises, and the gateway holds
       the request open with nothing on the wire for the whole turn. Judging
       that by the same clock is what made the Browser give up mid-answer.

       Still bounded rather than infinite: a genuinely dead gateway should
       eventually surface as an error rather than a window that waits
       forever. Streaming calls have their own liveness signal (chunks keep
       arriving) and set no read timeout at all. *)
    property TimeoutMs: Integer read FTimeoutMs write FTimeoutMs;
    property ModelTimeoutMs: Integer read FModelTimeoutMs write FModelTimeoutMs;
    property LastError: string read FLastError;
    (* Set it and every call this client makes is reported. Nothing else
       turns it on: tracing that needs enabling is tracing you do not have
       when the thing you wanted to see already happened. *)
    property OnTrace: TRequestTraceProc read FOnTrace write FOnTrace;

    function Ping(out Version: string): Boolean;

    { ---- workspaces ---- }
    function Workspaces: TWorkspaceRows;
    function CreateWorkspace(const ALabel: string): string;
    function ActivateWorkspace(const Name: string): Boolean;

    { ---- projects ---- }
    function Projects: TProjectRows; overload;
    (* With archived projects too when IncludeArchived. ArchivedCount is how
       many are archived either way, so a list can offer "show archived (3)"
       without asking twice. *)
    function Projects(IncludeArchived: Boolean;
      out ArchivedCount: Integer): TProjectRows; overload;
    { POST /v1/projects/<p>/archive: file it away, or bring it back. Nothing
      is moved or deleted; it is one flag. }
    function ArchiveProject(const Name: string; Archived: Boolean;
      out Err: string): Boolean;
    (* POST /v1/suite: Notes, Calendar, Mail and the rest, as ordinary
       projects. Never touches a project that exists: Skipped names the
       suite apps a project of the same name kept out. *)
    function InstallSuite(out Created: Integer; out Skipped: TClientStrings;
      out Note, Err: string): Boolean;

    { ---- background work ---- }
    (* POST /v1/background/detach {"session"}: send the subagent the chat's
       turn is waiting on (a `spawn`) to the background. The turn carries on
       without it; Handles are the jobs sent. Err says why not -- nothing
       running, already in the background, or the background is full. *)
    function DetachBackground(const Session: string; out Handles: TClientStrings;
      out Err: string): Boolean; overload;
    (* The same, with the gateway's word for why nothing was sent. True with
       Handles when something was; True with no Handles and Reason
       'starting' when what the turn will wait on has not started yet (it
       is sent the moment it has). False otherwise: Reason is
       'nothing_waiting' (it has finished), 'background' (sent already),
       'at_cap' (the background is full) -- none of them a fault -- or ''
       when the request itself failed. Err is the gateway's sentence.
       BackgroundRefusalText turns Reason into what to show. *)
    function DetachBackground(const Session: string; out Handles: TClientStrings;
      out Reason, Err: string): Boolean; overload;
    { GET /v1/background/<handle>. False when there is no such job. }
    function BackgroundJob(const Handle: string; out Job: TBackgroundJobRow): Boolean;
    (* The body of GET /v1/background, for TBgWaitState.ApplyListJSON:
       what every chat's turn waits on, from the job list. Take
       State.BeginSync BEFORE this call. False when the gateway did not
       answer. Blocks: not for the UI thread. *)
    function BackgroundListJSON(out JSON: string): Boolean;
    function Project(const Name: string; out Row: TProjectRow): Boolean;
    function CreateProject(const Title: string): string; overload;
    (* With the slug asked for, as FreeProjectName reserved it. The create is
       idempotent: a Name that is already a project hands that project back,
       so a caller meaning "a new one" picks a free name first. *)
    function CreateProject(const Title, Name: string): string; overload;
    function DeleteProject(const Name: string): Boolean;
    (* Rename a project, or replace its description.

       An EMPTY string means "leave that field alone": the key is left out of
       the request entirely, and the store treats an absent key as unchanged.
       So renaming does not require knowing the description, which is what a
       rename dialog has. *)
    function UpdateProject(const Name, Title, Description: string): Boolean;

    { ---- tasks + jobs ---- }
    function Tasks(const Project: string): TTaskRows;
    function CreateTask(const Project, Title: string): string;
    function UpdateTaskStatus(const Project, TaskId, Status: string): Boolean;
    { Title, Notes and Status, each optional on the same "empty means leave
      it alone" rule as UpdateProject. }
    function UpdateTask(const Project, TaskId, Title, Notes,
      Status: string): Boolean;
    function Task(const Project, TaskId: string; out Row: TTaskRow): Boolean;
    (* A new task (TaskId '') or an edit to one, with an owner, acceptance
       checks and what it waits on. Answers the task's id -- the new one's
       for a create -- or '' with Err set. The id is the result, not an out
       parameter, because an out string is cleared before the call starts:
       a caller passing one variable as both would send its edit as a new
       task. *)
    function SaveTask(const Project, TaskId: string; const Edit: TTaskEdit;
      out Err: string): string;
    { A task's history from the board's activity log, oldest first. }
    function TaskActivity(const Project, TaskId: string;
      Limit: Integer): TActivityRows;
    function Jobs(const Project, TaskId: string): TJobRows;
    function JobLog(const Project, TaskId, JobId: string): string;
    (* Start an agent turn ON A TASK, which is what opens a job under it.

       This is the step that made tasks and jobs feel like two disconnected
       lists: a task sat there with no way to act on it, and jobs appeared
       only when something else happened to create one. Prompt may be empty,
       in which case the agent works from the task's own title and notes.

       Needs a gateway with an agent attached; without one it answers 503 and
       Err says so rather than the call looking like it worked. *)
    function RunTask(const Project, TaskId, Prompt: string;
      out JobId, Err: string): Boolean;

    { ---- needs you ---- }
    { Both reads. One that fails reads as empty, as on the web desktop: a
      queue that can't be read has nothing in it to answer. }
    function NeedsYou: TNeedsYou;
    { POST /v1/decisions/<id>/answer. With choices, Answer must be one. }
    function AnswerDecision(const Id, Answer: string; out Err: string): Boolean;
    { POST /v1/permissions/<id>: 'allow' (once), 'session' or 'deny'. }
    function AnswerAsk(const Id, Answer: string; out Err: string): Boolean;
    { POST /v1/projects/<p>/tasks/<id>/verdict. A reject needs a Reason. }
    function GiveVerdict(const Project, TaskId: string; Accept: Boolean;
      const Reason: string; out Err: string): Boolean;

    { ---- standing agents ---- }
    function Agents: TAgentRows;
    { POST /v1/agents: a new agent, reporting to Parent ('' = top level). }
    function CreateAgent(const Name, Role, Parent: string; out Err: string): Boolean;
    { POST /v1/agents/<n>/send, from the operator. Delivered says when it
      acts on it: 'mid-turn' (it is working and saw it) or 'queued'. }
    function SendToAgent(const Name, Text: string; out Delivered, Err: string): Boolean;
    { POST /v1/agents/<n>/run: a turn now. }
    function WakeAgent(const Name: string; out Err: string): Boolean;
    { DELETE /v1/agents/<n>: its manifest and record go; its conversation
      (the session agent-<n>) stays. }
    function RetireAgent(const Name: string; out Err: string): Boolean;
    function AgentMessages(const Name: string): TAgentMessageRows;
    { GET /v1/agents/pause. False when the gateway did not answer. }
    function AgentsPaused(out Paused: Boolean): Boolean;
    { POST /v1/agents/pause. Stopping lists who was told to wind down. }
    function PauseAgents(Paused: Boolean; out Stopping, Err: string): Boolean;
    (* POST /v1/agents/supervise: restart the agents that stopped, or with
       Dry only say which it would. Acted lists the ones not "ok". *)
    function SuperviseAgents(Dry: Boolean; out Acted: string;
      out Restarted: Integer; out Err: string): Boolean;

    { ---- teams ---- }
    function TeamTemplates: TTeamTemplateRows;
    function TeamStatus: TTeamStatusRows;
    (* POST /v1/teams/up: a team on a Goal (it makes the project and plans
       it) or on an existing Project's board. Team and NewProject say
       which and where. *)
    function TeamUp(const Template, Goal, Project: string;
      out Team, NewProject, Err: string): Boolean; overload;
    function TeamUp(const Template, Goal, Project: string;
      out Up: TTeamUpResult; out Err: string): Boolean; overload;
    { POST /v1/teams/down: park it; agents, board and conversation stay. }
    function TeamDown(const Team: string; out Err: string): Boolean;
    function TeamFeed(const Team: string; Limit: Integer; out Feed: TTeamFeed;
      out Err: string): Boolean;

    { ---- apps ---- }
    function App(const Project: string; out Row: TAppRow): Boolean;
    { Absolute URL a browser control should open for a servable app. }
    function AppURL(const Project: string): string;
    { GET /v1/desktop/config: whether apps have an origin of their own
      (--apps-port) and which. False when the gateway did not answer. }
    function DesktopConfig(out AppsIsolated: Boolean; out AppsOrigin: string): Boolean;
    (* GET /v1/onboarding: whether setup was done -- by any client or
       `pasclaw onboard`, config.json's "onboarding" -- and whether a
       provider the gateway has can be used. A client opens setup by
       itself only when neither holds. False when the gateway did not
       answer (one too old for the route). *)
    function Onboarding(out Done, Usable: Boolean): Boolean;
    (* POST /v1/tts: Text read aloud, as an audio file written to Audio.
       Voice '' uses the configured one. The gateway cleans the text for
       speaking (no code, no markdown marks). On False, Err is the
       gateway's reason in words for a person -- no voice engine set up,
       the voice service failed -- or the transport error. Can take as
       long as the voice service does: not for the UI thread. *)
    function Speak(const Text, Voice: string; Audio: TStream;
      out Mime, Err: string): Boolean; overload;
    (* The same, saying more about a refusal. NeedsSetup: the gateway has
       no voice engine (not a failure of one), and PlainText is then the
       reply as it would have been spoken -- code and markdown taken out --
       for a client that has a voice of its own to read it with. *)
    function Speak(const Text, Voice: string; Audio: TStream;
      out Mime, Err, PlainText: string; out NeedsSetup: Boolean): Boolean; overload;
    (* POST /v1/stt: an audio file (the whole of Audio, from its start)
       to the words in it. Mime is what the file is ('audio/wav');
       Language '' uses the configured one. On False, Err is the gateway's
       reason -- nothing set up for speech to text, audio it cannot read
       -- or the transport error. Takes as long as the engine does: not
       for the UI thread. *)
    function Transcribe(Audio: TStream; const Mime, Language: string;
      out Text, Err: string): Boolean; overload;
    { The same; NeedsSetup says nothing is set up to listen with. }
    function Transcribe(Audio: TStream; const Mime, Language: string;
      out Text, Err: string; out NeedsSetup: Boolean): Boolean; overload;
    (* Speech to text as the gateway has it (GET /v1/stt). Ready: something
       listens. Busy: a model is downloading, Note its step. When nothing
       listens and nothing was chosen, SuggestName/Title/MB are the one
       download the gateway offers ('' when it offers none). Note is the
       download's error or the reason nothing listens. False when the
       gateway could not be asked. *)
    function SpeechListenState(out Ready, Busy: Boolean; out Note, SuggestName,
      SuggestTitle: string; out SuggestMB: Integer): Boolean;
    { Start downloading a speech model (POST /v1/stt/model). }
    function SpeechModelDownload(const Name: string; out Err: string): Boolean;
    (* The reply sounds as the gateway has them set (GET /v1/sounds): the
       style by the gateway's name for it, the volume (0..100) and which
       events sound. False when the gateway could not be asked -- one too
       old has no sounds -- and the outs are then the defaults. *)
    function SoundsSettings(out Style: string; out Volume: Integer;
      out OnReply, OnAsk, OnFailed: Boolean): Boolean;
    (* POST /v1/sounds/classify: which sound a finished reply is ('done',
       'yes', 'no', 'error', 'question', ...), and the words the Droid
       style chatters. False when the gateway did not say. *)
    function SoundsClassify(const Text: string; Failed, Asking: Boolean;
      out Kind, Say: string): Boolean;
    (* GET one sound as a WAV into Audio. PathAndQuery is
       /v1/sounds/<kind>?style=... (PasClaw.Client.Voice's VoiceSoundsPath).
       Status is the gateway's answer, 0 when it could not be reached: a
       400 to the Droid style is a gateway from before it was named that
       (VoiceSoundsRetryOlder). *)
    function Sound(const PathAndQuery: string; Audio: TStream;
      out Status: Integer): Boolean;
    { Asks for an app's page with NO token, as a browser window would: True
      when the gateway answers 401. A token-gated gateway without an apps
      origin can't serve a page to a window that has no token, and the token
      is never put in the page's address, where the app's own code could
      read it. False on any other answer, or none. }
    function AppPageNeedsToken(const Url: string): Boolean;
    function StateGet(const Project, Key: string; out Value: string): Boolean;
    function StateSet(const Project, Key, Value: string): Boolean;

    { ---- process apps ---- }
    (* Start a process app. Consent is not a formality: without it the
       gateway answers 409 and hands back the exact command, which is what a
       client must show the user BEFORE asking. PlannedCommand gets that
       command without starting anything. *)
    function PlannedCommand(const Project: string; out Cmd: string): Boolean;
    function RunApp(const Project: string; out Row: TRunRow;
      out Err: string): Boolean;
    function StopApp(const Project: string): Boolean;
    function RunState(const Project: string; out Row: TRunRow): Boolean;
    function RunLog(const Project: string): string;

    (* Read and replace an app's entry file. The pair behind artifact
       versions: a client captures the body a turn produced and can put it
       back later. PutAppEntry writes ONE file -- the entry the manifest
       already declares. *)
    function AppEntry(const Project: string): string;
    function PutAppEntry(const Project, Body: string): Boolean;

    { ---- files ---- }
    (* Browse the workspace. Sandbox-checked and secret-filtered server-side,
       so a client shows exactly what the operator surface will show. Pass an
       empty path for the gateway's default landing directory.

       Listing is `var`, not `out`, on purpose. The natural way to descend is
       ListDir(D.Path + '/sub', D) -- and with an `out` parameter the
       compiler is free to clear D BEFORE evaluating that expression, so the
       path silently becomes '/sub'. That cost an afternoon once; `var` makes
       the idiom mean what it reads like. *)
    function ListDir(const Path: string; var Listing: TDirListing): Boolean;
    (* Read a file. Binary says so rather than handing back mojibake, and
       Truncated says so rather than quietly showing the first slice of a
       log as if it were the whole thing. *)
    function ReadFile_(const Path: string; out Content: string;
      out Binary, Truncated: Boolean): Boolean;

    { ---- pages ---- }
    function Pages: TPageRows;
    function PageURL(const Id: string): string;
    { Ask the gateway to research a query and render it as a page. Returns the
      new page id. Needs a gateway with an agent attached. }
    function CreatePage(const Query: string; out Id: string): Boolean;
    { The same, with the mode chosen. Research takes minutes and narrates
      through page-progress events; the others come back in one go. }
    function CreatePageOfKind(const Query: string; Kind: TPageKindSel;
      out Id: string): Boolean; overload;
    (* The same, continuing an existing page.

       RevisePageId names the page the user is looking at, making this
       question a change to that document rather than a new topic -- which
       is what a follow-up in a browser almost always means. The result is
       still a NEW page: the old one is the record of an answer at a time
       and has to survive to stay true. Pass '' for an ordinary question. *)
    function CreatePageOfKind(const Query: string; Kind: TPageKindSel;
      const RevisePageId: string; out Id: string): Boolean; overload;
    (* "Make this interactive" -- copy a page into a new project as an html
       app. The page stays in the history: it is the record of an answer at a
       time, and the app is the part that changes. *)
    function PromotePage(const PageId: string; out Project: string): Boolean;

    { ---- desktop state ---- }
    (* The window layout, stored per WORKSPACE on the gateway rather than per
       client. Both desktops read and write the same document, so a layout
       arranged in one is the layout the other opens with. *)
    function DesktopState: string;
    function SetDesktopState(const JSON: string): Boolean;
    (* The same two, against a NAMED desktop instead of whichever is current.

       Paging desks is save-here then switch-there, and "here" stops being
       current the moment the switch lands. Anything that saves without
       naming the desktop -- a deferred autosave that fires after the
       switch, say -- writes the wrong layout to the wrong desk, and the
       arrangement the user had is simply gone. Naming the number removes
       the ordering question entirely. N < 1 means "current", so these are
       a superset of the two above. *)
    function DesktopStateFor(N: Integer): string;
    function SetDesktopStateFor(N: Integer; const JSON: string): Boolean;
    (* Desktops inside the workspace: numbered layouts, like a pager.
       Switching one is cheap and invisible to the agent -- the whole
       difference from a workspace switch. *)
    function Desktops(out Current, Count: Integer): Boolean;
    function SwitchDesktop(N: Integer; out Current, Count: Integer): Boolean;

    (* Create / delete beside Sessions (declared with the Library calls
       below). An attached terminal (`pasclaw agent --attach`) goes through
       these so the gateway stays the one owner of the session files. *)
    { POST /v1/sessions. Returns the new id, '' on failure. }
    function CreateSession(const Title: string = ''): string;
    function DeleteSession(const Id: string): Boolean;
    (* PUT /v1/sessions/<id>/pin. Pins the chat to the top of every
       client's list, or takes the pin off. False when the gateway said
       no (no such session). *)
    function PinSession(const Id: string; Pinned: Boolean): Boolean;

    { ---- chat ---- }
    (* Stream one turn through /v1/chat/completions. History is a JSON array
       of {"role","content"} objects; System, when non-empty, is sent as the
       leading system message. OnChunk receives assistant text as it arrives.
       Returns the full reply. *)
    function Chat(const HistoryJSON, System_: string;
      OnChunk: TChatChunkProc): string; overload;
    (* The same turn, with the model's tool use narrated. Separate overload
       rather than a nil-able extra parameter on the one above so existing
       callers are untouched. *)
    function Chat(const HistoryJSON, System_: string;
      OnChunk: TChatChunkProc; OnTool: TToolTraceProc): string; overload;
    { A turn of a conversation the gateway keeps (see TSessionTurn). Takes
      its session from Turn, not from SessionId, so windows that share one
      client each name their own. The reply; Err is this turn's own error,
      which a caller on another thread can trust where LastError, shared
      by every call on the client, may already hold someone else's. }
    function ChatTurn(const Turn: TSessionTurn; OnChunk: TChatChunkProc;
      OnTool: TToolTraceProc; out Err: string): string;
    (* POST /v1/steer: a note for the turn running in Session, which the loop
       folds in at its next step. With no turn running it waits for the
       session's next one. Pending is how many are queued. *)
    function Steer(const Session, Text: string; out Pending: Integer;
      out Err: string): Boolean;
    (* POST /v1/suggest: the gateway's guess at the person's next message
       after Session's last reply, for a client to show grey in its empty
       composer (docs/gateway.md, "/v1/suggest"). '' when there is none:
       Skipped then says why -- the route's own "skipped" (e.g. "disabled"
       when prompt_suggestions.enabled is off), or the error. WaitMs bounds
       the call; 0 = ModelTimeoutMs. Ask after the turn's stream ended. *)
    function Suggest(const Session: string; WaitMs: Integer;
      out Skipped: string): string;
    { POST /v1/suggest/feedback: whether Session's last guess was taken. }
    function SuggestFeedback(const Session: string; Accepted: Boolean): Boolean;

    (* Subscribe to /v1/desktop/events and pump until the callback stops it or
       the connection drops. BLOCKS -- run it on its own thread. The FMX
       client does exactly that, which is how its tree updates while an agent
       works instead of waiting for a refresh click. *)
    procedure WatchEvents(OnEvent: TDesktopEventProc);
    (* Set before WatchEvents: this desktop shows the agent its screen and
       acts on it -- the gateway's ui_tree / ui_click / ui_type -- and says
       so on connect (?ui=1). It then answers each screen_request event
       addressed to it with ScreenAnswer. *)
    property ScreenAccess: Boolean read FScreenAccess write FScreenAccess;
    (* Set with ScreenAccess: what this desktop does beyond the first
       three tools, comma separated, from PasClaw.Client.Screen's
       ScreenCap* names ("point,numbers,takeover,changed"). Said on
       connect (&uicaps=); for what is left out, the gateway's tools say
       the desktop cannot rather than ask it. *)
    property ScreenCaps: string read FScreenCaps write FScreenCaps;
    (* The answer to screen request Id: PasClaw.Client.Screen's
       ScreenAnswerJSON. False when the gateway no longer waits on it. *)
    function ScreenAnswer(const Id, Body: string): Boolean;
    (* This desktop's "Agent clicks and typing" switch, under the name the
       feed's hello gave it. On, a click or typing asks nobody. The gateway
       holds it for the connection, so say it again after a reconnect. *)
    function SetScreenAuto(const ClientId: string; On: Boolean): Boolean;
    (* Set before WatchEvents: this client offers the computer it runs on
       to the gateway's screen_* tools -- 'look' or 'act' -- under
       ComputerName (PasClaw.Desktop.Computer). It connects as a passive
       reader then (it is no desktop), says so on connect, and answers each
       computer_request addressed to it with ComputerAnswer. '' offers
       nothing. *)
    property ComputerOffer: string read FComputerOffer write FComputerOffer;
    property ComputerName: string read FComputerName write FComputerName;
    (* Set before WatchEvents: this client only watches the feed (?passive=1)
       -- Studio's chat, for the questions of background jobs, with its
       computer not offered. Not a desktop then: the gateway names it for no
       desktop command and does not count it as someone a turn's question
       can be shown to. *)
    property Passive: Boolean read FPassive write FPassive;
    (* The answer to computer request Id (PasClaw.ComputerUse.Act's
       CUPerformJSON). False when the gateway no longer waits on it. *)
    function ComputerAnswer(const Id, Body: string; out Err: string): Boolean;

    { ---- library ---- }
    (* Saved conversations, newest first as the gateway orders them. Pages
       answer "what did I look up"; these answer "what did I talk about",
       and the Library window wants both. *)
    function Sessions: TSessionRows;
    (* One session's messages, as the JSON array a chat window seeds its
       history from -- the same [{role,content}] shape Chat sends back, so
       reopening a conversation is loading it, not re-deriving it. Empty
       array when the session is gone or unreadable: an unopenable session
       should give you a blank window, not an exception. *)
    function SessionHistory(const Id: string): string;
    (* Write a conversation back.

       Chat completions is stateless: a reopened session continues only in
       whatever the client holds in memory, so without this the follow-up
       turns are lost the moment the window closes -- the session looks
       resumed and then silently isn't.

       Conflict comes back True when the gateway REFUSES the write because
       the session holds a rich agent transcript (tool and system turns).
       That refusal is deliberate -- flattening it to role/content would
       destroy the structure terminal resume needs -- so a caller should
       report it rather than retry. *)
    function SaveSessionHistory(const Id, MessagesJSON, Title: string;
      out Conflict: Boolean): Boolean;

    { ---- logs ---- }
    (* Subscribe to /v1/logs. Same shape as WatchEvents -- BLOCKS, so run it
       on its own thread -- and the gateway replays its recent ring buffer
       before going live, so a viewer opens with history rather than waiting
       for the next line.

       What arrives is bounded by the GATEWAY's log level, not by anything
       a client can ask for: a line below that level was never recorded and
       cannot be recovered here. Debug output needs gateway.log_level set to
       "debug" on the server. *)
    procedure WatchLogs(OnLine: TLogLineProc);
    (* Cut the log subscription now, from any thread. Safe to call when
       none is running. Call this BEFORE joining the watcher thread. *)
    procedure CancelLogs;
    { Arm the log stream for a new watch, clearing a previous cancel. Call it
      on the thread that STARTS the watcher, before starting it. }
    procedure BeginLogs;
    { ---- relay worker (docs/providers-relay.md) ---- }
    (* Be a relay worker: open GET /v1/relay/poll as WorkerId, offering the
       models in Caps (comma-separated; '' = any), and hand OnData what the
       stream sends until it ends, OnData asks to stop, or CancelRelay cuts
       it. BLOCKS, so run it on a thread of its own. OnData is called on
       that thread and may take as long as the work takes: the gateway
       keeps what it sends meanwhile. LastError says why it ended, '' for a
       stop that was asked for. *)
    procedure RelayPoll(const WorkerId, Caps: string; OnData: TRelayDataProc);
    { Cut the poll stream now, from any thread. Latches until BeginRelay. }
    procedure CancelRelay;
    { Arm the poll stream, clearing a previous cancel: on the thread that
      starts the poller, before it starts. }
    procedure BeginRelay;
    (* POST /v1/relay/respond/<id>: the answer to one request, or its
       {"error": ...}. *)
    function RelayRespond(const RequestId, BodyJSON: string; out Err: string): Boolean;
    { GET /v1/relay/status: the queue and the workers connected. }
    function RelayStatus(out JSON, Err: string): Boolean;
    (* GET /v1/relay/worker-token: the token that opens /v1/relay/* and
       nothing else, which is what a worker should hold instead of this
       client's own. The gateway makes a new one each time it starts. *)
    function RelayWorkerToken(out WorkerToken, Err: string): Boolean;

    { ---- config ---- }
    (* The saved config.json as the gateway returns it (secrets masked,
       environment markers as written): the text a save is built on. *)
    function SavedConfig(out JSON, Err: string): Boolean;
    (* PUT /v1/config. Masked secrets sent back are kept as stored. Reply
       is the gateway's answer: what it applied at once and what waits for
       a restart. *)
    function SaveConfig(const JSON: string; out Reply, Err: string): Boolean;

    (* Cut every request currently in flight.

       For shutdown. A caller closing while a minutes-long call is out has
       two options -- wait for it, or free the client under it -- and both
       are wrong. This is the third: reach the sockets, so those threads
       unwind in milliseconds and the wait that follows actually ends.

       Only what is on the wire NOW. A request started afterwards is a new
       request and runs normally, which is what lets a shutdown cancel its
       stragglers and still write one last thing. *)
    procedure CancelAll;
    (* The same for the desktop event stream, and separately -- because this
       one has to LATCH.

       Terminate the thread first, then this, then join it. The flag alone
       will not wake a reader parked in a zero-timeout Get. *)
    procedure CancelEvents;
    { Arm the event stream for a new watch, clearing a previous cancel. Call
      it on the thread that STARTS the watcher, before starting it. }
    procedure BeginEvents;

    { ---- raw bytes ---- }
    (* A bounded window of a file's bytes, for the hex viewer: a binary file
       is worth looking at, and downloading a 2 GB one to show 256 bytes of
       it is not. Total comes back as the file's real size so a viewer can
       page. Len is capped at 64 KB by the gateway. *)
    function PeekFile(const Path: string; Offset, Len: Int64;
      out Data: TBytes; out Total: Int64): Boolean;

    { ---- MCP sign-ins ---- }
    (* Start (or rejoin) the OAuth sign-in to the MCP server Name: POST
       /v1/mcp/auth. AuthorizeURL is the server's login page, to open in
       the person's browser; once they sign in, the gateway takes the
       answer and connects the server, and it leaves Needs you. *)
    function StartMCPSignIn(const Name: string; out AuthorizeURL, Err: string): Boolean;

    { ---- chat attachments ---- }
    (* Put a file attached in a chat into the workspace (POST /v1/uploads),
       as the web composers do with one that is not inlined. Path comes back
       as the workspace path it landed at -- "uploads/<chat>/<name>", with
       -2, -3... when the name was taken -- for the message to name
       (AttachPathBlock). The file is streamed from disk, not loaded.
       OnProgress, when given, hears the bytes go out and can cancel. *)
    function UploadChatFile(const Session, Name, FileName: string;
      OnProgress: TUploadProgressProc; out Path, Err: string): Boolean;
  end;

(* Split an assistant reply into the text a human reads and the UI blocks a
   client should render. Both clients call this on every finished turn. *)
procedure ParseUIBlocks(const Reply: string; out VisibleText: string;
  out Blocks: TUIBlocks);

(* Decode a [{role,content}] array into records.

   Through the real JSON parser rather than a hand-scan for escapes. A
   scanner that knows about \n and \" but not \uXXXX turns every accented
   letter, dash and emoji in a reopened conversation into literal escape
   text -- which is exactly what a transcript full of model prose is made
   of. The parser already decodes the whole escape set, including surrogate
   pairs, so there is no second implementation to disagree with it.

   A malformed array yields an empty result rather than raising: one odd
   session must not be able to stop a window from opening. *)
function ParseChatMessages(const ArrayJSON: string): TChatMessages;

(* ---- where an app's page is shown from ----
   The web desktop's appPath / appURL, for a native window. *)

{ An apps origin GET /v1/desktop/config may name: http(s)://host[:port] and
  nothing after it. }
function AppsOriginOk(const S: string): Boolean;

{ The address of an app's page: the url its manifest carries (/apps/<p>/,
  or /apps/<p>/~<32 hex>/; anything else is ignored for /apps/<p>/), on the
  apps origin when the gateway has a valid one, else on the gateway. }
function AppPageURL(const Base, AppsOrigin, Project, ManifestUrl: string): string;

{ The same page under an address the browser has not cached: ?t=<stamp>,
  or &t= when it already has a query. }
function AppReloadURL(const Url: string; Stamp: Int64): string;

(* ---- needs you ---- *)

{ The bodies of GET /v1/needs-you and GET /v1/permissions, decoded. A body
  that is empty or not JSON gives empty lists. }
function ParseNeedsYou(const NeedsJSON, PermissionsJSON: string): TNeedsYou;
function NeedsYouCount(const N: TNeedsYou): Integer;

{ One line for what a held tool call would do: "write_file: notes.md". A
  tool with no resource -- the board and agent tools, team_up -- is told by
  its arguments ("task: create, title Add a search box"). }
function AskSummary(const Tool, Resource, ArgsJSON: string): string;

{ The body of a session turn: the one new message, stream, session_context,
  and the title, system and mode when set. }
{ A session list with the pinned ones first, newest pin first, and the
  rest in the order given (the gateway's: newest first). What every chat
  list shows. }
function PinnedFirst(const Rows: TSessionRows): TSessionRows;
function SessionTurnBody(const Turn: TSessionTurn): string;

(* A piece of a chat stream through the reader PostChat uses, for a test:
   the text it gathered, and whether a callback asked to stop. *)
function ChatStreamFeed(const Data: string; OnChunk: TChatChunkProc;
  OnTool: TToolTraceProc; out Stopped: Boolean): string;

(* How many of the first Len bytes are whole UTF-8 characters: Len, less a
   character cut off at the end, which a stream reader holds back until the
   rest of it arrives. *)
function UTF8WholeLength(const B: TBytes; Len: Integer): Integer;

(* The project a link asks the desktop to open -- the web desktop's
   /desktop?open=<project>. Takes the link itself (anything with "open=" in
   it: the web desktop's address, or --open=<project>), or a bare project
   name, which is what follows a separate --open. '' for anything else. *)
function OpenLinkTarget(const Arg: string): string;

(* A project's title from the sentence that asked for it -- the web
   desktop's deriveProjectTitle, so "build me a stopwatch" is "Stopwatch"
   on both desktops. Drops the request framing ("build me a", "I want an"),
   keeps the first clause, and trims on a word boundary to 48 characters,
   never ending on a preposition or an article. '' for nothing. *)
function DeriveProjectTitle(const Text: string): string;

{ What a title becomes on disk: the store's SanitizeName, mirrored because
  the answer is needed BEFORE the create -- to know whether that name is
  already somebody's project. }
function ProjectSlugFor(const Title: string): string;

(* A title no project in Taken (their slugs) is using: Title, then
   "Title 2" .. "Title 20", then a timestamped one rather than failing.
   Name is the slug it reserved; Siblings, the projects it had to step
   over -- named out loud by the caller, because stepping over them
   quietly is how a workspace fills with seventeen copies of one idea. *)
function FreeProjectName(const Title: string; const Taken: TClientStrings;
  out Name: string; out Siblings: TClientStrings): string;

(* The shell's entry for talking to a live team: "Tell the Shop team" --
   and "Tell the Software Team", not "...Team team", for a template whose
   title already says it. Title '' falls back to the team's name. *)
function TellTeamLabel(const Title, Name: string): string;

{ The body of GET /v1/background/<handle>, decoded. False when it is not a job. }
function ParseBackgroundJob(const JSON: string; out Job: TBackgroundJobRow): Boolean;
(* What to show when the gateway sent nothing to the background: Reason is
   DetachBackground's, Said the gateway's own sentence. A plain sentence
   that says what is true and asks for nothing -- "That command has already
   finished." -- for the screen to show as a note, not as an error. *)
function BackgroundRefusalText(const Reason, Said: string; IsCommand: Boolean): string;
(* The message a chat carries on with when subagents it sent to the
   background are done: the same words the web UI sends, so the model reads
   one thing whichever client it is. Agents and Handles pair up. *)
function BackgroundCarryOnText(const Agents, Handles: array of string): string;

(* What the gateway says each chat's turn is waiting on -- what "Send to
   background" goes by -- kept right from two sources that race:
   "background_wait" on the event feed, and the job list (GET
   /v1/background) read when the feed connects or reconnects, since an
   event sent while this client was not connected is never seen.

   Neither may simply overwrite the other. A list that was taken before an
   event must not undo it (a job that started after the list was taken
   would lose its control, one that had just finished or been sent would
   get it back), so each handle keeps the last thing said about it, and a
   list only replaces what it is newer than:
     - the gateway numbers its events ("seq") and stamps the list with the
       number of the last event sent before the list was taken
       ("event_seq"): an event with a higher number wins over the list;
     - where there is no number (an older gateway, or something this
       client did itself -- Forget), what arrived after the list was asked
       for wins.
   A new connection of the feed starts over (Reset): the numbers may be a
   restarted gateway's, and a list asked for before it is dropped. A list
   asked for before one already applied is dropped too.

   Safe from any thread. The web UI's bgWait* functions are the same rules. *)
type
  TBgWaitRow = record
    Handle, Session, Kind, Agent: string;   { Kind: 'subagent' or 'shell' }
    CanKill: Boolean;
  end;
  TBgWaitRows = array of TBgWaitRow;
  TBgWaitSync = record
    Epoch, Gen: Integer;
  end;
  TBgWaitSeen = record
    Row: TBgWaitRow;
    Seq: Int64;
    Gen: Integer;
    Waiting: Boolean;
  end;

  TBgWaitState = class
  private
    FLock: TCriticalSection;
    FRows: TBgWaitRows;
    FSeen: array of TBgWaitSeen;
    FEpoch, FGen, FAppliedGen: Integer;
    function RowIndex(const Handle: string): Integer;
    function SeenIndex(const Handle: string): Integer;
    procedure SetRow(const Row: TBgWaitRow);
    procedure DropRow(const Handle: string);
    procedure Note(const Row: TBgWaitRow; Seq: Int64; Waiting: Boolean);
  public
    constructor Create;
    destructor Destroy; override;
    { The feed connected, or connected again. }
    procedure Reset;
    (* A "background_wait" event. False when it changed nothing (an event
       older than what is known about that handle is ignored). *)
    function ApplyEvent(Seq: Int64; const Handle, Session, Kind, Agent: string;
                        CanKill, Waiting: Boolean): Boolean;
    { Call before asking for the job list; hand the result to ApplyList. }
    function BeginSync: TBgWaitSync;
    (* The job list that was asked for at Sync: EventSeq its "event_seq" (0
       when it has none), Jobs the running jobs a turn waits on. False when
       the list was dropped (asked for before a Reset, or before a list
       already applied). *)
    function ApplyList(const Sync: TBgWaitSync; EventSeq: Int64;
                       const Jobs: TBgWaitRows): Boolean;
    { The same from the body of GET /v1/background. False also when it is not one. }
    function ApplyListJSON(const Sync: TBgWaitSync; const JSON: string): Boolean;
    { Is chat Session's turn waiting on something that can be sent? }
    function WaitingFor(const Session: string; out IsCommand: Boolean): Boolean;
    function RowsOf(const Session: string): TBgWaitRows;
    (* This client knows chat Session waits on nothing any more (it sent
       the jobs away, or the turn ended): counts as said after every list
       asked for so far. *)
    procedure Forget(const Session: string);
    function Count: Integer;
  end;

{ The body of GET /v1/projects/<p>/tasks, decoded. }
function ParseTasks(const JSON, Project: string): TTaskRows;
{ The body of GET /v1/projects/<p>/activity, decoded. }
function ParseActivity(const JSON: string): TActivityRows;

(* The edit a task form makes. Creating: every field, the owner only when
   there is one. Editing Before: only what differs from it, waits-on
   compared as a set. *)
function TaskEditFrom(const Before: TTaskRow; Creating: Boolean;
  const Title, Notes, Assignee, Criteria: string;
  const WaitsOn: TClientStrings): TTaskEdit;
function TaskEditIsEmpty(const E: TTaskEdit): Boolean;
{ The request body for an edit: the set fields, nothing else. }
function TaskEditJSON(const E: TTaskEdit): string;

(* A task as a row on the board: its id and title, then who owns it, what
   it was found for, and what it is waiting for -- a verdict, or other
   tasks -- as the web desktop's board says it. *)
function TaskLine(const T: TTaskRow): string;

{ The bodies of GET /v1/agents and GET /v1/teams/<t>/feed, decoded. }
function ParseAgents(const JSON: string): TAgentRows;
function ParseTeamFeed(const JSON: string): TTeamFeed;

{ One "data:" payload of /v1/desktop/events, decoded. False when it is not
  JSON. A held tool call (permission_request) carries the ask's id in Id and
  its AskSummary in Line. }
function ParseDesktopEvent(const Payload: string; out Ev: TDesktopEvent): Boolean;

(* ---- desktop commands ----
   The web desktop's SHELL_ACTIONS, for a native window manager. The
   geometry is here, not in the form, so it is the same on both desktops
   and can be tested without one. *)

{ The actions of a desktop-command event (its Raw). }
function ParseDesktopActions(const EventJSON: string): TDesktopActions;

{ Actions whose effect outlives the screen -- a project made, a turn
  started, a page written. The gateway names ONE desktop to run them; the
  others skip them, or two desktops would build the same app twice. }
function DesktopActionHasEffects(const Do_: string): Boolean;

{ tile: a grid of ceil(sqrt(n)) columns over the stage, 4 px apart. }
function TileRects(Count: Integer; StageW, StageH: Double): TDeskRects;
{ cascade: one size, each step down and to the right. }
function CascadeRects(Count: Integer; StageW, StageH: Double): TDeskRects;
(* place: a named region (left, top-right, center...) and a size (full,
   half, third, quarter), or x/y/w/h. "half" on the left is half the width
   at full height; in a corner, half of both. Never off the stage. *)
function PlaceRect(const Cur: TDeskRect; StageW, StageH: Double;
  const A: TDesktopAction): TDeskRect;

(* ---- the calling context ----

   Names whoever is about to make requests, so a trace can say which window
   or conversation a call came from. Per THREAD, not per client: one client
   object serves every window, and the deep-research call runs on its own
   thread while the main one keeps serving the board -- a single shared
   field would attribute whichever finished last to whoever set it first.

   Callers set it at the top of an operation and are not required to clear
   it; the next Set on that thread replaces it. '' means unattributed,
   which a trace should render rather than hide. *)
procedure SetClientContext(const Name: string);
function ClientContext: string;

(* One GET of any https or http URL into Dest, as it arrives: a download.
   Not a gateway call -- no token goes with it. Headers are name, value,
   name, value (a Range, say). Redirects are followed. Stop is asked as
   data arrives and about twice a second while none does; when it says
   True the download ends with Err = 'stopped'. A read that brings nothing
   for ReadTimeoutMs fails. Status is the HTTP status (0 when there was no
   answer); True only for a 2xx whose body arrived whole. *)
function HttpGetTo(const URL: string; const Headers: array of string;
  Dest: TStream; Stop: TClientStopFunc; ReadTimeoutMs: Integer;
  out Status: Integer; out Err: string): Boolean;

implementation

uses
  PasClaw.JSON,
  PasClaw.Utils,
  PasClaw.Client.Suggest,    { ParseSuggestReply -- /v1/suggest's answer }
  DateUtils,                 { MilliSecondsBetween -- request timing }
  Math,                      { Ceil, Floor, Min, Max -- window geometry }
  {$IFDEF FPC}
  IdHTTP, IdGlobal,
  {$IFNDEF FREEPASCALOS}IdSSLOpenSSL,{$ENDIF}   { FreePascalOS: no OpenSSL, see NewHttp }
  {$IF DEFINED(FPC) AND DEFINED(LINUX)}PasClaw.Net.TLS,{$IFEND}
  IdComponent;
  {$ELSE}
  { Delphi: the platform's own HTTP stack, so no Indy and no OpenSSL. }
  System.Net.URLClient, System.Net.HttpClient;
  {$ENDIF}

{ Defined further down, used by the board calls above them. }
function Call(C: TPasClawClient; const Method, Path, Body: string;
  out Resp, Err: string): Boolean; forward;
function StringsOf(Arr: TJsonArray): TClientStrings; forward;

function ParseChatMessages(const ArrayJSON: string): TChatMessages;
var
  Arr: TJsonArray;
  Root, Item: TJsonObject;
  I, N: Integer;
begin
  SetLength(Result, 0);
  if Trim(ArrayJSON) = '' then Exit;
  Arr := nil;
  Root := nil;
  try
    { The parser's entry point is an object, so wrap the array in one. }
    Root := TJsonObject.Parse('{"m":' + ArrayJSON + '}');
  except
    Exit;
  end;
  if Root = nil then Exit;
  try
    (* ChildArray and ItemObject hand back NON-OWNING wrappers -- see
       CreateWrapping(D, False) in PasClaw.JSON -- so every one of them is
       the caller's to free. A transcript is the worst place to forget:
       reopening long conversations is exactly what the Library invites,
       and the desktop process is long-lived, so a wrapper per message per
       open accumulates for the life of the app. One wrapper per iteration,
       freed in a finally; the array freed before the root. *)
    Arr := Root.ChildArray('m');
    if Arr = nil then Exit;
    SetLength(Result, Arr.Count);
    N := 0;
    for I := 0 to Arr.Count - 1 do
    begin
      Item := Arr.ItemObject(I);
      if Item = nil then Continue;
      try
        Result[N].Role    := Item.GetStr('role', '');
        Result[N].Content := Item.GetStr('content', '');
      finally
        Item.Free;
      end;
      if Result[N].Role <> '' then Inc(N);
    end;
    SetLength(Result, N);
  finally
    Arr.Free;
    Root.Free;
  end;
end;

threadvar
  GContext: string;

procedure SetClientContext(const Name: string);
begin
  GContext := Name;
end;

function ClientContext: string;
begin
  Result := GContext;
end;

type
  { Indy hands us the body as it arrives; this feeds the caller's callback
    without buffering the whole SSE stream first. }
  TSSEStream = class(TStream)
  private
    FBuf: string;
    FCarry: TBytes;   { a character cut off at the end of the last read }
    FText: string;
    FOnChunk: TChatChunkProc;
    FOnTool: TToolTraceProc;
    FAbort: Boolean;
    procedure Consume(const Data: string);
    procedure HandleToolComment(const Payload: string);
    procedure HandleThinkingComment(const Payload: string);
    procedure HandleUsageComment(const Payload: string);
  public
    OnThinking: TChatThinkingProc;
    OnUsage: TChatUsageProc;
    constructor Create(AOnChunk: TChatChunkProc;
      AOnTool: TToolTraceProc = nil);
    function Write(const Buffer; Count: Longint): Longint; override;
    function Read(var Buffer; Count: Longint): Longint; override;
    function Seek(Offset: Longint; Origin: Word): Longint; override;
    property Text: string read FText;
    property Aborted: Boolean read FAbort;
    { Ask the caller whether to stop, with nothing having arrived. }
    function AskStop: Boolean;
  end;

constructor TSSEStream.Create(AOnChunk: TChatChunkProc;
  AOnTool: TToolTraceProc);
begin
  inherited Create;
  FOnChunk := AOnChunk;
  FOnTool := AOnTool;
end;

(* One ": pasclaw-tool {...}" comment off the chat stream.

   These ride the SSE channel as comments precisely so a client that does
   not care keeps working: an OpenAI-compatible consumer skips them without
   knowing they exist. A client that DOES care gets the model's working
   shown. *)
procedure TSSEStream.HandleToolComment(const Payload: string);
var
  Obj: TJsonObject;
  Kind, Name, Detail: string;
  IsErr: Boolean;
begin
  if not Assigned(FOnTool) then Exit;
  try
    Obj := TJsonObject.Parse(Payload);
  except
    Exit;
  end;
  if Obj = nil then Exit;
  try
    Kind := Obj.GetStr('t', '');
    Name := Obj.GetStr('name', '');
    if Kind = 'call' then
    begin
      Detail := Obj.GetStr('args', '');
      IsErr := False;
    end
    else
    begin
      Detail := Obj.GetStr('err', '');
      IsErr := Detail <> '';
      if not IsErr then Detail := Obj.GetStr('result', '');
    end;
    if Name <> '' then FOnTool(Kind, Name, Detail, IsErr);
  finally
    Obj.Free;
  end;
end;

procedure TSSEStream.HandleThinkingComment(const Payload: string);
var
  Obj: TJsonObject;
begin
  if not Assigned(OnThinking) then Exit;
  try
    Obj := TJsonObject.Parse(Payload);
  except
    Exit;
  end;
  if Obj = nil then Exit;
  try
    OnThinking(Obj.GetStr('text', ''), Obj.GetBool('first', False),
               Integer(Obj.GetInt('round', 1)));
  finally
    Obj.Free;
  end;
end;

procedure TSSEStream.HandleUsageComment(const Payload: string);
var
  Obj: TJsonObject;
  U: TChatUsage;
begin
  if not Assigned(OnUsage) then Exit;
  try
    Obj := TJsonObject.Parse(Payload);
  except
    Exit;
  end;
  if Obj = nil then Exit;
  try
    U.InputTokens      := Obj.GetInt('input_tokens', 0);
    U.OutputTokens     := Obj.GetInt('output_tokens', 0);
    U.CacheReadTokens  := Obj.GetInt('cache_read_tokens', 0);
    U.CacheWriteTokens := Obj.GetInt('cache_write_tokens', 0);
    U.Iterations       := Integer(Obj.GetInt('iterations', 0));
    OnUsage(U);
  finally
    Obj.Free;
  end;
end;

function ChatStreamFeed(const Data: string; OnChunk: TChatChunkProc;
  OnTool: TToolTraceProc; out Stopped: Boolean): string;
var
  S: TSSEStream;
  B: TBytes;
begin
  S := TSSEStream.Create(OnChunk, OnTool);
  try
    B := TEncoding.UTF8.GetBytes(Data);
    try
      if Length(B) > 0 then S.Write(B[0], Length(B));
    except
      on E: EAbort do ;
    end;
    Stopped := S.Aborted;
    Result := S.Text;
  finally
    S.Free;
  end;
end;

function TSSEStream.AskStop: Boolean;
begin
  if (not FAbort) and Assigned(FOnChunk) then
    FOnChunk('', FAbort);
  Result := FAbort;
end;

function TSSEStream.Read(var Buffer; Count: Longint): Longint;
begin
  Result := 0;
end;

function TSSEStream.Seek(Offset: Longint; Origin: Word): Longint;
begin
  Result := 0;
end;

procedure TSSEStream.Consume(const Data: string);
var
  NL: Integer;
  Line, Payload, Delta: string;
  Obj, Choice, DeltaObj: TJsonObject;
  Arr: TJsonArray;
begin
  FBuf := FBuf + Data;
  repeat
    NL := Pos(#10, FBuf);
    if NL = 0 then Break;
    Line := Copy(FBuf, 1, NL - 1);
    Delete(FBuf, 1, NL);
    Line := StringReplace(Line, #13, '', [rfReplaceAll]);
    (* The gateway's ": pasclaw-tool ..." SSE comments carry tool detail.
       Routed to the trace callback when a caller wants it, skipped
       otherwise -- which is what keeps a plain OpenAI client working
       against this stream. Paren-star delimiters because a brace in the
       example would close the comment. *)
    if Line = '' then Continue;
    if Line[1] = ':' then
    begin
      if HasPrefix(Line, ': pasclaw-tool ') then
        HandleToolComment(Trim(Copy(Line, 16, MaxInt)))
      else if HasPrefix(Line, ': pasclaw-thinking ') then
        HandleThinkingComment(Trim(Copy(Line, 20, MaxInt)))
      else if HasPrefix(Line, ': pasclaw-usage ') then
        HandleUsageComment(Trim(Copy(Line, 17, MaxInt)));
      { nothing to show, but a moment to ask the caller whether to stop }
      if AskStop then Break;
      Continue;
    end;
    if not HasPrefix(Line, 'data:') then Continue;
    Payload := Trim(Copy(Line, 6, MaxInt));
    if (Payload = '') or (Payload = '[DONE]') then Continue;
    Delta := '';
    try
      Obj := TJsonObject.Parse(Payload);
    except
      Continue;
    end;
    try
      Arr := Obj.ChildArray('choices');
      if (Arr <> nil) and (Arr.Count > 0) then
      begin
        Choice := Arr.ItemObject(0);
        if Choice <> nil then
        begin
          DeltaObj := Choice.ChildObject('delta');
          if DeltaObj <> nil then
            Delta := DeltaObj.GetStr('content', '');
        end;
      end;
    finally
      Obj.Free;
    end;
    if Delta = '' then Continue;
    FText := FText + Delta;
    if Assigned(FOnChunk) then
      FOnChunk(Delta, FAbort);
    { stopped: what is left of this read belongs to a turn nobody wants }
    if FAbort then Break;
  until False;
end;

function UTF8WholeLength(const B: TBytes; Len: Integer): Integer;
var
  I, Need: Integer;
begin
  Result := Len;
  if Len <= 0 then Exit(0);
  { back over continuation bytes to the start of the last character }
  I := Len - 1;
  while (I > 0) and (Len - I < 4) and ((B[I] and $C0) = $80) do Dec(I);
  if B[I] >= $F0 then Need := 4
  else if B[I] >= $E0 then Need := 3
  else if B[I] >= $C0 then Need := 2
  else Need := 1;
  if I + Need > Len then Result := I;
end;

(* Bytes off the wire, as text. The gateway sends UTF-8. An FPC string IS
   UTF-8 bytes, so they pass through. A Delphi string is UTF-16, and the
   bytes used to go through an AnsiString -- decoded in the system code
   page, so every accent, dash and emoji in a reply arrived as two or three
   wrong characters. Decoded as UTF-8 now, with a character split across
   two reads carried to the next. *)
function TakeUTF8(var Carry: TBytes; const Buffer; Count: Longint): string;
{$IFDEF FPC}
var
  S: AnsiString;
begin
  SetLength(S, Count);
  Move(Buffer, S[1], Count);
  Result := string(S);
end;
{$ELSE}
var
  All: TBytes;
  N, Whole: Integer;
begin
  N := Length(Carry);
  SetLength(All, N + Count);
  if N > 0 then Move(Carry[0], All[0], N);
  Move(Buffer, All[N], Count);
  Whole := UTF8WholeLength(All, Length(All));
  Result := TEncoding.UTF8.GetString(All, 0, Whole);
  Carry := Copy(All, Whole, Length(All) - Whole);
end;
{$ENDIF}

function TSSEStream.Write(const Buffer; Count: Longint): Longint;
begin
  Result := Count;
  if Count <= 0 then Exit;
  Consume(TakeUTF8(FCarry, Buffer, Count));
  { Indy has no cancel hook on the content stream, so an aborted stream
    raises out of Write -- the caller catches it and keeps the text so far. }
  if FAbort then
    raise EAbort.Create('chat aborted by caller');
end;


{ ------------------------------------------------------- UI block parsing -- }

function ParseOneUIBlock(const JSONText: string; out Block: TUIBlock): Boolean;
var
  Obj, Item: TJsonObject;
  Arr: TJsonArray;
  I, N: Integer;
  UI: string;
begin
  Result := False;
  FillChar(Block, SizeOf(Block), 0);
  Block.Kind := ubNone;
  Block.Title := ''; Block.Text := ''; Block.Kind_ := '';
  SetLength(Block.Steps, 0);
  SetLength(Block.Buttons, 0);

  try
    Obj := TJsonObject.Parse(JSONText);
  except
    Exit;   { unparseable -> the caller leaves it as visible text }
  end;
  try
    UI := LowerCase(Trim(Obj.GetStr('ui', '')));
    if      UI = 'wizard'  then Block.Kind := ubWizard
    else if UI = 'message' then Block.Kind := ubMessage
    else if UI = 'ask'     then Block.Kind := ubAsk
    else Exit;

    Block.Title := Obj.GetStr('title', '');
    Block.Text  := Obj.GetStr('text', '');
    Block.Kind_ := LowerCase(Obj.GetStr('kind', ''));
    if Block.Kind_ = '' then
      if Block.Kind = ubAsk then Block.Kind_ := 'ask' else Block.Kind_ := 'info';

    Arr := Obj.ChildArray('steps');
    if Arr <> nil then
    begin
      SetLength(Block.Steps, Arr.Count);
      N := 0;
      for I := 0 to Arr.Count - 1 do
      begin
        Item := Arr.ItemObject(I);
        if Item = nil then Continue;
        Block.Steps[N].Title := Item.GetStr('title', '');
        Block.Steps[N].Body  := Item.GetStr('body', '');
        if (Block.Steps[N].Title = '') and (Block.Steps[N].Body = '') then Continue;
        Inc(N);
      end;
      SetLength(Block.Steps, N);
    end;

    Arr := Obj.ChildArray('buttons');
    if Arr <> nil then
    begin
      SetLength(Block.Buttons, Arr.Count);
      N := 0;
      for I := 0 to Arr.Count - 1 do
      begin
        Item := Arr.ItemObject(I);
        if Item = nil then Continue;
        Block.Buttons[N].Caption := Item.GetStr('label', '');
        Block.Buttons[N].Value   := Item.GetStr('value', Block.Buttons[N].Caption);
        if Block.Buttons[N].Caption = '' then Continue;
        Inc(N);
      end;
      SetLength(Block.Buttons, N);
    end;

    { A wizard with no steps is not a wizard; rendering an empty one would be
      worse than leaving the text. }
    if (Block.Kind = ubWizard) and (Length(Block.Steps) = 0) then Exit;
    { A question with no buttons gets one, so it can at least be dismissed. }
    if (Block.Kind in [ubMessage, ubAsk]) and (Length(Block.Buttons) = 0) then
    begin
      SetLength(Block.Buttons, 1);
      Block.Buttons[0].Caption := 'OK';
      Block.Buttons[0].Value   := 'OK';
    end;
    Result := True;
  finally
    Obj.Free;
  end;
end;

procedure ParseUIBlocks(const Reply: string; out VisibleText: string;
  out Blocks: TUIBlocks);
const
  Fence = '```pasclaw-ui';
var
  Rest, Body, Before: string;
  P, Q: Integer;
  Block: TUIBlock;
begin
  VisibleText := Reply;
  SetLength(Blocks, 0);
  if Pos(Fence, Reply) = 0 then Exit;

  VisibleText := '';
  Rest := Reply;
  repeat
    P := Pos(Fence, Rest);
    if P = 0 then
    begin
      VisibleText := VisibleText + Rest;
      Break;
    end;
    Before := Copy(Rest, 1, P - 1);
    Rest := Copy(Rest, P + Length(Fence), MaxInt);
    { Body runs to the closing fence. An unterminated block is malformed:
      put the whole thing back rather than swallowing the rest of the reply. }
    Q := Pos('```', Rest);
    if Q = 0 then
    begin
      VisibleText := VisibleText + Before + Fence + Rest;
      Break;
    end;
    Body := Copy(Rest, 1, Q - 1);
    Rest := Copy(Rest, Q + 3, MaxInt);

    if ParseOneUIBlock(Body, Block) then
    begin
      SetLength(Blocks, Length(Blocks) + 1);
      Blocks[High(Blocks)] := Block;
      VisibleText := VisibleText + Before;
    end
    else
      { Not a block we understand -- leave it where the model put it. }
      VisibleText := VisibleText + Before + Fence + Body + '```';
  until False;
  VisibleText := Trim(VisibleText);
end;

{ ----------------------------------------------------------- event stream -- }

type
  (* Feeds /v1/desktop/events into the caller's callback as frames arrive.
     Same shape as TSSEStream above; different payload. *)
  TEventStream = class(TStream)
  private
    FBuf: string;
    FCarry: TBytes;   { a character cut off at the end of the last read }
    FOnEvent: TDesktopEventProc;
    FStop: Boolean;
    procedure Consume(const Data: string);
  public
    constructor Create(AOnEvent: TDesktopEventProc);
    function Write(const Buffer; Count: Longint): Longint; override;
    function Read(var Buffer; Count: Longint): Longint; override;
    function Seek(Offset: Longint; Origin: Word): Longint; override;
    property Stopped: Boolean read FStop;
  end;

  { The same sink shape for /v1/logs. Separate class rather than a mode flag
    on the one above: the payloads have nothing in common -- one is a JSON
    object, one is a bracketed line -- and a stream that had to ask which it
    was would be harder to read than two that each know. }
  TLogStream = class(TStream)
  private
    FBuf: string;
    FCarry: TBytes;   { a character cut off at the end of the last read }
    FOnLine: TLogLineProc;
    FStop: Boolean;
    procedure Consume(const Data: string);
  public
    constructor Create(AOnLine: TLogLineProc);
    function Write(const Buffer; Count: Longint): Longint; override;
    function Read(var Buffer; Count: Longint): Longint; override;
    function Seek(Offset: Longint; Origin: Word): Longint; override;

    property Stopped: Boolean read FStop;
  end;

constructor TEventStream.Create(AOnEvent: TDesktopEventProc);
begin
  inherited Create;
  FOnEvent := AOnEvent;
end;

function TEventStream.Read(var Buffer; Count: Longint): Longint;
begin
  Result := 0;
end;

function TEventStream.Seek(Offset: Longint; Origin: Word): Longint;
begin
  Result := 0;
end;

function ParseDesktopEvent(const Payload: string; out Ev: TDesktopEvent): Boolean;
var
  Obj, Ask: TJsonObject;
begin
  Ev := Default(TDesktopEvent);
  Ev.Raw := Payload;
  Result := False;
  try
    Obj := TJsonObject.Parse(Payload);
  except
    Exit;
  end;
  if Obj = nil then Exit;
  try
    Ev.Seq     := Obj.GetInt('seq', 0);
    Ev.EvType  := Obj.GetStr('type', '');
    Ev.Project := Obj.GetStr('project', '');
    Ev.Task    := Obj.GetStr('task', '');
    Ev.Id      := Obj.GetStr('id', '');
    Ev.Status  := Obj.GetStr('status', '');
    Ev.Line    := Obj.GetStr('line', '');
    (* Some event types name their fields differently. Mapping them onto
       Status and Line keeps the record flat -- a client that asks "what
       happened, and what is it called" reads the same two fields whatever
       produced them, instead of re-parsing Raw per type.

       Without this, `app` events arrived with an empty Status and `page`
       events with nothing but an id: everything a client would say about
       them was in the JSON and not in the record. *)
    if Ev.EvType = 'page-progress' then
    begin
      Ev.Status := Obj.GetStr('phase', '');
      Ev.Line   := Obj.GetStr('detail', '');
    end
    else if Ev.EvType = 'app' then
      Ev.Status := Obj.GetStr('state', '')
    else if Ev.EvType = 'app-dirty' then
    begin
      if Obj.GetBool('dirty', False) then Ev.Status := 'dirty'
                                     else Ev.Status := 'clean';
    end
    else if Ev.EvType = 'page' then
      Ev.Line := Obj.GetStr('title', '')
    else if Ev.EvType = 'hello' then
      { the name the gateway knows this reader by }
      Ev.Id := Obj.GetStr('client', '')
    else if Ev.EvType = 'desktop-command' then
      { the one desktop that runs the actions with effects }
      Ev.Id := Obj.GetStr('target', '')
    else if Ev.EvType = 'agent' then
      { an agent started or finished a turn }
      Ev.Id := Obj.GetStr('name', '')
    else if Ev.EvType = 'background_done' then
    begin
      { a background job finished: which, for which chat, and how }
      Ev.Id      := Obj.GetStr('handle', '');
      Ev.Session := Obj.GetStr('session', '');
      Ev.Status  := Obj.GetStr('kind', '');
      Ev.Line    := Obj.GetStr('summary', '');
    end
    else if Ev.EvType = 'background_wait' then
    begin
      Ev.Id      := Obj.GetStr('handle', '');
      Ev.Session := Obj.GetStr('session', '');
      Ev.Status  := Obj.GetStr('kind', '');
      Ev.Line    := Obj.GetStr('agent', '');
      Ev.Waiting := Obj.GetBool('waiting', False);
    end
    else if Ev.EvType = 'agent-activity' then
    begin
      { what a working agent is doing: its tool, and the call's detail }
      Ev.Id := Obj.GetStr('name', '');
      Ev.Line := Obj.GetStr('tool', '');
      if Obj.GetStr('detail', '') <> '' then
        Ev.Line := Ev.Line + '(' + Obj.GetStr('detail', '') + ')';
    end
    else if Ev.EvType = 'permission_request' then
    begin
      { The held call is nested under "ask": its id, and what it would do. }
      Ask := Obj.ChildObject('ask');
      if Ask <> nil then
      try
        Ev.Id := Ask.GetStr('id', '');
        Ev.Line := AskSummary(Ask.GetStr('tool', ''),
          Ask.GetStr('resource', ''), Ask.GetStr('args', ''));
      finally
        Ask.Free;
      end;
    end;
    Result := True;
  finally
    Obj.Free;
  end;
end;

{ nil, never an exception, for a body that is empty or not JSON. }
function ParseObjOrNil(const S: string): TJsonObject;
begin
  try
    Result := TJsonObject.Parse(S);
  except
    Result := nil;
  end;
end;

(* A number in an action, given as a number or as a string of one. Read
   from the JSON text rather than through a "missing" sentinel: on FPC
   x86_64 a Double never compares equal to an Extended constant. *)
function ActionNumber(A: TJsonObject; const Key: string; out V: Double): Boolean;
var
  Raw: string;
  FS: TFormatSettings;
begin
  V := 0;
  Raw := Trim(A.GetRaw(Key, ''));
  if (Length(Raw) >= 2) and (Raw[1] = '"') then
    Raw := Trim(Copy(Raw, 2, Length(Raw) - 2));
  FS := FormatSettings;
  FS.DecimalSeparator := '.';
  Result := (Raw <> '') and TryStrToFloat(Raw, V, FS);
  if not Result then V := 0;
end;

function ParseDesktopActions(const EventJSON: string): TDesktopActions;
var
  Root, Item: TJsonObject;
  Arr: TJsonArray;
  I, N: Integer;
  A: TDesktopAction;
begin
  SetLength(Result, 0);
  Root := ParseObjOrNil(EventJSON);
  if Root = nil then Exit;
  try
    Arr := Root.ChildArray('actions');
    if Arr = nil then Exit;
    try
      SetLength(Result, Arr.Count);
      N := 0;
      for I := 0 to Arr.Count - 1 do
      begin
        Item := Arr.ItemObject(I);
        if Item = nil then Continue;
        try
          A := Default(TDesktopAction);
          A.Do_ := Item.GetStr('do', '');
          A.Key := Item.GetStr('key', '');
          A.Project := Item.GetStr('project', '');
          A.Brief := Item.GetStr('brief', '');
          A.Title := Item.GetStr('title', '');
          A.At := LowerCase(Item.GetStr('at', ''));
          A.Size := LowerCase(Item.GetStr('size', ''));
          A.Id := Item.GetStr('id', '');
          A.Query := Item.GetStr('query', '');
          A.Kind := Item.GetStr('kind', '');
          A.Template := Item.GetStr('template', '');
          A.Agent := Item.GetStr('agent', '');
          A.HasX := ActionNumber(Item, 'x', A.X);
          A.HasY := ActionNumber(Item, 'y', A.Y);
          A.HasW := ActionNumber(Item, 'w', A.W);
          A.HasH := ActionNumber(Item, 'h', A.H);
          Result[N] := A;
          Inc(N);
        finally
          Item.Free;
        end;
      end;
      SetLength(Result, N);
    finally
      Arr.Free;
    end;
  finally
    Root.Free;
  end;
end;

function DesktopActionHasEffects(const Do_: string): Boolean;
begin
  Result := (Do_ = 'build_app') or (Do_ = 'edit_app') or
            (Do_ = 'open_page') or (Do_ = 'team_up');
end;

function TileRects(Count: Integer; StageW, StageH: Double): TDeskRects;
var
  Cols, Rows, I: Integer;
  CW, CH: Double;
begin
  SetLength(Result, 0);
  if Count <= 0 then Exit;
  Cols := Ceil(Sqrt(Count));
  Rows := Ceil(Count / Cols);
  CW := Floor(StageW / Cols);
  CH := Floor(StageH / Rows);
  SetLength(Result, Count);
  for I := 0 to Count - 1 do
  begin
    Result[I].X := (I mod Cols) * CW;
    Result[I].Y := (I div Cols) * CH;
    Result[I].W := CW - 4;
    Result[I].H := CH - 4;
  end;
end;

function CascadeRects(Count: Integer; StageW, StageH: Double): TDeskRects;
var
  I: Integer;
  W0, H0: Double;
begin
  SetLength(Result, 0);
  if Count <= 0 then Exit;
  W0 := Min(720.0, Round(StageW * 0.62));
  H0 := Min(520.0, Round(StageH * 0.68));
  SetLength(Result, Count);
  for I := 0 to Count - 1 do
  begin
    Result[I].X := Min(24.0 + I * 26, Max(0.0, StageW - W0 - 8));
    Result[I].Y := Min(18.0 + I * 24, Max(0.0, StageH - H0 - 8));
    Result[I].W := W0;
    Result[I].H := H0;
  end;
end;

function PlaceRect(const Cur: TDeskRect; StageW, StageH: Double;
  const A: TDesktopAction): TDeskRect;
var
  F, W, H, X, Y: Double;
  SplitsX, SplitsY, HasF: Boolean;
begin
  W := 0;
  H := 0;
  if A.HasW then W := A.W;
  if A.HasH then H := A.H;
  HasF := True;
  if A.Size = 'full' then F := 1
  else if A.Size = 'half' then F := 0.5
  else if A.Size = 'third' then F := 1 / 3
  else if A.Size = 'quarter' then F := 0.25
  else
  begin
    HasF := False;
    F := 1;
  end;
  SplitsX := (Pos('left', A.At) > 0) or (Pos('right', A.At) > 0);
  SplitsY := (Pos('top', A.At) > 0) or (Pos('bottom', A.At) > 0);
  if HasF then
  begin
    if SplitsX or not SplitsY then W := Round(StageW * F) else W := StageW;
    if SplitsY or not SplitsX then H := Round(StageH * F) else H := StageH;
  end;
  if W <= 0 then W := Cur.W;
  if H <= 0 then H := Cur.H;
  W := Max(200.0, Min(W, StageW));
  H := Max(110.0, Min(H, StageH));
  X := Cur.X;
  Y := Cur.Y;
  if A.HasX then X := A.X;
  if A.HasY then Y := A.Y;
  if A.At <> '' then
  begin
    if Pos('right', A.At) > 0 then X := StageW - W
    else if Pos('left', A.At) > 0 then X := 0
    else X := Round((StageW - W) / 2);
    if Pos('bottom', A.At) > 0 then Y := StageH - H
    else if Pos('top', A.At) > 0 then Y := 0
    else Y := Round((StageH - H) / 2);
  end;
  { never off the stage, whatever was asked for }
  Result.X := Max(0.0, Min(X, StageW - W));
  Result.Y := Max(0.0, Min(Y, StageH - H));
  Result.W := W;
  Result.H := H;
end;

procedure TEventStream.Consume(const Data: string);
var
  NL: Integer;
  Line, Payload: string;
  Ev: TDesktopEvent;
begin
  FBuf := FBuf + Data;
  repeat
    NL := Pos(#10, FBuf);
    if NL = 0 then Break;
    Line := Copy(FBuf, 1, NL - 1);
    Delete(FBuf, 1, NL);
    Line := StringReplace(Line, #13, '', [rfReplaceAll]);
    if (Line = '') or (Line[1] = ':') then Continue;   { blank / keepalive }
    if not HasPrefix(Line, 'data:') then Continue;
    Payload := Trim(Copy(Line, 6, MaxInt));
    if Payload = '' then Continue;
    if not ParseDesktopEvent(Payload, Ev) then Continue;
    if Assigned(FOnEvent) then
      FOnEvent(Ev, FStop);
    if FStop then Break;
  until False;
end;

function TEventStream.Write(const Buffer; Count: Longint): Longint;
begin
  Result := Count;
  if Count <= 0 then Exit;
  Consume(TakeUTF8(FCarry, Buffer, Count));
  { Indy offers no cancel hook on the content stream, so a caller-requested
    stop unwinds through an exception the subscriber catches. }
  if FStop then
    raise EAbort.Create('event subscription stopped by caller');
end;

{$IFNDEF FPC}
(* ---- Delphi transport: System.Net.HttpClient ----

  Studio and Desktop are Delphi builds, and THTTPClient is the platform's
  own HTTP stack -- WinHTTP and SChannel on Windows, NSURLSession on macOS
  -- so an https gateway needs no OpenSSL DLLs next to the exe. FPC keeps
  Indy above, TaurusTLS and all.

  One TNetCall per request, the same lifetime as a TIdHTTP there: created
  for the call, registered so another thread can cut it, freed after.
  Errors come back the way Indy's did, so callers see no difference: a
  non-2xx answer raises EGatewayStatus with the status line as its message
  and the body alongside (EIdHTTPProtocolException's Message, ErrorCode
  and ErrorMessage), and a sink that asks to stop surfaces as EAbort.

  Cancelling is the part Indy made easy: Disconnect from another thread
  and the blocked read fails. THTTPClient has IHTTPRequest.Cancel, but
  whether that wakes a thread parked in a read depends on the platform
  stack (under Wine it does not; the read waits for the next byte). So
  the request runs on a thread of its own (TNetJob) and the caller waits
  on an event instead: a cancel wakes the caller at once, whatever the
  stack does. The job is then abandoned -- it still asks the request to
  cancel, and frees itself whenever its read does end -- and it never
  touches the caller's streams again: the body comes back to the caller's
  thread through a buffer, and the upload source is read under a lock the
  abandon takes. *)
type
  EGatewayStatus = class(Exception)
  public
    Code: Integer;
    Body: string;
  end;

  TNetJob = class;

  { What THTTPClient writes the body into: a hand-off to the waiting caller. }
  TJobSink = class(TStream)
  private
    FJob: TNetJob;
  public
    constructor Create(AJob: TNetJob);
    function Write(const Buffer; Count: Longint): Longint; override;
    function Read(var Buffer; Count: Longint): Longint; override;
    function Seek(const Offset: Int64; Origin: TSeekOrigin): Int64; override;
  end;

  { What THTTPClient reads the request body from: the caller's stream, read
    under the job's lock so an abandoned job cannot reach it after the
    caller has freed it. }
  TJobSource = class(TStream)
  private
    FJob: TNetJob;
    FSrc: TStream;
  protected
    function GetSize: Int64; override;
  public
    constructor Create(AJob: TNetJob; ASrc: TStream);
    function Read(var Buffer; Count: Longint): Longint; override;
    function Write(const Buffer; Count: Longint): Longint; override;
    function Seek(const Offset: Int64; Origin: TSeekOrigin): Int64; override;
  end;

  TNetJob = class
  private
    FRefs: Integer;
  public
    Lock: TCriticalSection;
    Wake: TEvent;
    Client: THTTPClient;
    Req: IHTTPRequest;
    Source: TJobSource;
    Sink: TJobSink;
    Pending: TBytesStream;    { body bytes not yet handed to the caller }
    Sent: Int64;              { upload progress }
    Headers: TNetHeaders;
    Done, Abandoned: Boolean;
    ErrMsg: string;
    Failed: Boolean;
    Code: Integer;
    Mime, StatusText: string;
    RespHeaders: TNetHeaders;
    constructor Create;
    destructor Destroy; override;
    procedure Release;
    procedure Abandon;
    procedure ReceiveData(const Sender: TObject; AContentLength: Int64;
      AReadCount: Int64; var AAbort: Boolean);
    procedure Execute;
  end;

  TNetCall = class
  private
    FLock: TCriticalSection;
    FJob: TNetJob;
    FCancelled: Boolean;
    FHeaders: TNetHeaders;
    FReadMs, FConnectMs: Integer;
    FCode: Integer;
    FMime: string;
    FRespHeaders: TNetHeaders;
    function SinkStopped: Boolean;
  public
    { A streamed sink's own stop flag, checked as data arrives. }
    Stopped: TFunc<Boolean>;
    { Ask Stopped this often while nothing arrives; 0 only when something does. }
    StopPollMs: Integer;
    { Upload progress: called on the caller's thread; Cancel stops it. }
    OnProgress: TUploadProgressProc;
    UploadCancelled: Boolean;
    constructor Create(const Token: string; ReadTimeoutMs: Integer;
      ConnectTimeoutMs: Integer = 15000);
    destructor Destroy; override;
    procedure Header(const Name, Value: string);
    (* One request. A 2xx body goes to Dest: as it arrives when Streamed,
       else once it is whole (so an error body never lands in, say, the
       caller's audio stream). Dest may be nil. *)
    procedure Run(const Method, URL: string; Src, Dest: TStream;
      Streamed: Boolean = False);
    { From any thread: wakes the caller now and gives up on the request. }
    procedure Cancel;
    function ResponseHeader(const Name: string): string;
    property ResponseCode: Integer read FCode;
    property MimeType: string read FMime;
  end;

function BytesText(const B: TBytes; Len: Integer): string;
begin
  if Len <= 0 then Exit('');
  Result := TEncoding.UTF8.GetString(B, 0, Len);
end;

function TextStream(const S: string): TBytesStream;
begin
  Result := TBytesStream.Create(TEncoding.UTF8.GetBytes(S));
end;

{ TJobSink }

constructor TJobSink.Create(AJob: TNetJob);
begin
  inherited Create;
  FJob := AJob;
end;

function TJobSink.Write(const Buffer; Count: Longint): Longint;
begin
  Result := Count;
  if Count <= 0 then Exit;
  FJob.Lock.Acquire;
  try
    if FJob.Abandoned then
      raise EAbort.Create('request abandoned');
    FJob.Pending.WriteBuffer(Buffer, Count);
  finally
    FJob.Lock.Release;
  end;
  FJob.Wake.SetEvent;
end;

function TJobSink.Read(var Buffer; Count: Longint): Longint;
begin
  Result := 0;
end;

function TJobSink.Seek(const Offset: Int64; Origin: TSeekOrigin): Int64;
begin
  Result := 0;
end;

{ TJobSource }

constructor TJobSource.Create(AJob: TNetJob; ASrc: TStream);
begin
  inherited Create;
  FJob := AJob;
  FSrc := ASrc;
end;

function TJobSource.GetSize: Int64;
begin
  FJob.Lock.Acquire;
  try
    if FJob.Abandoned then Exit(0);
    Result := FSrc.Size;
  finally
    FJob.Lock.Release;
  end;
end;

function TJobSource.Read(var Buffer; Count: Longint): Longint;
begin
  FJob.Lock.Acquire;
  try
    if FJob.Abandoned then
      raise EAbort.Create('request abandoned');
    Result := FSrc.Read(Buffer, Count);
    Inc(FJob.Sent, Result);
  finally
    FJob.Lock.Release;
  end;
  if Result > 0 then FJob.Wake.SetEvent;
end;

function TJobSource.Write(const Buffer; Count: Longint): Longint;
begin
  Result := 0;
end;

function TJobSource.Seek(const Offset: Int64; Origin: TSeekOrigin): Int64;
begin
  FJob.Lock.Acquire;
  try
    if FJob.Abandoned then Exit(0);
    Result := FSrc.Seek(Offset, Origin);
    if (Origin = soBeginning) and (Offset = 0) then FJob.Sent := 0;
  finally
    FJob.Lock.Release;
  end;
end;

{ TNetJob }

constructor TNetJob.Create;
begin
  inherited Create;
  FRefs := 2;                  { the caller and the job's thread }
  Lock := TCriticalSection.Create;
  Wake := TEvent.Create(nil, False, False, '');
  Pending := TBytesStream.Create;
  Client := THTTPClient.Create;
  Sink := TJobSink.Create(Self);
end;

destructor TNetJob.Destroy;
begin
  Req := nil;
  Client.Free;
  Source.Free;
  Sink.Free;
  Pending.Free;
  Wake.Free;
  Lock.Free;
  inherited;
end;

procedure TNetJob.Release;
begin
  if TInterlocked.Decrement(FRefs) = 0 then Free;
end;

procedure TNetJob.Abandon;
begin
  Lock.Acquire;
  try
    Abandoned := True;
    { The platform's own cancel too: where it closes the connection, the
      job's thread ends now rather than at the gateway's next byte. }
    if (Req <> nil) and not Done then
      try
        Req.Cancel;
      except
      end;
  finally
    Lock.Release;
  end;
end;

procedure TNetJob.ReceiveData(const Sender: TObject; AContentLength: Int64;
  AReadCount: Int64; var AAbort: Boolean);
begin
  if Abandoned then AAbort := True;
end;

procedure TNetJob.Execute;
var
  Resp: IHTTPResponse;
begin
  try
    try
      Resp := Client.Execute(Req, Sink, Headers);
      Code := Resp.StatusCode;
      Mime := Resp.MimeType;
      RespHeaders := Resp.Headers;
      StatusText := Resp.StatusText;
      Resp := nil;
    except
      on E: Exception do
      begin
        Failed := True;
        ErrMsg := E.Message;
      end;
    end;
  finally
    Lock.Acquire;
    try
      Done := True;
    finally
      Lock.Release;
    end;
    Wake.SetEvent;
    Release;
  end;
end;

{ TNetCall }

constructor TNetCall.Create(const Token: string; ReadTimeoutMs: Integer;
  ConnectTimeoutMs: Integer);
begin
  inherited Create;
  FLock := TCriticalSection.Create;
  FReadMs := ReadTimeoutMs;
  FConnectMs := ConnectTimeoutMs;
  Header('Accept', 'application/json');
  if Token <> '' then
    Header('Authorization', 'Bearer ' + Token);
end;

destructor TNetCall.Destroy;
begin
  FLock.Free;
  inherited;
end;

procedure TNetCall.Header(const Name, Value: string);
var
  I: Integer;
begin
  for I := 0 to High(FHeaders) do
    if SameText(FHeaders[I].Name, Name) then
    begin
      FHeaders[I] := TNetHeader.Create(Name, Value);
      Exit;
    end;
  FHeaders := FHeaders + [TNetHeader.Create(Name, Value)];
end;

function TNetCall.ResponseHeader(const Name: string): string;
var
  I: Integer;
begin
  Result := '';
  for I := 0 to High(FRespHeaders) do
    if SameText(FRespHeaders[I].Name, Name) then
      Exit(FRespHeaders[I].Value);
end;

function TNetCall.SinkStopped: Boolean;
begin
  Result := Assigned(Stopped) and Stopped();
end;

procedure TNetCall.Cancel;
begin
  FLock.Acquire;
  try
    FCancelled := True;
    if FJob <> nil then FJob.Wake.SetEvent;
  finally
    FLock.Release;
  end;
end;

procedure TNetCall.Run(const Method, URL: string; Src, Dest: TStream;
  Streamed: Boolean);
var
  Job: TNetJob;
  Body, Head: TBytesStream;
  Chunk: TBytes;
  N: Integer;
  Finished, Gone, Cancel: Boolean;
  Sent, LastSent, Total: Int64;
  Text: string;
  E2: EGatewayStatus;
begin
  Job := TNetJob.Create;
  Body := TBytesStream.Create;
  Head := TBytesStream.Create;
  Gone := False;
  try
    Job.Client.HandleRedirects := True;
    Job.Client.ConnectionTimeout := FConnectMs;
    { 0 is Indy's "wait for the body indefinitely" -- a stream whose
      liveness is the arrival of chunks. }
    if FReadMs > 0 then
      Job.Client.ResponseTimeout := FReadMs
    else
      Job.Client.ResponseTimeout := MaxInt;
    Job.Client.OnReceiveData := Job.ReceiveData;
    Job.Headers := FHeaders;
    Job.Req := Job.Client.GetRequest(Method, URL);
    Total := 0;
    if Src <> nil then
    begin
      Job.Source := TJobSource.Create(Job, Src);
      Job.Req.SourceStream := Job.Source;
      Total := Src.Size;
    end;
    { Publish under the lock, refusing if a cancel got here first: a
      cancel that finds nothing to wake must not be lost. }
    FLock.Acquire;
    try
      if FCancelled then
      begin
        Job.Release;     { the thread's reference: it never starts }
        raise Exception.Create('request cancelled');
      end;
      FJob := Job;
    finally
      FLock.Release;
    end;
    TThread.CreateAnonymousThread(Job.Execute).Start;
    LastSent := 0;
    repeat
      if Assigned(Stopped) and (StopPollMs > 0) then
        Job.Wake.WaitFor(StopPollMs)   { timed out: nothing came, ask anyway }
      else
        Job.Wake.WaitFor(INFINITE);
      Job.Lock.Acquire;
      try
        Finished := Job.Done;
        Chunk := Copy(Job.Pending.Bytes, 0, Job.Pending.Size);
        Job.Pending.Clear;
        Sent := Job.Sent;
      finally
        Job.Lock.Release;
      end;
      N := Length(Chunk);
      if N > 0 then
      begin
        if Streamed and (Dest <> nil) then
        begin
          { the first bytes are kept too, so an error answer can be read }
          if Head.Size < 65536 then
            Head.WriteBuffer(Chunk[0], Min(N, 65536 - Integer(Head.Size)));
          Dest.WriteBuffer(Chunk[0], N);   { a sink's EAbort leaves from here }
        end
        else
          Body.WriteBuffer(Chunk[0], N);
      end;
      if Assigned(OnProgress) and (Sent <> LastSent) then
      begin
        LastSent := Sent;
        Cancel := False;
        OnProgress(Min(Sent, Total), Total, Cancel);
        if Cancel then
        begin
          UploadCancelled := True;
          raise EAbort.Create('upload cancelled');
        end;
      end;
      if SinkStopped then raise EAbort.Create('stopped by caller');
      if FCancelled then raise Exception.Create('request cancelled');
    until Finished;
    Gone := True;
    if Job.Failed then
      raise Exception.Create(Job.ErrMsg);
    FCode := Job.Code;
    FMime := Job.Mime;
    FRespHeaders := Job.RespHeaders;
    if (FCode < 200) or (FCode > 299) then
    begin
      if Streamed and (Dest <> nil) then
        Text := BytesText(Head.Bytes, Head.Size)
      else
        Text := BytesText(Body.Bytes, Body.Size);
      E2 := EGatewayStatus.Create(Format('HTTP/1.1 %d %s', [FCode, Job.StatusText]));
      E2.Code := FCode;
      E2.Body := Text;
      raise E2;
    end;
    if not Streamed and (Dest <> nil) and (Body.Size > 0) then
      Dest.WriteBuffer(Body.Bytes[0], Body.Size);
  finally
    FLock.Acquire;
    try
      FJob := nil;
    finally
      FLock.Release;
    end;
    { Leaving early -- a cancel, a stop, a sink that raised: the job's
      thread may still be inside the request. It is told to let go of the
      caller's streams and left to free itself. }
    if not Gone then Job.Abandon;
    Job.Release;
    Head.Free;
    Body.Free;
  end;
end;
{$ENDIF}

{ --------------------------------------------------------------- client -- }

constructor TPasClawClient.Create(const ABaseURL: string);
begin
  inherited Create;
  FBaseURL := ABaseURL;
  while (FBaseURL <> '') and (FBaseURL[Length(FBaseURL)] = '/') do
    SetLength(FBaseURL, Length(FBaseURL) - 1);
  FLogLock := TCriticalSection.Create;
  FRelayLock := TCriticalSection.Create;
  FLiveLock := TCriticalSection.Create;
  FLive := TList.Create;
  FEventLock := TCriticalSection.Create;
  FTimeoutMs := 30000;
  FModelTimeoutMs := 20 * 60 * 1000;   { deep research runs for minutes }
end;

(* Percent-encoding of S's UTF-8 bytes. FPC's string already holds them;
   Delphi's is UTF-16, and encoding its code units as they were wrote
   "%E9" for an e-acute (Latin-1, not UTF-8) and four hex digits for
   anything past U+00FF -- a file attached in Studio with such a name
   reached the gateway as a different, or broken, name. *)
function UrlEncode_(const S: string): string;
var
  I: Integer;
  C: Char;
{$IFNDEF FPC}
  U: UTF8String;
{$ENDIF}
begin
  Result := '';
{$IFDEF FPC}
  for I := 1 to Length(S) do
  begin
    C := S[I];
    if CharInSet(C, ['A'..'Z', 'a'..'z', '0'..'9', '-', '_', '.', '~', '/']) then
      Result := Result + C
    else
      Result := Result + '%' + IntToHex(Ord(C), 2);
  end;
{$ELSE}
  U := UTF8String(S);
  for I := 1 to Length(U) do
  begin
    C := Char(Ord(U[I]));
    if CharInSet(C, ['A'..'Z', 'a'..'z', '0'..'9', '-', '_', '.', '~', '/']) then
      Result := Result + C
    else
      Result := Result + '%' + IntToHex(Ord(U[I]), 2);
  end;
{$ENDIF}
end;

(* ReadTimeoutMs of 0 means "wait indefinitely for the body" -- correct for
   a stream whose liveness is the arrival of chunks. ConnectTimeout is kept
   separate and never infinite: a gateway that is not listening should fail
   in seconds, whatever the body clock says, or the UI hangs on a typo in
   the address. *)
destructor TPasClawClient.Destroy;
begin
  CancelLogs;
  CancelRelay;
  CancelEvents;
  CancelAll;
  FreeAndNil(FLogLock);
  FreeAndNil(FRelayLock);
  FreeAndNil(FLive);
  FreeAndNil(FLiveLock);
  FreeAndNil(FEventLock);
  inherited;
end;

{ ---- cancellation ----

  A request registers itself for as long as it is on the wire, so a cancel
  from another thread can reach the socket. Registration is cheap -- a
  pointer in a locked list -- and unconditional, because the call that
  matters is exactly the one nobody predicted would be slow. }

procedure TPasClawClient.TrackHttp(H: TObject);
begin
  if (FLiveLock = nil) or (FLive = nil) then Exit;
  FLiveLock.Acquire;
  try
    FLive.Add(H);
  finally
    FLiveLock.Release;
  end;
end;

procedure TPasClawClient.UntrackHttp(H: TObject);
var
  I: Integer;
begin
  if (FLiveLock = nil) or (FLive = nil) then Exit;
  FLiveLock.Acquire;
  try
    I := FLive.IndexOf(H);
    if I >= 0 then FLive.Delete(I);
  finally
    FLiveLock.Release;
  end;
end;

procedure TPasClawClient.CancelAll;
var
  I: Integer;
begin
  if (FLiveLock = nil) or (FLive = nil) then Exit;
  (* Disconnected UNDER the lock, not from a copy taken out of it.

     Copying the handles and releasing first looks kinder to the threads
     trying to unregister -- and hands every one of them the chance to
     finish, unregister and FREE its TIdHTTP before the loop below reaches
     it. Disconnect would then be a method call on freed memory, which no
     amount of try/except makes safe.

     UntrackHttp takes this lock before its owner frees anything, so holding
     it here is exactly what keeps these objects alive for the length of the
     call. The threads it blocks are the ones that must wait. *)
  FLiveLock.Acquire;
  try
    for I := 0 to FLive.Count - 1 do
      { Disconnecting from another thread is how Indy cancels a blocked
        read: the reader surfaces a socket error and unwinds. Swallowed
        because a race with normal completion is a no-op, not a problem. }
      try
        {$IFDEF FPC}
        TIdHTTP(FLive[I]).Disconnect(False);
        {$ELSE}
        TNetCall(FLive[I]).Cancel;
        {$ENDIF}
      except
      end;
  finally
    FLiveLock.Release;
  end;
end;

{$IFDEF FPC}
function NewHttp(const BaseURL, Token: string; ReadTimeoutMs: Integer;
  ConnectTimeoutMs: Integer = 15000): TIdHTTP;
{$IF DEFINED(FPC) AND DEFINED(LINUX)}
var
  TLSErr: string;
{$IFEND}
begin
  Result := TIdHTTP.Create(nil);
  Result.HandleRedirects := True;
  Result.ConnectTimeout  := ConnectTimeoutMs;
  Result.ReadTimeout     := ReadTimeoutMs;
  Result.Request.ContentType := 'application/json';
  Result.Request.Accept      := 'application/json';
  if Token <> '' then
    Result.Request.CustomHeaders.AddValue('Authorization', 'Bearer ' + Token);
  { A gateway reached over https (a tunnel, a remote box) needs the TLS
    handler; a local http gateway never touches it. FreePascalOS has no
    OpenSSL for Indy's: there the client speaks http only, and an https
    URL fails with Indy's "IOHandler value is not valid". }
  {$IFNDEF FREEPASCALOS}
  {$IF DEFINED(FPC) AND DEFINED(LINUX)}
  { Linux FPC: TaurusTLS on OpenSSL 3/4, or Indy's handler on 1.0.2,
    picked at the first https use (PasClaw.Net.TLS) -- so an http
    gateway does not pick one. When neither loads, the handler fails
    the request with the help text. }
  if (Length(BaseURL) >= 8) and SameText(Copy(BaseURL, 1, 8), 'https://') then
    Result.IOHandler := NewTLSClientIOHandler(Result, TLSErr);
  {$ELSE}
  Result.IOHandler := TIdSSLIOHandlerSocketOpenSSL.Create(Result);
  {$IFEND}
  {$ENDIF}
end;
{$ENDIF}

constructor TLogStream.Create(AOnLine: TLogLineProc);
begin
  inherited Create;
  FOnLine := AOnLine;
end;

function TLogStream.Read(var Buffer; Count: Longint): Longint;
begin
  Result := 0;
end;

function TLogStream.Seek(Offset: Longint; Origin: Word): Longint;
begin
  Result := 0;
end;

function TLogStream.Write(const Buffer; Count: Longint): Longint;
begin
  Result := Count;
  if Count <= 0 then Exit;
  Consume(TakeUTF8(FCarry, Buffer, Count));
  if FStop then
    raise EAbort.Create('log subscription stopped by caller');
end;

procedure TLogStream.Consume(const Data: string);
var
  NL, Close_: Integer;
  Line, Payload, Level, Body: string;
  Obj: TJsonObject;
begin
  FBuf := FBuf + Data;
  repeat
    NL := Pos(#10, FBuf);
    if NL = 0 then Break;
    Line := Copy(FBuf, 1, NL - 1);
    Delete(FBuf, 1, NL);
    Line := StringReplace(Line, #13, '', [rfReplaceAll]);
    if (Line = '') or (Line[1] = ':') then Continue;   { blank / keepalive }
    if not HasPrefix(Line, 'data:') then Continue;
    Payload := Trim(Copy(Line, 6, MaxInt));
    if Payload = '' then Continue;

    { The gateway JSON-escapes the line but does not quote it. Round-tripping
      it through the parser as a one-field object is cheaper than a second
      unescaper that could disagree with the first. }
    Obj := nil;
    try
      Obj := TJsonObject.Parse('{"m":"' + Payload + '"}');
    except
      Obj := nil;
    end;
    if Obj <> nil then
    begin
      try
        Payload := Obj.GetStr('m', Payload);
      finally
        Obj.Free;
      end;
    end;

    { "[info] listening on ..." -> level + body. A line that does not carry
      a tag is still a line; it is shown at info rather than dropped. }
    Level := 'info';
    Body  := Payload;
    if (Payload <> '') and (Payload[1] = '[') then
    begin
      Close_ := Pos(']', Payload);
      if Close_ > 2 then
      begin
        Level := Copy(Payload, 2, Close_ - 2);
        Body  := TrimLeft(Copy(Payload, Close_ + 1, MaxInt));
      end;
    end;

    if Assigned(FOnLine) then
      FOnLine(Level, Body, FStop);
    if FStop then Break;
  until False;
end;

{$IFDEF FPC}
procedure TPasClawClient.WatchLogs(OnLine: TLogLineProc);
var
  Http: TIdHTTP;
  Sink: TLogStream;
begin
  FLastError := '';
  Sink := TLogStream.Create(OnLine);
  Http := NewHttp(FBaseURL, FToken, 0);
  try
    { Same deal as WatchEvents: an open, mostly-idle connection. }
    Http.ReadTimeout := 0;
    Http.Request.Accept := 'text/event-stream';
    { Test the latch and publish the handle in one critical section -- see
      WatchEvents. BeginLogs clears the latch, before this thread exists. }
    FLogLock.Acquire;
    try
      if FLogCancelled then Exit;
      FLogHttp := Http;
    finally
      FLogLock.Release;
    end;
    try
      Http.Get(FBaseURL + '/v1/logs', Sink);
    except
      on E: EAbort do ;      { caller asked to stop }
      { A cancel arrives here as a socket error, which is the intended
        outcome and not worth recording as a failure. }
      on E: Exception do
        if not FLogCancelled then FLastError := E.Message;
    end;
  finally
    FLogLock.Acquire;
    try
      FLogHttp := nil;
    finally
      FLogLock.Release;
    end;
    Http.Free;
    Sink.Free;
  end;
end;
{$ELSE}
procedure TPasClawClient.WatchLogs(OnLine: TLogLineProc);
var
  Http: TNetCall;
  Sink: TLogStream;
begin
  FLastError := '';
  Sink := TLogStream.Create(OnLine);
  Http := TNetCall.Create(FToken, 0);
  try
    Http.Header('Accept', 'text/event-stream');
    Http.Stopped := function: Boolean begin Result := Sink.Stopped end;
    FLogLock.Acquire;
    try
      if FLogCancelled then Exit;
      FLogHttp := Http;
    finally
      FLogLock.Release;
    end;
    try
      Http.Run('GET', FBaseURL + '/v1/logs', nil, Sink, True);
    except
      on E: EAbort do ;
      on E: Exception do
        if not FLogCancelled then FLastError := E.Message;
    end;
  finally
    FLogLock.Acquire;
    try
      FLogHttp := nil;
    finally
      FLogLock.Release;
    end;
    Http.Free;
    Sink.Free;
  end;
end;
{$ENDIF}

procedure TPasClawClient.CancelLogs;
begin
  if FLogLock = nil then Exit;
  { Latched, and disconnected under the lock -- for both reasons spelled out
    on CancelEvents. This one had the same two holes; the Log window is
    opened and closed often enough to hit them. }
  FLogLock.Acquire;
  try
    FLogCancelled := True;
    if FLogHttp = nil then Exit;
    try
      {$IFDEF FPC}
      TIdHTTP(FLogHttp).Disconnect(False);
      {$ELSE}
      TNetCall(FLogHttp).Cancel;
      {$ENDIF}
    except
    end;
  finally
    FLogLock.Release;
  end;
end;

procedure TPasClawClient.BeginLogs;
begin
  if FLogLock = nil then Exit;
  FLogLock.Acquire;
  try
    FLogCancelled := False;
  finally
    FLogLock.Release;
  end;
end;

{ ---- relay worker ---- }

type
  { The poll stream's sink: bytes to text, to the worker. }
  TRelayStream = class(TStream)
  private
    FCarry: TBytes;
    FOnData: TRelayDataProc;
    FStop: Boolean;
  public
    constructor Create(AOnData: TRelayDataProc);
    function Write(const Buffer; Count: Longint): Longint; override;
    function Read(var Buffer; Count: Longint): Longint; override;
    function Seek(Offset: Longint; Origin: Word): Longint; override;
    property Stopped: Boolean read FStop;
  end;

constructor TRelayStream.Create(AOnData: TRelayDataProc);
begin
  inherited Create;
  FOnData := AOnData;
end;

function TRelayStream.Read(var Buffer; Count: Longint): Longint;
begin
  Result := 0;
end;

function TRelayStream.Seek(Offset: Longint; Origin: Word): Longint;
begin
  Result := 0;
end;

function TRelayStream.Write(const Buffer; Count: Longint): Longint;
begin
  Result := Count;
  if Count <= 0 then Exit;
  if Assigned(FOnData) then
    FOnData(TakeUTF8(FCarry, Buffer, Count), FStop);
  if FStop then
    raise EAbort.Create('relay poll stopped by caller');
end;

{$IFDEF FPC}
procedure TPasClawClient.RelayPoll(const WorkerId, Caps: string; OnData: TRelayDataProc);
var
  Http: TIdHTTP;
  Sink: TRelayStream;
begin
  FLastError := '';
  Sink := TRelayStream.Create(OnData);
  Http := NewHttp(FBaseURL, FToken, 0);
  try
    { open and mostly idle, like the log stream: no read timeout }
    Http.ReadTimeout := 0;
    Http.Request.Accept := 'text/event-stream';
    Http.Request.CustomHeaders.AddValue('X-Relay-Worker-Id', WorkerId);
    if Caps <> '' then
      Http.Request.CustomHeaders.AddValue('X-Relay-Capabilities', Caps);
    FRelayLock.Acquire;
    try
      if FRelayCancelled then Exit;
      FRelayHttp := Http;
    finally
      FRelayLock.Release;
    end;
    try
      Http.Get(FBaseURL + '/v1/relay/poll', Sink);
      { the gateway closed it: it is stopping, or gone }
      if not FRelayCancelled then FLastError := 'the gateway closed the connection';
    except
      on E: EAbort do ;
      on E: EIdHTTPProtocolException do
        if not FRelayCancelled then
          FLastError := JsonReadStr(E.ErrorMessage, 'error', E.Message);
      on E: Exception do
        if not FRelayCancelled then FLastError := E.Message;
    end;
  finally
    FRelayLock.Acquire;
    try
      FRelayHttp := nil;
    finally
      FRelayLock.Release;
    end;
    Http.Free;
    Sink.Free;
  end;
end;
{$ELSE}
procedure TPasClawClient.RelayPoll(const WorkerId, Caps: string; OnData: TRelayDataProc);
var
  Http: TNetCall;
  Sink: TRelayStream;
begin
  FLastError := '';
  Sink := TRelayStream.Create(OnData);
  Http := TNetCall.Create(FToken, 0);
  try
    Http.Header('Accept', 'text/event-stream');
    Http.Header('X-Relay-Worker-Id', WorkerId);
    if Caps <> '' then
      Http.Header('X-Relay-Capabilities', Caps);
    Http.Stopped := function: Boolean begin Result := Sink.Stopped end;
    FRelayLock.Acquire;
    try
      if FRelayCancelled then Exit;
      FRelayHttp := Http;
    finally
      FRelayLock.Release;
    end;
    try
      Http.Run('GET', FBaseURL + '/v1/relay/poll', nil, Sink, True);
      if not FRelayCancelled then FLastError := 'the gateway closed the connection';
    except
      on E: EAbort do ;
      on E: EGatewayStatus do
        if not FRelayCancelled then
          FLastError := JsonReadStr(E.Body, 'error', E.Message);
      on E: Exception do
        if not FRelayCancelled then FLastError := E.Message;
    end;
  finally
    FRelayLock.Acquire;
    try
      FRelayHttp := nil;
    finally
      FRelayLock.Release;
    end;
    Http.Free;
    Sink.Free;
  end;
end;
{$ENDIF}

procedure TPasClawClient.CancelRelay;
begin
  if FRelayLock = nil then Exit;
  { latched, and cut under the lock: see CancelEvents }
  FRelayLock.Acquire;
  try
    FRelayCancelled := True;
    if FRelayHttp = nil then Exit;
    try
      {$IFDEF FPC}
      TIdHTTP(FRelayHttp).Disconnect(False);
      {$ELSE}
      TNetCall(FRelayHttp).Cancel;
      {$ENDIF}
    except
    end;
  finally
    FRelayLock.Release;
  end;
end;

procedure TPasClawClient.BeginRelay;
begin
  if FRelayLock = nil then Exit;
  FRelayLock.Acquire;
  try
    FRelayCancelled := False;
  finally
    FRelayLock.Release;
  end;
end;

function TPasClawClient.RelayRespond(const RequestId, BodyJSON: string;
  out Err: string): Boolean;
var
  Resp: string;
begin
  Result := Call(Self, 'POST', '/v1/relay/respond/' + UrlEncode_(RequestId),
    BodyJSON, Resp, Err);
end;

function TPasClawClient.RelayStatus(out JSON, Err: string): Boolean;
begin
  Result := Call(Self, 'GET', '/v1/relay/status', '', JSON, Err);
end;

function TPasClawClient.RelayWorkerToken(out WorkerToken, Err: string): Boolean;
var
  Body: string;
begin
  WorkerToken := '';
  Result := Call(Self, 'GET', '/v1/relay/worker-token', '', Body, Err);
  if Result then WorkerToken := JsonReadStr(Body, 'token', '');
end;

function TPasClawClient.SavedConfig(out JSON, Err: string): Boolean;
begin
  Result := Call(Self, 'GET', '/v1/config?source=file', '', JSON, Err);
end;

function TPasClawClient.SaveConfig(const JSON: string; out Reply, Err: string): Boolean;
begin
  Result := Call(Self, 'PUT', '/v1/config', JSON, Reply, Err);
end;

{ ---- a download ---- }

type
  { Passes what arrives on to the caller's stream, asking Stop each time. }
  TFetchGuard = class(TStream)
  private
    FDest: TStream;
    FStop: TClientStopFunc;
    FStopped: Boolean;
  public
    constructor Create(ADest: TStream; AStop: TClientStopFunc);
    function AskStop: Boolean;
    function Write(const Buffer; Count: Longint): Longint; override;
    function Read(var Buffer; Count: Longint): Longint; override;
    function Seek(Offset: Longint; Origin: Word): Longint; override;
  end;

constructor TFetchGuard.Create(ADest: TStream; AStop: TClientStopFunc);
begin
  inherited Create;
  FDest := ADest;
  FStop := AStop;
end;

function TFetchGuard.AskStop: Boolean;
begin
  if not FStopped and Assigned(FStop) and FStop() then FStopped := True;
  Result := FStopped;
end;

function TFetchGuard.Read(var Buffer; Count: Longint): Longint;
begin
  Result := 0;
end;

function TFetchGuard.Seek(Offset: Longint; Origin: Word): Longint;
begin
  Result := 0;
end;

function TFetchGuard.Write(const Buffer; Count: Longint): Longint;
begin
  Result := Count;
  if AskStop then raise EAbort.Create('stopped');
  if (Count > 0) and (FDest <> nil) then FDest.WriteBuffer(Buffer, Count);
end;

function HttpGetTo(const URL: string; const Headers: array of string;
  Dest: TStream; Stop: TClientStopFunc; ReadTimeoutMs: Integer;
  out Status: Integer; out Err: string): Boolean;
var
  Guard: TFetchGuard;
  I: Integer;
  {$IFDEF FPC}
  Http: TIdHTTP;
  {$ELSE}
  Http: TNetCall;
  {$ENDIF}
begin
  Result := False;
  Status := 0;
  Err := '';
  if ReadTimeoutMs <= 0 then ReadTimeoutMs := 60000;
  Guard := TFetchGuard.Create(Dest, Stop);
  try
    {$IFDEF FPC}
    Http := NewHttp(URL, '', ReadTimeoutMs);
    try
      Http.Request.Accept := '*/*';
      Http.Request.ContentType := '';
      Http.Request.UserAgent := 'PasClaw';
      I := 0;
      while I + 1 <= High(Headers) do
      begin
        Http.Request.CustomHeaders.AddValue(Headers[I], Headers[I + 1]);
        Inc(I, 2);
      end;
      try
        Http.Get(URL, Guard);
        Status := Http.ResponseCode;
        Result := (Status >= 200) and (Status <= 299);
        if not Result then Err := 'HTTP ' + IntToStr(Status);
      except
        on E: EAbort do Err := 'stopped';
        on E: EIdHTTPProtocolException do
        begin
          Status := E.ErrorCode;
          Err := 'HTTP ' + IntToStr(E.ErrorCode);
        end;
        on E: Exception do
          if Guard.AskStop then Err := 'stopped' else Err := E.Message;
      end;
    finally
      Http.Free;
    end;
    {$ELSE}
    Http := TNetCall.Create('', ReadTimeoutMs);
    try
      Http.Header('Accept', '*/*');
      Http.Header('User-Agent', 'PasClaw');
      I := 0;
      while I + 1 <= High(Headers) do
      begin
        Http.Header(Headers[I], Headers[I + 1]);
        Inc(I, 2);
      end;
      Http.Stopped := function: Boolean begin Result := Guard.AskStop end;
      Http.StopPollMs := 500;
      try
        Http.Run('GET', URL, nil, Guard, True);
        Status := Http.ResponseCode;
        Result := True;
      except
        on E: EAbort do Err := 'stopped';
        on E: EGatewayStatus do
        begin
          Status := E.Code;
          Err := 'HTTP ' + IntToStr(E.Code);
        end;
        on E: Exception do
          if Guard.AskStop then Err := 'stopped' else Err := E.Message;
      end;
    finally
      Http.Free;
    end;
    {$ENDIF}
  finally
    Guard.Free;
  end;
end;

procedure TPasClawClient.CancelEvents;
begin
  if FEventLock = nil then Exit;
  (* The whole thing under one lock, deliberately.

     The handle cannot be copied out and used afterwards: if the stream ends
     naturally in that gap, WatchEvents clears the field and frees the
     TIdHTTP, and this would then call Disconnect on freed memory. An except
     block does not make that safe -- it is not an exception, it is a method
     call on an object that is gone.

     WatchEvents' cleanup takes the same lock before it frees, so holding it
     across the Disconnect is what keeps the object alive for the length of
     the call. Disconnect can block briefly and the only thread it can block
     is that cleanup, which is precisely the thread that must wait. *)
  FEventLock.Acquire;
  try
    FEventCancelled := True;
    if FEventHttp = nil then Exit;
    { Disconnecting from another thread is how Indy cancels a blocked read:
      the reader surfaces a socket error and unwinds. Swallowed because a
      race with normal completion is a no-op, not a problem. }
    try
      {$IFDEF FPC}
      TIdHTTP(FEventHttp).Disconnect(False);
      {$ELSE}
      TNetCall(FEventHttp).Cancel;
      {$ENDIF}
    except
    end;
  finally
    FEventLock.Release;
  end;
end;

procedure TPasClawClient.BeginEvents;
begin
  if FEventLock = nil then Exit;
  { Cleared HERE rather than at the top of WatchEvents, which is the whole
    point: the starter runs before the thread exists, so a cancel arriving
    afterwards cannot be lost. }
  FEventLock.Acquire;
  try
    FEventCancelled := False;
  finally
    FEventLock.Release;
  end;
end;

function TPasClawClient.Sessions: TSessionRows;
var
  Body: string;
  Root: TJsonObject;
  Arr: TJsonArray;
  Item: TJsonObject;
  I, N: Integer;
begin
  SetLength(Result, 0);
  Body := GetJSON('/v1/sessions');
  if Trim(Body) = '' then Exit;
  try
    Root := TJsonObject.Parse(Body);
  except
    Exit;
  end;
  if Root = nil then Exit;
  try
    Arr := Root.ChildArray('sessions');
    if Arr = nil then Exit;
    N := 0;
    SetLength(Result, Arr.Count);
    for I := 0 to Arr.Count - 1 do
    begin
      Item := Arr.ItemObject(I);
      if Item = nil then Continue;
      Result[N].Id       := Item.GetStr('id', '');
      Result[N].Title    := Item.GetStr('title', '');
      Result[N].Model    := Item.GetStr('model', '');
      Result[N].Provider := Item.GetStr('provider', '');
      Result[N].Updated  := Item.GetInt('updated_at', Item.GetInt('updated', 0));
      Result[N].Pinned   := Item.GetInt('pinned_at', 0);
      if Result[N].Id <> '' then Inc(N);
    end;
    SetLength(Result, N);
  finally
    Root.Free;
  end;
end;

function TPasClawClient.SessionHistory(const Id: string): string;
var
  Body: string;
  Root: TJsonObject;
  Arr: TJsonArray;
begin
  Result := '[]';
  if Trim(Id) = '' then Exit;
  Body := GetJSON('/v1/sessions/' + UrlEncode_(Id));
  if Trim(Body) = '' then Exit;
  try
    Root := TJsonObject.Parse(Body);
  except
    Exit;
  end;
  if Root = nil then Exit;
  try
    Arr := Root.ChildArray('messages');
    if Arr <> nil then Result := Arr.ToJSON;
  finally
    Root.Free;
  end;
end;

function TPasClawClient.SaveSessionHistory(const Id, MessagesJSON,
  Title: string; out Conflict: Boolean): Boolean;
var
  Body: string;
begin
  Result := False;
  Conflict := False;
  if Trim(Id) = '' then Exit;
  Body := '{"messages":' + MessagesJSON;
  if Trim(Title) <> '' then
    Body := Body + ',"title":"' + JsonEscape(Title) + '"';
  Body := Body + '}';
  try
    Request('PUT', '/v1/sessions/' + UrlEncode_(Id), Body);
    Result := True;
  except
    on E: EPasClawClient do
      Conflict := E.Status = 409;
    on E: Exception do
      ;
  end;
end;

{$IFDEF FPC}
function TPasClawClient.PeekFile(const Path: string; Offset, Len: Int64;
  out Data: TBytes; out Total: Int64): Boolean;
var
  Http: TIdHTTP;
  Mem: TMemoryStream;
  Hdr: string;
  Started: TDateTime;
begin
  Result := False;
  SetLength(Data, 0);
  Total := 0;
  FLastError := '';
  Started := Now;
  Http := NewHttp(FBaseURL, FToken, FTimeoutMs);
  TrackHttp(Http);
  Mem  := TMemoryStream.Create;
  try
    { Raw bytes, not JSON -- this is the one route whose body is the file. }
    Http.Request.Accept := 'application/octet-stream';
    try
      Http.Get(FBaseURL + '/v1/fs/peek?path=' + UrlEncode_(Path) +
               '&offset=' + IntToStr(Offset) + '&len=' + IntToStr(Len), Mem);
    except
      on E: Exception do
      begin
        FLastError := E.Message;
        Trace('GET', '/v1/fs/peek', 0,
              MilliSecondsBetween(Now, Started), E.Message);
        Exit;
      end;
    end;
    Trace('GET', '/v1/fs/peek', Http.ResponseCode,
          MilliSecondsBetween(Now, Started), Path);
    Hdr := Http.Response.RawHeaders.Values['X-File-Total'];
    Total := StrToInt64Def(Trim(Hdr), Mem.Size);
    SetLength(Data, Mem.Size);
    if Mem.Size > 0 then
    begin
      Mem.Position := 0;
      Mem.ReadBuffer(Data[0], Mem.Size);
    end;
    Result := True;
  finally
    Mem.Free;
    UntrackHttp(Http);
    Http.Free;
  end;
end;
{$ELSE}
function TPasClawClient.PeekFile(const Path: string; Offset, Len: Int64;
  out Data: TBytes; out Total: Int64): Boolean;
var
  Http: TNetCall;
  Mem: TMemoryStream;
  Started: TDateTime;
begin
  Result := False;
  SetLength(Data, 0);
  Total := 0;
  FLastError := '';
  Started := Now;
  Http := TNetCall.Create(FToken, FTimeoutMs);
  TrackHttp(Http);
  Mem  := TMemoryStream.Create;
  try
    Http.Header('Accept', 'application/octet-stream');
    try
      Http.Run('GET', FBaseURL + '/v1/fs/peek?path=' + UrlEncode_(Path) +
               '&offset=' + IntToStr(Offset) + '&len=' + IntToStr(Len), nil, Mem);
    except
      on E: Exception do
      begin
        FLastError := E.Message;
        Trace('GET', '/v1/fs/peek', 0,
              MilliSecondsBetween(Now, Started), E.Message);
        Exit;
      end;
    end;
    Trace('GET', '/v1/fs/peek', Http.ResponseCode,
          MilliSecondsBetween(Now, Started), Path);
    Total := StrToInt64Def(Trim(Http.ResponseHeader('X-File-Total')), Mem.Size);
    SetLength(Data, Mem.Size);
    if Mem.Size > 0 then
    begin
      Mem.Position := 0;
      Mem.ReadBuffer(Data[0], Mem.Size);
    end;
    Result := True;
  finally
    Mem.Free;
    UntrackHttp(Http);
    Http.Free;
  end;
end;
{$ENDIF}

{$IFDEF FPC}
type
  { Indy's work events, for UploadChatFile's progress: a method pointer, so
    a small object holds the caller's hook and the total. }
  TUploadWork = class
  public
    Total: Int64;
    OnProgress: TUploadProgressProc;
    procedure Work(ASender: TObject; AWorkMode: TWorkMode; AWorkCount: Int64);
  end;

procedure TUploadWork.Work(ASender: TObject; AWorkMode: TWorkMode;
  AWorkCount: Int64);
var
  Cancel: Boolean;
begin
  if (AWorkMode <> wmWrite) or not Assigned(OnProgress) then Exit;
  if AWorkCount > Total then AWorkCount := Total;
  Cancel := False;
  OnProgress(AWorkCount, Total, Cancel);
  { out of Indy's write and out of Post: the request stops here }
  if Cancel then raise EAbort.Create('upload cancelled');
end;

{$ENDIF}

{$IFDEF FPC}
function TPasClawClient.UploadChatFile(const Session, Name, FileName: string;
  OnProgress: TUploadProgressProc; out Path, Err: string): Boolean;
var
  Http: TIdHTTP;
  Src: TFileStream;
  Resp: TStringStream;
  Work: TUploadWork;
  Url: string;
  Started: TDateTime;
begin
  Result := False;
  Path := '';
  Err := '';
  FLastError := '';
  try
    Src := TFileStream.Create(FileName, fmOpenRead or fmShareDenyWrite);
  except
    on E: Exception do
    begin
      Err := E.Message;
      FLastError := Err;
      Exit;
    end;
  end;
  Started := Now;
  Url := '/v1/uploads?session=' + UrlEncode_(Session) + '&name=' + UrlEncode_(Name);
  { a large file over a slow link: the read timeout is for the answer,
    which comes once the gateway has the whole body }
  if FTimeoutMs > 120000 then
    Http := NewHttp(FBaseURL, FToken, FTimeoutMs)
  else
    Http := NewHttp(FBaseURL, FToken, 120000);
  TrackHttp(Http);
  Resp := TStringStream.Create('');
  Work := TUploadWork.Create;
  try
    Http.Request.ContentType := 'application/octet-stream';
    Work.Total := Src.Size;
    Work.OnProgress := OnProgress;
    Http.OnWork := Work.Work;
    try
      Http.Post(FBaseURL + Url, Src, Resp);
      Path := JsonReadStr(Resp.DataString, 'path', '');
      Trace('POST', '/v1/uploads', Http.ResponseCode,
            MilliSecondsBetween(Now, Started), Path);
      if Path = '' then
        Err := 'the gateway saved nothing (no path in its answer)'
      else
        Result := True;
    except
      on E: EAbort do
        Err := 'cancelled';
      on E: EIdHTTPProtocolException do
      begin
        Err := JsonReadStr(E.ErrorMessage, 'error', E.Message);
        Trace('POST', '/v1/uploads', E.ErrorCode,
              MilliSecondsBetween(Now, Started), Err);
      end;
      on E: Exception do
      begin
        Err := E.Message;
        Trace('POST', '/v1/uploads', 0, MilliSecondsBetween(Now, Started), Err);
      end;
    end;
  finally
    Http.OnWork := nil;
    UntrackHttp(Http);
    Work.Free;
    Resp.Free;
    Http.Free;
    Src.Free;
  end;
  FLastError := Err;
end;
{$ELSE}
function TPasClawClient.UploadChatFile(const Session, Name, FileName: string;
  OnProgress: TUploadProgressProc; out Path, Err: string): Boolean;
var
  Http: TNetCall;
  Src: TFileStream;
  Resp: TBytesStream;
  Url, Text: string;
  Started: TDateTime;
begin
  Result := False;
  Path := '';
  Err := '';
  FLastError := '';
  try
    Src := TFileStream.Create(FileName, fmOpenRead or fmShareDenyWrite);
  except
    on E: Exception do
    begin
      Err := E.Message;
      FLastError := Err;
      Exit;
    end;
  end;
  Started := Now;
  Url := '/v1/uploads?session=' + UrlEncode_(Session) + '&name=' + UrlEncode_(Name);
  if FTimeoutMs > 120000 then
    Http := TNetCall.Create(FToken, FTimeoutMs)
  else
    Http := TNetCall.Create(FToken, 120000);
  TrackHttp(Http);
  Resp := TBytesStream.Create;
  try
    Http.Header('Content-Type', 'application/octet-stream');
    Http.OnProgress := OnProgress;
    try
      Http.Run('POST', FBaseURL + Url, Src, Resp);
      Text := BytesText(Resp.Bytes, Resp.Size);
      Path := JsonReadStr(Text, 'path', '');
      Trace('POST', '/v1/uploads', Http.ResponseCode,
            MilliSecondsBetween(Now, Started), Path);
      if Path = '' then
        Err := 'the gateway saved nothing (no path in its answer)'
      else
        Result := True;
    except
      on E: EAbort do
        Err := 'cancelled';
      on E: EGatewayStatus do
      begin
        Err := JsonReadStr(E.Body, 'error', E.Message);
        Trace('POST', '/v1/uploads', E.Code,
              MilliSecondsBetween(Now, Started), Err);
      end;
      on E: Exception do
        if Http.UploadCancelled then
          Err := 'cancelled'
        else
        begin
          Err := E.Message;
          Trace('POST', '/v1/uploads', 0, MilliSecondsBetween(Now, Started), Err);
        end;
    end;
  finally
    UntrackHttp(Http);
    Resp.Free;
    Http.Free;
    Src.Free;
  end;
  FLastError := Err;
end;
{$ENDIF}

{$IFDEF FPC}
procedure TPasClawClient.WatchEvents(OnEvent: TDesktopEventProc);
var
  Http: TIdHTTP;
  Sink: TEventStream;
begin
  FLastError := '';
  Sink := TEventStream.Create(OnEvent);
  Http := NewHttp(FBaseURL, FToken, 0);
  try
    { No read timeout: this connection is SUPPOSED to stay open and quiet.
      Which means nothing here will ever end this call on its own -- see the
      note on FEventHttp for why the keepalive does not, either. The handle
      is published below so a caller can. }
    Http.ReadTimeout := 0;
    Http.Request.Accept := 'text/event-stream';
    (* Test the latch and publish the handle in ONE critical section.

       Two separate steps leave a window at exactly the wrong moment: a
       Terminate + CancelEvents landing after the thread's loop check but
       before the handle is published finds nothing to cut, and the worker
       then blocks in a Get nobody can reach while the joiner is already
       waiting. Closing hangs anyway, which is the bug.

       So the cancel LATCHES rather than firing once, and this refuses to
       start when the latch is set. BeginEvents clears it, on the thread
       that starts the watcher, before the watcher exists. *)
    FEventLock.Acquire;
    try
      if FEventCancelled then Exit;
      FEventHttp := Http;
    finally
      FEventLock.Release;
    end;
    try
      if FComputerOffer <> '' then
        Http.Get(FBaseURL + '/v1/desktop/events?passive=1&computer=' +
          UrlEncode_(FComputerOffer) + '&computer_name=' + UrlEncode_(FComputerName), Sink)
      else if FScreenAccess and (FScreenCaps <> '') then
        Http.Get(FBaseURL + '/v1/desktop/events?ui=1&uicaps=' + FScreenCaps, Sink)
      else if FScreenAccess then
        Http.Get(FBaseURL + '/v1/desktop/events?ui=1', Sink)
      else if FPassive then
        Http.Get(FBaseURL + '/v1/desktop/events?passive=1', Sink)
      else
        Http.Get(FBaseURL + '/v1/desktop/events', Sink);
    except
      on E: EAbort do ;      { caller asked to stop }
      on E: Exception do
        { A cancelled read is not a failure to report -- it is what was
          asked for. }
        if not FEventCancelled then FLastError := E.Message;
    end;
  finally
    (* One owner per handle. This one is NOT in the general registry: two
       mechanisms able to Disconnect the same socket, each under its own
       lock, is how the "hold the lock across the disconnect" guarantee stops
       composing -- CancelAll could be inside Disconnect while this is
       freeing. CancelEvents owns the event stream; CancelAll owns the rest. *)
    FEventLock.Acquire;
    try
      FEventHttp := nil;
    finally
      FEventLock.Release;
    end;
    Http.Free;
    Sink.Free;
  end;
end;
{$ELSE}
procedure TPasClawClient.WatchEvents(OnEvent: TDesktopEventProc);
var
  Http: TNetCall;
  Sink: TEventStream;
  Url: string;
begin
  FLastError := '';
  Sink := TEventStream.Create(OnEvent);
  Http := TNetCall.Create(FToken, 0);
  try
    Http.Header('Accept', 'text/event-stream');
    Http.Stopped := function: Boolean begin Result := Sink.Stopped end;
    { latch and publish in one critical section -- see the Indy version }
    FEventLock.Acquire;
    try
      if FEventCancelled then Exit;
      FEventHttp := Http;
    finally
      FEventLock.Release;
    end;
    if FComputerOffer <> '' then
      Url := '/v1/desktop/events?passive=1&computer=' +
        UrlEncode_(FComputerOffer) + '&computer_name=' + UrlEncode_(FComputerName)
    else if FScreenAccess and (FScreenCaps <> '') then
      Url := '/v1/desktop/events?ui=1&uicaps=' + FScreenCaps
    else if FScreenAccess then
      Url := '/v1/desktop/events?ui=1'
    else if FPassive then
      Url := '/v1/desktop/events?passive=1'
    else
      Url := '/v1/desktop/events';
    try
      Http.Run('GET', FBaseURL + Url, nil, Sink, True);
    except
      on E: EAbort do ;
      on E: Exception do
        if not FEventCancelled then FLastError := E.Message;
    end;
  finally
    FEventLock.Acquire;
    try
      FEventHttp := nil;
    finally
      FEventLock.Release;
    end;
    Http.Free;
    Sink.Free;
  end;
end;
{$ENDIF}

function TPasClawClient.Request(const Method, Path, Body: string): string;
begin
  Result := RequestT(Method, Path, Body, FTimeoutMs);
end;

procedure TPasClawClient.Trace(const Method, Path: string;
  Status, Millis: Integer; const Note: string);
begin
  if not Assigned(FOnTrace) then Exit;
  try
    FOnTrace(ClientContext, Method, Path, Status, Millis, Note);
  except
    { A trace listener must never be able to fail the call it is watching. }
  end;
end;

{$IFDEF FPC}
function TPasClawClient.RequestT(const Method, Path, Body: string;
  TimeoutMs: Integer): string;
var
  Http: TIdHTTP;
  Req: TStringStream;
  Resp: TStringStream;
  E2: EPasClawClient;
  Started: TDateTime;
  Ms: Integer;
begin
  Result := '';
  FLastError := '';
  Started := Now;
  Http := NewHttp(FBaseURL, FToken, TimeoutMs);
  { Registered for the length of the call so a shutdown can cut it. }
  TrackHttp(Http);
  Req  := nil;
  Resp := TStringStream.Create('');
  try
    try
      if Body <> '' then
        Req := TStringStream.Create(Body);
      if Method = 'GET' then
        Http.Get(FBaseURL + Path, Resp)
      else if Method = 'POST' then
        Http.Post(FBaseURL + Path, Req, Resp)
      else if Method = 'PUT' then
        Http.Put(FBaseURL + Path, Req, Resp)
      else if Method = 'DELETE' then
        Http.Delete(FBaseURL + Path)
      else if Method = 'PATCH' then
        Http.Patch(FBaseURL + Path, Req, Resp)
      else
        raise EPasClawClient.Create('unsupported method ' + Method);
      Result := Resp.DataString;
      Trace(Method, Path, Http.ResponseCode,
            MilliSecondsBetween(Now, Started), '');
    except
      on E: EIdHTTPProtocolException do
      begin
        { The gateway's error bodies are JSON with an "error" field; surface
          that rather than Indy's generic status text. }
        FLastError := JsonReadStr(E.ErrorMessage, 'error', E.Message);
        { Traced before the raise: a failed call is the one most worth
          seeing, and the caller may swallow this exception. }
        Trace(Method, Path, E.ErrorCode,
              MilliSecondsBetween(Now, Started), FLastError);
        E2 := EPasClawClient.Create(FLastError);
        E2.Status := E.ErrorCode;
        E2.Body   := E.ErrorMessage;
        raise E2;
      end;
      on E: Exception do
      begin
        FLastError := E.Message;
        Trace(Method, Path, 0, MilliSecondsBetween(Now, Started), E.Message);
        E2 := EPasClawClient.Create(E.Message);
        E2.Status := 0;
        raise E2;
      end;
    end;
  finally
    UntrackHttp(Http);
    Resp.Free;
    Req.Free;
    Http.Free;
  end;
end;
{$ELSE}
function TPasClawClient.RequestT(const Method, Path, Body: string;
  TimeoutMs: Integer): string;
var
  Http: TNetCall;
  Req: TBytesStream;
  Resp: TBytesStream;
  E2: EPasClawClient;
  Started: TDateTime;
begin
  Result := '';
  FLastError := '';
  Started := Now;
  Http := TNetCall.Create(FToken, TimeoutMs);
  TrackHttp(Http);
  Req  := nil;
  Resp := TBytesStream.Create;
  try
    try
      if (Method <> 'GET') and (Method <> 'POST') and (Method <> 'PUT') and
         (Method <> 'DELETE') and (Method <> 'PATCH') then
        raise EPasClawClient.Create('unsupported method ' + Method);
      if (Body <> '') and (Method <> 'GET') and (Method <> 'DELETE') then
        Req := TextStream(Body);
      if (Method = 'POST') or (Method = 'PUT') or (Method = 'PATCH') then
        Http.Header('Content-Type', 'application/json');
      { DELETE's body is dropped, as Indy's Delete(URL) drops it }
      if Method = 'DELETE' then
        Http.Run(Method, FBaseURL + Path, nil, nil)
      else
        Http.Run(Method, FBaseURL + Path, Req, Resp);
      Result := BytesText(Resp.Bytes, Resp.Size);
      Trace(Method, Path, Http.ResponseCode,
            MilliSecondsBetween(Now, Started), '');
    except
      on E: EGatewayStatus do
      begin
        FLastError := JsonReadStr(E.Body, 'error', E.Message);
        Trace(Method, Path, E.Code,
              MilliSecondsBetween(Now, Started), FLastError);
        E2 := EPasClawClient.Create(FLastError);
        E2.Status := E.Code;
        E2.Body   := E.Body;
        raise E2;
      end;
      on E: Exception do
      begin
        FLastError := E.Message;
        Trace(Method, Path, 0, MilliSecondsBetween(Now, Started), E.Message);
        E2 := EPasClawClient.Create(E.Message);
        E2.Status := 0;
        raise E2;
      end;
    end;
  finally
    UntrackHttp(Http);
    Resp.Free;
    Req.Free;
    Http.Free;
  end;
end;
{$ENDIF}

function TPasClawClient.GetJSON(const Path: string): string;
begin
  Result := Request('GET', Path, '');
end;

function TPasClawClient.Ping(out Version: string): Boolean;
var
  Body: string;
begin
  Version := '';
  try
    Body := GetJSON('/v1/health');
  except
    Exit(False);
  end;
  Version := JsonReadStr(Body, 'version', '');
  Result := JsonReadStr(Body, 'status', '') = 'ok';
end;

{ ---- workspaces ---- }

function TPasClawClient.Workspaces: TWorkspaceRows;
var
  Root: TJsonObject;
  Arr: TJsonArray;
  Item: TJsonObject;
  I: Integer;
begin
  SetLength(Result, 0);
  Root := TJsonObject.Parse(GetJSON('/v1/workspaces'));
  try
    Arr := Root.ChildArray('workspaces');
    if Arr = nil then Exit;
    SetLength(Result, Arr.Count);
    for I := 0 to Arr.Count - 1 do
    begin
      Item := Arr.ItemObject(I);
      if Item = nil then Continue;
      Result[I].Name     := Item.GetStr('name', '');
      Result[I].Label_   := Item.GetStr('label', '');
      Result[I].Slot     := Integer(Item.GetInt('slot', 0));
      Result[I].Projects := Integer(Item.GetInt('projects', 0));
      Result[I].Active   := Item.GetBool('active', False);
    end;
  finally
    Root.Free;
  end;
end;

function TPasClawClient.CreateWorkspace(const ALabel: string): string;
var
  Req: TJsonObject;
begin
  Req := TJsonObject.Create;
  try
    Req.PutStr('label', ALabel);
    Result := JsonReadStr(Request('POST', '/v1/workspaces', Req.ToJSON), 'name', '');
  finally
    Req.Free;
  end;
end;

function TPasClawClient.ActivateWorkspace(const Name: string): Boolean;
var
  Req: TJsonObject;
begin
  Req := TJsonObject.Create;
  try
    Req.PutStr('name', Name);
    Result := JsonReadStr(Request('POST', '/v1/workspaces/activate', Req.ToJSON),
                          'active', '') = Name;
  finally
    Req.Free;
  end;
end;

{ ---- projects ---- }

procedure ReadProject(Item: TJsonObject; var Row: TProjectRow);
begin
  Row.Name        := Item.GetStr('name', '');
  Row.Title       := Item.GetStr('title', Row.Name);
  Row.Description := Item.GetStr('description', '');
  Row.Icon        := Item.GetStr('icon', '');
  Row.Created     := Item.GetStr('created', '');
  Row.HasApp      := Item.GetBool('has_app', False);
  Row.AppReady    := Item.GetBool('app_ready', False);
  Row.AppKind     := Item.GetStr('app_kind', '');
  Row.AppWidth    := Integer(Item.GetInt('app_width', 640));
  Row.AppHeight   := Integer(Item.GetInt('app_height', 480));
  Row.Tasks       := Integer(Item.GetInt('tasks', 0));
  Row.OpenTasks   := Integer(Item.GetInt('open_tasks', 0));
  Row.Archived    := Item.GetBool('archived', False);
end;

function TPasClawClient.Projects: TProjectRows;
var
  N: Integer;
begin
  Result := Projects(False, N);
end;

function TPasClawClient.Projects(IncludeArchived: Boolean;
  out ArchivedCount: Integer): TProjectRows;
var
  Root: TJsonObject;
  Arr: TJsonArray;
  Item: TJsonObject;
  I: Integer;
  Path: string;
begin
  SetLength(Result, 0);
  ArchivedCount := 0;
  Path := '/v1/projects';
  if IncludeArchived then Path := Path + '?archived=1';
  Root := TJsonObject.Parse(GetJSON(Path));
  try
    ArchivedCount := Integer(Root.GetInt('archived', 0));
    Arr := Root.ChildArray('projects');
    if Arr = nil then Exit;
    try
      SetLength(Result, Arr.Count);
      for I := 0 to Arr.Count - 1 do
      begin
        Item := Arr.ItemObject(I);
        if Item = nil then Continue;
        try
          ReadProject(Item, Result[I]);
        finally
          Item.Free;
        end;
      end;
    finally
      Arr.Free;
    end;
  finally
    Root.Free;
  end;
end;

function TPasClawClient.ArchiveProject(const Name: string; Archived: Boolean;
  out Err: string): Boolean;
var
  Resp: string;
begin
  if Archived then
    Result := Call(Self, 'POST', '/v1/projects/' + Name + '/archive',
                   '{"archived":true}', Resp, Err)
  else
    Result := Call(Self, 'POST', '/v1/projects/' + Name + '/archive',
                   '{"archived":false}', Resp, Err);
end;

function TPasClawClient.InstallSuite(out Created: Integer;
  out Skipped: TClientStrings; out Note, Err: string): Boolean;
var
  Resp: string;
  Root: TJsonObject;
  Arr: TJsonArray;
begin
  Created := 0;
  SetLength(Skipped, 0);
  Note := '';
  Result := Call(Self, 'POST', '/v1/suite', '{}', Resp, Err);
  if not Result then Exit;
  Root := ParseObjOrNil(Resp);
  if Root = nil then Exit;
  try
    Created := Integer(Root.GetInt('created', 0));
    Note := Root.GetStr('note', '');
    Arr := Root.ChildArray('skipped');
    try
      Skipped := StringsOf(Arr);
    finally
      Arr.Free;
    end;
  finally
    Root.Free;
  end;
end;

function TPasClawClient.DetachBackground(const Session: string;
  out Handles: TClientStrings; out Err: string): Boolean;
var
  Reason: string;
begin
  Result := DetachBackground(Session, Handles, Reason, Err);
end;

function TPasClawClient.DetachBackground(const Session: string;
  out Handles: TClientStrings; out Reason, Err: string): Boolean;
var
  Req, Root: TJsonObject;
  Arr: TJsonArray;
  Resp: string;
begin
  SetLength(Handles, 0);
  Reason := '';
  Err := '';
  Resp := '';
  Result := False;
  Req := TJsonObject.Create;
  try
    Req.PutStr('session', Session);
    try
      Resp := Request('POST', '/v1/background/detach', Req.ToJSON);
      Result := True;
    except
      on E: EPasClawClient do
      begin
        { the body says why, as a word: the sentence alone would have to
          be read to tell "it finished" from a request that failed }
        Err := E.Message;
        Reason := JsonReadStr(E.Body, 'reason', '');
      end;
      on E: Exception do
        Err := E.Message;
    end;
  finally
    Req.Free;
  end;
  if not Result then Exit;
  Root := ParseObjOrNil(Resp);
  if Root = nil then Exit;
  try
    Reason := Root.GetStr('reason', '');
    if Root.GetBool('pending', False) then Err := Root.GetStr('message', '');
    Arr := Root.ChildArray('detached');
    try
      Handles := StringsOf(Arr);
    finally
      Arr.Free;
    end;
  finally
    Root.Free;
  end;
end;

function BackgroundRefusalText(const Reason, Said: string; IsCommand: Boolean): string;
var
  It: string;
begin
  if IsCommand then It := 'That command' else It := 'That subagent';
  if (Reason = 'nothing_waiting') or (Reason = 'finished') or (Reason = 'not_found') then
    Result := It + ' has already finished.'
  else if Reason = 'starting' then
    Result := 'It is still starting; it goes to the background as soon as it has started.'
  else if Trim(Said) <> '' then
    Result := Trim(Said)
  else
    Result := 'It was not sent to the background.';
end;

function TPasClawClient.BackgroundJob(const Handle: string;
  out Job: TBackgroundJobRow): Boolean;
var
  Resp, Err: string;
begin
  Job := Default(TBackgroundJobRow);
  Result := Call(Self, 'GET', '/v1/background/' + Handle, '', Resp, Err) and
            ParseBackgroundJob(Resp, Job);
end;

function TPasClawClient.BackgroundListJSON(out JSON: string): Boolean;
var
  Err: string;
begin
  JSON := '';
  Result := Call(Self, 'GET', '/v1/background', '', JSON, Err);
end;

function TPasClawClient.Project(const Name: string; out Row: TProjectRow): Boolean;
var
  Obj: TJsonObject;
begin
  Result := False;
  try
    Obj := TJsonObject.Parse(GetJSON('/v1/projects/' + Name));
  except
    Exit;
  end;
  try
    ReadProject(Obj, Row);
    Result := Row.Name <> '';
  finally
    Obj.Free;
  end;
end;

function TPasClawClient.CreateProject(const Title: string): string;
begin
  Result := CreateProject(Title, '');
end;

function TPasClawClient.CreateProject(const Title, Name: string): string;
var
  Req: TJsonObject;
begin
  Req := TJsonObject.Create;
  try
    Req.PutStr('title', Title);
    if Name <> '' then Req.PutStr('name', Name);
    Result := JsonReadStr(Request('POST', '/v1/projects', Req.ToJSON), 'name', '');
  finally
    Req.Free;
  end;
end;

function TPasClawClient.DeleteProject(const Name: string): Boolean;
begin
  Result := True;
  try
    Request('DELETE', '/v1/projects/' + Name, '');
  except
    Result := False;
  end;
end;

function TPasClawClient.UpdateProject(const Name, Title,
  Description: string): Boolean;
var
  Req: TJsonObject;
begin
  Req := TJsonObject.Create;
  try
    if Title <> '' then Req.PutStr('title', Title);
    if Description <> '' then Req.PutStr('description', Description);
    Result := True;
    try
      Request('PATCH', '/v1/projects/' + Name, Req.ToJSON);
    except
      Result := False;
    end;
  finally
    Req.Free;
  end;
end;

{ ---- tasks + jobs ---- }

function TPasClawClient.Tasks(const Project: string): TTaskRows;
var
  Body: string;
begin
  Body := GetJSON('/v1/projects/' + Project + '/tasks');
  { a body that is not JSON raises, as it always has: the board says the
    project's tasks did not load rather than that it has none }
  TJsonObject.Parse(Body).Free;
  Result := ParseTasks(Body, Project);
end;

function TPasClawClient.Task(const Project, TaskId: string;
  out Row: TTaskRow): Boolean;
var
  Body: string;
  Rows: TTaskRows;
begin
  Row := Default(TTaskRow);
  try
    Body := GetJSON('/v1/projects/' + Project + '/tasks/' + TaskId);
  except
    Exit(False);
  end;
  { one task is the list's item shape: parse it as a list of one }
  Rows := ParseTasks('{"tasks":[' + Body + ']}', Project);
  Result := (Length(Rows) = 1) and (Rows[0].Id <> '');
  if Result then Row := Rows[0];
end;

function TPasClawClient.SaveTask(const Project, TaskId: string;
  const Edit: TTaskEdit; out Err: string): string;
var
  Resp: string;
begin
  Result := '';
  if TaskId = '' then
  begin
    if Call(Self, 'POST', '/v1/projects/' + Project + '/tasks',
            TaskEditJSON(Edit), Resp, Err) then
    begin
      Result := JsonReadStr(Resp, 'id', '');
      if Result = '' then Err := 'the gateway made no task';
    end;
    Exit;
  end;
  Err := '';
  { nothing changed: nothing to send }
  if TaskEditIsEmpty(Edit) or
     Call(Self, 'PATCH', '/v1/projects/' + Project + '/tasks/' + TaskId,
          TaskEditJSON(Edit), Resp, Err) then
    Result := TaskId;
end;

function TPasClawClient.TaskActivity(const Project, TaskId: string;
  Limit: Integer): TActivityRows;
var
  Body: string;
begin
  try
    Body := GetJSON('/v1/projects/' + Project + '/activity?task=' + TaskId +
                    '&limit=' + IntToStr(Limit));
  except
    Body := '';
  end;
  Result := ParseActivity(Body);
end;

function TPasClawClient.CreateTask(const Project, Title: string): string;
var
  Req: TJsonObject;
begin
  Req := TJsonObject.Create;
  try
    Req.PutStr('title', Title);
    Result := JsonReadStr(
      Request('POST', '/v1/projects/' + Project + '/tasks', Req.ToJSON), 'id', '');
  finally
    Req.Free;
  end;
end;

function TPasClawClient.UpdateTaskStatus(const Project, TaskId, Status: string): Boolean;
begin
  Result := UpdateTask(Project, TaskId, '', '', Status);
end;

function TPasClawClient.UpdateTask(const Project, TaskId, Title, Notes,
  Status: string): Boolean;
var
  Req: TJsonObject;
begin
  Req := TJsonObject.Create;
  try
    if Title <> ''  then Req.PutStr('title', Title);
    if Notes <> ''  then Req.PutStr('notes', Notes);
    if Status <> '' then Req.PutStr('status', Status);
    Result := True;
    try
      Request('PATCH', '/v1/projects/' + Project + '/tasks/' + TaskId, Req.ToJSON);
    except
      Result := False;
    end;
  finally
    Req.Free;
  end;
end;

function TPasClawClient.RunTask(const Project, TaskId, Prompt: string;
  out JobId, Err: string): Boolean;
var
  Req: TJsonObject;
begin
  JobId := '';
  Err := '';
  Result := False;
  Req := TJsonObject.Create;
  try
    if Prompt <> '' then Req.PutStr('prompt', Prompt);
    try
      { Returns as soon as the job is OPEN, not when the turn finishes: the
        gateway runs it on its own thread and reports progress through
        desktop events. So the ordinary clock is the right one here -- a
        client that blocked for the whole turn would be waiting on something
        this call deliberately does not wait for. }
      JobId := JsonReadStr(
        Request('POST', '/v1/projects/' + Project + '/tasks/' + TaskId + '/run',
                Req.ToJSON), 'job', '');
      Result := JobId <> '';
      if not Result then Err := 'the gateway started no job';
    except
      on E: Exception do
        Err := E.Message;
    end;
  finally
    Req.Free;
  end;
end;

function TPasClawClient.Jobs(const Project, TaskId: string): TJobRows;
var
  Root: TJsonObject;
  Arr: TJsonArray;
  Item: TJsonObject;
  I: Integer;
begin
  SetLength(Result, 0);
  Root := TJsonObject.Parse(
    GetJSON('/v1/projects/' + Project + '/tasks/' + TaskId + '/jobs'));
  try
    Arr := Root.ChildArray('jobs');
    if Arr = nil then Exit;
    SetLength(Result, Arr.Count);
    for I := 0 to Arr.Count - 1 do
    begin
      Item := Arr.ItemObject(I);
      if Item = nil then Continue;
      Result[I].Id        := Item.GetStr('id', '');
      Result[I].Project   := Item.GetStr('project', Project);
      Result[I].Task      := Item.GetStr('task', TaskId);
      Result[I].Status    := Item.GetStr('status', '');
      Result[I].SessionId := Item.GetStr('session_id', '');
      Result[I].Started   := Item.GetStr('started', '');
      Result[I].Ended     := Item.GetStr('ended', '');
      Result[I].Summary   := Item.GetStr('summary', '');
    end;
  finally
    Root.Free;
  end;
end;

function TPasClawClient.JobLog(const Project, TaskId, JobId: string): string;
begin
  Result := JsonReadStr(
    GetJSON('/v1/projects/' + Project + '/tasks/' + TaskId + '/jobs/' + JobId + '/log'),
    'log', '');
end;

{ ---- apps ---- }

function TPasClawClient.App(const Project: string; out Row: TAppRow): Boolean;
var
  Obj: TJsonObject;
begin
  Result := False;
  FillChar(Row, SizeOf(Row), 0);
  Row.Name := ''; Row.Kind := ''; Row.Entry := ''; Row.Icon := '';
  Row.Network := ''; Row.Env := ''; Row.URL := '';
  try
    Obj := TJsonObject.Parse(GetJSON('/v1/apps/' + Project));
  except
    Exit;
  end;
  try
    Row.Exists   := Obj.GetBool('exists', False);
    Row.Ready    := Obj.GetBool('ready', False);
    Row.Servable := Obj.GetBool('servable', False);
    Row.Runnable := Obj.GetBool('runnable', False);
    Row.Name     := Obj.GetStr('name', Project);
    Row.Kind     := Obj.GetStr('kind', '');
    Row.Entry    := Obj.GetStr('entry', '');
    Row.Icon     := Obj.GetStr('icon', '');
    Row.Network  := Obj.GetStr('network', '');
    Row.Env      := Obj.GetStr('env', '');
    Row.URL      := Obj.GetStr('url', '');
    Row.Width    := Integer(Obj.GetInt('width', 640));
    Row.Height   := Integer(Obj.GetInt('height', 480));
    Result := True;
  finally
    Obj.Free;
  end;
end;

function TPasClawClient.AppURL(const Project: string): string;
begin
  Result := FBaseURL + '/apps/' + Project + '/';
end;

function AppsOriginOk(const S: string): Boolean;
var
  Rest: string;
  I: Integer;
begin
  if Copy(S, 1, 8) = 'https://' then
    Rest := Copy(S, 9, MaxInt)
  else if Copy(S, 1, 7) = 'http://' then
    Rest := Copy(S, 8, MaxInt)
  else
    Exit(False);
  Result := Rest <> '';
  for I := 1 to Length(Rest) do
    if (Rest[I] = '/') or (Rest[I] <= ' ') or (Rest[I] = '?') or (Rest[I] = '#') then
      Exit(False);
end;

{ /apps/<name>/ or /apps/<name>/~<32 lowercase hex>/, the two shapes the
  gateway hands out; a name with ? # or ~ in it is neither. }
function AppManifestUrlOk(const U: string): Boolean;
var
  I, P: Integer;
  Rest: string;
begin
  Result := False;
  if Copy(U, 1, 6) <> '/apps/' then
    Exit;
  Rest := Copy(U, 7, MaxInt);
  P := Pos('/', Rest);
  if P <= 1 then
    Exit;
  for I := 1 to P - 1 do
    if (Rest[I] = '?') or (Rest[I] = '#') or (Rest[I] = '~') then
      Exit;
  Rest := Copy(Rest, P + 1, MaxInt);
  if Rest = '' then
    Exit(True);
  if (Length(Rest) <> 34) or (Rest[1] <> '~') or (Rest[34] <> '/') then
    Exit;
  for I := 2 to 33 do
    if not (((Rest[I] >= '0') and (Rest[I] <= '9')) or
            ((Rest[I] >= 'a') and (Rest[I] <= 'f'))) then
      Exit;
  Result := True;
end;

function AppPageURL(const Base, AppsOrigin, Project, ManifestUrl: string): string;
var
  Host, U: string;
begin
  if AppManifestUrlOk(ManifestUrl) then
    U := ManifestUrl
  else
    U := '/apps/' + Project + '/';
  if AppsOriginOk(AppsOrigin) then
    Host := AppsOrigin
  else
    Host := Base;
  while (Host <> '') and (Host[Length(Host)] = '/') do
    SetLength(Host, Length(Host) - 1);
  Result := Host + U;
end;

function AppReloadURL(const Url: string; Stamp: Int64): string;
begin
  if Pos('?', Url) > 0 then
    Result := Url + '&t=' + IntToStr(Stamp)
  else
    Result := Url + '?t=' + IntToStr(Stamp);
end;

{ ---- needs you ---- }

(* ChildArray, ChildObject and ItemObject hand back non-owning wrappers
   that are the caller's to free (see ParseChatMessages): the desktop asks
   for this queue every 30 seconds for as long as it runs. *)

procedure ReadDecisionRow(Item: TJsonObject; var D: TDecisionRow);
var
  Choices: TJsonArray;
  Payload: TJsonObject;
  J: Integer;
begin
  D.Id := Item.GetStr('id', '');
  D.Kind := Item.GetStr('kind', '');
  D.AskedBy := Item.GetStr('asked_by', '');
  D.Question := Item.GetStr('question', '');
  D.Project := Item.GetStr('project', '');
  D.Task := Item.GetStr('task', '');
  Choices := Item.ChildArray('choices');
  if Choices <> nil then
  try
    SetLength(D.Choices, Choices.Count);
    for J := 0 to Choices.Count - 1 do
      D.Choices[J] := Choices.ItemStr(J, '');
  finally
    Choices.Free;
  end;
  Payload := Item.ChildObject('payload');
  if Payload <> nil then
  try
    D.Script := Payload.GetStr('script', '');
  finally
    Payload.Free;
  end;
end;

procedure ReadReviewRow(Item: TJsonObject; var R: TReviewRow);
begin
  R.Id := Item.GetStr('id', '');
  R.Project := Item.GetStr('project', '');
  R.Title := Item.GetStr('title', '');
  R.SubmittedBy := Item.GetStr('submitted_by', '');
  R.Evidence := Item.GetStr('evidence', '');
  R.Criteria := Item.GetStr('criteria', '');
end;

procedure ReadAskRow(Item: TJsonObject; var A: TAskRow);
begin
  A.Id := Item.GetStr('id', '');
  A.Session := Item.GetStr('session', '');
  A.Tool := Item.GetStr('tool', '');
  A.Resource := Item.GetStr('resource', '');
  A.Args := Item.GetStr('args', '');
  A.Action := Item.GetStr('action', '');
  A.Reason := Item.GetStr('reason', '');
end;

function ParseNeedsYou(const NeedsJSON, PermissionsJSON: string): TNeedsYou;
var
  Root, Item: TJsonObject;
  Arr: TJsonArray;
  I, N: Integer;
begin
  Result := Default(TNeedsYou);
  Root := ParseObjOrNil(NeedsJSON);
  if Root <> nil then
  try
    Arr := Root.ChildArray('decisions');
    if Arr <> nil then
    try
      SetLength(Result.Decisions, Arr.Count);
      N := 0;
      for I := 0 to Arr.Count - 1 do
      begin
        Item := Arr.ItemObject(I);
        if Item = nil then Continue;
        try
          ReadDecisionRow(Item, Result.Decisions[N]);
          Inc(N);
        finally
          Item.Free;
        end;
      end;
      SetLength(Result.Decisions, N);
    finally
      Arr.Free;
    end;
    Arr := Root.ChildArray('reviews');
    if Arr <> nil then
    try
      SetLength(Result.Reviews, Arr.Count);
      N := 0;
      for I := 0 to Arr.Count - 1 do
      begin
        Item := Arr.ItemObject(I);
        if Item = nil then Continue;
        try
          ReadReviewRow(Item, Result.Reviews[N]);
          Inc(N);
        finally
          Item.Free;
        end;
      end;
      SetLength(Result.Reviews, N);
    finally
      Arr.Free;
    end;
    { MCP servers waiting for a sign-in (a gateway from before has none) }
    Arr := Root.ChildArray('sign_ins');
    if Arr <> nil then
    try
      SetLength(Result.SignIns, Arr.Count);
      N := 0;
      for I := 0 to Arr.Count - 1 do
      begin
        Item := Arr.ItemObject(I);
        if Item = nil then Continue;
        try
          Result.SignIns[N].Name  := Item.GetStr('name', '');
          Result.SignIns[N].State := Item.GetStr('state', 'none');
          Result.SignIns[N].Error := Item.GetStr('error', '');
          if Result.SignIns[N].Name <> '' then Inc(N);
        finally
          Item.Free;
        end;
      end;
      SetLength(Result.SignIns, N);
    finally
      Arr.Free;
    end;
  finally
    Root.Free;
  end;
  Root := ParseObjOrNil(PermissionsJSON);
  if Root <> nil then
  try
    Arr := Root.ChildArray('pending');
    if Arr <> nil then
    try
      SetLength(Result.Asks, Arr.Count);
      N := 0;
      for I := 0 to Arr.Count - 1 do
      begin
        Item := Arr.ItemObject(I);
        if Item = nil then Continue;
        try
          ReadAskRow(Item, Result.Asks[N]);
          Inc(N);
        finally
          Item.Free;
        end;
      end;
      SetLength(Result.Asks, N);
    finally
      Arr.Free;
    end;
  finally
    Root.Free;
  end;
end;

function NeedsYouCount(const N: TNeedsYou): Integer;
begin
  Result := Length(N.Decisions) + Length(N.Reviews) + Length(N.Asks) +
            Length(N.SignIns);
end;

function TPasClawClient.StartMCPSignIn(const Name: string;
  out AuthorizeURL, Err: string): Boolean;
var
  Req: TJsonObject;
  Resp: string;
begin
  AuthorizeURL := '';
  Req := TJsonObject.Create;
  try
    Req.PutStr('name', Name);
    Result := Call(Self, 'POST', '/v1/mcp/auth', Req.ToJSON, Resp, Err);
  finally
    Req.Free;
  end;
  if not Result then Exit;
  AuthorizeURL := JsonReadStr(Resp, 'authorize_url', '');
  if AuthorizeURL = '' then
  begin
    Err := 'the gateway gave no sign-in page';
    Result := False;
  end;
end;

{ The first N characters, never half of one: FPC strings are UTF-8 bytes,
  so the cut backs off a continuation byte. }
function FirstChars(const S: string; N: Integer): string;
begin
  if Length(S) <= N then Exit(S);
  {$IFDEF FPC}
  while (N > 0) and ((Ord(S[N + 1]) and $C0) = $80) do Dec(N);
  {$ENDIF}
  Result := Copy(S, 1, N);
end;

function AskSummary(const Tool, Resource, ArgsJSON: string): string;
const
  Keys: array[0..4] of string = ('title', 'name', 'project', 'text', 'question');
var
  What, V: string;
  Args, Act: TJsonObject;
  Acts: TJsonArray;
  I: Integer;

  procedure Add(const Part: string);
  begin
    if What <> '' then What := What + ', ';
    What := What + Part;
  end;

begin
  What := Resource;
  if What = '' then
  begin
    Args := ParseObjOrNil(ArgsJSON);
    if Args <> nil then
    try
      if Args.GetStr('action', '') <> '' then Add(Args.GetStr('action', ''));
      for I := 0 to High(Keys) do
      begin
        V := Args.GetStr(Keys[I], '');
        if V <> '' then Add(Keys[I] + ' ' + FirstChars(V, 80));
      end;
      Acts := Args.ChildArray('actions');
      if Acts <> nil then
      try
        for I := 0 to Acts.Count - 1 do
        begin
          Act := Acts.ItemObject(I);
          if Act = nil then Continue;
          try
            V := Act.GetStr('do', '');
            if V = '' then Continue;
            if Act.GetStr('brief', '') <> '' then
              V := V + ' ' + FirstChars(Act.GetStr('brief', ''), 80);
            Add(V);
          finally
            Act.Free;
          end;
        end;
      finally
        Acts.Free;
      end;
    finally
      Args.Free;
    end;
  end;
  if What = '' then What := '(no details)';
  Result := Tool + ': ' + What;
end;

function TPasClawClient.NeedsYou: TNeedsYou;
var
  Needs, Perms: string;
begin
  try
    Needs := GetJSON('/v1/needs-you');
  except
    Needs := '';
  end;
  try
    Perms := GetJSON('/v1/permissions');
  except
    Perms := '';
  end;
  Result := ParseNeedsYou(Needs, Perms);
end;

{ POST a JSON body; True on a 2xx, else False with the gateway's error. }
function PostAnswer(C: TPasClawClient; const Path, Body: string;
  out Err: string): Boolean;
begin
  Err := '';
  try
    C.Request('POST', Path, Body);
    Result := True;
  except
    on E: Exception do
    begin
      Err := E.Message;
      Result := False;
    end;
  end;
end;

function TPasClawClient.AnswerDecision(const Id, Answer: string;
  out Err: string): Boolean;
var
  Req: TJsonObject;
begin
  Req := TJsonObject.Create;
  try
    Req.PutStr('answer', Answer);
    Result := PostAnswer(Self, '/v1/decisions/' + UrlEncode_(Id) + '/answer',
                         Req.ToJSON, Err);
  finally
    Req.Free;
  end;
end;

function TPasClawClient.AnswerAsk(const Id, Answer: string;
  out Err: string): Boolean;
var
  Req: TJsonObject;
begin
  Req := TJsonObject.Create;
  try
    Req.PutStr('answer', Answer);
    Result := PostAnswer(Self, '/v1/permissions/' + UrlEncode_(Id),
                         Req.ToJSON, Err);
  finally
    Req.Free;
  end;
end;

function TPasClawClient.GiveVerdict(const Project, TaskId: string;
  Accept: Boolean; const Reason: string; out Err: string): Boolean;
var
  Req: TJsonObject;
begin
  Req := TJsonObject.Create;
  try
    if Accept then Req.PutStr('verdict', 'accept')
    else Req.PutStr('verdict', 'reject');
    if Reason <> '' then Req.PutStr('reason', Reason);
    Result := PostAnswer(Self, '/v1/projects/' + UrlEncode_(Project) +
                         '/tasks/' + UrlEncode_(TaskId) + '/verdict',
                         Req.ToJSON, Err);
  finally
    Req.Free;
  end;
end;

{ ---- standing agents and teams ---- }

function OpenLinkTarget(const Arg: string): string;
var
  S, V: string;
  P, I, Code: Integer;
begin
  Result := '';
  S := Trim(Arg);
  if S = '' then Exit;
  P := Pos('open=', S);
  if P = 0 then
  begin
    { a bare name; a flag of some other kind is not one }
    if (S[1] = '-') or (Pos('/', S) > 0) or (Pos('?', S) > 0) then Exit;
    Exit(S);
  end;
  { "open=" must start a parameter, not end another one ("reopen=") }
  if (P > 1) and not CharInSet(S[P - 1], ['?', '&', '-']) then Exit;
  V := Copy(S, P + Length('open='), MaxInt);
  P := Pos('&', V);
  if P > 0 then V := Copy(V, 1, P - 1);
  P := Pos('#', V);
  if P > 0 then V := Copy(V, 1, P - 1);
  { the query's own encoding: + is a space, %XX a byte (a project's slug
    is ASCII, so a byte is a character) }
  V := StringReplace(V, '+', ' ', [rfReplaceAll]);
  I := 1;
  while I <= Length(V) do
  begin
    if (V[I] = '%') and (I + 2 <= Length(V)) then
    begin
      Val('$' + Copy(V, I + 1, 2), P, Code);
      if Code = 0 then
      begin
        Result := Result + Chr(P);
        Inc(I, 3);
        Continue;
      end;
    end;
    Result := Result + V[I];
    Inc(I);
  end;
  Result := Trim(Result);
end;

const
  { Comfortably inside the server's 64-character slug cap, with room for
    the " 2".." 20" a free-name search appends: a title that fills the cap
    makes every candidate sanitize to the same slug. }
  ProjectTitleMax = 48;
  { Words a title never ENDS on, and where a long one is best cut. }
  TitleTailWords =
    ' a an the my our your its their this that these those and or but ' +
    'with for to of in on at from by into using is are be as some any ';
  TitleCutWords =
    ' with for to of in on at from by into using and or but so plus ';

function IsBlankChar(C: Char): Boolean;
begin
  Result := (C <= ' ') or (C = #$A0);
end;

{ JS's \w, the test the web desktop's word lists use. }
function IsWordChar(C: Char): Boolean;
begin
  Result := ((C >= 'a') and (C <= 'z')) or ((C >= 'A') and (C <= 'Z')) or
            ((C >= '0') and (C <= '9')) or (C = '_');
end;

function DeriveProjectTitle(const Text: string): string;
var
  S: string;
  P, I, Sp: Integer;
  Words: array of string;
  Cut: Boolean;

  { Word at P, any case, then at least one blank: eaten, P past the blanks. }
  function Eat(const W: string; var At: Integer): Boolean;
  var
    Q: Integer;
  begin
    Result := False;
    if not SameText(Copy(S, At, Length(W)), W) then Exit;
    Q := At + Length(W);
    if (Q > Length(S)) or not IsBlankChar(S[Q]) then Exit;
    while (Q <= Length(S)) and IsBlankChar(S[Q]) do Inc(Q);
    At := Q;
    Result := True;
  end;

  function Bare(const W: string): string;
  var
    K: Integer;
  begin
    Result := '';
    for K := 1 to Length(W) do
      if IsWordChar(W[K]) then Result := Result + LowerCase(W[K]);
  end;

  function InList(const List, W: string): Boolean;
  var
    B: string;
  begin
    B := Bare(W);
    Result := (B <> '') and (Pos(' ' + B + ' ', List) > 0);
  end;

  function Joined: string;
  var
    K: Integer;
  begin
    Result := '';
    for K := 0 to High(Words) do
      if K = 0 then Result := Words[K] else Result := Result + ' ' + Words[K];
  end;

  function TrimTailPunct(const T: string): string;
  begin
    Result := T;
    while (Result <> '') and CharInSet(Result[Length(Result)], [',', ';', ':']) do
      Delete(Result, Length(Result), 1);
    Result := Trim(Result);
  end;

begin
  S := Trim(Text);
  { "please can you build me", in that order, the verb required -- the
    web's one regex, spelled out }
  P := 1;
  Eat('please', P);
  I := P;
  if not (Eat('can', I) and Eat('you', I)) then I := P;
  if Eat('make', I) or Eat('build', I) or Eat('create', I) or Eat('write', I) or
     Eat('design', I) or Eat('generate', I) or Eat('give', I) then
  begin
    Eat('me', I);
    S := Copy(S, I, MaxInt);
  end;
  P := 1;
  if Eat('i', P) and (Eat('want', P) or Eat('need', P) or
     (Eat('would', P) and Eat('like', P))) then
    S := Copy(S, P, MaxInt);
  { The leading article: "Stopwatch" beats "A Stopwatch" as a name. A
    whole word only -- "an" is not "a" and a stray "n". }
  if (Length(S) >= 3) and SameText(Copy(S, 1, 3), 'the') and
     ((Length(S) = 3) or not IsWordChar(S[4])) then
    S := TrimLeft(Copy(S, 4, MaxInt))
  else if (Length(S) >= 2) and SameText(Copy(S, 1, 2), 'an') and
          ((Length(S) = 2) or not IsWordChar(S[3])) then
    S := TrimLeft(Copy(S, 3, MaxInt))
  else if (Length(S) >= 1) and SameText(Copy(S, 1, 1), 'a') and
          ((Length(S) = 1) or not IsWordChar(S[2])) then
    S := TrimLeft(Copy(S, 2, MaxInt));

  { First clause only: a sentence end is . ! or ? followed by a blank or
    the end -- not every dot, or "a Node.js dashboard" loses the word that
    said what it was -- or a line break. }
  for I := 1 to Length(S) do
    if (S[I] = #10) or
       (CharInSet(S[I], ['.', '!', '?']) and
        ((I = Length(S)) or IsBlankChar(S[I + 1]))) then
    begin
      S := Copy(S, 1, I - 1);
      Break;
    end;
  S := Trim(S);

  SetLength(Words, 0);
  I := 1;
  while I <= Length(S) do
  begin
    while (I <= Length(S)) and IsBlankChar(S[I]) do Inc(I);
    if I > Length(S) then Break;
    P := I;
    while (I <= Length(S)) and not IsBlankChar(S[I]) do Inc(I);
    SetLength(Words, Length(Words) + 1);
    Words[High(Words)] := Copy(S, P, I - P);
  end;
  Cut := Length(Words) > 6;
  if Cut then SetLength(Words, 6);
  { the character budget, on a word boundary }
  while (Length(Words) > 2) and (Length(Joined) > ProjectTitleMax) do
  begin
    SetLength(Words, Length(Words) - 1);
    Cut := True;
  end;
  while (Length(Words) > 2) and InList(TitleTailWords, Words[High(Words)]) do
  begin
    SetLength(Words, Length(Words) - 1);
    Cut := True;
  end;
  { something was dropped: cut where the qualification began }
  if Cut then
    for I := High(Words) downto 2 do
      if InList(TitleCutWords, Words[I]) then
      begin
        SetLength(Words, I);
        Break;
      end;

  Result := TrimTailPunct(Joined);
  if Result = '' then Result := Trim(Text);
  { Hard bound, whatever the word count: one enormous token sails past the
    loop above, and past the slug cap the free-name suffix falls off. }
  if Length(Result) > ProjectTitleMax then
  begin
    Result := Copy(Result, 1, ProjectTitleMax);
    Sp := 0;
    for I := Length(Result) downto 1 do
      if Result[I] = ' ' then
      begin
        Sp := I;
        Break;
      end;
    { the web's lastIndexOf(" ") >= 12, counted from 1 }
    if Sp >= 13 then Result := Copy(Result, 1, Sp - 1);
    Result := Trim(Result);
  end;
  Result := TrimTailPunct(Result);
  if Result = '' then Exit;
{$IFDEF FPC}
  if (Result[1] >= 'a') and (Result[1] <= 'z') then
    Result[1] := Chr(Ord(Result[1]) - 32);
{$ELSE}
  Result := AnsiUpperCase(Copy(Result, 1, 1)) + Copy(Result, 2, MaxInt);
{$ENDIF}
end;

function TellTeamLabel(const Title, Name: string): string;
var
  T: string;
begin
  T := Trim(Title);
  if T = '' then T := Trim(Name);
  Result := 'Tell the ' + T;
  { a whole word: "Steam" is not a team }
  if not (SameText(Copy(T, Length(T) - 3, 4), 'team') and
          ((Length(T) = 4) or not IsWordChar(T[Length(T) - 4]))) then
    Result := Result + ' team';
end;

function ProjectSlugFor(const Title: string): string;
var
  I: Integer;
  C: Char;
begin
  Result := '';
  for I := 1 to Length(Title) do
  begin
    C := Title[I];
    if (C >= 'A') and (C <= 'Z') then C := Chr(Ord(C) + 32)
    else if not (((C >= 'a') and (C <= 'z')) or ((C >= '0') and (C <= '9'))) then
      C := '-';
    if (C = '-') and ((Result = '') or (Result[Length(Result)] = '-')) then
      Continue;
    Result := Result + C;
  end;
  if Length(Result) > 64 then SetLength(Result, 64);
  while (Result <> '') and (Result[Length(Result)] = '-') do
    SetLength(Result, Length(Result) - 1);
end;

function FreeProjectName(const Title: string; const Taken: TClientStrings;
  out Name: string; out Siblings: TClientStrings): string;
var
  Base, T, Slug: string;
  N: Integer;

  function IsTaken(const S: string): Boolean;
  var
    K: Integer;
  begin
    for K := 0 to High(Taken) do
      if Taken[K] = S then Exit(True);
    Result := False;
  end;

begin
  SetLength(Siblings, 0);
  Base := Trim(Title);
  if Base = '' then Base := 'App';
  for N := 1 to 20 do
  begin
    if N = 1 then T := Base else T := Base + ' ' + IntToStr(N);
    Slug := ProjectSlugFor(T);
    if (Slug <> '') and not IsTaken(Slug) then
    begin
      Name := Slug;
      Exit(T);
    end;
    if Slug <> '' then
    begin
      SetLength(Siblings, Length(Siblings) + 1);
      Siblings[High(Siblings)] := Slug;
    end;
  end;
  { an ugly name beats refusing to build }
  Result := Base + ' ' + FormatDateTime('sszzz', Now);
  Name := ProjectSlugFor(Result);
end;

function ParseBackgroundJob(const JSON: string; out Job: TBackgroundJobRow): Boolean;
var
  Obj: TJsonObject;
  Fin: string;
begin
  Job := Default(TBackgroundJobRow);
  Obj := ParseObjOrNil(JSON);
  if Obj = nil then Exit(False);
  try
    Job.Handle     := Obj.GetStr('handle', '');
    Job.Agent      := Obj.GetStr('agent', '');
    Job.State      := Obj.GetStr('state', '');
    Job.Session    := Obj.GetStr('session', '');
    Fin            := Trim(Obj.GetRaw('finished_at', ''));
    Job.Finished   := (Fin <> '') and (Fin <> 'null');
    Job.Delivered  := Obj.GetBool('delivered', False);
    Job.Foreground := Obj.GetBool('foreground', False);
    Result := Job.Handle <> '';
  finally
    Obj.Free;
  end;
end;

{ ---- TBgWaitState ---- }

constructor TBgWaitState.Create;
begin
  inherited Create;
  FLock := TCriticalSection.Create;
end;

destructor TBgWaitState.Destroy;
begin
  FLock.Free;
  inherited Destroy;
end;

function TBgWaitState.RowIndex(const Handle: string): Integer;
var
  I: Integer;
begin
  for I := 0 to High(FRows) do
    if FRows[I].Handle = Handle then Exit(I);
  Result := -1;
end;

function TBgWaitState.SeenIndex(const Handle: string): Integer;
var
  I: Integer;
begin
  for I := 0 to High(FSeen) do
    if FSeen[I].Row.Handle = Handle then Exit(I);
  Result := -1;
end;

procedure TBgWaitState.SetRow(const Row: TBgWaitRow);
var
  I: Integer;
begin
  I := RowIndex(Row.Handle);
  if I < 0 then
  begin
    I := Length(FRows);
    SetLength(FRows, I + 1);
  end;
  FRows[I] := Row;
end;

procedure TBgWaitState.DropRow(const Handle: string);
var
  I, J: Integer;
begin
  I := RowIndex(Handle);
  if I < 0 then Exit;
  for J := I to High(FRows) - 1 do FRows[J] := FRows[J + 1];
  SetLength(FRows, Length(FRows) - 1);
end;

procedure TBgWaitState.Note(const Row: TBgWaitRow; Seq: Int64; Waiting: Boolean);
var
  I: Integer;
begin
  I := SeenIndex(Row.Handle);
  if I < 0 then
  begin
    I := Length(FSeen);
    SetLength(FSeen, I + 1);
  end;
  FSeen[I].Row := Row;
  FSeen[I].Seq := Seq;
  FSeen[I].Gen := FGen;
  FSeen[I].Waiting := Waiting;
end;

procedure TBgWaitState.Reset;
begin
  FLock.Acquire;
  try
    Inc(FEpoch);
    SetLength(FSeen, 0);
    FAppliedGen := 0;
  finally
    FLock.Release;
  end;
end;

function TBgWaitState.ApplyEvent(Seq: Int64; const Handle, Session, Kind, Agent: string;
  CanKill, Waiting: Boolean): Boolean;
var
  Row: TBgWaitRow;
  I: Integer;
begin
  Result := False;
  if Handle = '' then Exit;
  Row.Handle := Handle;
  Row.Session := Session;
  if Kind = 'shell' then Row.Kind := 'shell' else Row.Kind := 'subagent';
  Row.Agent := Agent;
  Row.CanKill := CanKill;
  FLock.Acquire;
  try
    I := SeenIndex(Handle);
    { told again, or out of order: what is known is at least as new }
    if (I >= 0) and (Seq > 0) and (FSeen[I].Seq >= Seq) then Exit;
    Note(Row, Seq, Waiting and (Session <> ''));
    if Waiting and (Session <> '') then
    begin
      Result := True;
      SetRow(Row);
    end
    else
    begin
      Result := RowIndex(Handle) >= 0;
      DropRow(Handle);
    end;
  finally
    FLock.Release;
  end;
end;

function TBgWaitState.BeginSync: TBgWaitSync;
begin
  FLock.Acquire;
  try
    Inc(FGen);
    Result.Gen := FGen;
    Result.Epoch := FEpoch;
  finally
    FLock.Release;
  end;
end;

function TBgWaitState.ApplyList(const Sync: TBgWaitSync; EventSeq: Int64;
  const Jobs: TBgWaitRows): Boolean;
var
  I, N: Integer;
  Newer: Boolean;
begin
  Result := False;
  FLock.Acquire;
  try
    if (Sync.Epoch <> FEpoch) or (Sync.Gen < FAppliedGen) then Exit;
    FAppliedGen := Sync.Gen;
    Result := True;
    SetLength(FRows, 0);
    for I := 0 to High(Jobs) do
      if (Jobs[I].Handle <> '') and (Jobs[I].Session <> '') then SetRow(Jobs[I]);
    { what was said about a handle after the list was taken stands }
    N := 0;
    for I := 0 to High(FSeen) do
    begin
      if (FSeen[I].Seq > 0) and (EventSeq > 0) then
        Newer := FSeen[I].Seq > EventSeq
      else
        Newer := FSeen[I].Gen >= Sync.Gen;
      if not Newer then Continue;   { the list has it, or has it gone }
      if FSeen[I].Waiting then SetRow(FSeen[I].Row) else DropRow(FSeen[I].Row.Handle);
      FSeen[N] := FSeen[I];
      Inc(N);
    end;
    SetLength(FSeen, N);
  finally
    FLock.Release;
  end;
end;

function TBgWaitState.ApplyListJSON(const Sync: TBgWaitSync; const JSON: string): Boolean;
var
  Root, Item: TJsonObject;
  Arr: TJsonArray;
  Jobs: TBgWaitRows;
  I, N: Integer;
  EventSeq: Int64;
begin
  Result := False;
  Root := ParseObjOrNil(JSON);
  if Root = nil then Exit;
  try
    EventSeq := Root.GetInt('event_seq', 0);
    { ChildArray and ItemObject hand back non-owning wrappers: freed here }
    Arr := Root.ChildArray('jobs');
    if Arr = nil then Exit;
    try
      SetLength(Jobs, Arr.Count);
      N := 0;
      for I := 0 to Arr.Count - 1 do
      begin
        Item := Arr.ItemObject(I);
        if Item = nil then Continue;
        try
          if (not Item.GetBool('foreground', False)) or (Item.GetStr('state', '') <> 'running') then
            Continue;
          Jobs[N].Handle := Item.GetStr('handle', '');
          Jobs[N].Session := Item.GetStr('session', '');
          if Item.GetStr('kind', '') = 'shell' then Jobs[N].Kind := 'shell'
          else Jobs[N].Kind := 'subagent';
          Jobs[N].Agent := Item.GetStr('agent', '');
          Jobs[N].CanKill := Item.GetBool('can_kill', False);
          Inc(N);
        finally
          Item.Free;
        end;
      end;
      SetLength(Jobs, N);
    finally
      Arr.Free;
    end;
  finally
    Root.Free;
  end;
  Result := ApplyList(Sync, EventSeq, Jobs);
end;

function TBgWaitState.WaitingFor(const Session: string; out IsCommand: Boolean): Boolean;
var
  I: Integer;
begin
  Result := False;
  IsCommand := False;
  if Session = '' then Exit;
  FLock.Acquire;
  try
    for I := 0 to High(FRows) do
      if FRows[I].Session = Session then
      begin
        Result := True;
        IsCommand := FRows[I].Kind = 'shell';
        Break;
      end;
  finally
    FLock.Release;
  end;
end;

function TBgWaitState.RowsOf(const Session: string): TBgWaitRows;
var
  I, N: Integer;
begin
  FLock.Acquire;
  try
    SetLength(Result, Length(FRows));
    N := 0;
    for I := 0 to High(FRows) do
      if FRows[I].Session = Session then
      begin
        Result[N] := FRows[I];
        Inc(N);
      end;
    SetLength(Result, N);
  finally
    FLock.Release;
  end;
end;

procedure TBgWaitState.Forget(const Session: string);
var
  I: Integer;
  Gone: TBgWaitRows;
begin
  if Session = '' then Exit;
  Gone := RowsOf(Session);
  FLock.Acquire;
  try
    for I := 0 to High(Gone) do
    begin
      Note(Gone[I], 0, False);
      DropRow(Gone[I].Handle);
    end;
  finally
    FLock.Release;
  end;
end;

function TBgWaitState.Count: Integer;
begin
  FLock.Acquire;
  try
    Result := Length(FRows);
  finally
    FLock.Release;
  end;
end;

function BackgroundCarryOnText(const Agents, Handles: array of string): string;
var
  I: Integer;
  Who, Agent: string;
begin
  Who := '';
  for I := 0 to High(Handles) do
  begin
    Agent := '';
    if I <= High(Agents) then Agent := Agents[I];
    if Agent = '' then Agent := 'subagent';
    if Who <> '' then Who := Who + ', ';
    Who := Who + Agent + ' (' + Handles[I] + ')';
  end;
  Result := '[Background] ' + Who + ' finished. Its result is with you now; carry on.';
end;

function ParseTasks(const JSON, Project: string): TTaskRows;
var
  Root, Item: TJsonObject;
  Arr, Sub: TJsonArray;
  I, N: Integer;
begin
  SetLength(Result, 0);
  Root := ParseObjOrNil(JSON);
  if Root = nil then Exit;
  try
    Arr := Root.ChildArray('tasks');
    if Arr = nil then Exit;
    try
      SetLength(Result, Arr.Count);
      N := 0;
      for I := 0 to Arr.Count - 1 do
      begin
        Item := Arr.ItemObject(I);
        if Item = nil then Continue;
        try
          Result[N] := Default(TTaskRow);
          Result[N].Id      := Item.GetStr('id', '');
          Result[N].Project := Item.GetStr('project', Project);
          Result[N].Title   := Item.GetStr('title', '');
          Result[N].Status  := Item.GetStr('status', 'todo');
          Result[N].Notes   := Item.GetStr('notes', '');
          Result[N].Jobs    := Integer(Item.GetInt('jobs', 0));
          Result[N].Assignee := Item.GetStr('assignee', '');
          Result[N].Criteria := Item.GetStr('criteria', '');
          Result[N].SubmittedBy  := Item.GetStr('submitted_by', '');
          Result[N].SubmittedAt  := Item.GetStr('submitted_at', '');
          Result[N].SubmittedJob := Item.GetStr('submitted_job', '');
          Result[N].Evidence     := Item.GetStr('evidence', '');
          Result[N].Verdict      := Item.GetStr('verdict', '');
          Result[N].VerdictBy    := Item.GetStr('verdict_by', '');
          Result[N].VerdictAt    := Item.GetStr('verdict_at', '');
          Result[N].VerdictNote  := Item.GetStr('verdict_note', '');
          Result[N].FindingCause := Item.GetStr('finding_cause', '');
          Sub := Item.ChildArray('waits_on');
          try
            Result[N].WaitsOn := StringsOf(Sub);
          finally
            Sub.Free;
          end;
          Sub := Item.ChildArray('waiting_on');
          try
            Result[N].WaitingOn := StringsOf(Sub);
          finally
            Sub.Free;
          end;
          Inc(N);
        finally
          Item.Free;
        end;
      end;
      SetLength(Result, N);
    finally
      Arr.Free;
    end;
  finally
    Root.Free;
  end;
end;

function ParseActivity(const JSON: string): TActivityRows;
var
  Root, Item: TJsonObject;
  Arr: TJsonArray;
  I, N: Integer;
  D, From_, To_: string;
begin
  SetLength(Result, 0);
  Root := ParseObjOrNil(JSON);
  if Root = nil then Exit;
  try
    Arr := Root.ChildArray('events');
    if Arr = nil then Exit;
    try
      SetLength(Result, Arr.Count);
      N := 0;
      for I := 0 to Arr.Count - 1 do
      begin
        Item := Arr.ItemObject(I);
        if Item = nil then Continue;
        try
          Result[N].At := StringReplace(StringReplace(Item.GetStr('at', ''),
                            'T', ' ', []), 'Z', '', []);
          Result[N].By := Item.GetStr('by', '');
          Result[N].Event := Item.GetStr('event', '');
          Result[N].Task := Item.GetStr('task', '');
          { the web desktop's rule: the reason or the note, else who it went
            to, else what moved }
          D := Item.GetStr('reason', '');
          if D = '' then D := Item.GetStr('note', '');
          if D = '' then
          begin
            From_ := Item.GetStr('from', '');
            To_ := Item.GetStr('to', '');
            if Result[N].Event = 'assign' then
            begin
              if To_ <> '' then D := '-> ' + To_ else D := '-> nobody';
            end
            else if (From_ <> '') or (To_ <> '') then
              D := From_ + ' -> ' + To_;
          end;
          Result[N].Detail := D;
          Inc(N);
        finally
          Item.Free;
        end;
      end;
      SetLength(Result, N);
    finally
      Arr.Free;
    end;
  finally
    Root.Free;
  end;
end;

{ The same strings in any order. }
function SameSet(const A, B: TClientStrings): Boolean;
var
  LA, LB: TStringList;
  I: Integer;
begin
  LA := TStringList.Create;
  LB := TStringList.Create;
  try
    for I := 0 to High(A) do if Trim(A[I]) <> '' then LA.Add(Trim(A[I]));
    for I := 0 to High(B) do if Trim(B[I]) <> '' then LB.Add(Trim(B[I]));
    LA.Sort;
    LB.Sort;
    Result := LA.Text = LB.Text;
  finally
    LA.Free;
    LB.Free;
  end;
end;

function TaskEditFrom(const Before: TTaskRow; Creating: Boolean;
  const Title, Notes, Assignee, Criteria: string;
  const WaitsOn: TClientStrings): TTaskEdit;
begin
  Result := Default(TTaskEdit);
  Result.Title := Trim(Title);
  Result.Notes := Notes;
  Result.Assignee := Trim(Assignee);
  Result.Criteria := Trim(Criteria);
  Result.WaitsOn := WaitsOn;
  if Creating then
  begin
    Result.SetTitle := True;
    Result.SetNotes := True;
    Result.SetCriteria := True;
    Result.SetWaitsOn := True;
    { no owner is the team lead's to give: not sent at all }
    Result.SetAssignee := Result.Assignee <> '';
    Exit;
  end;
  Result.SetTitle := Result.Title <> Before.Title;
  Result.SetNotes := Result.Notes <> Before.Notes;
  { "" is sent on purpose: it unassigns }
  Result.SetAssignee := Result.Assignee <> Before.Assignee;
  Result.SetCriteria := Result.Criteria <> Trim(Before.Criteria);
  Result.SetWaitsOn := not SameSet(Result.WaitsOn, Before.WaitsOn);
end;

function TaskEditIsEmpty(const E: TTaskEdit): Boolean;
begin
  Result := not (E.SetTitle or E.SetNotes or E.SetAssignee or E.SetCriteria or
                 E.SetWaitsOn);
end;

function TaskEditJSON(const E: TTaskEdit): string;
var
  Req: TJsonObject;
  Arr: TJsonArray;
  I: Integer;
begin
  Req := TJsonObject.Create;
  try
    if E.SetTitle then Req.PutStr('title', E.Title);
    if E.SetNotes then Req.PutStr('notes', E.Notes);
    if E.SetAssignee then Req.PutStr('assignee', E.Assignee);
    if E.SetCriteria then Req.PutStr('criteria', E.Criteria);
    if E.SetWaitsOn then
    begin
      Arr := TJsonArray.Create;
      for I := 0 to High(E.WaitsOn) do
        if Trim(E.WaitsOn[I]) <> '' then Arr.AddStr(Trim(E.WaitsOn[I]));
      Req.PutArray('waits_on', Arr);
    end;
    Result := Req.ToJSON;
  finally
    Req.Free;
  end;
end;

function TaskLine(const T: TTaskRow): string;
var
  I: Integer;
  W: string;
begin
  Result := T.Id + '  [' + T.Status + ']  ' + T.Title;
  if T.Assignee <> '' then Result := Result + '  @' + T.Assignee;
  if T.FindingCause <> '' then Result := Result + '  (finding: ' + T.FindingCause + ')';
  if T.Status = 'review' then Result := Result + '  -- waiting for a verdict';
  { a todo task still waiting on unfinished work says on what: it is not
    something anyone can start yet }
  if (T.Status = 'todo') and (Length(T.WaitingOn) > 0) then
  begin
    W := '';
    for I := 0 to High(T.WaitingOn) do
      if W = '' then W := T.WaitingOn[I] else W := W + ', ' + T.WaitingOn[I];
    Result := Result + '  -- waits on ' + W;
  end;
end;

function StringsOf(Arr: TJsonArray): TClientStrings;
var
  I: Integer;
begin
  SetLength(Result, 0);
  if Arr = nil then Exit;
  SetLength(Result, Arr.Count);
  for I := 0 to Arr.Count - 1 do Result[I] := Arr.ItemStr(I, '');
end;

function ParseAgents(const JSON: string): TAgentRows;
var
  Root, Item: TJsonObject;
  Arr: TJsonArray;
  I, N: Integer;
begin
  SetLength(Result, 0);
  Root := ParseObjOrNil(JSON);
  if Root = nil then Exit;
  try
    Arr := Root.ChildArray('agents');
    if Arr = nil then Exit;
    try
      SetLength(Result, Arr.Count);
      N := 0;
      for I := 0 to Arr.Count - 1 do
      begin
        Item := Arr.ItemObject(I);
        if Item = nil then Continue;
        try
          Result[N].Name := Item.GetStr('name', '');
          Result[N].Title := Item.GetStr('title', '');
          Result[N].Role := Item.GetStr('role', '');
          Result[N].Parent := Item.GetStr('parent', '');
          Result[N].Model := Item.GetStr('model', '');
          Result[N].RunState := Item.GetStr('run_state', '');
          Result[N].RunNote := Item.GetStr('run_note', '');
          Result[N].Busy := Item.GetBool('busy', False);
          Result[N].Pending := Integer(Item.GetInt('pending', 0));
          Inc(N);
        finally
          Item.Free;
        end;
      end;
      SetLength(Result, N);
    finally
      Arr.Free;
    end;
  finally
    Root.Free;
  end;
end;

function ParseTeamFeed(const JSON: string): TTeamFeed;
var
  Root, Item: TJsonObject;
  Arr: TJsonArray;
  I, N: Integer;
begin
  Result := Default(TTeamFeed);
  Root := ParseObjOrNil(JSON);
  if Root = nil then Exit;
  try
    Result.Team := Root.GetStr('team', '');
    Result.Title := Root.GetStr('title', '');
    Result.Project := Root.GetStr('project', '');
    Result.Goal := Root.GetStr('goal', '');
    Result.Enabled := Root.GetBool('enabled', False);
    Result.AutoParked := Root.GetBool('auto_parked', False);
    Result.Paused := Root.GetBool('paused', False);
    Arr := Root.ChildArray('leads');
    try
      Result.Leads := StringsOf(Arr);
    finally
      Arr.Free;
    end;
    Arr := Root.ChildArray('members');
    if Arr <> nil then
    try
      SetLength(Result.Members, Arr.Count);
      N := 0;
      for I := 0 to Arr.Count - 1 do
      begin
        Item := Arr.ItemObject(I);
        if Item = nil then Continue;
        try
          Result.Members[N].Name := Item.GetStr('name', '');
          Result.Members[N].Title := Item.GetStr('title', '');
          Result.Members[N].RunState := Item.GetStr('run_state', '');
          Result.Members[N].Busy := Item.GetBool('busy', False);
          Result.Members[N].Pending := Integer(Item.GetInt('pending', 0));
          Inc(N);
        finally
          Item.Free;
        end;
      end;
      SetLength(Result.Members, N);
    finally
      Arr.Free;
    end;
    Arr := Root.ChildArray('asks');
    if Arr <> nil then
    try
      SetLength(Result.Asks, Arr.Count);
      N := 0;
      for I := 0 to Arr.Count - 1 do
      begin
        Item := Arr.ItemObject(I);
        if Item = nil then Continue;
        try
          Result.Asks[N].Id := Item.GetStr('id', '');
          Result.Asks[N].Kind := Item.GetStr('kind', '');
          Result.Asks[N].AskedBy := Item.GetStr('asked_by', '');
          Result.Asks[N].Question := Item.GetStr('question', '');
          Inc(N);
        finally
          Item.Free;
        end;
      end;
      SetLength(Result.Asks, N);
    finally
      Arr.Free;
    end;
    Arr := Root.ChildArray('feed');
    if Arr <> nil then
    try
      SetLength(Result.Feed, Arr.Count);
      N := 0;
      for I := 0 to Arr.Count - 1 do
      begin
        Item := Arr.ItemObject(I);
        if Item = nil then Continue;
        try
          Result.Feed[N].At := Item.GetStr('at', '');
          Result.Feed[N].Kind := Item.GetStr('kind', '');
          Result.Feed[N].Who := Item.GetStr('who', '');
          Result.Feed[N].Task := Item.GetStr('task', '');
          Result.Feed[N].Event := Item.GetStr('event', '');
          Result.Feed[N].Text := Item.GetStr('text', '');
          Inc(N);
        finally
          Item.Free;
        end;
      end;
      SetLength(Result.Feed, N);
    finally
      Arr.Free;
    end;
  finally
    Root.Free;
  end;
end;

{ A request whose answer is only "it worked": True, or False with Err. }
function Call(C: TPasClawClient; const Method, Path, Body: string;
  out Resp, Err: string): Boolean;
begin
  Err := '';
  Resp := '';
  try
    Resp := C.Request(Method, Path, Body);
    Result := True;
  except
    on E: Exception do
    begin
      Err := E.Message;
      Result := False;
    end;
  end;
end;

function TPasClawClient.Agents: TAgentRows;
var
  Body: string;
begin
  try
    Body := GetJSON('/v1/agents');
  except
    Body := '';
  end;
  Result := ParseAgents(Body);
end;

function TPasClawClient.CreateAgent(const Name, Role, Parent: string;
  out Err: string): Boolean;
var
  Req: TJsonObject;
  Resp: string;
begin
  Req := TJsonObject.Create;
  try
    Req.PutStr('name', Name);
    Req.PutStr('title', Name);
    Req.PutStr('role', Role);
    Req.PutStr('parent', Parent);
    Result := Call(Self, 'POST', '/v1/agents', Req.ToJSON, Resp, Err);
  finally
    Req.Free;
  end;
end;

function TPasClawClient.SendToAgent(const Name, Text: string;
  out Delivered, Err: string): Boolean;
var
  Req: TJsonObject;
  Resp: string;
begin
  Delivered := '';
  Req := TJsonObject.Create;
  try
    Req.PutStr('from', 'operator');
    Req.PutStr('text', Text);
    Result := Call(Self, 'POST', '/v1/agents/' + UrlEncode_(Name) + '/send',
                   Req.ToJSON, Resp, Err);
    if Result then Delivered := JsonReadStr(Resp, 'delivered', '');
  finally
    Req.Free;
  end;
end;

function TPasClawClient.WakeAgent(const Name: string; out Err: string): Boolean;
var
  Resp: string;
begin
  Result := Call(Self, 'POST', '/v1/agents/' + UrlEncode_(Name) + '/run', '{}',
                 Resp, Err);
end;

function TPasClawClient.RetireAgent(const Name: string; out Err: string): Boolean;
var
  Resp: string;
begin
  Result := Call(Self, 'DELETE', '/v1/agents/' + UrlEncode_(Name), '', Resp, Err);
end;

function TPasClawClient.AgentMessages(const Name: string): TAgentMessageRows;
var
  Root, Item: TJsonObject;
  Arr: TJsonArray;
  I, N: Integer;
  Body: string;
begin
  SetLength(Result, 0);
  try
    Body := GetJSON('/v1/agents/' + UrlEncode_(Name) + '/messages');
  except
    Exit;
  end;
  Root := ParseObjOrNil(Body);
  if Root = nil then Exit;
  try
    Arr := Root.ChildArray('messages');
    if Arr = nil then Exit;
    try
      SetLength(Result, Arr.Count);
      N := 0;
      for I := 0 to Arr.Count - 1 do
      begin
        Item := Arr.ItemObject(I);
        if Item = nil then Continue;
        try
          Result[N].At := Item.GetStr('at', '');
          Result[N].From := Item.GetStr('from', '');
          Result[N].Text := Item.GetStr('text', '');
          Result[N].Delivered := Item.GetStr('delivered', '');
          Inc(N);
        finally
          Item.Free;
        end;
      end;
      SetLength(Result, N);
    finally
      Arr.Free;
    end;
  finally
    Root.Free;
  end;
end;

function TPasClawClient.AgentsPaused(out Paused: Boolean): Boolean;
var
  Body: string;
begin
  Paused := False;
  try
    Body := GetJSON('/v1/agents/pause');
  except
    Exit(False);
  end;
  Paused := JsonReadBool(Body, 'paused', False);
  Result := True;
end;

function TPasClawClient.PauseAgents(Paused: Boolean; out Stopping, Err: string): Boolean;
var
  Req, Root: TJsonObject;
  Arr: TJsonArray;
  Resp: string;
  I: Integer;
begin
  Stopping := '';
  Req := TJsonObject.Create;
  try
    Req.PutBool('paused', Paused);
    Result := Call(Self, 'POST', '/v1/agents/pause', Req.ToJSON, Resp, Err);
  finally
    Req.Free;
  end;
  if not Result then Exit;
  Root := ParseObjOrNil(Resp);
  if Root = nil then Exit;
  try
    Arr := Root.ChildArray('told_to_wind_down');
    if Arr <> nil then
    try
      for I := 0 to Arr.Count - 1 do
      begin
        if Stopping <> '' then Stopping := Stopping + ', ';
        Stopping := Stopping + Arr.ItemStr(I, '');
      end;
    finally
      Arr.Free;
    end;
  finally
    Root.Free;
  end;
end;

function TPasClawClient.SuperviseAgents(Dry: Boolean; out Acted: string;
  out Restarted: Integer; out Err: string): Boolean;
var
  Req, Root, Item: TJsonObject;
  Arr: TJsonArray;
  Resp: string;
  I: Integer;
begin
  Acted := '';
  Restarted := 0;
  Req := TJsonObject.Create;
  try
    Req.PutBool('dry', Dry);
    Result := Call(Self, 'POST', '/v1/agents/supervise', Req.ToJSON, Resp, Err);
  finally
    Req.Free;
  end;
  if not Result then Exit;
  Root := ParseObjOrNil(Resp);
  if Root = nil then Exit;
  try
    Restarted := Integer(Root.GetInt('restarted', 0));
    Arr := Root.ChildArray('verdicts');
    if Arr <> nil then
    try
      for I := 0 to Arr.Count - 1 do
      begin
        Item := Arr.ItemObject(I);
        if Item = nil then Continue;
        try
          if Item.GetStr('action', 'ok') <> 'ok' then
          begin
            if Acted <> '' then Acted := Acted + ', ';
            Acted := Acted + Item.GetStr('name', '');
          end;
        finally
          Item.Free;
        end;
      end;
    finally
      Arr.Free;
    end;
  finally
    Root.Free;
  end;
end;

function TPasClawClient.TeamTemplates: TTeamTemplateRows;
var
  Root, Item: TJsonObject;
  Arr, Ag: TJsonArray;
  I, N: Integer;
  Body: string;
begin
  SetLength(Result, 0);
  try
    Body := GetJSON('/v1/teams');
  except
    Exit;
  end;
  Root := ParseObjOrNil(Body);
  if Root = nil then Exit;
  try
    Arr := Root.ChildArray('teams');
    if Arr = nil then Exit;
    try
      SetLength(Result, Arr.Count);
      N := 0;
      for I := 0 to Arr.Count - 1 do
      begin
        Item := Arr.ItemObject(I);
        if Item = nil then Continue;
        try
          Result[N].Name := Item.GetStr('name', '');
          Result[N].Title := Item.GetStr('title', '');
          Result[N].Description := Item.GetStr('description', '');
          Result[N].Project := Item.GetStr('project', '');
          Result[N].Up := Item.GetBool('up', False);
          Result[N].Enabled := Item.GetBool('enabled', False);
          Ag := Item.ChildArray('agents');
          if Ag <> nil then
          try
            Result[N].Agents := Ag.Count;
          finally
            Ag.Free;
          end;
          Inc(N);
        finally
          Item.Free;
        end;
      end;
      SetLength(Result, N);
    finally
      Arr.Free;
    end;
  finally
    Root.Free;
  end;
end;

function TPasClawClient.TeamStatus: TTeamStatusRows;
var
  Root, Item: TJsonObject;
  Arr, Leads: TJsonArray;
  I, N: Integer;
  Body: string;
begin
  SetLength(Result, 0);
  try
    Body := GetJSON('/v1/teams/status');
  except
    Exit;
  end;
  Root := ParseObjOrNil(Body);
  if Root = nil then Exit;
  try
    Arr := Root.ChildArray('teams');
    if Arr = nil then Exit;
    try
      SetLength(Result, Arr.Count);
      N := 0;
      for I := 0 to Arr.Count - 1 do
      begin
        Item := Arr.ItemObject(I);
        if Item = nil then Continue;
        try
          Result[N].Name := Item.GetStr('name', '');
          Result[N].Title := Item.GetStr('title', '');
          Result[N].Project := Item.GetStr('project', '');
          Result[N].Goal := Item.GetStr('goal', '');
          Result[N].Enabled := Item.GetBool('enabled', False);
          Result[N].AutoParked := Item.GetBool('auto_parked', False);
          Result[N].Tasks := Integer(Item.GetInt('tasks', 0));
          Result[N].OpenTasks := Integer(Item.GetInt('open_tasks', 0));
          Leads := Item.ChildArray('leads');
          try
            Result[N].Leads := StringsOf(Leads);
          finally
            Leads.Free;
          end;
          Inc(N);
        finally
          Item.Free;
        end;
      end;
      SetLength(Result, N);
    finally
      Arr.Free;
    end;
  finally
    Root.Free;
  end;
end;

function TPasClawClient.TeamUp(const Template, Goal, Project: string;
  out Team, NewProject, Err: string): Boolean;
var
  Up: TTeamUpResult;
begin
  Result := TeamUp(Template, Goal, Project, Up, Err);
  Team := Up.Team;
  NewProject := Up.Project;
end;

function TPasClawClient.TeamUp(const Template, Goal, Project: string;
  out Up: TTeamUpResult; out Err: string): Boolean;
var
  Req, Root: TJsonObject;
  Leads: TJsonArray;
  Resp: string;
begin
  Up := Default(TTeamUpResult);
  Req := TJsonObject.Create;
  try
    if Template <> '' then Req.PutStr('template', Template)
    else Req.PutStr('template', 'software-team');
    if Project <> '' then Req.PutStr('project', Project)
    else Req.PutStr('goal', Goal);
    Result := Call(Self, 'POST', '/v1/teams/up', Req.ToJSON, Resp, Err);
  finally
    Req.Free;
  end;
  if not Result then Exit;
  Root := ParseObjOrNil(Resp);
  if Root = nil then Exit;
  try
    Up.Team := Root.GetStr('team', '');
    Up.Title := Root.GetStr('title', '');
    Up.Project := Root.GetStr('project', '');
    Leads := Root.ChildArray('leads');
    try
      Up.Leads := StringsOf(Leads);
    finally
      Leads.Free;
    end;
  finally
    Root.Free;
  end;
end;

function TPasClawClient.TeamDown(const Team: string; out Err: string): Boolean;
var
  Req: TJsonObject;
  Resp: string;
begin
  Req := TJsonObject.Create;
  try
    Req.PutStr('team', Team);
    Result := Call(Self, 'POST', '/v1/teams/down', Req.ToJSON, Resp, Err);
  finally
    Req.Free;
  end;
end;

function TPasClawClient.TeamFeed(const Team: string; Limit: Integer;
  out Feed: TTeamFeed; out Err: string): Boolean;
var
  Resp, Path: string;
begin
  Feed := Default(TTeamFeed);
  Path := '/v1/teams/' + UrlEncode_(Team) + '/feed';
  if Limit > 0 then Path := Path + '?limit=' + IntToStr(Limit);
  Result := Call(Self, 'GET', Path, '', Resp, Err);
  if Result then Feed := ParseTeamFeed(Resp);
end;

function TPasClawClient.DesktopConfig(out AppsIsolated: Boolean;
  out AppsOrigin: string): Boolean;
var
  Obj: TJsonObject;
begin
  Result := False;
  AppsIsolated := False;
  AppsOrigin := '';
  try
    Obj := TJsonObject.Parse(GetJSON('/v1/desktop/config'));
  except
    Exit;
  end;
  try
    AppsIsolated := Obj.GetBool('apps_isolated', False);
    AppsOrigin := Obj.GetStr('apps_origin', '');
    Result := True;
  finally
    Obj.Free;
  end;
end;

function TPasClawClient.Speak(const Text, Voice: string; Audio: TStream;
  out Mime, Err: string): Boolean;
var
  Plain: string;
  Setup: Boolean;
begin
  Result := Speak(Text, Voice, Audio, Mime, Err, Plain, Setup);
end;

{$IFDEF FPC}
function TPasClawClient.Speak(const Text, Voice: string; Audio: TStream;
  out Mime, Err, PlainText: string; out NeedsSetup: Boolean): Boolean;
var
  Http: TIdHTTP;
  Req: TStringStream;
  Body: TJsonObject;
  Started: TDateTime;
begin
  Result := False;
  Mime := '';
  Err := '';
  PlainText := '';
  NeedsSetup := False;
  FLastError := '';
  Started := Now;
  Body := TJsonObject.Create;
  try
    Body.PutStr('text', Text);
    if Voice <> '' then Body.PutStr('voice', Voice);
    Req := TStringStream.Create(Body.ToJSON, TEncoding.UTF8);
  finally
    Body.Free;
  end;
  { the voice service answers in seconds, a long reply in tens of them }
  Http := NewHttp(FBaseURL, FToken, 120000);
  TrackHttp(Http);
  try
    Http.Request.Accept := 'audio/*, application/json';
    try
      Http.Post(FBaseURL + '/v1/tts', Req, Audio);
      Mime := Http.Response.ContentType;
      Result := True;
      Trace('POST', '/v1/tts', Http.ResponseCode, MilliSecondsBetween(Now, Started), '');
    except
      on E: EIdHTTPProtocolException do
      begin
        Err := JsonReadStr(E.ErrorMessage, 'error', E.Message);
        PlainText := JsonReadStr(E.ErrorMessage, 'text', '');
        NeedsSetup := JsonReadBool(E.ErrorMessage, 'setup', False);
        FLastError := Err;
        Trace('POST', '/v1/tts', E.ErrorCode, MilliSecondsBetween(Now, Started), Err);
      end;
      on E: Exception do
      begin
        Err := E.Message;
        FLastError := Err;
        Trace('POST', '/v1/tts', 0, MilliSecondsBetween(Now, Started), Err);
      end;
    end;
  finally
    UntrackHttp(Http);
    Http.Free;
    Req.Free;
  end;
end;
{$ELSE}
function TPasClawClient.Speak(const Text, Voice: string; Audio: TStream;
  out Mime, Err, PlainText: string; out NeedsSetup: Boolean): Boolean;
var
  Http: TNetCall;
  Req: TBytesStream;
  Body: TJsonObject;
  Started: TDateTime;
begin
  Result := False;
  Mime := '';
  Err := '';
  PlainText := '';
  NeedsSetup := False;
  FLastError := '';
  Started := Now;
  Body := TJsonObject.Create;
  try
    Body.PutStr('text', Text);
    if Voice <> '' then Body.PutStr('voice', Voice);
    Req := TextStream(Body.ToJSON);
  finally
    Body.Free;
  end;
  Http := TNetCall.Create(FToken, 120000);
  TrackHttp(Http);
  try
    Http.Header('Accept', 'audio/*, application/json');
    Http.Header('Content-Type', 'application/json');
    try
      Http.Run('POST', FBaseURL + '/v1/tts', Req, Audio);
      Mime := Http.MimeType;
      Result := True;
      Trace('POST', '/v1/tts', Http.ResponseCode, MilliSecondsBetween(Now, Started), '');
    except
      on E: EGatewayStatus do
      begin
        Err := JsonReadStr(E.Body, 'error', E.Message);
        PlainText := JsonReadStr(E.Body, 'text', '');
        NeedsSetup := JsonReadBool(E.Body, 'setup', False);
        FLastError := Err;
        Trace('POST', '/v1/tts', E.Code, MilliSecondsBetween(Now, Started), Err);
      end;
      on E: Exception do
      begin
        Err := E.Message;
        FLastError := Err;
        Trace('POST', '/v1/tts', 0, MilliSecondsBetween(Now, Started), Err);
      end;
    end;
  finally
    UntrackHttp(Http);
    Http.Free;
    Req.Free;
  end;
end;
{$ENDIF}

function TPasClawClient.Transcribe(Audio: TStream; const Mime, Language: string;
  out Text, Err: string): Boolean;
var
  Setup: Boolean;
begin
  Result := Transcribe(Audio, Mime, Language, Text, Err, Setup);
end;

function TPasClawClient.SpeechListenState(out Ready, Busy: Boolean; out Note,
  SuggestName, SuggestTitle: string; out SuggestMB: Integer): Boolean;
var
  Body: string;
begin
  Ready := False; Busy := False; Note := '';
  SuggestName := ''; SuggestTitle := ''; SuggestMB := 0;
  try
    Body := GetJSON('/v1/stt');
  except
    on E: Exception do
    begin
      Note := E.Message;
      Exit(False);
    end;
  end;
  Ready := JsonReadBool(Body, 'available', False);
  Busy := JsonReadBool(Body, 'downloading', False);
  SuggestName := JsonReadStr(Body, 'suggest_name', '');
  SuggestTitle := JsonReadStr(Body, 'suggest_title', '');
  SuggestMB := JsonReadInt(Body, 'suggest_mb', 0);
  Note := JsonReadStr(Body, 'download_error', '');
  if (Note = '') and Busy then Note := JsonReadStr(Body, 'download_step', '');
  if (Note = '') and not Ready then Note := JsonReadStr(Body, 'reason', '');
  Result := True;
end;

function TPasClawClient.SoundsSettings(out Style: string; out Volume: Integer;
  out OnReply, OnAsk, OnFailed: Boolean): Boolean;
var
  Body: string;
begin
  Style := 'tones';
  Volume := 60;
  OnReply := True;
  OnAsk := True;
  OnFailed := True;
  try
    Body := GetJSON('/v1/sounds');
  except
    Exit(False);
  end;
  if Trim(Body) = '' then Exit(False);
  Style := LowerCase(JsonReadStr(Body, 'style', 'tones'));
  Volume := Integer(JsonReadInt(Body, 'volume', 60));
  if Volume < 0 then Volume := 0;
  if Volume > 100 then Volume := 100;
  OnReply := JsonReadBool(Body, 'on_reply', True);
  OnAsk := JsonReadBool(Body, 'on_ask', True);
  OnFailed := JsonReadBool(Body, 'on_failed', True);
  Result := True;
end;

function TPasClawClient.SoundsClassify(const Text: string; Failed, Asking: Boolean;
  out Kind, Say: string): Boolean;
var
  Req: TJsonObject;
  Resp, Err: string;
begin
  Kind := '';
  Say := '';
  Req := TJsonObject.Create;
  try
    Req.PutStr('text', Text);
    Req.PutBool('failed', Failed);
    Req.PutBool('asking', Asking);
    Result := Call(Self, 'POST', '/v1/sounds/classify', Req.ToJSON, Resp, Err);
  finally
    Req.Free;
  end;
  if not Result then Exit;
  Kind := JsonReadStr(Resp, 'kind', '');
  Say := JsonReadStr(Resp, 'say', '');
  Result := Kind <> '';
end;

{$IFDEF FPC}
function TPasClawClient.Sound(const PathAndQuery: string; Audio: TStream;
  out Status: Integer): Boolean;
var
  Http: TIdHTTP;
  Started: TDateTime;
begin
  Result := False;
  Status := 0;
  Started := Now;
  Http := NewHttp(FBaseURL, FToken, 20000);
  TrackHttp(Http);
  try
    Http.Request.Accept := 'audio/wav';
    try
      Http.Get(FBaseURL + PathAndQuery, Audio);
      Status := Http.ResponseCode;
      Result := True;
      Trace('GET', PathAndQuery, Status, MilliSecondsBetween(Now, Started), '');
    except
      on E: EIdHTTPProtocolException do
      begin
        Status := E.ErrorCode;
        Trace('GET', PathAndQuery, Status, MilliSecondsBetween(Now, Started), E.Message);
      end;
      on E: Exception do
        Trace('GET', PathAndQuery, 0, MilliSecondsBetween(Now, Started), E.Message);
    end;
  finally
    UntrackHttp(Http);
    Http.Free;
  end;
end;
{$ELSE}
function TPasClawClient.Sound(const PathAndQuery: string; Audio: TStream;
  out Status: Integer): Boolean;
var
  Http: TNetCall;
  Started: TDateTime;
begin
  Result := False;
  Status := 0;
  Started := Now;
  Http := TNetCall.Create(FToken, 20000);
  TrackHttp(Http);
  try
    Http.Header('Accept', 'audio/wav');
    try
      Http.Run('GET', FBaseURL + PathAndQuery, nil, Audio);
      Status := Http.ResponseCode;
      Result := True;
      Trace('GET', PathAndQuery, Status, MilliSecondsBetween(Now, Started), '');
    except
      on E: EGatewayStatus do
      begin
        Status := E.Code;
        Trace('GET', PathAndQuery, Status, MilliSecondsBetween(Now, Started), E.Message);
      end;
      on E: Exception do
        Trace('GET', PathAndQuery, 0, MilliSecondsBetween(Now, Started), E.Message);
    end;
  finally
    UntrackHttp(Http);
    Http.Free;
  end;
end;
{$ENDIF}

function TPasClawClient.SpeechModelDownload(const Name: string; out Err: string): Boolean;
begin
  Err := '';
  try
    Request('POST', '/v1/stt/model', '{"name":"' + JsonEscape(Name) + '"}');
    Result := True;
  except
    on E: Exception do
    begin
      Err := E.Message;
      Result := False;
    end;
  end;
end;

{$IFDEF FPC}
function TPasClawClient.Transcribe(Audio: TStream; const Mime, Language: string;
  out Text, Err: string; out NeedsSetup: Boolean): Boolean;
var
  Http: TIdHTTP;
  Resp: TStringStream;
  Path: string;
  Started: TDateTime;
begin
  Result := False;
  Text := '';
  Err := '';
  NeedsSetup := False;
  FLastError := '';
  Started := Now;
  Path := '/v1/stt';
  if Trim(Language) <> '' then Path := Path + '?language=' + UrlEncode_(Trim(Language));
  { a long recording on a small machine takes a while }
  Http := NewHttp(FBaseURL, FToken, 300000);
  TrackHttp(Http);
  Resp := TStringStream.Create('', TEncoding.UTF8);
  try
    if Mime <> '' then Http.Request.ContentType := Mime
    else Http.Request.ContentType := 'audio/wav';
    try
      Audio.Position := 0;
      Http.Post(FBaseURL + Path, Audio, Resp);
      Text := Trim(JsonReadStr(Resp.DataString, 'text', ''));
      Result := True;
      Trace('POST', '/v1/stt', Http.ResponseCode, MilliSecondsBetween(Now, Started), '');
    except
      on E: EIdHTTPProtocolException do
      begin
        Err := JsonReadStr(E.ErrorMessage, 'error', E.Message);
        NeedsSetup := JsonReadBool(E.ErrorMessage, 'setup', False);
        FLastError := Err;
        Trace('POST', '/v1/stt', E.ErrorCode, MilliSecondsBetween(Now, Started), Err);
      end;
      on E: Exception do
      begin
        Err := E.Message;
        FLastError := Err;
        Trace('POST', '/v1/stt', 0, MilliSecondsBetween(Now, Started), Err);
      end;
    end;
  finally
    UntrackHttp(Http);
    Http.Free;
    Resp.Free;
  end;
end;
{$ELSE}
function TPasClawClient.Transcribe(Audio: TStream; const Mime, Language: string;
  out Text, Err: string; out NeedsSetup: Boolean): Boolean;
var
  Http: TNetCall;
  Resp: TBytesStream;
  Path: string;
  Started: TDateTime;
begin
  Result := False;
  Text := '';
  Err := '';
  NeedsSetup := False;
  FLastError := '';
  Started := Now;
  Path := '/v1/stt';
  if Trim(Language) <> '' then Path := Path + '?language=' + UrlEncode_(Trim(Language));
  Http := TNetCall.Create(FToken, 300000);
  TrackHttp(Http);
  Resp := TBytesStream.Create;
  try
    if Mime <> '' then Http.Header('Content-Type', Mime)
    else Http.Header('Content-Type', 'audio/wav');
    try
      Audio.Position := 0;
      Http.Run('POST', FBaseURL + Path, Audio, Resp);
      Text := Trim(JsonReadStr(BytesText(Resp.Bytes, Resp.Size), 'text', ''));
      Result := True;
      Trace('POST', '/v1/stt', Http.ResponseCode, MilliSecondsBetween(Now, Started), '');
    except
      on E: EGatewayStatus do
      begin
        Err := JsonReadStr(E.Body, 'error', E.Message);
        NeedsSetup := JsonReadBool(E.Body, 'setup', False);
        FLastError := Err;
        Trace('POST', '/v1/stt', E.Code, MilliSecondsBetween(Now, Started), Err);
      end;
      on E: Exception do
      begin
        Err := E.Message;
        FLastError := Err;
        Trace('POST', '/v1/stt', 0, MilliSecondsBetween(Now, Started), Err);
      end;
    end;
  finally
    UntrackHttp(Http);
    Http.Free;
    Resp.Free;
  end;
end;
{$ENDIF}

function TPasClawClient.Onboarding(out Done, Usable: Boolean): Boolean;
var
  Obj: TJsonObject;
begin
  Result := False;
  Done := False;
  Usable := True;
  try
    Obj := TJsonObject.Parse(GetJSON('/v1/onboarding'));
  except
    Exit;
  end;
  if Obj = nil then Exit;
  try
    Done := Obj.GetBool('done', False);
    Usable := Obj.GetBool('usable', True);
    Result := True;
  finally
    Obj.Free;
  end;
end;

{$IFDEF FPC}
function TPasClawClient.AppPageNeedsToken(const Url: string): Boolean;
var
  Http: TIdHTTP;
  Started: TDateTime;
  Code: Integer;
begin
  Result := False;
  Code := 0;
  Started := Now;
  { no token: the request a window with no token makes }
  Http := NewHttp(FBaseURL, '', 10000);
  { registered like every other request, so closing the desktop can cut a
    probe that stalls rather than wait out its timeouts }
  TrackHttp(Http);
  try
    try
      Http.Request.Accept := 'text/html';
      Http.Get(Url);
      Code := Http.ResponseCode;
    except
      on E: EIdHTTPProtocolException do
      begin
        Code := E.ErrorCode;
        Result := Code = 401;
      end;
      on E: Exception do
        Code := 0;
    end;
    Trace('GET', Url, Code, MilliSecondsBetween(Now, Started), '');
  finally
    UntrackHttp(Http);
    Http.Free;
  end;
end;
{$ELSE}
function TPasClawClient.AppPageNeedsToken(const Url: string): Boolean;
var
  Http: TNetCall;
  Started: TDateTime;
  Code: Integer;
begin
  Result := False;
  Code := 0;
  Started := Now;
  { no token: the request a window with no token makes }
  Http := TNetCall.Create('', 10000);
  TrackHttp(Http);
  try
    try
      Http.Header('Accept', 'text/html');
      Http.Run('GET', Url, nil, nil);
      Code := Http.ResponseCode;
    except
      on E: EGatewayStatus do
      begin
        Code := E.Code;
        Result := Code = 401;
      end;
      on E: Exception do
        Code := 0;
    end;
    Trace('GET', Url, Code, MilliSecondsBetween(Now, Started), '');
  finally
    UntrackHttp(Http);
    Http.Free;
  end;
end;
{$ENDIF}

function TPasClawClient.StateGet(const Project, Key: string;
  out Value: string): Boolean;
var
  Obj: TJsonObject;
begin
  Value := '';
  Result := False;
  try
    Obj := TJsonObject.Parse(GetJSON('/v1/apps/' + Project + '/state/' + Key));
  except
    Exit;
  end;
  try
    Result := Obj.GetBool('exists', False);
    if Result then Value := Obj.GetStr('value', '');
  finally
    Obj.Free;
  end;
end;

function TPasClawClient.StateSet(const Project, Key, Value: string): Boolean;
begin
  Result := True;
  try
    Request('PUT', '/v1/apps/' + Project + '/state/' + Key, Value);
  except
    Result := False;
  end;
end;

{ ---- process apps ---- }

(* Percent-encode a path for a query string. Deliberately a whitelist of the
   unreserved set: a Windows path carries backslashes and a colon, and a
   filename can carry anything at all, so listing what is SAFE is the only
   version of this that stays correct. *)
{ Fill a run record from the gateway's JSON. Shared by run/stop/state so the
  three cannot drift into reporting different shapes of the same thing. }
procedure FillRun(Obj: TJsonObject; out Row: TRunRow);
begin
  Row.Project  := Obj.GetStr('project', '');
  Row.State    := Obj.GetStr('state', 'stopped');
  Row.Started  := Obj.GetStr('started', '');
  Row.Command  := Obj.GetStr('command', '');
  Row.Backend  := Obj.GetStr('backend', 'host');
  Row.Error    := Obj.GetStr('error', '');
  Row.URL      := Obj.GetStr('url', '');
  Row.Port     := Integer(Obj.GetInt('port', 0));
  Row.ExitCode := Integer(Obj.GetInt('exit_code', 0));
end;

function TPasClawClient.PlannedCommand(const Project: string;
  out Cmd: string): Boolean;
var
  Body: string;
begin
  Cmd := '';
  Result := False;
  (* Deliberately asks WITHOUT confirm. The 409 is not a failure here, it is
     the answer: it carries the exact command, which is the thing a consent
     dialog has to show. A confirmation that hides the command is theatre. *)
  Body := '';
  try
    Body := Request('POST', '/v1/apps/' + Project + '/run', '{}');
  except
    on E: EPasClawClient do
      Body := E.Body;
  end;
  Cmd := JsonReadStr(Body, 'command', '');
  Result := Cmd <> '';
end;

function TPasClawClient.RunApp(const Project: string; out Row: TRunRow;
  out Err: string): Boolean;
var
  Obj: TJsonObject;
begin
  FillChar(Row, SizeOf(Row), 0);
  Err := '';
  Result := False;
  try
    Obj := TJsonObject.Parse(
      Request('POST', '/v1/apps/' + Project + '/run', '{"confirm":true}'));
  except
    on E: EPasClawClient do
    begin
      Err := E.Message;
      Exit;
    end;
    on E: Exception do
    begin
      Err := E.Message;
      Exit;
    end;
  end;
  try
    FillRun(Obj, Row);
    Err := Row.Error;
    Result := True;
  finally
    Obj.Free;
  end;
end;

function TPasClawClient.StopApp(const Project: string): Boolean;
begin
  Result := False;
  try
    Request('POST', '/v1/apps/' + Project + '/stop', '{}');
    Result := True;
  except
    Result := False;
  end;
end;

function TPasClawClient.RunState(const Project: string; out Row: TRunRow): Boolean;
var
  Obj: TJsonObject;
begin
  FillChar(Row, SizeOf(Row), 0);
  Result := False;
  try
    Obj := TJsonObject.Parse(GetJSON('/v1/apps/' + Project + '/run'));
  except
    Exit;
  end;
  try
    FillRun(Obj, Row);
    Result := True;
  finally
    Obj.Free;
  end;
end;

function TPasClawClient.RunLog(const Project: string): string;
begin
  Result := JsonReadStr(GetJSON('/v1/apps/' + Project + '/runlog'), 'log', '');
end;

function TPasClawClient.AppEntry(const Project: string): string;
var
  Row: TAppRow;
begin
  Result := '';
  if not App(Project, Row) then Exit;
  if (not Row.Exists) or (Row.Entry = '') then Exit;
  { The served asset, not a JSON wrapper -- this is the file itself. }
  try
    Result := Request('GET', '/apps/' + Project + '/' + Row.Entry, '');
  except
    Result := '';
  end;
end;

function TPasClawClient.PutAppEntry(const Project, Body: string): Boolean;
begin
  Result := False;
  try
    Request('PUT', '/v1/apps/' + Project + '/entry', Body);
    Result := True;
  except
    Result := False;
  end;
end;

{ ---- files ---- }

function TPasClawClient.ListDir(const Path: string;
  var Listing: TDirListing): Boolean;
var
  Root: TJsonObject;
  Arr: TJsonArray;
  Item: TJsonObject;
  I: Integer;
  Q: string;
begin
  Listing.Path := '';
  Listing.WorkspaceRoot := '';
  Listing.CwdRoot := '';
  SetLength(Listing.Rows, 0);
  Result := False;
  if Path <> '' then Q := '/v1/fs?path=' + UrlEncode_(Path) else Q := '/v1/fs';
  try
    Root := TJsonObject.Parse(GetJSON(Q));
  except
    Exit;
  end;
  try
    Listing.Path          := Root.GetStr('path', '');
    Listing.WorkspaceRoot := Root.GetStr('workspace_root', '');
    Listing.CwdRoot       := Root.GetStr('cwd_root', '');
    Arr := Root.ChildArray('entries');
    if Arr <> nil then
    begin
      SetLength(Listing.Rows, Arr.Count);
      for I := 0 to Arr.Count - 1 do
      begin
        Item := Arr.ItemObject(I);
        if Item = nil then Continue;
        Listing.Rows[I].Name  := Item.GetStr('name', '');
        Listing.Rows[I].Size  := Item.GetInt('size', 0);
        Listing.Rows[I].IsDir := Item.GetBool('dir', False);
      end;
    end;
    Result := True;
  finally
    Root.Free;
  end;
end;

function TPasClawClient.ReadFile_(const Path: string; out Content: string;
  out Binary, Truncated: Boolean): Boolean;
var
  Root: TJsonObject;
begin
  Content := '';
  Binary := False;
  Truncated := False;
  Result := False;
  try
    Root := TJsonObject.Parse(GetJSON('/v1/fs/read?path=' + UrlEncode_(Path)));
  except
    Exit;
  end;
  try
    Binary    := Root.GetBool('binary', False);
    Truncated := Root.GetBool('truncated', False);
    Content   := Root.GetStr('content', '');
    Result    := True;
  finally
    Root.Free;
  end;
end;

{ ---- desktop state ---- }

function TPasClawClient.DesktopState: string;
begin
  { An empty object is the honest answer for a desktop nobody has arranged
    yet, and it is also what a gateway too old to know the route leaves us
    with -- either way the caller opens an empty desktop rather than an
    error. }
  Result := '';
  try
    Result := GetJSON('/v1/desktop/state');
  except
    Result := '';
  end;
  if Trim(Result) = '' then Result := '{}';
end;

function TPasClawClient.Desktops(out Current, Count: Integer): Boolean;
var
  Body: string;
begin
  Current := 1;
  Count := 1;
  Result := False;
  try
    Body := GetJSON('/v1/desktop/desktops');
  except
    Exit;
  end;
  Current := Integer(JsonReadInt(Body, 'current', 1));
  Count   := Integer(JsonReadInt(Body, 'count', 1));
  Result := True;
end;

function TPasClawClient.SwitchDesktop(N: Integer;
  out Current, Count: Integer): Boolean;
var
  Body: string;
begin
  Current := 1;
  Count := 1;
  Result := False;
  try
    Body := Request('POST', '/v1/desktop/desktops',
                    '{"current":' + IntToStr(N) + '}');
  except
    Exit;
  end;
  Current := Integer(JsonReadInt(Body, 'current', 1));
  Count   := Integer(JsonReadInt(Body, 'count', 1));
  Result := True;
end;

function TPasClawClient.SetDesktopState(const JSON: string): Boolean;
begin
  Result := SetDesktopStateFor(0, JSON);
end;

function TPasClawClient.ScreenAnswer(const Id, Body: string): Boolean;
var
  Resp, Err: string;
begin
  Result := (Id <> '') and Call(Self, 'POST', '/v1/desktop/screen/' + Id, Body, Resp, Err);
end;

function TPasClawClient.ComputerAnswer(const Id, Body: string; out Err: string): Boolean;
var
  Resp: string;
begin
  Err := '';
  Result := (Id <> '') and Call(Self, 'POST', '/v1/desktop/computer/' + UrlEncode_(Id),
                                Body, Resp, Err);
end;

function TPasClawClient.SetScreenAuto(const ClientId: string; On: Boolean): Boolean;
var
  Req: TJsonObject;
  Resp, Err: string;
begin
  Result := False;
  if ClientId = '' then Exit;
  Req := TJsonObject.Create;
  try
    Req.PutStr('client', ClientId);
    Req.PutBool('on', On);
    Result := Call(Self, 'POST', '/v1/desktop/screen-auto', Req.ToJSON, Resp, Err);
  finally
    Req.Free;
  end;
end;

function TPasClawClient.SetDesktopStateFor(N: Integer;
  const JSON: string): Boolean;
var
  Path: string;
begin
  Result := False;
  Path := '/v1/desktop/state';
  if N >= 1 then Path := Path + '?desktop=' + IntToStr(N);
  try
    Request('PUT', Path, JSON);
    Result := True;
  except
    Result := False;
  end;
end;

function TPasClawClient.DesktopStateFor(N: Integer): string;
var
  Path: string;
begin
  Result := '';
  Path := '/v1/desktop/state';
  if N >= 1 then Path := Path + '?desktop=' + IntToStr(N);
  try
    Result := GetJSON(Path);
  except
    Result := '';
  end;
  if Trim(Result) = '' then Result := '{}';
end;

{ ---- pages ---- }

function TPasClawClient.Pages: TPageRows;
var
  Root: TJsonObject;
  Arr: TJsonArray;
  Item: TJsonObject;
  I: Integer;
begin
  SetLength(Result, 0);
  Root := TJsonObject.Parse(GetJSON('/v1/pages'));
  try
    Arr := Root.ChildArray('pages');
    if Arr = nil then Exit;
    SetLength(Result, Arr.Count);
    for I := 0 to Arr.Count - 1 do
    begin
      Item := Arr.ItemObject(I);
      if Item = nil then Continue;
      Result[I].Id          := Item.GetStr('id', '');
      Result[I].Title       := Item.GetStr('title', '');
      Result[I].Query       := Item.GetStr('query', '');
      Result[I].Kind        := Item.GetStr('kind', '');
      Result[I].Created     := Item.GetStr('created', '');
      Result[I].URL         := Item.GetStr('url', '');
      Result[I].SourceCount := Integer(Item.GetInt('source_count', 0));
    end;
  finally
    Root.Free;
  end;
end;

function TPasClawClient.PageURL(const Id: string): string;
begin
  Result := FBaseURL + '/pages/' + Id + '/';
end;

function PageKindName(K: TPageKindSel): string;
begin
  case K of
    pkeData:     Result := 'data';
    pkeReport:   Result := 'report';
    pkeResearch: Result := 'research';
    else         Result := 'search';
  end;
end;

function TPasClawClient.CreatePageOfKind(const Query: string; Kind: TPageKindSel;
  out Id: string): Boolean;
begin
  Result := CreatePageOfKind(Query, Kind, '', Id);
end;

function TPasClawClient.CreatePageOfKind(const Query: string; Kind: TPageKindSel;
  const RevisePageId: string; out Id: string): Boolean;
var
  Req: TJsonObject;
begin
  Id := '';
  Req := TJsonObject.Create;
  try
    Req.PutStr('query', Query);
    Req.PutStr('kind', PageKindName(Kind));
    if Trim(RevisePageId) <> '' then Req.PutStr('revise', RevisePageId);
    try
      { The model clock: this call IS a turn. }
      Id := JsonReadStr(
        RequestT('POST', '/v1/pages', Req.ToJSON, FModelTimeoutMs), 'id', '');
    except
      Id := '';
    end;
  finally
    Req.Free;
  end;
  Result := Id <> '';
end;

function TPasClawClient.PromotePage(const PageId: string;
  out Project: string): Boolean;
begin
  Project := '';
  try
    Project := JsonReadStr(
      Request('POST', '/v1/pages/' + PageId + '/promote', '{}'), 'project', '');
  except
    Project := '';
  end;
  Result := Project <> '';
end;

function TPasClawClient.CreatePage(const Query: string; out Id: string): Boolean;
var
  Req: TJsonObject;
begin
  Id := '';
  Req := TJsonObject.Create;
  try
    Req.PutStr('query', Query);
    Req.PutStr('kind', 'search');
    try
      Id := JsonReadStr(Request('POST', '/v1/pages', Req.ToJSON), 'id', '');
    except
      Id := '';
    end;
  finally
    Req.Free;
  end;
  Result := Id <> '';
end;

{ ---- sessions: create / delete ---- }

function TPasClawClient.CreateSession(const Title: string): string;
var
  Req: TJsonObject;
begin
  Result := '';
  Req := TJsonObject.Create;
  try
    if Title <> '' then Req.PutStr('title', Title);
    try
      Result := JsonReadStr(Request('POST', '/v1/sessions', Req.ToJSON), 'id', '');
    except
      Result := '';
    end;
  finally
    Req.Free;
  end;
end;

function TPasClawClient.DeleteSession(const Id: string): Boolean;
begin
  Result := True;
  try
    Request('DELETE', '/v1/sessions/' + Id, '');
  except
    Result := False;
  end;
end;

function TPasClawClient.PinSession(const Id: string; Pinned: Boolean): Boolean;
begin
  Result := True;
  try
    if Pinned then
      Request('PUT', '/v1/sessions/' + Id + '/pin', '{"pinned":true}')
    else
      Request('PUT', '/v1/sessions/' + Id + '/pin', '{"pinned":false}');
  except
    Result := False;
  end;
end;

function PinnedFirst(const Rows: TSessionRows): TSessionRows;
var
  I, J, N: Integer;
  Tmp: TSessionRow;
begin
  SetLength(Result, Length(Rows));
  N := 0;
  for I := 0 to High(Rows) do
    if Rows[I].Pinned > 0 then
    begin
      Result[N] := Rows[I];
      { newest pin first; a tie keeps the gateway's order }
      J := N;
      while (J > 0) and (Result[J - 1].Pinned < Result[J].Pinned) do
      begin
        Tmp := Result[J - 1]; Result[J - 1] := Result[J]; Result[J] := Tmp;
        Dec(J);
      end;
      Inc(N);
    end;
  for I := 0 to High(Rows) do
    if Rows[I].Pinned <= 0 then
    begin
      Result[N] := Rows[I];
      Inc(N);
    end;
end;

{ ---- chat ---- }

function TPasClawClient.Chat(const HistoryJSON, System_: string;
  OnChunk: TChatChunkProc): string;
begin
  Result := Chat(HistoryJSON, System_, OnChunk, nil);
end;

function TPasClawClient.Chat(const HistoryJSON, System_: string;
  OnChunk: TChatChunkProc; OnTool: TToolTraceProc): string;
var
  Err: string;
begin
  Result := PostChat(ChatRequestBody(HistoryJSON, System_), FSessionId,
                     OnChunk, OnTool, Err);
end;

function TPasClawClient.ChatTurn(const Turn: TSessionTurn;
  OnChunk: TChatChunkProc; OnTool: TToolTraceProc; out Err: string): string;
begin
  Result := PostChat(SessionTurnBody(Turn), Turn.Session, OnChunk, OnTool, Err);
end;

{$IFDEF FPC}
function TPasClawClient.PostChat(const Body, Session: string;
  OnChunk: TChatChunkProc; OnTool: TToolTraceProc; out Err: string): string;
var
  Started: TDateTime;
  Code: Integer;
  Http: TIdHTTP;
  Req: TStringStream;
  Sink: TSSEStream;
begin
  Result := '';
  Err := '';
  FLastError := '';

  Sink := TSSEStream.Create(OnChunk, OnTool);
  Sink.OnThinking := FOnThinking;
  Sink.OnUsage := FOnUsage;
  Req  := nil;
  Started := Now;
  { A streamed turn carries its own liveness: chunks keep arriving, and a
    socket that dies still raises. A read timeout here only ever fires on a
    model that is thinking hard, which is not an error.

    Which is exactly why it is registered: with no read timeout there is
    nothing else that will ever end this call, so a shutdown has to be able
    to reach the socket. }
  Http := NewHttp(FBaseURL, FToken, 0);
  TrackHttp(Http);
  try
    Http.Request.Accept := 'text/event-stream';
    if Session <> '' then
      Http.Request.CustomHeaders.Values['X-PasClaw-Session'] := Session;
    Req := TStringStream.Create(Body);
    try
      Http.Post(FBaseURL + '/v1/chat/completions', Req, Sink);
    except
      on E: EAbort do
        { caller stopped the stream -- keep what arrived }
        ;
      on E: EIdHTTPProtocolException do
        Err := JsonReadStr(E.ErrorMessage, 'error', E.Message);
      on E: Exception do
        Err := E.Message;
    end;
    FLastError := Err;
    Result := Sink.Text;
    { One line for the whole turn. Chunks are the interesting part while it
      runs and the chat window already shows them; the trace records what
      the call was and how long it took. }
    if Err = '' then Code := 200 else Code := 0;
    Trace('POST', '/v1/chat/completions', Code,
          MilliSecondsBetween(Now, Started), Err);
  finally
    UntrackHttp(Http);
    Http.Free;
    Req.Free;
    Sink.Free;
  end;
end;
{$ELSE}
function TPasClawClient.PostChat(const Body, Session: string;
  OnChunk: TChatChunkProc; OnTool: TToolTraceProc; out Err: string): string;
var
  Started: TDateTime;
  Code: Integer;
  Http: TNetCall;
  Req: TBytesStream;
  Sink: TSSEStream;
begin
  Result := '';
  Err := '';
  FLastError := '';
  Sink := TSSEStream.Create(OnChunk, OnTool);
  Sink.OnThinking := FOnThinking;
  Sink.OnUsage := FOnUsage;
  Req  := nil;
  Started := Now;
  { no read timeout and registered, for the reasons on the Indy version }
  Http := TNetCall.Create(FToken, 0);
  TrackHttp(Http);
  try
    Http.Header('Accept', 'text/event-stream');
    Http.Header('Content-Type', 'application/json');
    if Session <> '' then
      Http.Header('X-PasClaw-Session', Session);
    (* Asked whenever something arrives and, with StopPollMs, a few times
       a second while nothing does: a turn deep in one tool call, or
       waiting on the model, sends nothing for as long as that takes, and
       a Stop that waited for the next line let the turn go on to its
       next tool. *)
    Http.Stopped := function: Boolean begin Result := Sink.AskStop end;
    Http.StopPollMs := 200;
    Req := TextStream(Body);
    try
      Http.Run('POST', FBaseURL + '/v1/chat/completions', Req, Sink, True);
    except
      on E: EAbort do
        { caller stopped the stream -- keep what arrived }
        ;
      on E: EGatewayStatus do
        Err := JsonReadStr(E.Body, 'error', E.Message);
      on E: Exception do
        Err := E.Message;
    end;
    FLastError := Err;
    Result := Sink.Text;
    if Err = '' then Code := 200 else Code := 0;
    Trace('POST', '/v1/chat/completions', Code,
          MilliSecondsBetween(Now, Started), Err);
  finally
    UntrackHttp(Http);
    Http.Free;
    Req.Free;
    Sink.Free;
  end;
end;
{$ENDIF}

function SessionTurnBody(const Turn: TSessionTurn): string;
var
  Root, Msg: TJsonObject;
  Msgs: TJsonArray;
begin
  Root := TJsonObject.Create;
  try
    Msgs := TJsonArray.Create;
    Msg := TJsonObject.Create;
    Msg.PutStr('role', 'user');
    Msg.PutStr('content', Turn.Text);
    Msgs.AddObject(Msg);
    Root.PutArray('messages', Msgs);
    Root.PutBool('stream', True);
    Root.PutBool('session_context', True);
    if Turn.Title <> '' then Root.PutStr('session_title', Turn.Title);
    if Turn.System <> '' then Root.PutStr('system', Turn.System);
    if Turn.Mode <> '' then Root.PutStr('mode', Turn.Mode);
    Result := Root.ToJSON;
  finally
    Root.Free;
  end;
end;

function TPasClawClient.Steer(const Session, Text: string;
  out Pending: Integer; out Err: string): Boolean;
var
  Req: TJsonObject;
  Resp: string;
begin
  Pending := 0;
  Err := '';
  Result := False;
  Req := TJsonObject.Create;
  try
    Req.PutStr('session', Session);
    Req.PutStr('text', Text);
    try
      Resp := Request('POST', '/v1/steer', Req.ToJSON);
      Pending := Integer(JsonReadInt(Resp, 'pending', 0));
      Result := True;
    except
      on E: Exception do
        Err := E.Message;
    end;
  finally
    Req.Free;
  end;
end;

function TPasClawClient.Suggest(const Session: string; WaitMs: Integer;
  out Skipped: string): string;
var
  Req: TJsonObject;
begin
  Result := '';
  Skipped := '';
  if Trim(Session) = '' then
  begin
    Skipped := 'no session';
    Exit;
  end;
  if WaitMs <= 0 then WaitMs := FModelTimeoutMs;
  Req := TJsonObject.Create;
  try
    Req.PutStr('session', Session);
    try
      Result := ParseSuggestReply(RequestT('POST', '/v1/suggest', Req.ToJSON, WaitMs),
                                  Skipped);
    except
      on E: Exception do
      begin
        Result := '';
        Skipped := E.Message;
      end;
    end;
  finally
    Req.Free;
  end;
end;

function TPasClawClient.SuggestFeedback(const Session: string; Accepted: Boolean): Boolean;
var
  Req: TJsonObject;
begin
  Result := False;
  if Trim(Session) = '' then Exit;
  Req := TJsonObject.Create;
  try
    Req.PutStr('session', Session);
    Req.PutBool('accepted', Accepted);
    try
      Request('POST', '/v1/suggest/feedback', Req.ToJSON);
      Result := True;
    except
      Result := False;
    end;
  finally
    Req.Free;
  end;
end;

function TPasClawClient.ChatRequestBody(const HistoryJSON, System_: string): string;
var
  Root: TJsonObject;
  Msgs, Hist: TJsonArray;
  Sys, Item: TJsonObject;
  I: Integer;
begin
  Root := TJsonObject.Create;
  try
    Msgs := TJsonArray.Create;
    { A system message leads the array -- the gateway lets a client system
      prompt win over its own default, which is how builder mode reaches
      the model without a server-side flag. }
    if Trim(System_) <> '' then
    begin
      Sys := TJsonObject.Create;
      Sys.PutStr('role', 'system');
      Sys.PutStr('content', System_);
      Msgs.AddObject(Sys);
    end;
    if Trim(HistoryJSON) <> '' then
    begin
      Hist := nil;
      try
        Hist := TJsonArray.Parse(HistoryJSON);
      except
        Hist := nil;
      end;
      if Hist <> nil then
        try
          for I := 0 to Hist.Count - 1 do
          begin
            Item := Hist.ItemObject(I);
            if Item = nil then Continue;
            try
              Msgs.AddRaw(Item.ToJSON);
            finally
              Item.Free;
            end;
          end;
        finally
          Hist.Free;
        end;
    end;
    Root.PutArray('messages', Msgs);
    Root.PutBool('stream', True);
    if FSessionContext and (FSessionId <> '') then
      Root.PutBool('session_context', True);
    { The turn's own asks. Each is written only when set, so a caller that
      never touches TurnOptions sends exactly the body it always did. The
      `system` FIELD, not a system message: the gateway composes the field
      into its own prompt (workspace, memory, the plan-mode section),
      where a system message would replace all of it. }
    if FTurn.Mode <> '' then Root.PutStr('mode', FTurn.Mode);
    if FTurn.Model <> '' then Root.PutStr('model', FTurn.Model);
    if FTurn.System <> '' then Root.PutStr('system', FTurn.System);
    if FTurn.MaxTokens > 0 then Root.PutInt('max_tokens', FTurn.MaxTokens);
    if FTurn.NoTools then Root.PutBool('no_tools', True);
    Result := Root.ToJSON;
  finally
    Root.Free;
  end;
end;

end.
