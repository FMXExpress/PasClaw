unit uDesktopMain;

(*
  PasClaw Desktop -- the FireMonkey client.

  Built on the RetroDesktop demo from Cross-Platform-Retro-OS-Styles:
  TRetroDesktop / TRetroWindow / TRetroTaskbar / TRetroDesktopIcon do the
  window management and take their entire appearance from the .style file in
  use, so switching styles reskins the shell, chrome included, at runtime.

  This is the twin of the browser client at <gateway>/desktop. Both drive the
  same HTTP surface through PasClaw.Client.Api, so a project built in one
  shows up in the other; both take their colors from the same generated
  palette table. What differs is only what a native shell can do better:
  real OS windows behind a real style engine, and F11 kiosk mode so the app
  can BE the desktop.

  Both halves of that are vendored so the app works from a plain checkout:
  the window manager under desktop/retro/, and the 27 styles with their
  skins under desktop/FMXStyles/Retro/. FindStyleDir still honours
  $RETRO_STYLES_DIR and a sibling checkout of the styles repo, for anyone
  developing the styles themselves.
*)

interface

uses
  System.SysUtils, System.Types, System.UITypes, System.Classes,
  System.IOUtils, System.StrUtils, System.Generics.Collections,
  System.SyncObjs, System.IniFiles,
  System.DateUtils,   { MilliSecondsBetween: app-updated's settle time }
  System.Math,        { Max: a Needs-you button's width }
  { TNotificationCenter is in System.Notification, not FMX.Notification.
    It was FMX-only long ago and moved when VCL apps got it too; the old
    name is gone, so naming it is a hard "unit not found" rather than
    anything that degrades. The FMX platform layer still provides the
    implementation underneath -- only the unit that declares it moved. }
  System.Notification,
  FMX.Types, FMX.Controls, FMX.Forms, FMX.Graphics, FMX.Dialogs,
  FMX.StdCtrls, FMX.Layouts, FMX.ListBox, FMX.Edit, FMX.Memo, FMX.Styles,
  FMX.Objects, FMX.TreeView, FMX.WebBrowser, FMX.ScrollBox,
  FMX.Media,      { TMediaPlayer: reading a reply aloud }
  FMX.Platform,   { IFMXSystemAppearanceService: whether the system is dark }
  FMX.Controls.Presentation, FMX.TabControl,
  FMX.RetroWindows, FMX.RetroSkins, uDesktopGlyphs,
  PasClaw.Client.Api,
  PasClaw.Client.Markdown,
  PasClaw.Client.Attach,   { attachments: the message text the web chats write }
  PasClaw.Client.InputHistory,   { the composer's Up-arrow history, the web UI's rules }
  PasClaw.Client.Suggest,        { the composer's grey next-prompt guess, the web UI's rules }
  PasClaw.Client.Screen,   { the screen tools: the control list, find by name }
  PasClaw.Client.LocalCommands,   { what Ask PasClaw runs with no model call }
  PasClaw.Client.Summon,   { the global hotkey's Ask bar and the tray icon }
  PasClaw.Client.Voice,    { the voice conversation, reply audio: what Studio runs }
  PasClaw.Client.Computer, { this computer, offered to the agent's screen_* tools }
  PasClaw.Client.ComputerStrip,   { ...and its strip, its question, Esc Esc }
  PasClaw.Client.OverlaySettings, { ...and its pointer, pause, corner switches }
  PasClaw.Client.Desk,     { tool lines in a chat, where a window goes, Esc twice }
  PasClaw.TTS.Windows;     { this computer's own voices, when PasClaw has none }

type
  (* What a line of the screen list (PasClaw.Client.Screen's TScreenNode)
     stands for, so a click finds its way back: a control, a window, or one
     of a window's title-bar buttons, which are parts of its style rather
     than controls of their own. *)
  TScreenTargetKind = (stkNone, stkControl, stkWindow, stkWinClose,
                       stkWinMin, stkWinMax);
  TScreenTarget = record
    Kind: TScreenTargetKind;
    Ctrl: TControl;
    Win: TRetroWindow;   { the window it is in; nil on the desktop or the bar }
  end;
  TScreenTargets = array of TScreenTarget;

  (* A file in a chat's composer, before Send: the web chats' chips.

     Read when it is added (AttachPrepare): a text file up to 256 KB is held
     as its text and goes into the message inline; anything else is uploaded
     into the workspace at once, on a worker, and the message names its
     path. Either way the message is the one chat-attach.js writes, so the
     web desktop, the web UI and the Library read it back as attachments. *)
  TChatAttState = (casText, casUploading, casReady, casError);
  TChatAttachItem = class
  public
    Key: string;          { the chat it belongs to }
    Name, FileName: string;
    Size: Int64;
    State: TChatAttState;
    Content: string;      { casText }
    Path, Mime: string;   { casReady: where it landed, and the type named }
    Err: string;          { casError }
    Percent: Integer;     { casUploading }
    (* Removed while it uploads: the upload is told to stop (Cancel, read
       on its thread) and frees the item when it returns (Orphaned) --
       its progress hook is a method of this object. *)
    Cancel: Boolean;
    Orphaned: Boolean;
    procedure UploadProgress(Sent, Total: Int64; var Stop: Boolean);
  end;

  (* A chat's voice row, under its composer: a lamp and Voice (the
     hands-free conversation and its phase), Reply audio, This computer,
     and the phase in words where there is room. Owned by the chat's
     window; what each shows is PasClaw.Client.Voice's to decide. *)
  TChatVoiceRow = class(TComponent)
  public
    Row: TLayout;
    Lamp: TCircle;
    VoiceBtn, AudioBtn, CuBtn: TButton;
    Note: TLabel;
  end;

  { A transcript card's View button holds the text it shows: owned by the
    button, so it goes when the transcript is rebuilt. }
  TAttachViewData = class(TComponent)
  public
    Title, Content: string;
  end;

  { What a tree node stands for -- the tree carries projects, their tasks and
    their jobs in one control, so each node remembers its own identity. }
  TNodeKind = (nkProject, nkApp, nkTask, nkJob);

  TNodeRef = class(TObject)
    Kind: TNodeKind;
    Project: string;
    TaskId: string;
    JobId: string;
    HasApp: Boolean;
    { On an app node: would the runner start something. Decides whether Open
      means "show the document" or "open the Run window". }
    Runnable: Boolean;
  end;

  { What the Projects tree and the Menu show under one project: its app, and
    its tasks with their jobs. Read with the project list, off the UI thread
    (ReadBoardDetail), and painted from here, so neither a board event nor a
    click on Menu waits on a round trip per project on the thread that
    paints. }
  TBoardDetail = record
    App: TAppRow;            { App.Exists is False when there is none }
    Tasks: TTaskRows;
    Jobs: TArray<TJobRows>;  { one per task, in step with Tasks }
  end;
  TBoardDetails = TArray<TBoardDetail>;

  { One row the Projects tree should show. Key names it across paints --
    kind, project, task, job -- and ParentKey the row it hangs under ('' at
    the top), so a paint can find the row it painted last time. }
  TTreeLine = record
    Key, ParentKey, Text: string;
    Kind: TNodeKind;
    Project, TaskId, JobId: string;
    HasApp, Runnable: Boolean;
  end;
  TTreeLines = TArray<TTreeLine>;

  TFormMain = class(TForm)
    procedure FormCreate(Sender: TObject);
    procedure FormDestroy(Sender: TObject);
    procedure FormKeyDown(Sender: TObject; var Key: Word;
      var KeyChar: WideChar; Shift: TShiftState);
  private
    FClient: TPasClawClient;
    FDesktop: TRetroDesktop;
    FTree: TTreeView;
    FStatus: TLabel;
    FNodeRefs: TObjectList<TNodeRef>;

    FStyleDir: string;
    FStyleFile: string;
    FSkinFile: string;
    FSkinFiles: TArray<string>;
    FStyleList: TListBox;
    FSkinList: TListBox;
    FFillingLists: Boolean;

    FStylePicker: TRetroWindow;
    FLibraryWin: TRetroWindow;
    FFilesWin: TRetroWindow;
    FBrowserWin: TRetroWindow;
    FProgressWin: TRetroWindow;

    { ---- the Menu ----
      A popup built as a window, because everything else here is: it wears
      the current style like the rest of the shell instead of arriving as an
      out-of-period native menu. One at a time, closed on choice. }
    FMenuWin: TRetroWindow;
    { Action per row, indexed by the Tag each row button carries. }
    FMenuActions: TStringList;

    { ---- the Projects window ----
      The tree used to be a permanent left dock with no chrome, sitting
      under the desktop icons it duplicates. It is a window now, opened from
      the Menu like everything else. }
    FTreeWin: TRetroWindow;

    { ---- Library ---- }
    FLibraryList: TListBox;
    FLibraryKinds: TStringList;   { "page:<id>" / "session:<id>", by row }

    { ---- Log ---- }
    FLogWin: TRetroWindow;
    FLogMemo: TMemo;
    FLogThread: TThread;
    FLogPending: TStringList;     { worker appends, timer drains }
    FLogLock: TCriticalSection;
    FLogStop: Boolean;
    { The segment currently being written, so a header is emitted only when
      the origin actually changes. Decided at DRAIN time, on the main
      thread: queueing happens from several threads and the order they
      interleave in is only settled once they are in the list. }
    FLogSegment: string;

    { ---- hex viewer ----
      A binary file is worth looking at; "(binary file)" is not a viewer.
      Paged over /v1/fs/peek so opening a huge one costs a window, not a
      download. }
    FHexWin: TRetroWindow;
    FHexMemo: TMemo;
    FHexPath: string;
    FHexOffset: Int64;
    FHexTotal: Int64;
    FHexPos: TLabel;
    { One chat / app / log window per project, so reopening focuses rather
      than stacking duplicates. Windows announce their own death through
      FreeNotification -- see Notification. }
    FChatWins: TDictionary<string, TRetroWindow>;
    FAppWins: TDictionary<string, TRetroWindow>;
    (* Where each app's window was last left, "x,y,w,h" by project: kept
       while the window is open (WatchWindowPlaces), used when it opens
       again (PlaceAppWindow), and written to desktop.ini's [app_windows]
       so it is there after a restart. An app window is built when its
       manifest arrives, long after the call that opened it, so this is
       also how a restored layout's place reaches it. *)
    FAppGeo: TDictionary<string, string>;
    { The layout document at the last look, and as last saved or restored:
      how a window moved or resized is noticed (DeskLayoutMoved). }
    FPlacesSeen, FPlacesSaved: string;
    { An open app window's browser and the page it shows (without the
      cache-busting stamp), so a live update can load it again. }
    FAppBrowsers: TDictionary<string, TWebBrowser>;
    FAppPageUrls: TDictionary<string, string>;
    (* app-updated events, by project: when the last one arrived. Written
       on the event thread, read on the timer, hence the lock; a window
       reloads once its project has been quiet a moment, because one change
       writes several files and a burst is one reload, not five. *)
    FAppUpdates: TDictionary<string, Int64>;
    FAppUpdateLock: TCriticalSection;
    (* Apps with unsaved work in them, from app-dirty events (event thread,
       under FAppUpdateLock). A reload would throw the work away, so an
       update to one is held and offered on the window's bar instead. *)
    FAppDirty: TDictionary<string, Boolean>;
    FAppHeldBars: TDictionary<string, TLayout>;
    { GET /v1/desktop/config's apps origin (--apps-port), read once. }
    FAppsOrigin: string;
    FAppsOriginKnown: Boolean;
    (* Needs you: decisions, held tool calls and verdicts that wait on a
       person. The taskbar button counts them and shows only when there is
       something; the window answers them. *)
    FNeedsBtn: TButton;
    FNeedsWin: TRetroWindow;
    FNeedsBox: TVertScrollBox;
    FNeeds: TNeedsYou;            { the last read; main thread }
    FNeedsShown: string;          { the ids the window last painted }
    FNeedsDirty: Boolean;         { an event said re-read; set off-thread }
    FNeedsLoading, FNeedsAgain: Boolean;
    FNeedsTimer: TTimer;
    FNeedsY: Single;              { the next row's seeded position }
    FRejectProject, FRejectTask: string;
    FChatLogs: TDictionary<string, TMemo>;
    (* The transcript as DATA, plus the browser that renders it.

       Chat used to be a TMemo, which shows markdown as its own asterisks
       and hashes and cannot do much with a code block. Turns are kept as
       role + text here and re-rendered to HTML when one completes, so the
       window shows formatted prose without the client having to lay out
       rich text itself.

       The memo stays, for streaming only: chunks arrive many times a
       second and rebuilding a document per chunk would be unusable. It is
       shown while a turn is in flight and hidden once the finished turn
       joins the transcript. *)
    FChatTurns: TObjectDictionary<string, TStringList>;
    { The transcript, as controls. No browser: see the note in OpenChat. }
    FChatFlows: TDictionary<string, TVertScrollBox>;
    { The entries each transcript shows now, as painted, so a render adds
      the turns that are new rather than building every turn again --
      which made a chat slower with every turn it had. Dropped with the
      window's transcript. }
    FChatPainted: TObjectDictionary<string, TStringList>;
    FChatInputs: TDictionary<string, TMemo>;
    FChatHistory: TDictionary<string, string>;
    { Each chat composer's Up / Down through that chat's messages. }
    FChatRecall: TObjectDictionary<string, TComposerHistory>;
    (* Each chat composer's grey guess at the next message (ChatSuggestFetch),
       and the TextPrompt the box had before one went on show. *)
    FChatSuggest: TObjectDictionary<string, TComposerSuggest>;
    FChatSuggestPrompt: TDictionary<string, string>;
    (* The gateway session each chat window's turns belong to, by chat key.
       The gateway keeps the conversation (session_context); the window is a
       view of it, as on the web desktop. *)
    FChatSessions: TDictionary<string, string>;
    { Chat keys with a turn in flight, each a TChatRun (implementation). }
    FChatRuns: TDictionary<string, TObject>;
    FChatSendBtns: TDictionary<string, TButton>;
    (* Send to background, beside Send: shown while the gateway says the
       chat's turn waits on a job it can stop waiting on -- a subagent, a
       shell command, an execute_code script. FBgWait is what the gateway
       said: "background_wait" on the event feed, and the job list read
       each time the feed connects (BgWaitResync), since an event sent
       while this desktop was not connected is never seen. TBgWaitState
       keeps the two from undoing each other and locks itself; FBgWaitDirty
       (under FCmdLock) asks the timer to show or hide the buttons.
       It used to be counted from the turn's tool events -- a call with no
       result yet -- which is not the same thing: a call still asking
       permission, or one already sent or finished, showed a button the
       gateway then refused. *)
    FChatBgBtns: TDictionary<string, TButton>;
    FBgWait: TBgWaitState;
    FBgWaitDirty: Boolean;
    (* Speak, beside Send: reads the chat's last reply aloud through the
       gateway's POST /v1/tts (whatever voice engine setup chose). One
       reading at a time across the desktop: FSpeechKey is the chat being
       fetched or played ('' when none), FSpeechSeq discards an answer
       that arrives after a stop, FSpeechFile is the temporary audio file
       the player has open. *)
    FChatSpeakBtns: TDictionary<string, TButton>;
    FSpeechKey: string;
    FSpeechSeq: Integer;
    FSpeechFile: string;
    FSpeechStarted: TDateTime;
    FSpeechPlayer: TMediaPlayer;
    FSpeechTimer: TTimer;
    (* Mic, beside Attach: records from the system microphone into a
       temporary file and sends it to the gateway's POST /v1/stt; the
       words are added to the chat's message box. One recording at a time
       across the desktop: FDictKey is the chat recording ('' when none),
       FDictBusy is true while a recording is being transcribed. *)
    FChatMicBtns: TDictionary<string, TButton>;
    FDictKey: string;
    FDictFile: string;
    FDictBusy: Boolean;
    FDictMic: TAudioCaptureDevice;
    FSetupVoiceOnly: Boolean;      { the next Setup window opens on Voice alone }
    FSpeechLocalNoted: Boolean;    { said once that Windows' own voice is reading }
    { the speech model offered when nothing listens, and the chat it was offered in }
    FSttOfferName, FSttOfferTitle, FSttOfferKey: string;
    (* What a turn in flight is doing, for as long as it runs: a row above
       the composer with three pulsing dots, "Thinking..." or the tool it is
       running, and the time so far -- the web UI's run status. Send turning
       into Stop was the only sign before, so through a slow model or a long
       tool call the window looked stalled. Above it, the turn's task list
       while the agent keeps one (todo_write). Each a TChatStatusRow
       (implementation), owned by its window, holding its task list.
       FChatClock steps the dots and the elapsed time, and runs only while
       a row is live. *)
    FChatStatus: TDictionary<string, TLayout>;
    FChatClock: TTimer;
    (* Files in each chat's composer, before Send, by chat key. Lists of
       TChatAttachItem; the dictionary owns the lists and the items are
       freed by hand (DropChatAttachment), because one still uploading is
       freed by its upload. The chips show in a strip at the top of the
       composer (FChatTrays), which grows to fit it (FChatBars). *)
    FChatAtts: TObjectDictionary<string, TList<TChatAttachItem>>;
    FChatTrays: TDictionary<string, THorzScrollBox>;
    FChatBars: TDictionary<string, TLayout>;
    (* Subagents this desktop sent to the background, handle -> chat key.
       When one is done and its chat is open and idle, the chat carries on
       with its result (BgAwayCheck), as it would have had the turn waited.
       FBgDone is what the event thread saw finish (under FCmdLock);
       FBgChecking / FBgAgain keep one check per chat at a time, with one
       more pass when asked meanwhile. *)
    FBgAway: TDictionary<string, string>;
    FBgDone: TStringList;
    FBgChecking: TStringList;
    FBgAgain: TStringList;
    (* Agents and teams. The roster's rows run parallel to FAgentRows; an
       agent event (set off-thread) re-reads it, and activity lines are
       queued under FCmdLock for the timer to show. *)
    FAgentsWin: TRetroWindow;
    FAgentsList: TListBox;
    FAgentsStatus: TLabel;
    FAgentsPauseBtn: TButton;
    FAgentRows: TAgentRows;
    FAgentsDirty: Boolean;
    FAgentActivity: TStringList;
    FNewAgentName, FNewAgentRole, FAgentPicked: string;
    { Software Factory windows, by team: each a TFactoryView. }
    FFactories: TObjectDictionary<string, TObject>;
    FFactoryDirty: Boolean;
    FLauncherWin: TRetroWindow;
    FLaunchGoal: TMemo;
    FLaunchTemplate: TComboBox;
    FLaunchList: TListBox;
    FLaunchStatus: TLabel;
    FLaunchTemplates, FLaunchTeams: TStringList;
    (* The desktop pager: desktops 1..9 and "+" on the taskbar -- window
       arrangements inside this workspace, as the web desktop's [1] [2] [+].
       FDeskBtns[0] is "+". FDeskCount 0 is "not read yet": no pager. *)
    FDeskBtns: array[0..9] of TButton;
    FDeskCur, FDeskCount: Integer;
    (* One switch in flight. Two at once can finish in either order, each
       restoring whichever layout the gateway called current by then, and
       leave FDeskCur naming a desk other than the one on screen -- so the
       next save writes over the wrong desk. A target picked meanwhile waits
       here (the latest one wins) and goes when the first lands. *)
    FDeskSwitching: Boolean;
    FDeskPending: Integer;
    { The board: archived projects listed too, and how many there are. }
    FShowArchived: Boolean;
    FArchivedCount: Integer;
    FArchiveToggle: TButton;
    { A task's detail window ("p/t") and its form ("form:p/t"), by key. }
    FTaskWins: TDictionary<string, TRetroWindow>;
    FVerdictProject, FVerdictTask: string;
    { The shell's intent picker -- the web desktop's ASK_KINDS -- and what
      its entries name: the templates "Build with a team" starts, and the
      live teams a "Tell the ... team" entry talks to. }
    FShellKind, FShellTmpl: TComboBox;
    FShellWhere: TLabel;
    FShellTmplIds: TClientStrings;
    FShellTeams: TTeamStatusRows;
    { Slugs a new app has reserved but the gateway has not made yet: two
      build_app in one turn must not both pick the same free name. }
    FPendingSlugs: TStringList;
    { The Agent Console: the gateway's own web UI, in a window. }
    FConsoleWin: TRetroWindow;
    { Setup: the web UI's wizard (/?setup=fmx-desktop), in a window. }
    FSetupWin: TRetroWindow;
    (* Where PasClaw is. The setup wizard cannot ask this: it is a page the
       gateway serves, so it is the one thing that does not load when the
       address is wrong. FGatewayCandidates are tried in order at startup
       (see ResolveGateway); the Connect window asks when none answers, or
       answers without letting us in, and from the Start menu. *)
    FSavedGatewayURL, FSavedGatewayToken: string;
    FGatewayCandidates: TArray<string>;
    FSessionStarted: Boolean;
    FConnectWin: TRetroWindow;
    FConnectUrlEdit, FConnectTokenEdit: TEdit;
    FConnectNote: TLabel;
    FConnectBusy: Boolean;
    (* The style and colour scheme the person picked, remembered in prefs.
       Both empty: nothing was picked, and the desktop wears PasClaw --
       dark or light as the system is, following it as it changes. *)
    FSavedStyle, FSavedSkin: string;
    FFollowingPasClaw, FPasClawDark: Boolean;
    FThemeTick: Integer;
    { A project to open once the desktop has loaded (--open / a link). }
    FOpenOnStart, FLinkProject: string;
    (* Desktop commands (the `desktop` tool), queued by the event thread and
       run on the timer; and this reader's name, from the feed's hello, which
       says whether a command's effects are this desktop's to carry out. *)
    FCmdLock: TCriticalSection;
    FCommands: TStringList;
    FMyClient: string;
    FShellBtn: TButton;
    FBrowsers: TObjectList<TWebBrowser>;
    FSnapshots: TDictionary<TWebBrowser, TImage>;
    { Temp files backing the generated documents -- one live file per key,
      replaced as the document is re-rendered. See ShowHtml. }
    FHtmlFiles: TDictionary<string, string>;
    FHtmlSeq: Integer;

    { ---- File Manager ---- }
    { Bumped per navigation, so a listing that arrives after a later one
      knows it has been overtaken and stays quiet. }
    FFilesGen: Integer;
    FFilesList: TListBox;
    FFilesPath: TEdit;
    FFilesDir: TDirListing;

    { ---- Browser ---- }
    FBrowserQuery: TEdit;
    FBrowserView: TWebBrowser;
    FBrowserStatus: TLabel;
    FBrowserSearch, FBrowserDeep, FBrowserPromote, FBrowserNew: TButton;
    FCurrentPage: string;
    (* Tabs over ONE browser control.

       Not one control per tab: TWebBrowser is a native window that paints
       above all FMX content, which is why an inactive one has to be swapped
       for a snapshot -- multiplying that by the number of open tabs
       multiplies the trick and the ways it goes wrong. A tab is a page id;
       switching one navigates the single view.

       This is also what makes follow-up questions work. With a page in the
       current tab, asking again REVISES it; New opens an empty tab, where
       asking starts a fresh page. Two obvious gestures instead of a mode. *)
    FBrowserTabs: TTabControl;
    (* What each tab is showing, by index. Two kinds, prefixed:

         ''             an empty tab
         page:<id>      a page from the library
         file:<path>    a local .html opened from the File Manager

       Prefixed rather than "a page id, and '' means empty", because a tab
       holding a file used to be indistinguishable from an empty one --
       switching away and back showed the blank-tab placeholder and the file
       was simply gone. *)
    FBrowserTabPages: TStringList;
    FBrowserSwitching: Boolean;

    { ---- deep-research progress ----
      A research turn runs for minutes across many searches. The label shows
      what the agent is doing RIGHT NOW, fed by page-progress events, because
      a dialog that says nothing for that long is indistinguishable from a
      hang. }
    FProgressText: TLabel;
    FProgressLine: string;
    { The research conversation, and the report it last produced. }
    FResearchKey: string;
    FResearchPage: string;
    FResearchRunning: Boolean;
    FResearchLastLine: string;
    { When it started, for the window's status row. }
    FResearchStarted: TDateTime;

    { ---- process apps ----
      One Run window per project, same rule as chat and app windows. }
    FRunWins: TDictionary<string, TRetroWindow>;
    FRunLogs: TDictionary<string, TMemo>;
    FRunHeads: TDictionary<string, TLabel>;
    FRunTimer: TTimer;
    { Projects whose poll is still out. The timer fires on a fixed beat and
      a round of it can outlast that beat on a slow gateway; without this,
      the second round starts on top of the first and requests queue up
      faster than they finish. }
    FRunBusy: TList<string>;

    (* ---- artifact versions ----
       What each turn's app body was, newest last, per project. A card in the
       transcript is only meaningful if it can still show what THAT turn
       produced -- the app directory holds one file and every turn overwrites
       it, so if this does not capture it, nothing can. *)
    FVersions: TObjectDictionary<string, TStringList>;
    FVersionWin: TRetroWindow;
    FVersionBody: string;
    FVersionProject: string;

    FProjects: TProjectRows;
    { What was read under each of FProjects, by project name. }
    FBoard: TDictionary<string, TBoardDetail>;
    { That read included tasks and jobs. False when the Projects window was
      shut at the time, so opening it reads them. }
    FBoardHasTasks: Boolean;
    (* What the tree and the desktop icons were last painted from. Most
       board reads change nothing either shows -- any event at all asks for
       one -- and rebuilding them anyway was most of the desktop's CPU
       while an agent worked. *)
    FTreeSig: string;
    FIconSig: string;
    { The tree's rows by TTreeLine.Key, and each parent's child keys in
      order, as last painted -- what lets a paint add the new rows to the
      ones already there instead of building all of them again. }
    FTreeItems: TDictionary<string, TTreeViewItem>;
    FTreeKids: TDictionary<string, string>;
    FWorkspaces: TWorkspaceRows;
    { The live dialog, its edit, and the handler its OK button runs. Only one
      dialog of each kind is open at a time, so fields are enough. }
    FDialogWin: TRetroWindow;
    FDialogEdit: TEdit;
    FDialogAccept: TNotifyEvent;
    FPendingProject: string;
    (* What the Projects window's buttons are about to act on.

       Captured when the button is pressed, not read back when OK is: the
       dialogs are non-modal TRetroWindows, so between the two the user can
       click a different node -- or an arriving desktop event can rebuild the
       tree under them, which frees the very TNodeRef the handler would have
       consulted. *)
    FTreeProject: string;
    FTreeTask: string;

    { ---- app source editor ----
      One at a time. The manifest's entry file, over /v1/apps/<p>/entry --
      the same pair artifact versions use to capture and restore a body. }
    FAppSrcWin: TRetroWindow;
    FAppSrcMemo: TMemo;
    FAppSrcProject: string;
    { The body as it was loaded, so "has this been edited" is a comparison
      rather than a guess -- FMX's TMemo has no dependable Modified flag. }
    FAppSrcLoaded: string;
    { Which project the unsaved-changes dialog is about to open. }
    FPendingSrcProject: string;

    { The live wizard: its steps, where we are, and the project whose board
      Finish will add tasks to. }
    FWizWin: TRetroWindow;
    FWizSteps: TUISteps;
    FWizIndex: Integer;
    FWizProject: string;
    FWizTitle: string;
    FWizPage: TLayout;
    FWizBack, FWizNext: TButton;

    (* ---- notifications ----

       Work that finishes while you are looking at something else is the
       whole reason this exists. An agent turn on a task takes minutes, deep
       research takes longer, and a process app can die twenty seconds after
       you start it -- and the tree quietly updating is no use to someone in
       another window.

       Only terminal outcomes: a job that landed, a report that is ready, an
       app that stopped on its own. Everything else the board reports is a
       step along the way, and a toast per step would train you to dismiss
       them without reading, which is worse than not having them.

       And only when the desktop is NOT the active window. If you are
       looking at it, the tree updating in front of you IS the notification;
       a toast on top of that is noise about something you just watched
       happen.

       Events arrive on a worker thread and TNotificationCenter is
       main-thread only, so these queue here and the event timer presents
       them -- the same shape the log tail already uses. *)
    FNotify: TNotificationCenter;
    FNotifyOn: Boolean;
    (* The screen tools (the gateway's ui_tree / ui_click / ui_type): this
       desktop offers its screen on connect, and this is its "agent clicks
       and typing" switch -- off (the default), each click or typing asks
       you first, through Needs you; on, it does not. Saved in desktop.ini
       and told to the gateway on every connect. *)
    FScreenAuto: Boolean;
    (* True while a screen tool's click or typing runs. The person's own
       answers -- a decision, a held tool call, a verdict on a task -- are
       refused while it is (SendNeedsAnswer): whichever window or dialog the
       click came through, an agent never gives them. *)
    FScreenActing: Boolean;
    (* Who is at the controls (PasClaw.Client.Screen): fed every screen
       request and every real mouse press and key (MouseDown / KeyDown
       below), so a turn the person interrupts stops clicking. *)
    FTakeover: TScreenTakeover;
    { The last numbering a numbered ui_tree gave out, for ui_click by number. }
    FScreenMarks: TScreenMarks;
    { Takes the ring or the numbers off the glass again. }
    FScreenMarkTimer: TTimer;
    FNotifyPending: TStringList;   { Title#1Body, oldest first }
    FNotifyLock: TCriticalSection;
    FNotifySeq: Integer;

    { Events arrive on a worker thread; the UI is touched only from the main
      one. The worker sets a flag, a timer drains it. }
    FEventThread: TThread;
    FEventDirty: Boolean;
    FEventTimer: TTimer;
    FLayoutDirty: Boolean;
    { Set the moment teardown begins. Notification and the timers consult it
      so nothing touches state that FormDestroy has already released. }
    FClosing: Boolean;
    { How many workers are currently inside the client. Interlocked, and the
      one thing FormDestroy waits on before freeing it. }
    FInFlight: Integer;
    { True while a board refresh is out. Main thread only, so a plain
      Boolean is enough. }
    FBoardBusy: Boolean;
    { An event arrived while one was out, so the answer in flight predates
      it. Refresh again when it lands rather than dropping the change. }
    FBoardAgain: Boolean;
    { The layout write in flight, and the one waiting behind it. Only the
      newest is worth sending, so this supersedes rather than queues. }
    FStateBusy: Boolean;
    FStatePending: Boolean;
    FStatePendingBody: string;
    FStatePendingDesk: Integer;
    { True once RestoreDesktopState has opened at least one window, so a
      first run can tell "nothing was saved" from "the user closed it all". }
    FRestoredAnything: Boolean;
    { True while RestoreDesktopState is opening windows, so restoring does
      not immediately save a half-built layout back over the real one. }
    FRestoring: Boolean;

    function FindStyleDir: string;
    procedure BuildDesktop;
    procedure BuildStylePicker;
    procedure RefreshWorkspaces;
    procedure RefreshProjects;
    { The painting halves of the two above, for callers that already have
      the data. }
    procedure ApplyWorkspaces;
    procedure ApplyProjects;
    procedure SwitchToWorkspace(const Name_: string);
    procedure RebuildTree;
    { What the tree should show, from FProjects and FBoard. }
    function TreeLines: TTreeLines;
    { RebuildTree's painting half. }
    procedure PaintTree(const Lines: TTreeLines);
    { Off the UI thread: everything the tree and the menu show under each of
      Rows. Tasks and jobs only WithTasks -- the Projects window is open. }
    function ReadBoardDetail(const Rows: TProjectRows;
      WithTasks: Boolean): TBoardDetails;
    { On it: the project list and what was read under it, kept together. }
    procedure TakeBoard(const Rows: TProjectRows;
      const Detail: TBoardDetails; WithTasks: Boolean);
    function BoardApp(const Project: string; out App: TAppRow): Boolean;

    procedure MenuClick(Sender: TObject);
    procedure NewProjectClick(Sender: TObject);
    procedure RefreshClick(Sender: TObject);
    { ---- the desktop pager ---- }
    procedure PaintPager;
    procedure DeskPagerClick(Sender: TObject);
    procedure SwitchToDesktop(N: Integer);
    { ---- the board: archive, a task's detail and its form, the suite ---- }
    procedure TreeArchiveClick(Sender: TObject);
    procedure ArchiveToggleClick(Sender: TObject);
    procedure OpenTaskDetail(const Project, TaskId: string);
    procedure LoadTaskDetail(const Key: string);
    procedure TaskDetailAction(Sender: TObject);
    procedure TaskJobDblClick(Sender: TObject);
    procedure TaskAcceptConfirmed(Sender: TObject);
    procedure OpenTaskForm(const Project, TaskId: string);
    procedure BuildTaskForm(const Project, TaskId: string; const Before: TTaskRow;
      const Agents: TAgentRows; const Tasks: TTaskRows; BoardOk: Boolean);
    procedure TaskFormSave(Sender: TObject);
    procedure InstallSuiteClick(Sender: TObject);
    procedure TreeDblClick(Sender: TObject);
    procedure IconOpen(Sender: TObject);
    procedure StyleChange(Sender: TObject);
    procedure SkinChange(Sender: TObject);
    procedure ApplyCurrentStyle;
    procedure FillSkinList;
    procedure BrowserActiveChanged(Sender: TObject);

    { Period-correct dialogs rather than InputQuery / MessageDlg: they are
      TRetroWindows, so they wear the current style like everything else --
      and the agent's own questions can use the same furniture (the plan's
      "speaks through dialog boxes" idea). Non-modal, so each carries what to
      do on OK. }
    function AskText(const ACaption, APrompt, ADefault: string;
      AOnAccept: TNotifyEvent): TRetroWindow;
    function Confirm(const ACaption, AMessage: string;
      AOnYes: TNotifyEvent): TRetroWindow;
    { A message with one OK. }
    function Inform(const ACaption, AMessage: string): TRetroWindow;
    { app-updated: reload the windows of apps that have been quiet a moment. }
    procedure ReloadUpdatedApps;
    procedure ReloadAppWindow(const Project: string);
    procedure AppReloadClick(Sender: TObject);
    { Needs you: read the queue off-thread, then count it and paint it. }
    procedure LoadNeedsYou;
    procedure UpdateNeedsButton;
    procedure OpenNeedsYou;
    procedure PaintNeedsYou;
    procedure NeedsClick(Sender: TObject);
    procedure NeedsTimerTick(Sender: TObject);
    procedure NeedsActionClick(Sender: TObject);
    procedure NeedsRejectAccepted(Sender: TObject);
    { ---- agents ---- }
    procedure OpenAgents;
    procedure LoadAgents;
    procedure PaintAgents(Paused: Boolean);
    function PickedAgent(out A: TAgentRow): Boolean;
    procedure AgentsSay(const Text_: string);
    procedure AgentNewClick(Sender: TObject);
    procedure AgentNewNameAccepted(Sender: TObject);
    procedure AgentNewRoleAccepted(Sender: TObject);
    procedure AgentNewParentAccepted(Sender: TObject);
    procedure AgentMessageClick(Sender: TObject);
    procedure AgentMessageAccepted(Sender: TObject);
    procedure AgentWakeClick(Sender: TObject);
    procedure AgentRetireClick(Sender: TObject);
    procedure AgentRetireConfirmed(Sender: TObject);
    procedure AgentPauseClick(Sender: TObject);
    procedure AgentSuperviseClick(Sender: TObject);
    procedure AgentsDblClick(Sender: TObject);
    procedure OpenAgentChat(const Name: string);
    procedure SendAgentChat(const Key, Text: string);
    procedure ShowAgentActivity(const Name, Line: string);
    { ---- the Software Factory ---- }
    procedure OpenFactory(const Team: string);
    procedure OpenFactoryLauncher;
    procedure LoadLauncher;
    procedure LaunchClick(Sender: TObject);
    procedure LaunchListDblClick(Sender: TObject);
    procedure LoadFactory(const Team: string);
    procedure FactorySendClick(Sender: TObject);
    procedure FactoryParkClick(Sender: TObject);
    procedure FactoryAppClick(Sender: TObject);
    procedure FactoryAnswerClick(Sender: TObject);
    procedure StartTeam(const Template, Goal, Project: string);
    { ---- the Agent Console, and opening from a link ---- }
    procedure OpenConsole;
    procedure OpenSetup;
    { Setup on its Voice step alone: where reading aloud and dictation are set. }
    procedure OpenVoiceSetup;
    procedure OfferSpeechModel(const Key, Name, Title: string; MB: Integer);
    procedure SpeechModelConfirmed(Sender: TObject);
    procedure SetupBrowserLoaded(ASender: TObject);
    procedure MaybeOpenSetup;
    { ---- where PasClaw is ---- }
    procedure ResolveGateway;
    procedure StartSession;
    procedure OpenConnect(const Why: string);
    procedure ConnectGo(Sender: TObject);
    procedure ConnectCancel(Sender: TObject);
    procedure SaveGatewayPrefs(const Url, Token: string);
    procedure OpenFromLink(const Project: string);
    procedure OpenLinkChatConfirmed(Sender: TObject);
    { ---- the PasClaw style ---- }
    function PasClawFiles(out StyleFile, SkinFile: string): Boolean;
    procedure UsePasClaw;
    procedure SelectStyleInList;
    procedure RememberStyle;
    procedure SendNeedsAnswer(const Kind, Id, Value, Reason: string);
    procedure DialogOK(Sender: TObject);
    procedure DialogCancel(Sender: TObject);
    procedure NewProjectAccepted(Sender: TObject);
    procedure OpenAppConfirmed(Sender: TObject);
    procedure LibraryClick(Sender: TObject);

    procedure OpenChat(const Project: string);
    procedure OpenApp(const Project: string);
    { The window, from a manifest already read. Shared by the ordinary path
      and the one that had to ask about declared permissions first. }
    procedure BuildAppWindow(const Project: string; const App: TAppRow);
    procedure OpenJobLog(const Project, TaskId, JobId: string);
    procedure OpenLibrary;
    { Fetch both lists off-thread, then hand them to PaintLibrary. }
    procedure FillLibrary;
    { The painting half, from rows already fetched. }
    procedure PaintLibrary(const Pages: TPageRows; const SessIn: TSessionRows);
    procedure LibraryRefreshClick(Sender: TObject);
    procedure LibraryDblClick(Sender: TObject);
    procedure OpenSessionChat(const SessionId: string);

    { ---- the Menu ---- }
    (* Built fresh on every open rather than once at startup: half of it is
       the live project list, with each project's apps under it, and a menu
       that showed yesterday's projects would be worse than no menu. *)
    procedure BuildMenu;
    procedure MenuPick(Sender: TObject);
    procedure CloseMenu;
    procedure OpenTree;
    { The same window, opened ON a project: its node selected and expanded,
      so "Tasks" in the menu lands on the task list rather than on a tree
      the user then has to find their project in. }
    procedure OpenTreeAt(const Project: string);
    { ---- the Projects window's actions ----
      The tree already showed project -> task -> job. What it had no way to
      do was ACT on any of it: no way to add a task, none to start one, none
      to see the app that hangs off the same project. These are that. }
    function SelectedRef(out Ref: TNodeRef): Boolean;
    procedure OpenSelected;
    procedure TreeOpenClick(Sender: TObject);
    procedure TreeNewTaskClick(Sender: TObject);
    procedure TreeRunTaskClick(Sender: TObject);
    procedure TreeRunTaskAccepted(Sender: TObject);
    procedure TreeStatusClick(Sender: TObject);
    procedure TreeRenameClick(Sender: TObject);
    procedure TreeRenameAccepted(Sender: TObject);
    procedure TreeDeleteClick(Sender: TObject);
    procedure TreeDeleteConfirmed(Sender: TObject);
    procedure TreeOpenAppSourceClick(Sender: TObject);
    procedure OpenAppSource(const Project: string);
    { The editor window, from a manifest and body already read. }
    procedure BuildAppSourceWindow(const Project: string; const App: TAppRow;
      const Body: string);
    function AppSourceDirty: Boolean;
    procedure AppSourceDiscarded(Sender: TObject);
    procedure AppSourceSaveClick(Sender: TObject);
    procedure OpenPlainChat;
    procedure PickWorkspaceClick(Sender: TObject);
    procedure NewWorkspaceClick(Sender: TObject);
    procedure NewWorkspaceAccepted(Sender: TObject);
    procedure PickWorkspaceAccepted(Sender: TObject);
    procedure OpenDisplayProperties;

    { ---- Log ---- }
    procedure OpenLog;
    procedure LogLine(const Level, Text_: string; var Stop: Boolean);
    procedure ClientTrace(const Origin, Method, Path: string;
      Status, Millis: Integer; const Note: string);
    procedure QueueLogEntry(const Kind, Origin, Text_: string);
    procedure DrainLogLines;
    procedure StopLogWatch;
    (* Stop the desktop event watcher.

       Terminate alone does not do it, and this is why closing the app was
       nearly impossible. The thread spends its life inside WatchEvents,
       blocked on a read with no timeout; Terminated is only consulted
       between reconnects, and the callback's Stop flag is only consulted
       when a real event arrives. A keepalive does not count -- it is a
       comment line and gets dropped before the callback sees it.

       So on an idle board, which is most of the time, joining this thread
       waits for something to happen on the gateway. Measured at 45 seconds
       and still going, against a gateway that was perfectly healthy. *)
    procedure StopEventWatch;

    { ---- hex viewer ---- }
    procedure OpenHex(const Path: string);
    procedure HexRender;
    { The painting half, from a window of bytes already fetched. }
    procedure HexPaint(const Data: TBytes; Total, Offset: Int64);
    procedure HexPrevClick(Sender: TObject);
    procedure HexNextClick(Sender: TObject);

    { ---- File Manager ---- }
    procedure OpenFiles;
    procedure FilesShow(const Path: string);
    { The painting half, from FFilesDir as it already stands. }
    procedure PaintFiles;
    procedure FilesOpenSel(Sender: TObject);
    procedure FilesUpClick(Sender: TObject);
    procedure FilesHomeClick(Sender: TObject);
    procedure FilesPathKey(Sender: TObject; var Key: Word;
      var KeyChar: WideChar; Shift: TShiftState);
    procedure OpenFileView(const Path, Name: string);

    { ---- Browser ---- }
    procedure OpenBrowser(const PageId: string);
    procedure BrowserNewTabClick(Sender: TObject);
    procedure ShowBlankTab;
    procedure BrowserTabChange(Sender: TObject);
    function NewBrowserTab(const Caption: string): Integer;
    procedure BrowserSearchClick(Sender: TObject);
    procedure BrowserDeepClick(Sender: TObject);
    procedure StartResearch(const Query, RevisePageId: string);
    procedure BrowserPromoteClick(Sender: TObject);
    procedure RunPageQuery(Kind: TPageKindSel);
    procedure ShowPage(const PageId: string);
    procedure ShowPageInTab(const PageId: string; TabIndex: Integer);
    procedure ShowFileInBrowser(const Path, Name: string);
    { Record which file the active tab holds -- including when reading it
      failed, so the tab can be tried again. }
    procedure SetFileTab(const Path, Name: string);
    { True when the tab in front is still the one that asked for this file. }
    function TabHoldsFile(const Path: string): Boolean;
    function TabIsEmpty(Index: Integer): Boolean;
    procedure ShowProgress(const Caption, Text_: string);
    procedure CloseProgress;

    { ---- process apps ---- }
    procedure OpenRun(const Project: string);
    { The window, once the manifest has said it should exist. }
    procedure BuildRunWindow(const Project: string);
    procedure RunStartClick(Sender: TObject);
    procedure RunStopClick(Sender: TObject);
    procedure RunConfirmed(Sender: TObject);
    procedure RunTimerTick(Sender: TObject);
    procedure RefreshRun(const Project: string);

    { ---- artifact versions ---- }
    { Keep Body as Project's newest version. UI thread; the caller reads
      the body (AppEntry) off it. }
    procedure CaptureVersion(const Project, Body: string);
    procedure AddArtifactCard(const Project: string; const App: TAppRow;
      const Body: string);
    { The end of a turn, once the worker has asked whether it left an app. }
    procedure ShowTurnApp(const Project: string; Got: Boolean;
      const App: TAppRow; const Body: string);
    procedure ViewVersionClick(Sender: TObject);
    procedure RestoreVersionClick(Sender: TObject);
    procedure RestoreConfirmed(Sender: TObject);

    { ---- desktop state ---- }
    procedure SaveDesktopState;
    procedure SaveDesktopStateNow;
    { Sync only at teardown, where the client is about to be freed and there
      is no "later" to send it in. Everywhere else the PUT goes off-thread:
      this fires from the event timer whenever the layout is dirty. }
    procedure SaveDesktopStateTo(Desk: Integer; Sync: Boolean = False);
    { The layout as a document, without sending it. Walking the windows is
      UI-thread work; a caller that needs the send ORDERED against something
      else captures here and sends it itself. }
    function CaptureDesktopState: string;
    procedure SendDesktopState(Desk: Integer; const Body: string);
    procedure RestoreDesktopState;
    { The painting half: reopens the windows a layout document names. Split
      out so a caller that already fetched the document -- a workspace
      switch, which fetches everything in one trip -- can hand it straight
      over instead of asking the gateway a second time. }
    procedure RestoreDesktopStateFrom(const State: string);
    procedure CloseAllWindows;
    { Mark the layout changed; the event timer flushes it. Saving inline on
      every open and close would put a blocking PUT in the middle of opening
      a window. }
    procedure MarkLayoutDirty;
    { Windows moved or resized since the last look: the layout and the
      app windows' own places. On the event timer. }
    procedure WatchWindowPlaces;
    procedure RememberAppPlace(const Project: string; W: TRetroWindow);
    procedure RememberAppPlaces;
    procedure AppWindowClosing(Sender: TObject);
    procedure PlaceAppWindow(const Project: string; W: TRetroWindow);
    function DesktopArea: TDeskBox;

    procedure FilesClick(Sender: TObject);
    procedure BrowserClick(Sender: TObject);
    procedure SendChat(Sender: TObject);
    { The session a chat key's turns go to, and its title for the Library. }
    function ChatSessionFor(const Key: string; out Title: string): string;
    { The stored conversation into a window that has just opened. }
    procedure LoadChatHistory(const Key: string; Force: Boolean = False);
    { Send, or -- while a turn runs -- Steer (text in the box) or Stop. }
    procedure UpdateChatButton(const Key: string);
    { Send to background: the subagent the chat's turn waits on goes on
      without it (POST /v1/background/detach). }
    procedure ChatBgClick(Sender: TObject);
    { What the gateway says chat Session's turn waits on (FBgWait). }
    function BgWaitingFor(const Session: string; out IsCommand: Boolean): Boolean;
    procedure BgWaitForget(const Session: string);
    (* Read what every chat's turn waits on from the job list: on each
       connection of the event feed. Main thread; the request is not. *)
    procedure BgWaitResync;
    { Speak / Stop: see FChatSpeakBtns. }
    procedure ChatSpeakClick(Sender: TObject);
    procedure SpeechPlay(const Key: string; Audio: TMemoryStream; const Mime: string);
    procedure SpeechStop;
    procedure SpeechTick(Sender: TObject);
    procedure SpeechBtnText(const Key, Text_: string);
    { Mic / Stop: see FChatMicBtns. }
    procedure ChatMicClick(Sender: TObject);
    procedure DictStart(const Key: string);
    procedure DictStop(Transcribe: Boolean);
    procedure DictBtnText(const Key, Text_: string);
  private
    (* ---- Voice, Reply audio and This computer: Studio's, in this shell ----

       The logic is shared with Studio and tested without a UI
       (PasClaw.Client.Voice, PasClaw.Client.Computer); this form draws it
       in the Desktop's own controls. One voice conversation at a time
       across the desktop, in the chat it was started in (FVoiceKey), as
       one dictation and one reading are. Reply audio is one setting for
       every chat: Off, Tones, Droid or Read aloud (desktop.ini [voice]
       reply_audio). FSoundsEpoch moves whenever a sound on its way is no
       longer wanted; FSoundsSeq names the newest one asked for. *)
    FChatVoiceRows: TDictionary<string, TChatVoiceRow>;
    FVoice: TVoiceTalk;
    FVoiceKey: string;
    FVoiceTimer: TTimer;
    FSpeechVoice: Boolean;       { the reading is the conversation's own }
    FReplyAudio: string;
    FLocalSpeak: Boolean;        { read aloud with this computer's own voice }
    FSoundsEpoch, FSoundsSeq: Integer;
    FSoundsPlayer: TMediaPlayer;
    FSoundsFile: string;
    FSndLoaded: Boolean;         { the gateway's "sounds" setting, as last read }
    FSndAt: TDateTime;
    FSndVolume: Integer;
    FSndOnReply, FSndOnAsk, FSndOnFailed: Boolean;
    FSndOlder: Boolean;          { this gateway knows Droid by its older name }
    FAudioWin: TRetroWindow;     { the Reply audio chooser }
    FAudioRows: array[0..3] of TButton;
    FAudioNote: TLabel;
    (* This computer, offered to the agent's screen_* tools as Studio offers
       its own (desktop.ini [computer] use / control / control_confirmed).
       FComputer is nil where it cannot be (not Windows). *)
    FComputer: TClientComputer;
    { Esc twice in the desktop (DeskEscTwice): the last press, and whether
      the key is still down -- a held key repeats, and is one press. }
    FEscTick: Cardinal;
    FEscHeld: Boolean;
    FCuUse, FCuControl, FCuConfirmed: Boolean;
    FCuState: string;
    FCuWin: TRetroWindow;        { the This computer panel }
    FCuRows: array[0..2] of TButton;
    FCuNote: TLabel;
    (* the panel's three switches for what the person sees and does
       (config.json computer_use.pointer / takeover / corner_stop, read
       from the gateway; PasClaw.Client.OverlaySettings) *)
    FCuOpts: array[0..CUOverlayKeyCount - 1] of TButton;
    FCuOptVal: TCUOverlayValues;
    FCuOptKnown: Boolean;
    procedure CuOptClick(Sender: TObject);
    procedure CuOptLoad;
    function ChatHasVoiceRow(const Key: string): Boolean;
    procedure BuildVoiceRow(W: TRetroWindow; Bar: TLayout; const Key: string);
    procedure VoiceRowResized(Sender: TObject);
    procedure PaintVoiceRow(const Key: string);
    procedure PaintVoiceRows;
    procedure VoiceBtnClick(Sender: TObject);
    procedure VoiceStart(const Key: string);
    procedure VoiceEnd;
    procedure VoiceTick(Sender: TObject);
    procedure VoiceHeard(const Wav: TBytes);
    procedure VoiceSay(const Key, Said: string);
    { Read Say aloud in chat Key: Speak, Read aloud, or a conversation. }
    procedure SpeechSay(const Key, Say: string; ForVoice: Boolean);
    { A turn ended: the conversation reads it, or the reply sound and
      Read aloud do. }
    procedure ChatTurnAudio(const Key, Reply, Err: string; Aborted: Boolean);
    procedure SoundsTurnDone(const Text: string; Failed, Aborted: Boolean);
    procedure SoundsCancel;
    procedure ReplyAudioSet(const Mode: string);
    procedure ReplyAudioBtnClick(Sender: TObject);
    procedure OpenReplyAudio;
    procedure ReplyAudioPickClick(Sender: TObject);
    procedure PaintReplyAudio;
    procedure ToggleLocalSpeak;
    function CuWord: string;
    function CuHint: string;
    procedure CuBtnClick(Sender: TObject);
    procedure OpenThisComputer;
    procedure CuPickClick(Sender: TObject);
    procedure CuSet(Use, Control: Boolean);
    procedure CuApplySet(Use, Control: Boolean);
    procedure CuConfirmYes(Sender: TObject);
    procedure CuPaint;
    procedure ApplyComputer;
    procedure ComputerStopped(const Conv: string);
    { A chat with subagents it sent away: when they are done and it is open
      and idle, it carries on with their results. }
    procedure BgAwayCheck(const Key: string);
    { A turn of Text in a chat window that is already open. Mode is the
      turn's mode for the gateway ('plan', 'build'); '' for its default. }
    procedure RunChatTurn(const Project, Text: string; const Mode: string = '');
    { ---- the shell, and desktop commands ---- }
    procedure OpenShell;
    procedure ShellClick(Sender: TObject);
    function ShellPrompt: string;
    { What a desktop action did, said where the person will see it. }
    procedure ShellSay(const Text_: string);
    { The keyed windows, as the web desktop names them: key=window. }
    procedure ListWindowKeys(L: TStringList);
    function WindowByKey(const Key: string): TRetroWindow;
    procedure RunDesktopCommand(const Raw: string);
    function RunDesktopAction(const A: TDesktopAction; Mine: Boolean): string;
    { ---- the shell's intent picker ---- }
    procedure BuildShellPicker(W: TRetroWindow; Bar: TLayout);
    procedure LoadShellPicker(const SelectTeam: string);
    procedure FillShellTeams(const Rows: TTeamStatusRows; const Select: string);
    function ShellKindId: string;
    procedure PaintShellWhere;
    procedure ShellKindChange(Sender: TObject);
    procedure RunShellIntent(const Text: string);
    function TryLocalCommand(const Text: string): Boolean;
    procedure StartShellTeam(const Goal: string);
    procedure TellShellTeam(const Team, Text: string);
    { The Browser answers Q, or researches it. }
    procedure AskInBrowser(const Q: string; Research: Boolean);
    (* A NEW project from a sentence, set planning or building: the web
       desktop's createAppFrom. Title '' derives one from Text. *)
    procedure CreateAppFrom(const Title, Text: string; Plan: Boolean);
    procedure MakeAppProject(const Title, Slug_, Text: string; Plan: Boolean);
    procedure SiblingChoiceClick(Sender: TObject);
    function ApplyThemeId(const Id: string): Boolean;
    procedure ChatInputChanged(Sender: TObject);
    procedure ChatInputKeyDown(Sender: TObject; var Key: Word;
      var KeyChar: WideChar; Shift: TShiftState);
    function ChatSuggestFor(const Key: string): TComposerSuggest;
    procedure ChatSuggestFetch(const Key: string);
    procedure ChatSuggestHide(const Key: string; Ignored: Boolean);
    procedure ChatSuggestPaint(const Key: string);
    procedure ChatSuggestFeedback(const Session: string; Accepted: Boolean);
    { ---- attachments: Attach, a file dropped on the window, the chips ---- }
    procedure ChatAttachClick(Sender: TObject);
    procedure ChatDragOver(Sender: TObject; const Data: TDragObject;
      const Point: TPointF; var Operation: TDragOperation);
    procedure ChatDragDrop(Sender: TObject; const Data: TDragObject;
      const Point: TPointF);
    procedure AddChatFiles(const Key: string; const Files: array of string);
    procedure StartChatUpload(Item: TChatAttachItem);
    { The chat's chips, redrawn from its list, and Send to match. }
    procedure PaintChatTray(const Key: string);
    procedure ChatChipRemoveClick(Sender: TObject);
    function ChatAttList(const Key: string; Make: Boolean = False): TList<TChatAttachItem>;
    function ChatAttCount(const Key: string): Integer;
    { A file still reading or uploading / one that failed: Send waits. }
    function ChatAttachBusy(const Key: string): Boolean;
    function ChatAttachFailed(const Key: string): Boolean;
    { The message to send -- the files' blocks, then Typed -- and the tray
      emptied. Typed alone when there are none. }
    function TakeChatAttachments(const Key, Typed: string): string;
    procedure DropChatAttachment(Item: TChatAttachItem);
    procedure DropChatAttachments(const Key: string);
    { A chip: the type badge, the name, a line under it. }
    function AttachChip(AOwner: TComponent; AParent: TFmxObject;
      const Name, Sub, Kind: string; IsError: Boolean): TRectangle;
    { A sent turn's files, as cards in the transcript; View shows a text
      file's contents in a window of its own. }
    procedure AddAttachCards(Flow: TVertScrollBox; const Atts: TAttachments);
    procedure AttachViewClick(Sender: TObject);
    { A turn's stream, painted into its window (main thread, queued). }
    procedure StreamChunk(const Key, Chunk: string);
    procedure StreamTool(const Key, Kind, Name, Detail: string; IsErr: Boolean);
    { The rest of a turn, once its reply is in. }
    procedure FinishChatTurn(const Key, Reply, Err: string);
    { ---- a turn's status row ---- }
    { Whether Key's window has a turn in flight, since when, what it is
      doing in words, and its checklist ('' for none). }
    function ChatBusy(const Key: string; out Started: TDateTime;
      out What, Checklist: string): Boolean;
    { One window's row, shown or hidden to match; True while it is live. }
    function PaintChatStatus(const Key: string): Boolean;
    { Every row, and the clock on only while one of them is live. }
    procedure PaintChatStatuses;
    procedure ChatClockTick(Sender: TObject);
    { ---- transcript rendering ---- }
    function StyleColor(const Role, Fallback: string): string;
    procedure AppendTurn(const Project, Role, Text_: string);
    procedure RenderTranscript(const Project: string);
    { One turn as controls, and the two blocks that are not labels. }
    procedure AddTurnControls(Flow: TVertScrollBox; const Role, Text_: string);
    procedure AddCodeBlock(Flow: TVertScrollBox; const Code: string);
    procedure AddRule(Flow: TVertScrollBox);
    { Generated HTML into a browser, through a temp file and .URL. See the
      implementation for why not LoadFromStrings. }
    function ShowHtml(B: TWebBrowser; const Key, Html: string): Boolean;
    function SafeFileKey(const Key: string): string;
    procedure DiscardHtmlFiles;
    procedure ShowStreaming(const Project: string; Streaming: Boolean);

    { Live board updates. The client subscribes to /v1/desktop/events on its
      own thread and refreshes when something it displays changes, so the
      tree moves while the agent works instead of waiting for a click. }
    procedure StartEventWatch;
    procedure OnDesktopEvent(const Ev: TDesktopEvent; var Stop: Boolean);
    procedure ApplyPendingEvents;
    procedure EventTimerTick(Sender: TObject);
    { Assert that the active window's browser is live, rather than trusting
      the activation events to have left it that way. }
    procedure EnsureLiveBrowsers;

    { ---- notifications ---- }
    (* Where the switch lives.

       NOT in the desktop layout, which is shared: both clients read and
       write one state document per workspace, and the web client's writer
       replaces it wholesale with the four fields it knows about -- so a
       `notify` field parked in there survives exactly until someone opens
       /desktop, and a user who turned notifications off finds them back on.

       It does not belong there anyway. A layout is about a workspace and is
       meant to follow you between clients; whether THIS machine's
       notification centre gets used is about this machine. A local file is
       the honest home for it, and the right one for the next per-machine
       preference too. *)
    function PrefsPath: string;
    procedure LoadPrefs;
    procedure SavePrefs;
    { Decide whether this event is worth telling someone about, and queue it
      if so. Called on the EVENT thread: pure string work, no controls. }
    procedure NoteEvent(const Ev: TDesktopEvent);
    { Queue one. Safe from any thread. }
    procedure QueueNotification(const Title, Body: string);
    { Present whatever is queued. Main thread only. }
    procedure DrainNotifications;
    procedure ToggleNotifications;
    { The screen tools. A screen_request queued by the event thread lands
      in HandleScreenRequest, on the main thread. }
    procedure HandleScreenRequest(const Raw: string);
    procedure ScreenWalk(out Nodes: TScreenNodes; out Targets: TScreenTargets);
    function ScreenClick(const R: TScreenRequest; const N: TScreenNode;
      const T: TScreenTarget; out Done, Err: string): Boolean;
    function ScreenType(const R: TScreenRequest; const N: TScreenNode;
      const T: TScreenTarget; out Done, Err: string): Boolean;
    procedure ScreenReply(const Id: string; Ok: Boolean; const Text: string);
    function ScreenForbidden(const T: TScreenTarget): string;
    { What the screen tools draw for the person: a ring round one control
      (Caption = ''), or a numbered badge on its corner. }
    procedure ScreenDrawMark(const N: TScreenNode; const Caption: string);
    procedure ScreenDrawNumbers(const Nodes: TScreenNodes; const Filter: string);
    procedure ScreenClearMarks(Sender: TObject);
    procedure ScreenMarksFor(Ms: Integer);
    procedure SendScreenAuto;
    procedure ToggleScreenAuto;

    { Period-native output, same convention as the web client -- the parsing
      is shared (PasClaw.Client.Api.ParseUIBlocks), only the rendering is
      FireMonkey. }
    procedure RenderUIBlocks(const Project: string; const Blocks: TUIBlocks);
    procedure ShowWizard(const Project: string; const Block: TUIBlock);
    procedure ShowAsk(const Project: string; const Block: TUIBlock);
    procedure WizardBack(Sender: TObject);
    procedure WizardNext(Sender: TObject);
    procedure AskButtonClick(Sender: TObject);
    procedure PaintWizard;

    { ---- off-thread work ----
      See the comment on the implementation. Work runs on its own thread,
      Done on the UI thread afterwards; FInFlight is what teardown waits on
      so the client is never freed out from under a call. }
    procedure Async(const Context: string; const Work, Done: TProc);
    procedure WaitForAsync(TimeoutMs: Integer);
    { True while the window is still open. Every completion that paints into
      a window it did not create asks this first -- see the implementation
      for why reading a field of the control is not an acceptable substitute. }
    function WindowAlive(W: TRetroWindow): Boolean;

    procedure Say(const Msg: string);
    function TrackWindow(AWindow: TRetroWindow): TRetroWindow;
    { Register a browser and its snapshot, and arrange to be told when the
      browser dies -- FBrowsers holds it without owning it. }
    procedure TrackBrowser(ABrowser: TWebBrowser; ASnap: TImage);
    function ProjectByName(const Name: string; out Row: TProjectRow): Boolean;
  private
    { ---- the global hotkey and the tray icon (PasClaw.Client.Summon) ----
      A chord pressed in any app opens a one-line Ask bar; what is typed
      there goes where the Ask PasClaw window's Send sends it. The tray
      icon's menu: Show, Ask, Stop, Start at login, Quit. Saved in
      desktop.ini [summon]. }
    FSummon: TSummon;
    FSummonChord: string;      { hotkey=, 'off' for none }
    FKeepInTray: Boolean;      { keep_in_tray=: closing hides to the tray }
    FSummonQuit: Boolean;      { Quit from the tray menu: close for real }
    FSummonNote: string;       { what could not be had, said once at start }
    FSummonNoteTimer: TTimer;
    procedure StartSummon;
    procedure SummonNoteTick(Sender: TObject);
    procedure ApplySummonHotkey;
    procedure SummonAsk(const Text: string);
    procedure SummonMenu(Item: TSummonMenuItem);
    function SummonRunning: Boolean;
    procedure SummonShowWindow;
    procedure SummonStop;
    procedure SummonCloseQuery(Sender: TObject; var CanClose: Boolean);
    procedure SummonHotkeyClick;
    procedure SummonHotkeyAccepted(Sender: TObject);
    procedure ToggleKeepInTray;
  protected
    procedure Notification(AComponent: TComponent;
      Operation: TOperation); override;
  public
    (* The person's own input, for the takeover pause. Every real mouse
       press and key on this form comes through these two; what the screen
       tools do never does -- they call the control's Click and KeyDown
       directly -- which is how the two are told apart. *)
    procedure MouseDown(Button: TMouseButton; Shift: TShiftState;
      X, Y: Single); override;
    procedure EscEscStop;
    procedure StopChatRun(const Key: string);
    procedure KeyUp(var Key: Word; var KeyChar: System.WideChar;
      Shift: TShiftState); override;
    procedure KeyDown(var Key: Word; var KeyChar: System.WideChar;
      Shift: TShiftState); override;
  end;

var
  FormMain: TFormMain;

implementation

uses
  {$IFDEF MSWINDOWS}
  FMX.Platform.Win,   { FormToHWND: the hotkey's bar brings this window forward }
  {$ENDIF}
  PasClaw.Utils,  { ShellSingleQuote -- the system browser on macOS / Linux }
  PasClaw.JSON;   { a todo_write call's checklist, out of its arguments }

{$R *.fmx}

type
  (* FMX.Objects declares a TPath too -- the vector shape control -- and it
     comes after System.IOUtils in this unit's uses clause, so a bare TPath
     resolves to the shape, and Combine on it is "undeclared identifier".
     Alias the one we mean rather than depending on uses-clause order, which
     is the kind of thing a later edit silently breaks. *)
  TIOPath = System.IOUtils.TPath;

  (* Cast targets for the screen tools, which reach a few protected
     members the way a click does: Click / DblClick / KeyDown on a control,
     the style a styled control carries as a child (ResourceLink -- not one
     of its own controls), a scroll box's content layer, and a list item's
     list. The standard Delphi access idiom; nothing here touches FMX. *)
  TScreenControlAccess = class(TControl);
  TScreenStyledAccess = class(TStyledControl);
  TScreenScrollAccess = class(TCustomScrollBox);
  TScreenListItemAccess = class(TListBoxItem);

  { Raised by what only the person may do, when a screen tool's click
    reached it. HandleScreenRequest answers the agent with its message. }
  EScreenPersonOnly = class(Exception);

  { A new app waiting on "you already have projects like this": owned by
    that dialog, so it goes when the dialog does, answered or not. }
  TPendingApp = class(TComponent)
  public
    Title, Slug, Text, Keep: string;
    Plan: Boolean;
  end;

  TShellKind = record
    Id, Caption, Where: string;
  end;

  { A task's detail window: owned by it, so it goes when the window does. }
  TTaskView = class(TComponent)
  public
    Project, TaskId: string;
    Row: TTaskRow;
    Head: TLabel;
    Body: TMemo;
    Jobs: TListBox;
    BEdit, BRun, BAccept, BReject: TButton;
  end;

  { A task's form, new or editing: the task as it was, and the controls. }
  TTaskFormView = class(TComponent)
  public
    Project, TaskId: string;
    Before: TTaskRow;
    TitleEdit: TEdit;
    Notes, Checks: TMemo;
    Owner: TComboBox;
    Waits: TListBox;
    Status: TLabel;
    Save: TButton;
    { index-aligned with Owner's items (0 is "nobody") and Waits' }
    OwnerIds, WaitIds: TClientStrings;
  end;

  (* A chat window's status row: three dots that pulse, then what the turn
     is doing and for how long, in one label. Hidden until a turn starts;
     PaintChatStatus shows it, words it, pulses it and hides it again.

     The dots are drawn shapes rather than a glyph, so they pulse the same
     under every style -- a retro bitmap font may have no bullet worth the
     name.

     They are NOT driven by TFloatAnimation, though that is the obvious tool,
     and the reason is measured rather than taste. Under Wine, three looping
     float animations kept the main thread so busy that no TTimer in the app
     fired for as long as they ran: this row's clock stood still, and so did
     the 30-second Needs-you poll -- every tick between the turn's start and
     its end went missing, and the next one came only after the dots
     stopped. The event timer is a TTimer too, and it is what puts a held
     tool call's question in front of you, during exactly the turns this row
     is for. So the form's one chat clock steps the dots as well, ten times a
     second, by setting their opacity from the time (ChatPulse): a handful
     of small repaints a second, and the clock that does it is an ordinary
     timer that takes its turn with the others. *)
  TChatTasksBox = class;
  TChatStatusRow = class(TLayout)
  public
    Words: TLabel;
    Dots: array[0..2] of TCircle;
    { The turn's checklist: a sibling just above this row, in the same
      window, shown and hidden with it (PaintChatStatus). }
    Tasks: TChatTasksBox;
    { The composer this row sits on, for placing it there as it shows. }
    Composer: TControl;
    { The theme's text colour, read when the row last appeared. }
    Ink: TAlphaColor;
    constructor Create(AOwner: TComponent); override;
  end;

  (* The turn's task list, pinned above the status row for as long as the
     turn runs and the list is not done -- the web UI's run-tasks, and the
     way Claude Code shows its todos. The agent keeps it with todo_write,
     and every call is the whole list, so the newest call is the list.

     Rebuilt only when the checklist's text (or the ink) changes: the clock
     repaints the status row ten times a second, and the list has no reason
     to be torn down and made again on each of those. *)
  TChatTasksBox = class(TRectangle)
  public
    { What the labels were built from, and whether it had an item left. }
    Shown: string;
    Ink: TAlphaColor;
    HasOpen: Boolean;
    constructor Create(AOwner: TComponent); override;
    function Rebuild(const Checklist: string; AInk: TAlphaColor): Boolean;
  end;

  TChecklistItem = record
    Done: Boolean;
    Text: string;
  end;

const
  (* Send to background's glyph: GLYPH_BGSEND, the web UI's i-bg-send as a
     filled outline in a 0..1 box. Generated (scripts/gen-studio-icons.py)
     into the file Studio draws from, so the three clients show one shape. *)
  {$I ..\studio\PasclawGlyphs.inc}
  BgSendHint = 'Send to background ' + #$2014 + ' the chat carries on and ' +
               'the result comes back when it is done';
  { desktop.ini: where each app's window was left, project=x,y,w,h }
  AppPlacesSection = 'app_windows';
  { the least a restored window is given: enough to see and to grab }
  WinMinW = 120;
  WinMinH = 60;
  { The web UI's RUN_TASKS_SHOWN: a longer list shows the stretch around
    the item being worked on, and says how many more there are. }
  ChatTasksShown = 8;
  ChatTaskLineHeight = 16;
  { The composer, and the strip of attachment chips that tops it when a
    file is waiting to be sent. }
  ChatComposerHeight = 64;
  { a 42-pixel chip and the strip's scroll bar under it }
  ChatTrayHeight = 60;

(* todo_write's markdown as items: "- [ ] step" and "- [x] done step" lines,
   "*" as good as "-", any other line ignored -- the web UI's pattern,
   ^\s*[-*]\s*\[([ xX])\]\s*(.+?)\s*$, by hand. *)
function ChecklistItems(const Markdown: string): TArray<TChecklistItem>;
var
  Lines: TStringList;
  I, N: Integer;
  S: string;
begin
  SetLength(Result, 0);
  Lines := TStringList.Create;
  try
    Lines.Text := Markdown;
    for I := 0 to Lines.Count - 1 do
    begin
      S := TrimLeft(Lines[I]);
      if (S = '') or ((S[1] <> '-') and (S[1] <> '*')) then Continue;
      S := TrimLeft(Copy(S, 2, MaxInt));
      if (Length(S) < 3) or (S[1] <> '[') or (S[3] <> ']') or
         not CharInSet(S[2], [' ', 'x', 'X']) then Continue;
      N := Length(Result);
      SetLength(Result, N + 1);
      Result[N].Done := S[2] <> ' ';
      Result[N].Text := Trim(Copy(S, 4, MaxInt));
      if Result[N].Text = '' then SetLength(Result, N);
    end;
  finally
    Lines.Free;
  end;
end;

(* One dot's opacity at a moment of the turn: the web UI's typingPulse --
   0.25, up to full at 40% of a 1.2 s cycle, back down by 80%, resting
   there to the end -- with each dot 0.15 s behind the one before, so the
   three ripple instead of blinking together. Eased in and out, as the
   web's keyframes are. *)
function ChatPulse(ElapsedMs: Int64; Dot: Integer): Single;
var
  T: Int64;
  P, X: Double;
begin
  T := ElapsedMs - Dot * 150;
  if T < 0 then Exit(0.25);
  P := (T mod 1200) / 1200;
  if P < 0.4 then
    X := P / 0.4
  else if P < 0.8 then
    X := 1 - (P - 0.4) / 0.4
  else
    X := 0;
  Result := 0.25 + 0.75 * (1 - Cos(Pi * X)) / 2;
end;

constructor TChatStatusRow.Create(AOwner: TComponent);
var
  I: Integer;
begin
  inherited Create(AOwner);
  Align := TAlignLayout.MostBottom;   { see OpenChat }
  Height := 22;
  Padding.Rect := TRectF.Create(10, 0, 8, 0);
  HitTest := False;
  { Machinery, not conversation: muted the way the transcript's tool lines
    are, so it reads as a note beside the reply rather than part of it. }
  Opacity := 0.65;
  Visible := False;
  for I := 0 to High(Dots) do
  begin
    Dots[I] := TCircle.Create(Self);
    Dots[I].Parent := Self;
    Dots[I].Align := TAlignLayout.Left;
    Dots[I].Width := 6;
    { 22 high less 8 above and below: a 6 by 6 dot on the text's middle }
    Dots[I].Margins.Rect := TRectF.Create(0, 8, 4, 8);
    Dots[I].Stroke.Kind := TBrushKind.None;
    Dots[I].HitTest := False;
    Dots[I].Opacity := 0.25;
  end;
  Words := TLabel.Create(Self);
  Words.Parent := Self;
  Words.Align := TAlignLayout.Client;
  Words.Margins.Left := 4;
  Words.HitTest := False;
  { The colour is the theme's text colour, set when the row appears (see
    PaintChatStatus) so it and the dots are one ink; the face stays the
    style's. }
  Words.StyledSettings := Words.StyledSettings -
    [TStyledSetting.FontColor, TStyledSetting.Size];
  Words.TextSettings.Font.Size := 11;
  Words.TextSettings.WordWrap := False;
  Words.TextSettings.Trimming := TTextTrimming.Character;
end;

constructor TChatTasksBox.Create(AOwner: TComponent);
begin
  inherited Create(AOwner);
  Align := TAlignLayout.MostBottom;   { see OpenChat }
  Height := ChatTaskLineHeight + 8;
  { a card, as on the web: an outline in the ink, faint, and no fill, so
    the window's own face shows through under every style }
  Fill.Kind := TBrushKind.None;
  Stroke.Thickness := 1;
  XRadius := 4;
  YRadius := 4;
  Margins.Rect := TRectF.Create(8, 4, 8, 2);
  Padding.Rect := TRectF.Create(10, 4, 8, 4);
  HitTest := False;
  Visible := False;
end;

function TChatTasksBox.Rebuild(const Checklist: string;
  AInk: TAlphaColor): Boolean;
var
  Items: TArray<TChecklistItem>;
  I, Done, Cur, From, N, Count: Integer;
  NewH: Single;

  procedure Line(const S: string; Strong: Boolean; Alpha: Single);
  var
    L: TLabel;
  begin
    L := TLabel.Create(Self);
    L.Parent := Self;
    L.Align := TAlignLayout.Top;
    L.Height := ChatTaskLineHeight;
    L.HitTest := False;
    L.StyledSettings := L.StyledSettings -
      [TStyledSetting.FontColor, TStyledSetting.Size, TStyledSetting.Style];
    L.TextSettings.Font.Size := 11;
    if Strong then
      L.TextSettings.Font.Style := [TFontStyle.fsBold]
    else
      L.TextSettings.Font.Style := [];
    L.TextSettings.FontColor := AInk;
    L.TextSettings.WordWrap := False;
    L.TextSettings.Trimming := TTextTrimming.Character;
    { the web's two inks: the item in hand at full strength, the rest muted }
    L.Opacity := Alpha;
    L.Text := S;
    Inc(Count);
  end;

begin
  if (Checklist = Shown) and (AInk = Ink) then Exit(HasOpen);
  Shown := Checklist;
  Ink := AInk;
  Count := 0;
  BeginUpdate;
  try
    while ChildrenCount > 0 do
      Children[ChildrenCount - 1].Free;
    Items := ChecklistItems(Checklist);
    Done := 0;
    Cur := -1;
    for I := 0 to High(Items) do
      if Items[I].Done then
        Inc(Done)
      else if Cur < 0 then
        Cur := I;
    { nothing to show for a list with nothing left to do }
    HasOpen := Cur >= 0;
    if not HasOpen then Exit(False);
    Stroke.Color := (AInk and $00FFFFFF) or $40000000;
    Line('Tasks ' + #$00B7 + ' ' + IntToStr(Done) + '/' + IntToStr(Length(Items)),
         True, 0.8);
    { the stretch around the item in hand, as the web UI picks it }
    From := Max(0, Min(Cur - 2, Length(Items) - ChatTasksShown));
    N := Min(ChatTasksShown, Length(Items) - From);
    (* The web UI's marks are a check (U+2713) and a small triangle
       (U+25B8). Neither is in the fonts this desktop gets everywhere, and
       without Direct2D's font fallback both drew as empty boxes -- the
       circle beside them was fine. So their nearest neighbours that every
       Windows UI font carries: a square-root tick (U+221A) and the full-size
       pointer (U+25BA), the same game SendChat plays with its guillemet. *)
    for I := From to From + N - 1 do
      if Items[I].Done then
        Line(#$221A + '  ' + Items[I].Text, False, 0.65)
      else if I = Cur then
        Line(#$25BA + '  ' + Items[I].Text, False, 1)
      else
        Line(#$25CB + '  ' + Items[I].Text, False, 0.65);
    if Length(Items) > N then
      Line('+' + IntToStr(Length(Items) - N) + ' more', False, 0.65);
    (* Grown or shrunk about its BOTTOM edge, in one move. FMX stacks these
       by where each one ends (see OpenChat), and a plain Height grows a
       control downward: a list that went from three lines to eleven ended
       past the status row and was re-stacked under it. *)
    NewH := Padding.Top + Padding.Bottom + Count * ChatTaskLineHeight;
    if NewH <> Height then
      SetBounds(Position.X, Position.Y + Height - NewH, Width, NewH);
  finally
    EndUpdate;
  end;
  Result := True;
end;

const
  (* What the shell's intents do, and where the answer lands -- the web
     desktop's ASK_KINDS. Auto is the default and the one most people need:
     PasClaw reads the sentence and answers, arranges or builds. The rest
     force one when that is what you want. *)
  ShellKinds: array[0..6] of TShellKind = (
    (Id: 'auto';     Caption: 'Auto';
     Where: 'PasClaw reads what you meant.'),
    (Id: 'ask';      Caption: 'Ask';
     Where: 'Answers as a page in the Browser.'),
    (Id: 'research'; Caption: 'Research';
     Where: 'Digs until saturated, then a sourced report in the Browser.'),
    (Id: 'plan';     Caption: 'Plan an app';
     Where: 'New project. Plans first -- nothing is built until you approve.'),
    (Id: 'build';    Caption: 'Build an app';
     Where: 'New project. Starts building straight away.'),
    (Id: 'team';     Caption: 'Build with a team';
     Where: 'New project. A team plans it into tasks, builds and reviews each one.'),
    (Id: 'control';  Caption: 'Control the desktop';
     Where: 'Arranges windows, opens apps, queues builds.'));
  { What "Plan an app" adds to the request: the web desktop's words. }
  PlanFirstText =
    sLineBreak + sLineBreak + 'Plan this first. Do not build anything yet: set ' +
    'out what the app is, what it is made of, and what you will do in what ' +
    'order, so I can approve it or change it.';

const
  NoSkin = '(style default)';
  (* The PasClaw style: the web UI's own look and the web desktop's default.
     Here it is a flat base style with the PasClaw colour scheme, dark or
     light (FMXStyles/Retro/Skins/synth/pasclaw-*.skin). *)
  PasClawEntry = 'PasClaw';
  PasClawBase = 'ClaudeCodeDark';
  DefaultGateway = 'http://127.0.0.1:8088';
  { The key the project-less chat window is filed under. A colon cannot
    appear in a project slug, so this can never collide with a real one. }
  PlainChatKey = ':chat';
  { The shell: "Ask PasClaw", the conversation that operates the desktop. }
  ShellChatKey = ':shell';
  { A standing agent's conversation: ':agent:<name>'. }
  AgentChatPrefix = ':agent:';
  { A conversation reopened from the Library, filed under its session id.
    Same reserved-colon rule as above. }
  SessionChatPrefix = ':session:';
  { The research conversation. Reserved-colon like the others, so it can
    never collide with a project slug. }
  ResearchChatKey = ':research';
  { One menu row: tall enough to hit with a mouse, short enough that the
    whole launcher fits without scrolling on an ordinary board. }
  MenuRowHeight = 22;
  { Marks a chat transcript that is hidden because its turn is streaming. }

{ Conditional string. StrUtils has one; a local helper keeps this unit's
  uses clause to what it actually needs. Declared here, above every caller,
  because Pascal resolves top-down. }
function IfThenStr(Cond: Boolean; const Yes, No: string): string;
begin
  if Cond then Result := Yes else Result := No;
end;

{ True for the synthetic chat keys -- the project-less window and any
  reopened Library session. A project slug can never start with a colon, so
  this cannot swallow a real project. }
(* Is the system in dark mode? PASCLAW_THEME=dark|light decides first --
   for a machine that will not say, and for screenshots of both. Dark when
   nothing answers, as the web UI is. *)
function SystemIsDark: Boolean;
var
  Svc: IFMXSystemAppearanceService;
  Env: string;
begin
  Env := LowerCase(Trim(GetEnvironmentVariable('PASCLAW_THEME')));
  if Env = 'light' then Exit(False);
  if Env = 'dark' then Exit(True);
  Result := True;
  if TPlatformServices.Current.SupportsPlatformService(
       IFMXSystemAppearanceService, Svc) then
    Result := Svc.ThemeKind <> TSystemThemeKind.Light;
end;

type
  (* One Software Factory window: its team, and the controls it paints. The
     controls belong to the window; this only points at them, and goes when
     the window does (Notification). *)
  TFactoryView = class
  public
    Team, Project, Lead: string;
    Enabled, Loading, Again: Boolean;
    Win: TRetroWindow;
    Head, AsksLabel, BoardHead: TLabel;
    AsksRow: TLayout;
    Feed: TMemo;
    Board: TListBox;
    Input: TMemo;
    ParkBtn: TButton;
  end;

function IsSyntheticChat(const Key: string): Boolean;
begin
  Result := (Key = '') or ((Length(Key) > 0) and (Key[1] = ':'));
end;



(* Is the UI still there?

   A unit-level variable rather than a field, and that is the whole point:
   a completion that arrives after the form has gone must not read a FIELD
   OF THE FORM to discover that the form has gone. This outlives it. *)
var
  GUIAlive: Boolean = True;

{ ------------------------------------------------------------- lifecycle -- }

(* ------------------------------------------------------------ off-thread --

   Every call into TPasClawClient is a blocking HTTP round trip, and until
   now most of them ran on the UI thread from a button handler. Locally that
   is a stutter; against a gateway on another machine it is a frozen window,
   and for a chat turn -- minutes of it -- the desktop simply stops being a
   desktop.

   The pattern was already here twice, in RunPageQuery and StartResearch,
   written out longhand each time. This is that pattern with a name:

     Async('Files',
       procedure begin  ...the blocking call, results into captured locals  end,
       procedure begin  ...paint them, on the UI thread                     end);

   Three rules it enforces so no call site has to remember them:

     - The client CONTEXT is set inside the worker. It is per-thread, so
       tagging it on the caller would attribute the call to whatever the
       main thread happened to be doing when the button was pressed.
     - An exception in Work cannot kill the process or vanish; it lands in
       the Log window, named with its context.
     - Done never runs after teardown, and FormDestroy will not free the
       client while a worker is still inside it.

   One dedicated thread per call rather than a pool: these are long blocking
   I/O waits, few at a time, and a pool exists to avoid thread churn for work
   that is neither. It also matches what RunPageQuery already does.

   The caller captures its own results. Delphi closures capture VARIABLES,
   not values, so a local declared in the Work closure is shared with the
   Done closure -- which is exactly how a result gets from one to the other,
   and exactly why a loop variable must never be captured this way. *)
procedure TFormMain.Async(const Context: string; const Work, Done: TProc);
begin
  if FClosing then Exit;
  TInterlocked.Increment(FInFlight);
  TThread.CreateAnonymousThread(
    procedure
    var
      Marshal: TThreadProcedure;
      Failure: string;
    begin
      Failure := '';
      try
        try
          SetClientContext(Context);
          if Assigned(Work) then Work();
        except
          on E: Exception do Failure := E.ClassName + ': ' + E.Message;
        end;
      finally
        { Before the marshal, not after: this count is what FormDestroy waits
          on, and what it is really asking is "is anyone still inside the
          client". By here, nobody is. }
        TInterlocked.Decrement(FInFlight);
      end;
      if not GUIAlive then Exit;
      { Typed local rather than an inline literal: Queue is overloaded on
        TThreadMethod and TThreadProcedure, and an anonymous method written
        straight into the call is ambiguous between them (E2250). Naming the
        type leaves exactly one candidate. }
      Marshal :=
        procedure
        begin
          if not GUIAlive then Exit;
          if Failure <> '' then
            QueueLogEntry('C', Context, 'async failed -- ' + Failure);
          if Assigned(Done) then Done();
        end;
      TThread.Queue(nil, Marshal);
    end).Start;
end;

(* Is this window still open?

   The question every completion has to ask before it paints. A window that
   opens now and fills in when the answer arrives can be closed in between,
   taking its controls with it -- so a captured TMemo may be freed memory by
   the time the Done half runs, and testing it by reading one of its fields
   is already the bug.

   This compares POINTER VALUES against the window manager's live list and
   never dereferences the candidate, which is what makes it safe to ask
   about a window that may not exist any more. *)
function TFormMain.WindowAlive(W: TRetroWindow): Boolean;
var
  I: Integer;
begin
  Result := False;
  if (W = nil) or (FDesktop = nil) or FClosing then Exit;
  for I := 0 to FDesktop.WindowCount - 1 do
    if FDesktop.Windows[I] = W then Exit(True);
end;

{ Block until nothing is inside the client, or the patience runs out. Called
  once, from FormDestroy, immediately before the client is freed. }
procedure TFormMain.WaitForAsync(TimeoutMs: Integer);
var
  Waited: Integer;
begin
  Waited := 0;
  while (TInterlocked.CompareExchange(FInFlight, 0, 0) > 0) and
        (Waited < TimeoutMs) do
  begin
    Sleep(10);
    Inc(Waited, 10);
  end;
end;

function TFormMain.FindStyleDir: string;
var
  Dir, Env: string;
  I: Integer;
begin
  { An explicit override wins -- a developer with the styles repo somewhere
    unusual shouldn't have to move it. }
  Env := GetEnvironmentVariable('RETRO_STYLES_DIR');
  if (Env <> '') and TDirectory.Exists(Env) then
    Exit(Env);

  { Otherwise walk up from the exe. The styles ship in desktop\FMXStyles\
    Retro, which this finds three levels up from the default
    desktop\<Platform>\<Config>\ output directory; the second form still
    picks up a sibling checkout of the styles repo, the way the RetroDesktop
    demo does, so a developer working from that checkout is unaffected. }
  Dir := ExtractFilePath(ParamStr(0));
  for I := 1 to 7 do
  begin
    if TDirectory.Exists(TIOPath.Combine(Dir, 'FMXStyles' + PathDelim + 'Retro')) then
      Exit(TIOPath.Combine(Dir, 'FMXStyles' + PathDelim + 'Retro'));
    if TDirectory.Exists(TIOPath.Combine(Dir,
         'Cross-Platform-Retro-OS-Styles' + PathDelim + 'FMXStyles' +
         PathDelim + 'Retro')) then
      Exit(TIOPath.Combine(Dir, 'Cross-Platform-Retro-OS-Styles' + PathDelim +
         'FMXStyles' + PathDelim + 'Retro'));
    Dir := ExtractFilePath(ExcludeTrailingPathDelimiter(Dir));
    if Dir = '' then Break;
  end;
  Result := '';
end;

procedure TFormMain.FormCreate(Sender: TObject);
var
  StartStyle, StartSkin, SkinPath: string;
  I: Integer;
begin
  Caption := 'PasClaw Desktop';

  FNodeRefs   := TObjectList<TNodeRef>.Create(True);
  FBoard      := TDictionary<string, TBoardDetail>.Create;
  FTreeItems  := TDictionary<string, TTreeViewItem>.Create;
  FTreeKids   := TDictionary<string, string>.Create;
  FChatWins   := TDictionary<string, TRetroWindow>.Create;
  FAppWins    := TDictionary<string, TRetroWindow>.Create;
  FAppGeo     := TDictionary<string, string>.Create;
  FAppBrowsers := TDictionary<string, TWebBrowser>.Create;
  FAppPageUrls := TDictionary<string, string>.Create;
  FAppUpdates := TDictionary<string, Int64>.Create;
  FAppUpdateLock := TCriticalSection.Create;
  FAppDirty := TDictionary<string, Boolean>.Create;
  FAppHeldBars := TDictionary<string, TLayout>.Create;
  FChatLogs   := TDictionary<string, TMemo>.Create;
  FChatTurns  := TObjectDictionary<string, TStringList>.Create([doOwnsValues]);
  FChatFlows  := TDictionary<string, TVertScrollBox>.Create;
  FChatPainted := TObjectDictionary<string, TStringList>.Create([doOwnsValues]);
  FChatInputs := TDictionary<string, TMemo>.Create;
  FChatHistory := TDictionary<string, string>.Create;
  FChatRecall := TObjectDictionary<string, TComposerHistory>.Create([doOwnsValues]);
  FChatSuggest := TObjectDictionary<string, TComposerSuggest>.Create([doOwnsValues]);
  FChatSuggestPrompt := TDictionary<string, string>.Create;
  FChatSessions := TDictionary<string, string>.Create;
  FChatRuns := TDictionary<string, TObject>.Create;
  FChatSendBtns := TDictionary<string, TButton>.Create;
  FChatBgBtns := TDictionary<string, TButton>.Create;
  FChatSpeakBtns := TDictionary<string, TButton>.Create;
  FChatMicBtns := TDictionary<string, TButton>.Create;
  FBgWait := TBgWaitState.Create;
  FChatStatus := TDictionary<string, TLayout>.Create;
  FChatAtts := TObjectDictionary<string, TList<TChatAttachItem>>.Create([doOwnsValues]);
  FChatTrays := TDictionary<string, THorzScrollBox>.Create;
  FChatBars := TDictionary<string, TLayout>.Create;
  FChatVoiceRows := TDictionary<string, TChatVoiceRow>.Create;
  FVoice := TVoiceTalk.Create;
  FReplyAudio := ReplyAudioOff;
  { One clock for every turn in flight, as on the web: off until one starts,
    and off again once none is left (PaintChatStatuses). A tenth of a second
    rather than the web's whole one, because it also steps the dots -- see
    TChatStatusRow for why they are not animations of their own. }
  FChatClock := TTimer.Create(Self);
  FChatClock.Interval := 100;
  FChatClock.Enabled := False;
  FChatClock.OnTimer := ChatClockTick;
  FBgAway := TDictionary<string, string>.Create;
  FBgDone := TStringList.Create;
  FBgChecking := TStringList.Create;
  FBgAgain := TStringList.Create;
  FCmdLock := TCriticalSection.Create;
  { What to open once connected: --open <project>, --open=<project>, the web
    desktop's link (/desktop?open=<project>), or PASCLAW_OPEN. }
  FOpenOnStart := OpenLinkTarget(GetEnvironmentVariable('PASCLAW_OPEN'));
  for I := 1 to ParamCount do
    if (ParamStr(I) = '--open') and (I < ParamCount) then
      FOpenOnStart := OpenLinkTarget(ParamStr(I + 1))
    else if Pos('open=', ParamStr(I)) > 0 then
      FOpenOnStart := OpenLinkTarget(ParamStr(I));
  FCommands := TStringList.Create;
  FAgentActivity := TStringList.Create;
  FFactories := TObjectDictionary<string, TObject>.Create([doOwnsValues]);
  FLaunchTemplates := TStringList.Create;
  FLaunchTeams := TStringList.Create;
  FTaskWins := TDictionary<string, TRetroWindow>.Create;
  FPendingSlugs := TStringList.Create;
  FBrowsers   := TObjectList<TWebBrowser>.Create(False);
  FHtmlFiles  := TDictionary<string, string>.Create;
  FSnapshots  := TDictionary<TWebBrowser, TImage>.Create;
  FRunWins    := TDictionary<string, TRetroWindow>.Create;
  FRunLogs    := TDictionary<string, TMemo>.Create;
  FRunHeads   := TDictionary<string, TLabel>.Create;
  FRunBusy    := TList<string>.Create;
  { Owns its lists: each holds one project's captured app bodies. }
  FVersions   := TObjectDictionary<string, TStringList>.Create([doOwnsValues]);

  (* Notifications, on by default and switchable from the Menu.

     TNotificationCenter is not available everywhere -- and on a machine
     where it is not, Supported says so and PresentNotification would be a
     silent no-op. Asking once here means the Menu can say "not available on
     this system" instead of offering a switch that does nothing. *)
  FNotifyPending := TStringList.Create;
  FNotifyLock := TCriticalSection.Create;
  FNotify := TNotificationCenter.Create(Self);
  FNotifyOn := FNotify.Supported;
  FSummonChord := DefaultSummonChord;
  LoadPrefs;
  (* This computer: offered once the session is up (ApplyComputer), at the
     level the switches were left at. Only where the strip and the screen
     backend are (Windows). *)
  if TClientComputer.Supported then
  begin
    FComputer := TClientComputer.Create('PasClaw Desktop');
    FComputer.OnState :=
      procedure(Text: string)
      begin
        FCuState := Text;
        CuPaint;
      end;
    FComputer.OnStop :=
      procedure(Conv: string)
      begin
        ComputerStopped(Conv);
      end;
  end;

  { One poll for every Run window. A child's output arrives when it arrives,
    and N timers would be N of the same question. Off until something runs. }
  FRunTimer := TTimer.Create(Self);
  FRunTimer.Interval := 1200;
  FRunTimer.Enabled := False;
  FRunTimer.OnTimer := RunTimerTick;

  FClient := TPasClawClient.Create(DefaultGateway);
  { This desktop shows the agent its screen: the gateway then offers
    ui_tree / ui_click / ui_type while it is connected. }
  FClient.ScreenAccess := True;
  { ...and what it does beyond the first three: pointing, numbers, the
    pause when the person takes over, and whether a click changed anything. }
  FClient.ScreenCaps := ScreenCapPoint + ',' + ScreenCapNumbers + ',' +
                        ScreenCapTakeover + ',' + ScreenCapChanged;
  { Where PasClaw is, and its token: see ResolveGateway. }
  ResolveGateway;
  { Always on. Tracing you have to enable is tracing you do not have when
    the thing you wanted to see already happened; the Log window is where
    it surfaces, and nothing accumulates while that window is closed. }
  FClient.OnTrace := ClientTrace;

  FStyleDir := FindStyleDir;
  BuildDesktop;
  (* Display Properties is NOT built here. It used to be, every start, and
     a window the desktop creates is a window on the desktop: it opened
     behind whatever the saved layout restored, each time, and there was
     never a flag that said "shown once" for it to consult. The Menu's
     Display Properties builds it when it is asked for
     (OpenDisplayProperties); nothing at startup needs its lists. *)

  if FStyleDir <> '' then
  begin
    (* What was picked, when something was. Otherwise PasClaw, as on the
       web desktop -- dark or light as the system is. Synthwave, then Win95,
       stay as the fallback for a styles checkout without the PasClaw
       scheme. *)
    StartStyle := '';
    StartSkin := '';
    if FSavedStyle <> '' then
    begin
      StartStyle := TIOPath.Combine(FStyleDir, FSavedStyle + '.style');
      if not TFile.Exists(StartStyle) then StartStyle := ''
      else if FSavedSkin <> '' then
        for SkinPath in TRetroSkins.SkinsFor(StartStyle) do
          if SameText(ExtractFileName(SkinPath), FSavedSkin) then StartSkin := SkinPath;
    end;
    FFollowingPasClaw := False;
    if (StartStyle = '') and PasClawFiles(StartStyle, StartSkin) then
    begin
      FFollowingPasClaw := True;
      FPasClawDark := SystemIsDark;
    end;
    if StartStyle = '' then
    begin
      StartStyle := TIOPath.Combine(FStyleDir, 'Synthwave.style');
      if not TFile.Exists(StartStyle) then
        StartStyle := TIOPath.Combine(FStyleDir, 'Win95.style');
    end;
    if TFile.Exists(StartStyle) then
    begin
      FStyleFile := StartStyle;
      FSkinFile := StartSkin;
      SelectStyleInList;
      FillSkinList;
      if StartSkin <> '' then
        TRetroSkins.Apply(StartStyle, StartSkin)
      else
        TStyleManager.SetStyleFromFile(StartStyle);
    end;
  end;

  StartSession;
  StartSummon;
end;

procedure TFormMain.FormDestroy(Sender: TObject);
var
  Key: string;
begin
  (* Order matters here, and getting it wrong is an access violation on
     close rather than anything subtle.

     1. Say we are closing, so Notification stops doing bookkeeping against
        fields that are about to be freed -- it fires once per owned
        component as the form comes apart, which is after this runs.
     2. Stop the timers, or a tick lands mid-teardown and repaints windows
        that are going away.
     3. Stop the watcher threads, which read through the client -- and
        stopping them means CUTTING them, not asking politely: both park
        inside a blocking read that a flag cannot reach.
     4. Save, while the client still exists -- the layout lives on the
        gateway, so there is no writing it afterwards.
     5. Only then free anything. *)
  FClosing := True;
  { Read by completions that may already be in flight, and it has to outlive
    this object for them to read it safely -- see GUIAlive. }
  GUIAlive := False;
  { the hotkey, the bar and the tray icon go first: nothing from them may
    arrive while the rest comes apart }
  FreeAndNil(FSummon);
  if FSummonNoteTimer <> nil then FSummonNoteTimer.Enabled := False;

  if FEventTimer <> nil then FEventTimer.Enabled := False;
  if FVoiceTimer <> nil then FVoiceTimer.Enabled := False;
  (* This computer is no longer offered: a batch the agent is part-way
     through, or a wait, ends before its next step, and its strip and
     keyboard hook go. Before the rest comes apart. *)
  FreeAndNil(FComputer);
  if FRunTimer <> nil then FRunTimer.Enabled := False;
  if FChatClock <> nil then FChatClock.Enabled := False;
  if FScreenMarkTimer <> nil then FScreenMarkTimer.Enabled := False;

  { Stop the watchers before the client they read through goes away. }
  StopEventWatch;
  StopLogWatch;
  (* And release the off-thread work, which is the other thing holding the
     client. Freeing it while a worker is mid-request is a use-after-free
     with a network round trip's worth of window to hit it in.

     Waiting alone is not enough, and a bounded wait alone is worse than
     useless: a research turn is minutes BY DESIGN, so any patience short
     enough to close a window promptly is short enough to expire while one
     is still out -- and then free the client under it anyway. So CUT the
     sockets first. Every request registers itself for the length of its
     call, so this reaches all of them and the threads unwind in
     milliseconds rather than at the gateway's convenience.

     The wait after it is then expected to succeed, and is bounded only
     because a desktop must close even when something has gone wrong. *)
  if FClient <> nil then FClient.CancelAll;
  WaitForAsync(5000);
  (* Save before the client goes: the layout is stored on the gateway, so
     there is no writing it once the connection is gone -- which is why this
     is the one save that waits.

     On a SHORT clock, though. This is a blocking PUT, and the ordinary
     thirty seconds is a sensible answer to "how long may a board call take"
     and a terrible one to "how long may closing the window take" -- a
     gateway that has stopped answering would hold the app open for half a
     minute over a layout nobody is waiting for. Losing the arrangement is
     the cheaper failure.

     After CancelAll, deliberately: that cut only what was already on the
     wire, so this opens a fresh connection and is not cancelled with them. *)
  if FClient <> nil then FClient.TimeoutMs := 3000;
  { app windows still open: where they are is where they were left }
  RememberAppPlaces;
  try
    SaveDesktopStateNow;
  except
    { A desktop that cannot record its layout still closes. }
  end;
  FreeAndNil(FClient);
  FreeAndNil(FVersions);
  FreeAndNil(FRunBusy);
  FreeAndNil(FRunHeads);
  FreeAndNil(FRunLogs);
  FreeAndNil(FRunWins);
  FreeAndNil(FSnapshots);
  FreeAndNil(FBrowsers);
  DiscardHtmlFiles;
  FreeAndNil(FChatSendBtns);
  FreeAndNil(FChatBgBtns);
  SpeechStop;                { and its temporary file }
  DictStop(False);           { a recording is dropped, not sent }
  FreeAndNil(FVoice);        { and the conversation's microphone }
  SoundsCancel;
  if FSoundsFile <> '' then
    try TFile.Delete(FSoundsFile); except end;
  FreeAndNil(FChatVoiceRows);
  FreeAndNil(FChatMicBtns);
  FreeAndNil(FChatSpeakBtns);
  FreeAndNil(FBgWait);
  FreeAndNil(FChatStatus);
  if FChatAtts <> nil then
    for Key in FChatAtts.Keys.ToArray do DropChatAttachments(Key);
  FreeAndNil(FChatAtts);
  FreeAndNil(FChatTrays);
  FreeAndNil(FChatBars);
  FreeAndNil(FBgAway);
  FreeAndNil(FBgDone);
  FreeAndNil(FBgChecking);
  FreeAndNil(FBgAgain);
  FreeAndNil(FCommands);
  FreeAndNil(FAgentActivity);
  FreeAndNil(FFactories);
  FreeAndNil(FLaunchTemplates);
  FreeAndNil(FLaunchTeams);
  FreeAndNil(FTaskWins);
  FreeAndNil(FPendingSlugs);
  FreeAndNil(FCmdLock);
  FreeAndNil(FChatRuns);
  FreeAndNil(FChatSessions);
  FreeAndNil(FChatHistory);
  FreeAndNil(FChatRecall);
  FreeAndNil(FChatSuggest);
  FreeAndNil(FChatSuggestPrompt);
  FreeAndNil(FChatInputs);
  FreeAndNil(FChatFlows);
  FreeAndNil(FChatPainted);
  FreeAndNil(FChatTurns);
  FreeAndNil(FChatLogs);
  FreeAndNil(FAppWins);
  FreeAndNil(FAppGeo);
  FreeAndNil(FAppBrowsers);
  FreeAndNil(FAppPageUrls);
  FreeAndNil(FAppUpdates);
  FreeAndNil(FAppDirty);
  FreeAndNil(FAppHeldBars);
  FreeAndNil(FAppUpdateLock);
  FreeAndNil(FChatWins);
  FreeAndNil(FNodeRefs);
  FreeAndNil(FBoard);
  FreeAndNil(FTreeItems);
  FreeAndNil(FTreeKids);
  FreeAndNil(FLogPending);
  FreeAndNil(FLogLock);
  { The centre itself is owned by the form and dies with it; these two are
    ours. After the event thread has been joined above, nothing can still be
    queueing into them. }
  FreeAndNil(FNotifyPending);
  FreeAndNil(FNotifyLock);
  FreeAndNil(FMenuActions);
  FreeAndNil(FLibraryKinds);
  FreeAndNil(FBrowserTabPages);
end;

procedure TFormMain.FormKeyDown(Sender: TObject; var Key: Word;
  var KeyChar: WideChar; Shift: TShiftState);
begin
  { F11 = the whole point of the native client: the app becomes the desktop. }
  if Key = vkF11 then
    FullScreen := not FullScreen
  (* Ctrl+Alt+Left/Right pages DESKTOPS, as on the web desktop. It used to
     move to the next workspace -- the consequential switch, the one that
     changes what PasClaw remembers, on a two-finger gesture; that is the
     Menu's Switch Workspace now, behind its dialog. *)
  else if ((Key = vkRight) or (Key = vkLeft)) and (ssCtrl in Shift) and
          (ssAlt in Shift) then
  begin
    if (Key = vkRight) and (FDeskCur < FDeskCount) then SwitchToDesktop(FDeskCur + 1)
    else if (Key = vkLeft) and (FDeskCur > 1) then SwitchToDesktop(FDeskCur - 1);
    Key := 0;
  end
  { Ctrl+K raises the shell from anywhere, as on the web desktop: what
    makes it the desktop's command line rather than one more window. }
  else if (ssCtrl in Shift) and ((Key = vkK) or (UpCase(Char(KeyChar)) = 'K')) then
  begin
    Key := 0;
    KeyChar := #0;
    OpenShell;
  end;
end;

{ Closing a window frees it, which would leave every field and dictionary
  entry here dangling. FreeNotification is the standard answer and survives
  RemoveWindow detaching ownership -- the window tells us as it dies. }
function TFormMain.TrackWindow(AWindow: TRetroWindow): TRetroWindow;
begin
  Result := AWindow;
  if AWindow <> nil then
    AWindow.FreeNotification(Self);
end;

(* The same contract for the browsers, and for the same reason.

   FBrowsers is created with OwnsObjects False -- every TWebBrowser belongs
   to the window it sits in, and closing that window frees it. Nothing was
   telling this form about that, so the list kept the pointer and the next
   walk over it read freed memory. Rare enough to look like stability while
   the only walk was BrowserActiveChanged, which needs a window to be
   activated first; EnsureLiveBrowsers walks the same list every 700 ms,
   which turns "eventually" into "on the next tick after any close".

   FreeNotification is what the windows already use. The browser reports its
   own death and Notification below drops both entries. *)
procedure TFormMain.TrackBrowser(ABrowser: TWebBrowser; ASnap: TImage);
begin
  if ABrowser = nil then Exit;
  ABrowser.FreeNotification(Self);
  FBrowsers.Add(ABrowser);
  FSnapshots.AddOrSetValue(ABrowser, ASnap);
end;

procedure TFormMain.Notification(AComponent: TComponent;
  Operation: TOperation);
var
  Key: string;
  Keys: TArray<string>;
  I: Integer;
begin
  inherited;
  if Operation <> TOperation.opRemove then Exit;

  (* Teardown.

     This fires for every component the form owns as the form is destroyed
     -- which happens AFTER FormDestroy has freed the dictionaries below.
     Reading them then dereferences nil, and closing the app raised an
     access violation every time. FormDestroy sets FClosing before it frees
     anything, so from that point the bookkeeping here is not merely
     unnecessary but wrong: everything it would tidy up is already gone. *)
  if FClosing then Exit;

  { A window closing is a layout change like any other. }
  if AComponent is TRetroWindow then MarkLayoutDirty;

  (* A browser dies with the window that owns it, and it dies FIRST -- a
     window frees its children on the way out, so this arrives before the
     branch that clears the window's own fields. Drop both entries here and
     that ordering stops mattering: whichever comes first, nothing is left
     in FBrowsers for the timer to walk into. *)
  if AComponent is TWebBrowser then
  begin
    if FBrowsers <> nil then FBrowsers.Remove(TWebBrowser(AComponent));
    if FSnapshots <> nil then FSnapshots.Remove(TWebBrowser(AComponent));
    Exit;
  end;

  if AComponent = FStylePicker then
  begin
    FStylePicker := nil;
    FStyleList := nil;    { owned by the picker, dying with it }
    FSkinList := nil;
    Exit;
  end;

  if AComponent = FMenuWin then
  begin
    FMenuWin := nil;
    Exit;
  end;

  if AComponent = FAudioWin then
  begin
    FAudioWin := nil;
    FAudioNote := nil;     { owned by the window, as its rows are }
    FAudioRows[0] := nil; FAudioRows[1] := nil;
    FAudioRows[2] := nil; FAudioRows[3] := nil;
    Exit;
  end;

  if AComponent = FCuWin then
  begin
    FCuWin := nil;
    FCuNote := nil;
    FCuRows[0] := nil; FCuRows[1] := nil; FCuRows[2] := nil;
    FCuOpts[0] := nil; FCuOpts[1] := nil; FCuOpts[2] := nil;
    Exit;
  end;

  if AComponent = FTreeWin then
  begin
    FTreeWin := nil;
    FTree := nil;         { owned by the window }
    FStatus := nil;
    FArchiveToggle := nil;
    Exit;
  end;

  if AComponent = FLogWin then
  begin
    FLogWin := nil;
    FLogMemo := nil;
    { Closing the window ends the subscription: an unread tail is a
      connection the gateway holds open for nobody. }
    StopLogWatch;
    Exit;
  end;

  if AComponent = FHexWin then
  begin
    FHexWin := nil;
    FHexMemo := nil;
    FHexPos := nil;
    Exit;
  end;
  if AComponent = FLibraryWin then
  begin
    FLibraryWin := nil;
    FLibraryList := nil;   { owned by the window, dying with it }
    Exit;
  end;
  if AComponent = FConsoleWin then
  begin
    FConsoleWin := nil;    { its browser reports its own death }
    Exit;
  end;
  if AComponent = FSetupWin then
  begin
    FSetupWin := nil;
    Exit;
  end;
  if AComponent = FAgentsWin then
  begin
    FAgentsWin := nil;
    FAgentsList := nil;    { owned by the window, dying with it }
    FAgentsStatus := nil;
    FAgentsPauseBtn := nil;
    Exit;
  end;
  if AComponent = FLauncherWin then
  begin
    FLauncherWin := nil;
    FLaunchGoal := nil;
    FLaunchTemplate := nil;
    FLaunchList := nil;
    FLaunchStatus := nil;
    Exit;
  end;
  if (FFactories <> nil) and (AComponent is TRetroWindow) then
    for Key in FFactories.Keys.ToArray do
      if TFactoryView(FFactories[Key]).Win = AComponent then
      begin
        FFactories.Remove(Key);   { frees the view; its controls were the window's }
        Exit;
      end;
  if AComponent = FNeedsWin then
  begin
    FNeedsWin := nil;
    FNeedsBox := nil;      { owned by the window, dying with it }
    Exit;
  end;
  if AComponent = FFilesWin then
  begin
    FFilesWin := nil;
    FFilesList := nil;    { owned by the window, dying with it }
    FFilesPath := nil;
    Exit;
  end;
  if AComponent = FBrowserWin then
  begin
    FBrowserWin := nil;
    FBrowserQuery := nil;
    FBrowserStatus := nil;
    FBrowserSearch := nil;
    FBrowserDeep := nil;
    FBrowserPromote := nil;
    { The view is also in FBrowsers/FSnapshots. Its own notification clears
      those -- it does not depend on this branch, and this branch must not
      pretend to do it. }
    FBrowserView := nil;
    FBrowserNew := nil;
    FBrowserTabs := nil;
    if FBrowserTabPages <> nil then FBrowserTabPages.Clear;
    FCurrentPage := '';
    Exit;
  end;
  if AComponent = FProgressWin then
  begin
    FProgressWin := nil;
    FProgressText := nil;
    Exit;
  end;
  if AComponent = FVersionWin then
  begin
    FVersionWin := nil;
    Exit;
  end;
  if AComponent = FAppSrcWin then
  begin
    FAppSrcWin := nil;
    FAppSrcMemo := nil;    { owned by the window, dying with it }
    FAppSrcProject := '';
    FAppSrcLoaded := '';
    Exit;
  end;

  { Streamed before FormCreate ran, so nothing below exists yet. They are
    all constructed together, so one check covers the three loops. }
  if FRunWins = nil then Exit;

  Keys := FRunWins.Keys.ToArray;
  for I := 0 to High(Keys) do
  begin
    Key := Keys[I];
    if FRunWins[Key] = AComponent then
    begin
      FRunWins.Remove(Key);
      FRunLogs.Remove(Key);       { memo and label were owned by the window }
      FRunHeads.Remove(Key);
    end;
  end;

  Keys := FChatWins.Keys.ToArray;
  for I := 0 to High(Keys) do
  begin
    Key := Keys[I];
    if FChatWins[Key] = AComponent then
    begin
      FChatWins.Remove(Key);
      if Key = ShellChatKey then
      begin
        FShellKind := nil;        { the picker was owned by the window }
        FShellTmpl := nil;
        FShellWhere := nil;
      end;
      FChatLogs.Remove(Key);      { memos were owned by the window }
      FChatFlows.Remove(Key);
      FChatPainted.Remove(Key);
      FChatTurns.Remove(Key);
      FChatInputs.Remove(Key);
      FChatRecall.Remove(Key);
      FChatSuggest.Remove(Key);
      FChatSuggestPrompt.Remove(Key);
      FChatSendBtns.Remove(Key);
      FChatBgBtns.Remove(Key);
      { a reading stops with its chat's window }
      if FSpeechKey = Key then SpeechStop;
      { and a recording: dropped, its box is going away }
      if FDictKey = Key then DictStop(False);
      { a voice conversation ends with the chat it was in, and a reply
        sound on its way for a chat that is gone does not play }
      if FChatVoiceRows <> nil then FChatVoiceRows.Remove(Key);
      if (FVoice <> nil) and (FVoiceKey = Key) then VoiceEnd;
      SoundsCancel;
      FChatMicBtns.Remove(Key);
      FChatSpeakBtns.Remove(Key);
      FChatStatus.Remove(Key);    { the row was the window's too }
      FChatTrays.Remove(Key);     { and the chips' strip, and the composer }
      FChatBars.Remove(Key);
      { files picked and never sent go with the window, as on the web }
      DropChatAttachments(Key);
      FChatHistory.Remove(Key);
      { a turn still running finishes on the gateway, and is filed there;
        its run object belongs to the worker, which frees it }
      FChatRuns.Remove(Key);
      { A plain chat reopened is a new conversation; a project's is the
        same one, by its derived name. }
      FChatSessions.Remove(Key);
    end;
  end;

  Keys := FTaskWins.Keys.ToArray;
  for I := 0 to High(Keys) do
    if FTaskWins[Keys[I]] = AComponent then
      FTaskWins.Remove(Keys[I]);

  Keys := FAppWins.Keys.ToArray;
  for I := 0 to High(Keys) do
  begin
    Key := Keys[I];
    if FAppWins[Key] = AComponent then
    begin
      FAppWins.Remove(Key);
      { the browser was the window's }
      FAppBrowsers.Remove(Key);
      FAppPageUrls.Remove(Key);
      FAppHeldBars.Remove(Key);
      FAppUpdateLock.Acquire;
      try
        FAppDirty.Remove(Key);     { the work went with the window }
      finally
        FAppUpdateLock.Release;
      end;
    end;
  end;
end;

procedure TFormMain.Say(const Msg: string);
begin
  if FStatus <> nil then
    FStatus.Text := Msg;
end;

{ ----------------------------------------------------------------- shell -- }

procedure TFormMain.BuildDesktop;
var
  I: Integer;
  B: TButton;
begin
  FDesktop := TRetroDesktop.Create(Self);
  FDesktop.Parent := Self;
  FDesktop.CreateTaskbar;
  FDesktop.Taskbar.MenuButton.OnClick := MenuClick;
  { Menu-bar styles (GEM, Mac OS 9, Apple System) show titles instead of a
    launcher button; the bar hides these under every other kind. }
  FDesktop.Taskbar.AddMenuTitle('PasClaw').OnClick := MenuClick;
  FDesktop.Taskbar.AddMenuTitle('Project').OnClick := NewProjectClick;
  FDesktop.Taskbar.AddMenuTitle('View').OnClick := RefreshClick;
  { Hidden until something waits on you. }
  FNeedsBtn := FDesktop.Taskbar.AddTrayButton('Needs you');
  FNeedsBtn.Visible := False;
  FNeedsBtn.OnClick := NeedsClick;
  FShellBtn := FDesktop.Taskbar.AddTrayButton('Ask PasClaw');
  FShellBtn.OnClick := ShellClick;
  (* The pager, left of those: "1 2 ... 9" and "+". The first added is
     outermost, so "+" goes first and 9 down to 1 after it, which reads
     1 2 + left to right. Hidden until the desktops are read. *)
  for I := 0 to 9 do
  begin
    if I = 0 then
    begin
      B := FDesktop.Taskbar.AddTrayButton('+');
      B.Hint := 'New desktop';
      FDeskBtns[0] := B;
    end
    else
    begin
      B := FDesktop.Taskbar.AddTrayButton(IntToStr(10 - I));
      B.Hint := 'Desktop ' + IntToStr(10 - I);
      FDeskBtns[10 - I] := B;
    end;
    B.TagFloat := 28;
    if I = 0 then B.Tag := 0 else B.Tag := 10 - I;
    B.StaysPressed := True;
    B.Visible := False;
    B.OnClick := DeskPagerClick;
  end;
  FDesktop.Taskbar.Relayout;
end;

(* The Projects window.

   This was a permanent left dock: a bare TLayout with no chrome, pinned to
   the edge, sitting on top of the desktop icons that name the same
   projects. Two lists of one thing, one of them unmovable and neither of
   them looking like part of the shell.

   It is a window now, opened from the Menu like Files or Library, so it can
   be moved, sized, closed and restored -- and the icons have the desktop to
   themselves. The status line moved into it; a shell with nowhere to speak
   would have to fall back on message boxes.

   And it is where the WHOLE hierarchy is visible at once:

     workspace -> project -> app / tasks -> jobs

   The tree drew most of those levels from the start. What it could not do
   was act on any of them, which made the bottom half read as a read-out
   rather than a place. There was no way to add a task, no way to start one
   -- so jobs only ever appeared because something else happened to create
   one -- and the app hanging off the same project was not in the tree at
   all, reachable only through the menu.

   The button rows are that, and they are selection-driven: whichever node
   is selected decides which of them apply. Run Task is the important one --
   it is the step that turns a task into a job, and without it the last link
   in the chain was invisible from the desktop. *)
procedure TFormMain.OpenTree;
var
  Bar: TLayout;

  { A button on a row, left to right. Three rows because nine actions do not
    fit in one at any width this window should be. Bottom-aligned rows stack
    in creation order, first at the very bottom -- so these are built from
    the least-used row upwards, leaving the common ones nearest the tree. }
  procedure Act(Row: TLayout; const Caption, AHint: string;
    AOnClick: TNotifyEvent; W: Single);
  var
    Btn: TButton;
  begin
    Btn := TButton.Create(FTreeWin);
    Btn.Parent := Row;
    Btn.Align := TAlignLayout.Left;
    Btn.Width := W;
    Btn.Margins.Rect := TRectF.Create(3, 2, 0, 2);
    Btn.Text := Caption;
    Btn.Hint := AHint;
    Btn.OnClick := AOnClick;
  end;

begin
  if FTreeWin <> nil then
  begin
    FTreeWin.Restore;
    Exit;
  end;
  FTreeWin := TrackWindow(FDesktop.CreateWindow('Projects', 380, 460));
  MarkLayoutDirty;

  Bar := TLayout.Create(FTreeWin);
  Bar.Parent := FTreeWin.Client;
  Bar.Align := TAlignLayout.Bottom;
  Bar.Height := 30;
  Act(Bar, 'Rename',   'Rename the selected project', TreeRenameClick, 74);
  Act(Bar, 'Archive',  'File the selected project away, or bring it back: ' +
      'nothing is moved or deleted', TreeArchiveClick, 70);
  Act(Bar, 'Delete',   'Delete the selected project and everything under it',
      TreeDeleteClick, 66);
  Act(Bar, 'Refresh',  'Re-read the board', RefreshClick, 72);

  Bar := TLayout.Create(FTreeWin);
  Bar.Parent := FTreeWin.Client;
  Bar.Align := TAlignLayout.Bottom;
  Bar.Height := 30;
  Act(Bar, 'New Project', '', NewProjectClick, 106);
  Act(Bar, 'Edit App',    'Edit the selected project''s app source',
      TreeOpenAppSourceClick, 84);
  { "Archived (3)": shown only when there is an archive }
  FArchiveToggle := TButton.Create(FTreeWin);
  FArchiveToggle.Parent := Bar;
  FArchiveToggle.Align := TAlignLayout.Left;
  FArchiveToggle.Width := 110;
  FArchiveToggle.Margins.Rect := TRectF.Create(3, 2, 0, 2);
  FArchiveToggle.Hint := 'List the archived projects too';
  FArchiveToggle.OnClick := ArchiveToggleClick;
  FArchiveToggle.Visible := FShowArchived or (FArchivedCount > 0);
  if FShowArchived then FArchiveToggle.Text := 'Hide Archived'
  else FArchiveToggle.Text := Format('Archived (%d)', [FArchivedCount]);

  Bar := TLayout.Create(FTreeWin);
  Bar.Parent := FTreeWin.Client;
  Bar.Align := TAlignLayout.Bottom;
  Bar.Height := 30;
  Act(Bar, 'Open',     'Open whatever is selected', TreeOpenClick, 60);
  Act(Bar, 'New Task', 'Add a task to the selected project',
      TreeNewTaskClick, 82);
  Act(Bar, 'Run Task', 'Put PasClaw to work on the selected task -- this is '
      + 'what opens a job under it', TreeRunTaskClick, 82);
  Act(Bar, 'Status',   'Cycle the selected task: todo -> active -> done',
      TreeStatusClick, 68);

  FStatus := TLabel.Create(FTreeWin);
  FStatus.Parent := FTreeWin.Client;
  FStatus.Align := TAlignLayout.Bottom;
  FStatus.Height := 32;
  FStatus.Margins.Bottom := 2;
  FStatus.WordWrap := True;
  FStatus.Text := '';

  FTree := TTreeView.Create(FTreeWin);
  { A new tree: nothing painted in it yet. The rows the last one held went
    with its window. }
  FTreeSig := '';
  FTreeItems.Clear;
  FTreeKids.Clear;
  FNodeRefs.Clear;
  FTree.Parent := FTreeWin.Client;
  FTree.Align := TAlignLayout.Client;
  FTree.OnDblClick := TreeDblClick;

  RebuildTree;
end;
(* Fetch and paint, split in two.

   Everything that talks to the gateway is off the UI thread now, so the
   halves are separate: the Refresh pair fetch and then hand over, and the
   Apply pair are pure painting from what is already in the fields. A caller
   that has already fetched -- switching workspace does, in one trip --
   calls the Apply half directly rather than asking again. *)
procedure TFormMain.ApplyWorkspaces;
var
  I: Integer;
begin
  for I := 0 to High(FWorkspaces) do
    if FWorkspaces[I].Active then
      Caption := 'PasClaw Desktop -- ' + FWorkspaces[I].Label_;
end;

procedure TFormMain.RefreshWorkspaces;
begin
  Async('Workspaces',
    procedure
    begin
      FWorkspaces := FClient.Workspaces;
    end,
    procedure
    begin
      ApplyWorkspaces;
    end);
end;

procedure TFormMain.RefreshProjects;
var
  WithTasks, Got: Boolean;
  Rows: TProjectRows;
  Detail: TBoardDetails;
begin
  (* Coalesced, and coalescing is not the same as dropping.

     This is driven by the event stream, and an agent writing files produces
     a burst -- so without a guard the timer starts a second fetch on top of
     an unfinished first and queues requests faster than the gateway answers
     them. One in flight, then.

     But the request that arrives while one is out cannot simply be
     discarded. The timer has already cleared FEventDirty by the time it
     calls this, and the response in flight was produced BEFORE the event
     that prompted the second call -- so the change it reported would be
     absent from the answer and nothing would ever ask again. The board
     would sit stale until something else happened to poke it.

     So: remember that one was asked for, and go round once more. *)
  if FBoardBusy then
  begin
    FBoardAgain := True;
    Exit;
  end;
  FBoardBusy := True;
  { Asked here, on the thread that owns the window: tasks and jobs are a
    round trip per project and per task, worth making only for a tree that
    is there to show them. }
  WithTasks := FTree <> nil;
  Got := False;
  Async('Board',
    procedure
    begin
      Rows := FClient.Projects(FShowArchived, FArchivedCount);
      Detail := ReadBoardDetail(Rows, WithTasks);
      Got := True;
    end,
    procedure
    begin
      FBoardBusy := False;
      { A read that failed (the gateway restarting, a bad answer) raised
        before Got: the board it would have replaced stays up, rather than
        an empty one taking the tree and every icon with it. }
      if Got then
      begin
        TakeBoard(Rows, Detail, WithTasks);
        ApplyProjects;
      end;
      if not FBoardAgain then Exit;
      FBoardAgain := False;
      { Something changed while that was on the wire, and this answer
        predates it. One more, which coalesces again in its turn. }
      RefreshProjects;
    end);
end;

procedure TFormMain.ApplyProjects;
var
  I: Integer;
  Icon: TRetroDesktopIcon;
  Key, Sig: string;
begin
  { Painted from what the board read brought back -- no call from here. }
  RebuildTree;

  { Desktop icons, one per project. Rebuilt wholesale when they change: the
    set is small and a diff would be more code than it saves. A task moving
    changes none of them, so most reads stop here. }
  Sig := '';
  for I := 0 to High(FProjects) do
    if not FProjects[I].Archived then
      Sig := Sig + IntToStr(I) + #1 + FProjects[I].Name + #1 +
        FProjects[I].Title + #1 + FProjects[I].Icon + #1 +
        BoolToStr(FProjects[I].HasApp, True) + #2;
  if Sig <> FIconSig then
  begin
    FIconSig := Sig;
    FDesktop.ClearIcons;

    for I := 0 to High(FProjects) do
    begin
      if FProjects[I].Archived then Continue;
      Icon := FDesktop.CreateIcon(FProjects[I].Title);
      { a drawing for what the project is -- mail, a calendar, recipes --
        from its icon hint, name or title; else an app or a folder }
      Icon.Glyph := MakeDesktopGlyph(Icon, DesktopGlyphName(FProjects[I].Icon,
        FProjects[I].Name, FProjects[I].Title, FProjects[I].HasApp));
      Icon.Tag := I;
      Icon.OnOpen := IconOpen;
      (* Behind the windows.

         FMX z-order is creation order, and this list is rebuilt every time
         the board changes -- so icons made after a window exists land on top
         of it, which is how they ended up painted over Display Properties at
         startup. The window manager already assumes icons sit below every
         window: its cycle-windows code refuses SendToBack for exactly this
         reason, since that would drop the window behind them. This keeps the
         assumption true after a refresh. *)
      Icon.SendToBack;
    end;
    FDesktop.ArrangeIcons;
  end;
  Say(Format('%d project(s)', [Length(FProjects)]));
  if FArchiveToggle <> nil then
  begin
    { said only when there is an archive to show, or it is showing }
    FArchiveToggle.Visible := FShowArchived or (FArchivedCount > 0);
    if FShowArchived then FArchiveToggle.Text := 'Hide Archived'
    else FArchiveToggle.Text := Format('Archived (%d)', [FArchivedCount]);
  end;
  { open task windows follow the board }
  for Key in FTaskWins.Keys.ToArray do
    if Copy(Key, 1, 5) <> 'form:' then LoadTaskDetail(Key);
end;

procedure TFormMain.RebuildTree;
var
  Lines: TTreeLines;
  Sig: string;
  I: Integer;
begin
  { The tree lives in a window that can be closed. Nothing else here needs
    it to exist, so a closed Projects window means there is simply nothing
    to rebuild -- not a reason for the board refresh to fault. }
  if FTree = nil then Exit;
  Lines := TreeLines;
  Sig := '';
  for I := 0 to High(Lines) do
    Sig := Sig + Lines[I].Key + #1 + Lines[I].Text + #1 +
      BoolToStr(Lines[I].HasApp, True) + BoolToStr(Lines[I].Runnable, True) + #2;
  { Unchanged since it was painted: leave it alone. }
  if Sig <> FTreeSig then
  begin
    FTreeSig := Sig;
    FTree.BeginUpdate;
    try
      PaintTree(Lines);
    finally
      FTree.EndUpdate;
    end;
  end;
  { Opened since the last read, which left tasks out because there was no
    tree to show them: read again, with them. Not a loop -- that read is
    made with the tree open, so it brings them. }
  if not FBoardHasTasks then RefreshProjects;
end;

function TFormMain.TreeLines: TTreeLines;
var
  N: Integer;
  I, J, K: Integer;
  PKey, TKey, AppText, Text: string;
  D: TBoardDetail;
  Tasks: TTaskRows;
  Jobs: TJobRows;
  Rows: TTreeLines;

  procedure Add(const Key, ParentKey, AText: string; AKind: TNodeKind;
    const P, T, Jb: string; AHasApp, ARunnable: Boolean);
  begin
    if N > High(Rows) then SetLength(Rows, N * 2 + 16);
    Rows[N] := Default(TTreeLine);
    Rows[N].Key := Key;
    Rows[N].ParentKey := ParentKey;
    Rows[N].Text := AText;
    Rows[N].Kind := AKind;
    Rows[N].Project := P;
    Rows[N].TaskId := T;
    Rows[N].JobId := Jb;
    Rows[N].HasApp := AHasApp;
    Rows[N].Runnable := ARunnable;
    Inc(N);
  end;

begin
  N := 0;
  Rows := nil;
  for I := 0 to High(FProjects) do
  begin
    { Everything under the project comes from the board read (TakeBoard),
      which made its calls off this thread. Asking the gateway from here,
      as this once did, was a round trip per project, per task and per job
      on the thread that paints -- on every board event, so the desktop
      stalled whenever an agent was busy. }
    if not FBoard.TryGetValue(FProjects[I].Name, D) then
      D := Default(TBoardDetail);
    PKey := 'p' + #1 + FProjects[I].Name;
    Text := FProjects[I].Title;
    if FProjects[I].OpenTasks > 0 then
      Text := Text + '  (' + IntToStr(FProjects[I].OpenTasks) + ')';
    if FProjects[I].Archived then Text := Text + '  -- archived';
    Add(PKey, '', Text, nkProject, FProjects[I].Name, '', '',
      FProjects[I].HasApp and FProjects[I].AppReady, False);

    (* The app, as a node of its own.

       It belongs to the project exactly as its tasks do, and leaving it out
       of the tree is what made the chain look like it stopped: a project
       could have an app you could only reach through the menu, so nothing on
       screen ever showed the two hanging off the same thing.

       Says which way it opens, because the two are genuinely different -- a
       document opens in a window, a program is started and stopped. *)
    AppText := '';
    if FProjects[I].HasApp and D.App.Exists then
    begin
      AppText := 'App: ' + D.App.Name + '  [' + D.App.Kind + ']';
      if D.App.Runnable then AppText := AppText + '  (run)';
      Add('a' + #1 + FProjects[I].Name, PKey, AppText, nkApp,
        FProjects[I].Name, '', '', True, D.App.Runnable);
    end;

    { a project whose tasks failed to load still belongs in the tree }
    Tasks := D.Tasks;
    for J := 0 to High(Tasks) do
    begin
      TKey := 't' + #1 + FProjects[I].Name + #1 + Tasks[J].Id;
      { owner, finding, and what it is waiting for, as the web board says it }
      Add(TKey, PKey, TaskLine(Tasks[J]), nkTask, FProjects[I].Name,
        Tasks[J].Id, '', False, False);
      if (Tasks[J].Jobs = 0) or (J > High(D.Jobs)) then Continue;
      Jobs := D.Jobs[J];
      for K := 0 to High(Jobs) do
      begin
        Text := Jobs[K].Id + '  ' + Jobs[K].Status;
        if Jobs[K].Summary <> '' then
          Text := Text + '  -- ' + Jobs[K].Summary;
        Add(TKey + #1 + Jobs[K].Id, TKey, Text, nkJob, FProjects[I].Name,
          Tasks[J].Id, Jobs[K].Id, False, False);
      end;
    end;
  end;
  SetLength(Rows, N);
  Result := Rows;
end;

(* Paint Lines into the tree.

   In place when it can be: rows already there keep their item -- only the
   text is set, and only when it changed -- and new rows are added after
   them. A task being added was a whole tree torn down and built again, a
   quarter of a second of the UI thread under Wine each time an agent
   touched the board, and it threw away whatever was expanded or selected.

   That works while each parent's rows are the ones it had, in the same
   order, with any new ones after them. Anything else -- a row gone, a new
   one in the middle -- is a full repaint, as every paint used to be. *)
procedure TFormMain.PaintTree(const Lines: TTreeLines);
var
  Kids: TDictionary<string, string>;
  Pair: TPair<string, string>;
  Have, Was: string;
  InPlace: Boolean;
  I: Integer;
  Item, Parent: TTreeViewItem;
  Ref: TNodeRef;
begin
  Kids := TDictionary<string, string>.Create;
  try
    for I := 0 to High(Lines) do
    begin
      if not Kids.TryGetValue(Lines[I].ParentKey, Have) then Have := '';
      Kids.AddOrSetValue(Lines[I].ParentKey, Have + Lines[I].Key + #2);
    end;

    InPlace := FTreeItems.Count > 0;
    if InPlace then
      for Pair in FTreeKids do
        if not Kids.TryGetValue(Pair.Key, Have) or
           not Have.StartsWith(Pair.Value) then
        begin
          InPlace := False;
          Break;
        end;

    if not InPlace then
    begin
      FTree.Clear;
      FTreeItems.Clear;
      FNodeRefs.Clear;   { owns the refs; clearing frees the previous generation }
    end;

    for I := 0 to High(Lines) do
    begin
      if not FTreeItems.TryGetValue(Lines[I].Key, Item) then
      begin
        Item := TTreeViewItem.Create(FTree);
        if (Lines[I].ParentKey <> '') and
           FTreeItems.TryGetValue(Lines[I].ParentKey, Parent) then
        begin
          Item.Parent := Parent;
          { a project that had nothing under it opens when it first does }
          if InPlace and not FTreeKids.TryGetValue(Lines[I].ParentKey, Was) then
            Parent.IsExpanded := True;
        end
        else
          Item.Parent := FTree;
        Ref := TNodeRef.Create;
        FNodeRefs.Add(Ref);
        Item.TagObject := Ref;
        FTreeItems.Add(Lines[I].Key, Item);
      end;
      if Item.Text <> Lines[I].Text then Item.Text := Lines[I].Text;
      Ref := TNodeRef(Item.TagObject);
      Ref.Kind := Lines[I].Kind;
      Ref.Project := Lines[I].Project;
      Ref.TaskId := Lines[I].TaskId;
      Ref.JobId := Lines[I].JobId;
      Ref.HasApp := Lines[I].HasApp;
      Ref.Runnable := Lines[I].Runnable;
    end;

    { A full paint opens each project that has anything under it, as it
      always has; an in-place one leaves open what the person left open. }
    if not InPlace then
      for I := 0 to High(Lines) do
        if (Lines[I].ParentKey = '') and Kids.ContainsKey(Lines[I].Key) and
           FTreeItems.TryGetValue(Lines[I].Key, Item) then
          Item.IsExpanded := True;

    FTreeKids.Clear;
    for Pair in Kids do
      FTreeKids.Add(Pair.Key, Pair.Value);
  finally
    Kids.Free;
  end;
end;

function TFormMain.ReadBoardDetail(const Rows: TProjectRows;
  WithTasks: Boolean): TBoardDetails;
var
  I, J: Integer;
begin
  { Worker thread: touches nothing but the client and its own result. }
  SetLength(Result, Length(Rows));
  for I := 0 to High(Rows) do
  begin
    if Rows[I].HasApp then
      try
        if not FClient.App(Rows[I].Name, Result[I].App) then
          Result[I].App := Default(TAppRow);
      except
        Result[I].App := Default(TAppRow);
      end;
    if not WithTasks then Continue;
    try
      Result[I].Tasks := FClient.Tasks(Rows[I].Name);
    except
      Result[I].Tasks := nil;
    end;
    SetLength(Result[I].Jobs, Length(Result[I].Tasks));
    for J := 0 to High(Result[I].Tasks) do
    begin
      if Result[I].Tasks[J].Jobs = 0 then Continue;
      try
        Result[I].Jobs[J] := FClient.Jobs(Rows[I].Name, Result[I].Tasks[J].Id);
      except
        Result[I].Jobs[J] := nil;
      end;
    end;
  end;
end;

procedure TFormMain.TakeBoard(const Rows: TProjectRows;
  const Detail: TBoardDetails; WithTasks: Boolean);
var
  I: Integer;
begin
  FProjects := Rows;
  FBoard.Clear;
  for I := 0 to High(Rows) do
    if I <= High(Detail) then
      FBoard.AddOrSetValue(Rows[I].Name, Detail[I]);
  FBoardHasTasks := WithTasks;
end;

function TFormMain.BoardApp(const Project: string; out App: TAppRow): Boolean;
var
  D: TBoardDetail;
begin
  App := Default(TAppRow);
  Result := FBoard.TryGetValue(Project, D) and D.App.Exists;
  if Result then App := D.App;
end;

function TFormMain.ProjectByName(const Name: string;
  out Row: TProjectRow): Boolean;
var
  I: Integer;
begin
  for I := 0 to High(FProjects) do
    if FProjects[I].Name = Name then
    begin
      Row := FProjects[I];
      Exit(True);
    end;
  Result := False;
end;

{ --------------------------------------------------------------- dialogs -- }

procedure TFormMain.DialogCancel(Sender: TObject);
begin
  if FDialogWin <> nil then
    FDialogWin.Close;
  FDialogWin := nil;
  FDialogEdit := nil;
  FDialogAccept := nil;
end;

procedure TFormMain.DialogOK(Sender: TObject);
var
  Handler: TNotifyEvent;
  Win: TRetroWindow;
begin
  { Take a copy of the handler and the window first: running the handler may
    open the NEXT dialog, which overwrites both fields. }
  Handler := FDialogAccept;
  Win := FDialogWin;
  FDialogAccept := nil;
  { Closed even when the handler raises -- a screen tool's click refused
    at SendNeedsAnswer, say -- or the dialog would stay up with an OK that
    no longer does anything. }
  try
    if Assigned(Handler) then
      Handler(Sender);
  finally
    if Win <> nil then
      Win.Close;
    if FDialogWin = Win then
    begin
      FDialogWin := nil;
      FDialogEdit := nil;
    end;
  end;
end;

function TFormMain.AskText(const ACaption, APrompt, ADefault: string;
  AOnAccept: TNotifyEvent): TRetroWindow;
var
  W: TRetroWindow;
  L: TLabel;
  E: TEdit;
  Row: TLayout;
  B: TButton;
begin
  W := TrackWindow(FDesktop.CreateWindow(ACaption, 340, 150));
  W.ShowMax := False;
  W.ShowMin := False;
  W.Sizeable := False;
  FDialogWin := W;

  Row := TLayout.Create(W);
  Row.Parent := W.Client;
  Row.Align := TAlignLayout.Bottom;
  Row.Height := 34;

  B := TButton.Create(W);
  B.Parent := Row;
  B.Align := TAlignLayout.Right;
  B.Width := 80;
  B.Margins.Rect := TRectF.Create(4, 4, 8, 4);
  B.Text := 'Cancel';
  B.OnClick := DialogCancel;

  B := TButton.Create(W);
  B.Parent := Row;
  B.Align := TAlignLayout.Right;
  B.Width := 80;
  B.Margins.Rect := TRectF.Create(4, 4, 0, 4);
  B.Text := 'OK';
  B.Default := True;
  B.OnClick := DialogOK;

  L := TLabel.Create(W);
  L.Parent := W.Client;
  L.Align := TAlignLayout.Top;
  L.Height := 26;
  L.Margins.Rect := TRectF.Create(8, 8, 8, 0);
  L.Text := APrompt;
  L.WordWrap := True;

  E := TEdit.Create(W);
  E.Parent := W.Client;
  E.Align := TAlignLayout.Top;
  E.Margins.Rect := TRectF.Create(8, 6, 8, 0);
  E.Text := ADefault;
  FDialogEdit := E;

  FDialogAccept := AOnAccept;
  Result := W;
end;

function TFormMain.Inform(const ACaption, AMessage: string): TRetroWindow;
var
  W: TRetroWindow;
  L: TLabel;
  Row: TLayout;
  B: TButton;
begin
  W := TrackWindow(FDesktop.CreateWindow(ACaption, 400, 170));
  W.ShowMax := False;
  W.ShowMin := False;
  W.Sizeable := False;
  FDialogWin := W;

  Row := TLayout.Create(W);
  Row.Parent := W.Client;
  Row.Align := TAlignLayout.Bottom;
  Row.Height := 34;

  B := TButton.Create(W);
  B.Parent := Row;
  B.Align := TAlignLayout.Right;
  B.Width := 80;
  B.Margins.Rect := TRectF.Create(4, 4, 8, 4);
  B.Text := 'OK';
  B.Default := True;
  B.OnClick := DialogCancel;

  L := TLabel.Create(W);
  L.Parent := W.Client;
  L.Align := TAlignLayout.Client;
  L.Margins.Rect := TRectF.Create(10, 10, 10, 4);
  L.Text := AMessage;
  L.WordWrap := True;

  FDialogAccept := nil;
  Result := W;
end;

function TFormMain.Confirm(const ACaption, AMessage: string;
  AOnYes: TNotifyEvent): TRetroWindow;
var
  W: TRetroWindow;
  L: TLabel;
  Row: TLayout;
  B: TButton;
begin
  W := TrackWindow(FDesktop.CreateWindow(ACaption, 380, 170));
  W.ShowMax := False;
  W.ShowMin := False;
  W.Sizeable := False;
  FDialogWin := W;

  Row := TLayout.Create(W);
  Row.Parent := W.Client;
  Row.Align := TAlignLayout.Bottom;
  Row.Height := 34;

  B := TButton.Create(W);
  B.Parent := Row;
  B.Align := TAlignLayout.Right;
  B.Width := 80;
  B.Margins.Rect := TRectF.Create(4, 4, 8, 4);
  B.Text := 'No';
  B.OnClick := DialogCancel;

  B := TButton.Create(W);
  B.Parent := Row;
  B.Align := TAlignLayout.Right;
  B.Width := 80;
  B.Margins.Rect := TRectF.Create(4, 4, 0, 4);
  B.Text := 'Yes';
  B.Default := True;
  B.OnClick := DialogOK;

  L := TLabel.Create(W);
  L.Parent := W.Client;
  L.Align := TAlignLayout.Client;
  L.Margins.Rect := TRectF.Create(10, 10, 10, 4);
  L.Text := AMessage;
  L.WordWrap := True;

  FDialogAccept := AOnYes;
  Result := W;
end;

procedure TFormMain.LibraryClick(Sender: TObject);
begin
  OpenLibrary;
end;

{ --------------------------------------------------------------- commands -- }

(* The Menu.

   A list in a small window rather than a native TPopupMenu: a native one
   arrives in the host OS's own chrome, which on a shell whose entire point
   is wearing a 1995 face is the one wrong-looking thing on screen. This is
   a TRetroWindow like every other, so it is skinned by the same .style.

   Rebuilt on every open because the bottom half is live: every project, and
   under each one its app. That is also the answer to "I built three apps
   and cannot find them" -- Notes, Calendar and the rest are ordinary
   projects with ordinary apps, and this is where you reach them without
   knowing that. *)
procedure TFormMain.MenuClick(Sender: TObject);
begin
  if FMenuWin <> nil then
  begin
    CloseMenu;      { second click on Menu closes it, as a Start button does }
    Exit;
  end;
  BuildMenu;
end;

procedure TFormMain.CloseMenu;
begin
  if FMenuWin <> nil then
  begin
    FMenuWin.Close;
    FMenuWin := nil;
  end;
end;

(* Build the Menu.

   Rows are BUTTONS in a scrolled layout, not a TListBox. A list box tracks
   a selection -- it highlights what you clicked and keeps highlighting it,
   with no notion of what the pointer is over -- so the menu had no hover
   focus, which is most of what makes a launcher feel like one. Buttons get
   rollover from the style engine, and every .style in the set paints its
   own period-correct hover, so this follows the skin instead of inventing
   a highlight colour that would be wrong in 26 looks out of 27.

   Rebuilt on every open because the bottom half is live: every project and
   its app. A menu showing yesterday's projects is worse than none. *)
procedure TFormMain.BuildMenu;
var
  I, H: Integer;
  Apps: TAppRow;
  Row: TProjectRow;
  Box: TVertScrollBox;
  Content: TLayout;
  Y: Single;

  procedure Item(const Caption, Action: string; Indent: Boolean);
  var
    B: TButton;
    L: Single;
  begin
    if Indent then L := 18 else L := 2;
    B := TButton.Create(FMenuWin);
    B.Parent := Content;
    B.Position.Point := PointF(L, Y);
    B.Width := 230 - L;
    B.Height := MenuRowHeight;
    B.Text := Caption;
    { Left-aligned like a menu, not centred like a dialog button. }
    B.StyledSettings := B.StyledSettings - [TStyledSetting.Other];
    B.TextSettings.HorzAlign := TTextAlign.Leading;
    { The row carries its own index, so there is no selection to consult
      and nothing to go stale if the menu is rebuilt underneath it. }
    B.Tag := FMenuActions.Count;
    B.OnClick := MenuPick;
    FMenuActions.Add(Action);
    Y := Y + MenuRowHeight + 1;
  end;

  procedure Sep;
  var
    Ln: TLine;
  begin
    Ln := TLine.Create(FMenuWin);
    Ln.Parent := Content;
    Ln.LineType := TLineType.Top;
    Ln.Position.Point := PointF(6, Y + 3);
    Ln.Width := 222;
    Ln.Height := 2;
    Y := Y + 9;
  end;

begin
  SetClientContext('Menu');
  if FMenuActions = nil then FMenuActions := TStringList.Create;
  FMenuActions.Clear;

  FMenuWin := TrackWindow(FDesktop.CreateWindow('PasClaw', 250, 420));
  FMenuWin.ShowMax := False;

  { Scrolled: the project list has no fixed length, and a menu taller than
    the screen is not a menu. }
  Box := TVertScrollBox.Create(FMenuWin);
  Box.Parent := FMenuWin.Client;
  Box.Align := TAlignLayout.Client;

  Content := TLayout.Create(FMenuWin);
  Content.Parent := Box;
  Content.Align := TAlignLayout.Top;
  Content.Width := 238;

  Y := 2;
  Item('Ask PasClaw',     'shell',      False);
  Item('Chat',            'chat',       False);
  Item('Browser',         'browser',    False);
  Item('Files',           'files',      False);
  Item('Library',         'library',    False);
  { Sessions live in the Library beside pages, which is right but not
    findable -- "where are my conversations" is not a question anyone
    answers with the word Library. Both entries, same window. }
  Item('Sessions',        'library',    False);
  Item('Log',             'log',        False);
  Item('Needs you',       'needs',      False);
  Item('Agents',          'agents',     False);
  Item('Software Factory', 'factory',   False);
  Item('Set up PasClaw...', 'setup',    False);
  Item('Agent Console',   'console',    False);
  Sep;
  Item('Projects',        'tree',       False);
  Item('New Project...',  'newproject', False);
  Item('Install the App Suite...', 'suite', False);
  Sep;

  { The live half: every project, with its app and its task list under it.
    This is how the seeded suite -- Notes, Calendar, Mail -- is reachable
    without knowing they are ordinary projects. }
  for I := 0 to High(FProjects) do
  begin
    Row := FProjects[I];
    { filed away: the board's "show archived" is where it is }
    if Row.Archived then Continue;
    Item(Row.Title, 'project:' + Row.Name, False);
    { Tasks under the project that owns them, so the level below a project
      is reachable in one gesture instead of Projects-then-find-the-row. }
    if Row.Tasks > 0 then
      Item(Format('Tasks (%d open of %d)', [Row.OpenTasks, Row.Tasks]),
           'tasks:' + Row.Name, True);
    if not Row.HasApp then Continue;
    { from the last board read: opening the menu makes no calls }
    if not BoardApp(Row.Name, Apps) then Continue;
    { Runnable, not "not servable": an app with no run command belongs on
      the open path even when its kind says otherwise. }
    if Apps.Runnable then
      Item(Apps.Name + '  (run)', 'run:' + Row.Name, True)
    else
      Item(Apps.Name, 'app:' + Row.Name, True);
  end;
  if Length(FProjects) > 0 then Sep;

  Item('Connect to PasClaw...', 'connect', False);
  Item('Switch Workspace...', 'pickws',  False);
  Item('New Workspace...',    'newws',   False);
  Item('Display Properties',  'display', False);
  { Says its current state rather than what it will do. A row reading
    "Notifications: on" is a fact you can check at a glance; one reading
    "Turn notifications off" makes you work out which way round it is. }
  if (FNotify <> nil) and FNotify.Supported then
    Item('Notifications: ' + IfThenStr(FNotifyOn, 'on', 'off'), 'notify', False)
  else
    Item('Notifications: unavailable', '', False);
  { What an agent may do on this screen without asking: click and type. }
  Item('Agent clicks and typing: ' + IfThenStr(FScreenAuto, 'allowed', 'ask first'),
       'screenauto', False);
  { What a finished reply sounds like, in every chat: a chooser. }
  Item('Reply audio: ' + ReplyAudioTitle(FReplyAudio), 'replyaudio', False);
  { Reading aloud with a voice of this computer's own, where it has one. }
  if Length(LocalVoiceEngines) > 0 then
    Item('Read aloud with: ' + IfThenStr(FLocalSpeak, 'this computer''s voice',
         'PasClaw''s voice'), 'localspeak', False);
  { Whether the agent may see this computer's screen, or use it too. }
  if FComputer <> nil then
    Item('This computer: ' + CuWord, 'thiscomputer', False)
  else
    Item('This computer: Windows only', '', False);
  { the global hotkey and the tray (PasClaw.Client.Summon) }
  if SummonSupported then
  begin
    if SummonChordOff(FSummonChord) then
      Item('Ask hotkey: off', 'hotkey', False)
    else if (FSummon <> nil) and (FSummon.HotkeyText = '') then
      Item('Ask hotkey: ' + FSummonChord + ' (taken by another app)',
           'hotkey', False)
    else
      Item('Ask hotkey: ' + FSummonChord, 'hotkey', False);
    { "Keep running in the tray when closed", short enough for the Menu }
    Item('Keep in tray on close: ' + IfThenStr(FKeepInTray, 'on', 'off'),
         'keeptray', False);
  end
  else
    Item('Ask hotkey and tray: not on this system yet', '', False);

  Content.Height := Y + 4;

  { Bottom-left, where a launcher belongs, and only as tall as it needs. }
  H := Round(Y) + 44;
  if H > Round(FDesktop.Height) - 60 then H := Round(FDesktop.Height) - 60;
  if H < 140 then H := 140;
  FMenuWin.Height := H;
  FMenuWin.Position.Point := PointF(8, FDesktop.Height - H - 44);
end;

procedure TFormMain.MenuPick(Sender: TObject);
var
  Idx, I: Integer;
  Action, Arg: string;
begin
  if not (Sender is TButton) then Exit;
  Idx := TButton(Sender).Tag;
  if (FMenuActions = nil) or (Idx < 0) or (Idx >= FMenuActions.Count) then Exit;
  Action := FMenuActions[Idx];
  if Action = '' then Exit;

  Arg := '';
  I := Pos(':', Action);
  if I > 0 then
  begin
    Arg := Copy(Action, I + 1, MaxInt);
    Action := Copy(Action, 1, I - 1);
  end;

  { Close first: every branch below opens a window, and the menu should be
    gone by the time it appears. }
  CloseMenu;

  if Action = 'chat' then OpenPlainChat
  else if Action = 'browser' then OpenBrowser('')
  else if Action = 'files' then OpenFiles
  else if Action = 'library' then OpenLibrary
  else if Action = 'log' then OpenLog
  else if Action = 'needs' then OpenNeedsYou
  else if Action = 'shell' then OpenShell
  else if Action = 'agents' then OpenAgents
  else if Action = 'factory' then OpenFactory('')
  else if Action = 'console' then OpenConsole
  else if Action = 'setup' then OpenSetup
  else if Action = 'connect' then OpenConnect('')
  else if Action = 'tree' then OpenTree
  else if (Action = 'tasks') and (Arg <> '') then OpenTreeAt(Arg)
  else if Action = 'newproject' then NewProjectClick(nil)
  else if Action = 'suite' then InstallSuiteClick(nil)
  else if Action = 'pickws' then PickWorkspaceClick(nil)
  else if Action = 'newws' then NewWorkspaceClick(nil)
  else if Action = 'display' then OpenDisplayProperties
  else if Action = 'notify' then ToggleNotifications
  else if Action = 'screenauto' then ToggleScreenAuto
  else if Action = 'replyaudio' then OpenReplyAudio
  else if Action = 'localspeak' then ToggleLocalSpeak
  else if Action = 'thiscomputer' then OpenThisComputer
  else if Action = 'hotkey' then SummonHotkeyClick
  else if Action = 'keeptray' then ToggleKeepInTray
  else if (Action = 'project') and (Arg <> '') then OpenChat(Arg)
  else if (Action = 'app') and (Arg <> '') then OpenApp(Arg)
  else if (Action = 'run') and (Arg <> '') then OpenRun(Arg);
end;

procedure TFormMain.OpenDisplayProperties;
begin
  if FStylePicker = nil then
    BuildStylePicker;
  if FStylePicker <> nil then
    FStylePicker.Restore;
end;

(* A chat with no project attached.

   Every other chat window here is a BUILDER: it sends a system prompt that
   says "your deliverable is an app in this project's directory", which is
   the right default for a desktop whose premise is software-not-text, and
   the wrong one for "what is the syntax for a Pascal set". This is the
   plain one -- no project, no builder prompt, just a conversation. It uses
   the reserved key below so it cannot collide with a project named 'chat'
   (project names are slugs and cannot contain a colon). *)
procedure TFormMain.OpenPlainChat;
begin
  OpenChat(PlainChatKey);
end;

procedure TFormMain.PickWorkspaceClick(Sender: TObject);
begin
  { Fetch first and open the dialog with the answer, rather than opening it
    against whatever the last refresh left behind. Refreshing is a round
    trip now, so reading FWorkspaces on the next line would read the OLD
    list -- the exact bug that turning a call asynchronous introduces if the
    caller is not moved with it. }
  Async('Workspaces',
    procedure
    begin
      FWorkspaces := FClient.Workspaces;
    end,
    procedure
    var
      I: Integer;
      Menu: string;
    begin
      ApplyWorkspaces;
      if Length(FWorkspaces) = 0 then Exit;
      Menu := '';
      for I := 0 to High(FWorkspaces) do
      begin
        Menu := Menu + IntToStr(FWorkspaces[I].Slot) + ': ' +
                FWorkspaces[I].Label_;
        if FWorkspaces[I].Active then Menu := Menu + ' (current)';
        Menu := Menu + sLineBreak;
      end;
      { A workspace is a wall, not a view -- name the consequence in the
        prompt rather than after the fact. }
      AskText('Switch Workspace',
              'This changes what PasClaw remembers: memory, sessions, skills' +
              sLineBreak + 'and files are all per workspace.' + sLineBreak +
              sLineBreak + Menu + 'Number:',
              '', PickWorkspaceAccepted);
    end);
end;

procedure TFormMain.PickWorkspaceAccepted(Sender: TObject);
var
  I, Slot: Integer;
begin
  if FDialogEdit = nil then Exit;
  Slot := StrToIntDef(Trim(FDialogEdit.Text), 0);
  DialogCancel(Sender);
  if Slot <= 0 then Exit;
  for I := 0 to High(FWorkspaces) do
    if (FWorkspaces[I].Slot = Slot) and (not FWorkspaces[I].Active) then
    begin
      SwitchToWorkspace(FWorkspaces[I].Name);
      Exit;
    end;
end;

(* Switching workspace is four round trips with the desktop torn down in the
   middle, so on the UI thread it was the longest freeze in the app that was
   not a chat turn -- and it happened with every window already closed, which
   is the worst possible moment to stop repainting.

   Shared by the menu and by Ctrl+Alt+Right rather than written twice: the
   two had already drifted once, and a switch that half-works from one of
   them is a workspace showing another workspace's windows. *)
procedure TFormMain.SwitchToWorkspace(const Name_: string);
var
  Ok: Boolean;
  Err, State, Leaving: string;
  Rows: TProjectRows;
  Detail: TBoardDetails;
begin
  (* The departing layout is written IN THE SAME WORKER, before the switch.

     /v1/desktop/state is scoped to whichever workspace is active when it
     arrives. Saving asynchronously and then activating meant the two were
     racing: a slow PUT could land after the activation and write the OLD
     workspace's windows into the NEW one -- and the DesktopState read below
     would then restore that. A workspace switch would corrupt the
     workspace you switched to.

     So the body is captured here, on the UI thread, while the windows still
     exist, and sent by the worker as its first act. Ordering by putting
     both in one thread, rather than by hoping. *)
  Leaving := CaptureDesktopState;
  CloseAllWindows;
  FVersions.Clear;
  Ok := False;
  Err := '';
  State := '';
  Async('Workspace',
    procedure
    begin
      if Leaving <> '' then FClient.SetDesktopStateFor(0, Leaving);
      Ok := FClient.ActivateWorkspace(Name_);
      if not Ok then
      begin
        Err := FClient.LastError;
        Exit;
      end;
      { Fetched here rather than by RestoreDesktopState below, so the whole
        switch is ONE trip off the UI thread instead of one plus another. }
      FWorkspaces := FClient.Workspaces;
      Rows := FClient.Projects(FShowArchived, FArchivedCount);
      { every window was just closed: the tree reads tasks when it reopens }
      Detail := ReadBoardDetail(Rows, False);
      State := FClient.DesktopState;
      { desktops belong to a workspace: the one arrived in has its own }
      if not FClient.Desktops(FDeskCur, FDeskCount) then FDeskCount := 0;
    end,
    procedure
    begin
      if not Ok then
      begin
        Say('Could not switch workspace: ' + Err);
        Exit;
      end;
      ApplyWorkspaces;
      TakeBoard(Rows, Detail, False);
      ApplyProjects;
      PaintPager;
      RestoreDesktopStateFrom(State);
      { decisions and reviews belong to a workspace }
      LoadNeedsYou;
    end);
end;

procedure TFormMain.NewWorkspaceClick(Sender: TObject);
begin
  AskText('New Workspace', 'What should this workspace be called?', '',
          NewWorkspaceAccepted);
end;

procedure TFormMain.NewWorkspaceAccepted(Sender: TObject);
var
  Name_, Created, Err: string;
begin
  if FDialogEdit = nil then Exit;
  Name_ := Trim(FDialogEdit.Text);
  DialogCancel(Sender);
  if Name_ = '' then Exit;
  Created := '';
  Err := '';
  Async('Workspaces',
    procedure
    begin
      Created := FClient.CreateWorkspace(Name_);
      if Created = '' then Err := FClient.LastError;
    end,
    procedure
    begin
      if Created = '' then
      begin
        Say('Could not create workspace: ' + Err);
        Exit;
      end;
      RefreshWorkspaces;
      Say('Workspace "' + Name_ + '" created. Switch to it from the Menu.');
    end);
end;

procedure TFormMain.NewProjectClick(Sender: TObject);
begin
  AskText('New Project', 'What should this project be called?', '',
          NewProjectAccepted);
end;

procedure TFormMain.NewProjectAccepted(Sender: TObject);
var
  Title, Slug, Err: string;
begin
  if FDialogEdit = nil then Exit;
  Title := Trim(FDialogEdit.Text);
  if Title = '' then Exit;
  Slug := '';
  Err := '';
  Async('Board',
    procedure
    begin
      Slug := FClient.CreateProject(Title);
      if Slug = '' then Err := FClient.LastError;
    end,
    procedure
    begin
      if Slug = '' then
      begin
        Say('Could not create the project: ' + Err);
        Exit;
      end;
      RefreshProjects;
      OpenChat(Slug);
    end);
end;

procedure TFormMain.RefreshClick(Sender: TObject);
begin
  RefreshWorkspaces;
  RefreshProjects;
end;

(* Tear down every window and forget every handle to one.

   Three call sites needed this and each kept its own list of fields to nil,
   which is a bug waiting for the next window kind: miss one and it becomes
   a dangling pointer the next Restore walks into. One place to update.

   FRestoring is held for the duration so the closes cannot mark the layout
   dirty -- the layout was already saved, deliberately, to a named desk. *)
procedure TFormMain.CloseAllWindows;
var
  WasRestoring: Boolean;
  W: TRetroWindow;
begin
  WasRestoring := FRestoring;
  FRestoring := True;
  try
    while FDesktop.WindowCount > 0 do
    begin
      W := FDesktop.Windows[0];
      (* The window's bookkeeping, NOW. RemoveWindow defers the free -- a
         close is usually a click on the window's own button -- and its
         Notification comes with the free, later: after this has cleared
         the dictionaries Notification matches a window against, and after
         the arriving desk may have opened new windows in the fields. So a
         field this list below forgot was left pointing at a freed window.
         FStatus was one: switch to a desk with no Projects window and the
         next status line was written into a freed label. Notification is
         the one place that knows every window's fields; running it here
         makes the list below a backstop rather than the whole of it. The
         second call, at the free, finds nothing left to match. *)
      Notification(W, TOperation.opRemove);
      W.Close;
    end;
  finally
    FRestoring := WasRestoring;
  end;
  FChatWins.Clear; FChatLogs.Clear; FChatInputs.Clear; FChatHistory.Clear;
  FChatRecall.Clear;
  FChatSuggest.Clear;
  FChatSuggestPrompt.Clear;
  FChatFlows.Clear; FChatPainted.Clear; FChatTurns.Clear; FChatStatus.Clear;
  FAppWins.Clear;
  FAppBrowsers.Clear;
  FAppPageUrls.Clear;
  FAppHeldBars.Clear;
  FTaskWins.Clear;
  FArchiveToggle := nil;
  FAppUpdateLock.Acquire;
  try
    FAppDirty.Clear;
  finally
    FAppUpdateLock.Release;
  end;
  FRunWins.Clear; FRunLogs.Clear; FRunHeads.Clear;
  FStylePicker := nil; FStyleList := nil; FSkinList := nil;
  FLibraryWin := nil; FLibraryList := nil;
  FTreeWin := nil; FTree := nil; FStatus := nil;
  FLogWin := nil; FLogMemo := nil;
  FFilesWin := nil; FFilesList := nil; FFilesPath := nil;
  FHexWin := nil; FHexMemo := nil;
  FBrowserWin := nil; FBrowserQuery := nil; FBrowserStatus := nil;
  FBrowserSearch := nil; FBrowserDeep := nil; FBrowserPromote := nil;
  FBrowserNew := nil; FBrowserTabs := nil;
  FBrowserView := nil; FCurrentPage := '';
  if FBrowserTabPages <> nil then FBrowserTabPages.Clear;
  FProgressWin := nil; FProgressText := nil;
  FVersionWin := nil;
  FMenuWin := nil;
  { The layout is now empty by construction; do not let that be written
    over the desk we are about to arrive at before it is restored. }
  FLayoutDirty := False;
  FPlacesSeen := '';
  FPlacesSaved := '';
end;

procedure TFormMain.IconOpen(Sender: TObject);
var
  Idx: Integer;
begin
  Idx := (Sender as TComponent).Tag;
  if (Idx < 0) or (Idx > High(FProjects)) then Exit;
  { Open means "show me the thing": the app when there is one, otherwise the
    conversation that will build it. }
  if FProjects[Idx].HasApp and FProjects[Idx].AppReady then
    OpenApp(FProjects[Idx].Name)
  else
    OpenChat(FProjects[Idx].Name);
end;

procedure TFormMain.OpenTreeAt(const Project: string);
var
  I: Integer;
  Item: TTreeViewItem;
begin
  OpenTree;
  if FTree = nil then Exit;
  for I := 0 to FTree.Count - 1 do
  begin
    Item := FTree.Items[I];
    if (Item = nil) or not (Item.TagObject is TNodeRef) then Continue;
    if TNodeRef(Item.TagObject).Project <> Project then Continue;
    Item.IsExpanded := True;
    FTree.Selected := Item;
    Exit;
  end;
end;

function TFormMain.SelectedRef(out Ref: TNodeRef): Boolean;
begin
  Ref := nil;
  Result := (FTree <> nil) and (FTree.Selected <> nil) and
            (FTree.Selected.TagObject is TNodeRef);
  if Result then Ref := TNodeRef(FTree.Selected.TagObject);
end;

{ Double-click and the Open button are the same act, so they are the same
  code -- the two drifting apart is exactly how a tree ends up with a menu
  that does something subtly different from the row it names. }
procedure TFormMain.OpenSelected;
var
  Ref: TNodeRef;
begin
  if not SelectedRef(Ref) then Exit;
  case Ref.Kind of
    nkProject:
      if Ref.HasApp then OpenApp(Ref.Project) else OpenChat(Ref.Project);
    nkApp:
      { Runnable, not "is it a page": an app the runner would refuse must go
        down the open path, or the Run window opens on a dead button. }
      if Ref.Runnable then OpenRun(Ref.Project) else OpenApp(Ref.Project);
    { what the task is held to, what was claimed, what was decided }
    nkTask: OpenTaskDetail(Ref.Project, Ref.TaskId);
    nkJob:  OpenJobLog(Ref.Project, Ref.TaskId, Ref.JobId);
  end;
end;

procedure TFormMain.TreeDblClick(Sender: TObject);
begin
  OpenSelected;
end;

procedure TFormMain.TreeOpenClick(Sender: TObject);
begin
  OpenSelected;
end;

procedure TFormMain.TreeNewTaskClick(Sender: TObject);
var
  Ref: TNodeRef;
begin
  if not SelectedRef(Ref) then
  begin
    Say('Select a project first.');
    Exit;
  end;
  { Every node knows its project, so a task can be added with a job selected
    -- the tree is a hierarchy and asking the user to click the right level
    of it first is a rule with no reason behind it. }
  { a task is more than a title on a board a team works: who owns it, what
    the verdict checks, what it waits on -- the form, not a one-line prompt }
  OpenTaskForm(Ref.Project, '');
end;

(* Run Task -- the step the desktop was missing.

   A task with no way to start it is a note to self. This is what opens a
   job under it: the gateway spawns the turn on its own thread and answers
   as soon as the job exists, so the tree fills in through desktop events
   rather than this call sitting on the UI thread for the whole turn.

   The prompt is optional. Left empty the agent works from the task's own
   title and notes, which is the common case and the reason the task was
   written down in the first place. *)
procedure TFormMain.TreeRunTaskClick(Sender: TObject);
var
  Ref: TNodeRef;
begin
  if not SelectedRef(Ref) then Exit;
  if Ref.TaskId = '' then
  begin
    Say('Select a task (or a job under one) to run.');
    Exit;
  end;
  FTreeProject := Ref.Project;
  FTreeTask := Ref.TaskId;
  AskText('Run task', 'Anything to add? Leave it empty to work from the ' +
          'task itself.', '', TreeRunTaskAccepted);
end;

procedure TFormMain.TreeRunTaskAccepted(Sender: TObject);
var
  Prompt, JobId, Err, Project, Task: string;
  Ok: Boolean;
begin
  if (FTreeProject = '') or (FTreeTask = '') then Exit;
  Prompt := '';
  if FDialogEdit <> nil then Prompt := Trim(FDialogEdit.Text);
  Project := FTreeProject;
  Task := FTreeTask;
  JobId := '';
  Err := '';
  Ok := False;
  Async('Board',
    procedure
    begin
      Ok := FClient.RunTask(Project, Task, Prompt, JobId, Err);
    end,
    procedure
    begin
      if not Ok then
      begin
        Say('Could not start it: ' + Err);
        Exit;
      end;
      Say(Format('%s/%s -- job %s started', [Project, Task, JobId]));
      RefreshProjects;
    end);
end;

{ todo -> active -> done -> todo. A cycle rather than a menu because there
  are three states and the button says which one is next by what it does. }
procedure TFormMain.TreeStatusClick(Sender: TObject);
var
  Ref: TNodeRef;
  Next, Project, Task, Err: string;
  Ok: Boolean;
begin
  if not SelectedRef(Ref) then Exit;
  if Ref.TaskId = '' then
  begin
    Say('Select a task to change its status.');
    Exit;
  end;
  { Read the current status and write the next one in ONE trip: two calls
    on a click is two stalls, and the tree ref they depend on can be freed
    by a board refresh between them. }
  Project := Ref.Project;
  Task := Ref.TaskId;
  Next := 'active';
  Ok := False;
  Err := '';
  Async('Board',
    procedure
    var
      Tasks: TTaskRows;
      J: Integer;
    begin
      Tasks := FClient.Tasks(Project);
      for J := 0 to High(Tasks) do
        if Tasks[J].Id = Task then
        begin
          if Tasks[J].Status = 'todo' then Next := 'active'
          else if Tasks[J].Status = 'active' then Next := 'done'
          { a submission waits for a verdict, which says why: not a cycle }
          else if Tasks[J].Status = 'review' then Next := ''
          else Next := 'todo';
          Break;
        end;
      if Next = '' then Exit;
      Ok := FClient.UpdateTaskStatus(Project, Task, Next);
      if not Ok then Err := FClient.LastError;
    end,
    procedure
    begin
      if Next = '' then
      begin
        Say(Task + ' is waiting for a verdict: open it to accept or reject it.');
        Exit;
      end;
      if not Ok then
      begin
        Say('Could not update it: ' + Err);
        Exit;
      end;
      Say(Task + ' is now ' + Next);
      RefreshProjects;
    end);
end;

procedure TFormMain.TreeRenameClick(Sender: TObject);
var
  Ref: TNodeRef;
  Row: TProjectRow;
  Current: string;
begin
  if not SelectedRef(Ref) then Exit;
  FTreeProject := Ref.Project;
  Current := Ref.Project;
  if ProjectByName(Ref.Project, Row) then Current := Row.Title;
  AskText('Rename project', 'Title for ' + Ref.Project, Current,
          TreeRenameAccepted);
end;

procedure TFormMain.TreeRenameAccepted(Sender: TObject);
var
  Title, Project, Err: string;
  Ok: Boolean;
begin
  if (FDialogEdit = nil) or (FTreeProject = '') then Exit;
  Title := Trim(FDialogEdit.Text);
  if Title = '' then Exit;
  { The TITLE changes; the name -- the slug everything on disk is keyed by
    -- does not. Renaming the key would break every window, task path and
    app URL already pointing at it. }
  Project := FTreeProject;
  Ok := False;
  Err := '';
  Async('Board',
    procedure
    begin
      Ok := FClient.UpdateProject(Project, Title, '');
      if not Ok then Err := FClient.LastError;
    end,
    procedure
    begin
      if not Ok then
      begin
        Say('Could not rename it: ' + Err);
        Exit;
      end;
      RefreshProjects;
    end);
end;

procedure TFormMain.TreeDeleteClick(Sender: TObject);
var
  Ref: TNodeRef;
begin
  if not SelectedRef(Ref) then Exit;
  FTreeProject := Ref.Project;
  Confirm('Delete project',
    Format('Delete "%s" and everything under it -- its tasks, jobs and app?' +
           sLineBreak + sLineBreak + 'This cannot be undone.', [Ref.Project]),
    TreeDeleteConfirmed);
end;

procedure TFormMain.TreeDeleteConfirmed(Sender: TObject);
var
  Name, Err: string;
  Ok: Boolean;
begin
  Name := FTreeProject;
  FTreeProject := '';
  if Name = '' then Exit;
  Ok := False;
  Err := '';
  { The route stops a running app before removing the project, so this one
    can legitimately take a moment. }
  Async('Board',
    procedure
    begin
      Ok := FClient.DeleteProject(Name);
      if not Ok then Err := FClient.LastError;
    end,
    procedure
    begin
      if not Ok then
      begin
        Say('Could not delete it: ' + Err);
        Exit;
      end;
      Say('Deleted ' + Name);
      RefreshProjects;
    end);
end;

procedure TFormMain.TreeOpenAppSourceClick(Sender: TObject);
var
  Ref: TNodeRef;
begin
  if not SelectedRef(Ref) then Exit;
  OpenAppSource(Ref.Project);
end;

(* Edit the app's source.

   The entry file the manifest declares -- index.html, main.py -- read and
   written through the same pair artifact versions use. One file, not the
   directory: the manifest names an entry, and an editor that let you
   silently create files beside it would be a file manager wearing the wrong
   name.

   The manifest itself is deliberately not editable here. It carries the
   declared network permissions, and a window that let those be widened
   without the agent's involvement would undo the point of showing them
   before an app opens. Ask PasClaw to change the manifest. *)
procedure TFormMain.OpenAppSource(const Project: string);
var
  App: TAppRow;
  Body: string;
  Ok: Boolean;
begin
  SetClientContext('App source: ' + Project);

  (* An editor already open is not something to throw away.

     This closed the previous one outright and reloaded the gateway's copy,
     so pressing Edit App twice -- or once more on the project you were
     already editing -- silently discarded whatever you had typed. Nothing
     warned, and there was nothing to undo it with.

     Same project: focus what is already there. The body on screen is the
     one being worked on, and replacing it with the saved copy is the
     destructive reading of "open this". *)
  if (FAppSrcWin <> nil) and (FAppSrcProject = Project) then
  begin
    FAppSrcWin.Restore;
    Exit;
  end;

  { A different project, with unsaved work in the window: ask, rather than
    deciding on the user's behalf. The answer arrives asynchronously, so the
    open resumes in AppSourceDiscarded. }
  if AppSourceDirty then
  begin
    FPendingSrcProject := Project;
    Confirm('Unsaved changes',
      Format('"%s" has edits that have not been saved.' + sLineBreak +
             sLineBreak + 'Open %s and lose them?',
             [FAppSrcProject, Project]),
      AppSourceDiscarded);
    Exit;
  end;

  { Manifest AND body in one trip -- two calls on a click is two stalls. }
  Ok := False;
  Body := '';
  Async('App source: ' + Project,
    procedure
    begin
      Ok := FClient.App(Project, App) and App.Exists;
      if Ok then Body := FClient.AppEntry(Project);
    end,
    procedure
    begin
      if not Ok then
      begin
        Say(Project + ' has no app yet -- ask PasClaw to build one.');
        Exit;
      end;
      BuildAppSourceWindow(Project, App, Body);
    end);
end;

procedure TFormMain.BuildAppSourceWindow(const Project: string;
  const App: TAppRow; const Body: string);
var
  Head: TLabel;
  Bar: TLayout;
  B: TButton;
  Old: TRetroWindow;
begin
  { Let go of the previous editor BEFORE closing it. Closing arrives back
    through Notification, and if that ran after the new window was already in
    the field it would clear the one just opened. }
  Old := FAppSrcWin;
  FAppSrcWin := nil;
  FAppSrcMemo := nil;
  FAppSrcLoaded := '';
  if Old <> nil then Old.Close;

  FAppSrcProject := Project;
  FAppSrcWin := TrackWindow(FDesktop.CreateWindow(
    Project + ' -- ' + App.Entry, 560, 420));
  MarkLayoutDirty;

  Head := TLabel.Create(FAppSrcWin);
  Head.Parent := FAppSrcWin.Client;
  Head.Align := TAlignLayout.Top;
  Head.Height := 34;
  Head.Margins.Rect := TRectF.Create(8, 4, 8, 0);
  Head.WordWrap := True;
  Head.Text := Format('%s   kind=%s   entry=%s%s',
    [App.Name, App.Kind, App.Entry,
     IfThenStr(App.Network <> '', '   network=' + App.Network, '')]);

  Bar := TLayout.Create(FAppSrcWin);
  Bar.Parent := FAppSrcWin.Client;
  Bar.Align := TAlignLayout.Bottom;
  Bar.Height := 30;

  B := TButton.Create(FAppSrcWin);
  B.Parent := Bar;
  B.Align := TAlignLayout.Left;
  B.Width := 70;
  B.Margins.Rect := TRectF.Create(4, 2, 0, 2);
  B.Text := 'Save';
  B.OnClick := AppSourceSaveClick;

  FAppSrcMemo := TMemo.Create(FAppSrcWin);
  FAppSrcMemo.Parent := FAppSrcWin.Client;
  FAppSrcMemo.Align := TAlignLayout.Client;
  FAppSrcMemo.Text := Body;
  { What was loaded, so "has this been edited" is a comparison rather than a
    guess. FMX's TMemo has no dependable Modified flag to lean on, and the
    body is small enough that holding a second copy costs nothing. }
  FAppSrcLoaded := FAppSrcMemo.Text;
end;

{ True when the open editor holds something that is not on disk. }
function TFormMain.AppSourceDirty: Boolean;
begin
  Result := (FAppSrcWin <> nil) and (FAppSrcMemo <> nil) and
            (FAppSrcMemo.Text <> FAppSrcLoaded);
end;

{ Yes on the unsaved-changes dialog: the edits are forfeit, so drop the
  comparison point and open the other project as if nothing had been typed. }
procedure TFormMain.AppSourceDiscarded(Sender: TObject);
var
  Project: string;
begin
  Project := FPendingSrcProject;
  FPendingSrcProject := '';
  if Project = '' then Exit;
  if FAppSrcMemo <> nil then FAppSrcLoaded := FAppSrcMemo.Text;
  OpenAppSource(Project);
end;

procedure TFormMain.AppSourceSaveClick(Sender: TObject);
var
  Project, Body, Err, Prev: string;
  Ok: Boolean;
begin
  if (FAppSrcMemo = nil) or (FAppSrcProject = '') then Exit;
  Project := FAppSrcProject;
  Body := FAppSrcMemo.Text;
  Ok := False;
  Err := '';
  Prev := '';
  Async('App source: ' + Project,
    procedure
    begin
      { Capture first: the saved body becomes a version like any turn's
        would, so an edit that breaks the app is as recoverable as one the
        agent made. Both calls in the one worker, in that order; the
        version list itself is the UI thread's, so kept below. }
      Prev := FClient.AppEntry(Project);
      Ok := FClient.PutAppEntry(Project, Body);
      if not Ok then Err := FClient.LastError;
    end,
    procedure
    begin
      CaptureVersion(Project, Prev);
      if not Ok then
      begin
        Say('Could not save it: ' + Err);
        Exit;
      end;
      { Saved is the new baseline, or the window would go on claiming edits
        it has already written -- but only if this is still the same body in
        the same editor, since the user can type while a save is on the
        wire. }
      if (FAppSrcMemo <> nil) and (FAppSrcProject = Project) and
         (FAppSrcMemo.Text = Body) then
        FAppSrcLoaded := Body;
      Say('Saved ' + Project);
    end);
end;

{ ------------------------------------------------------------- live board -- }

type
  { Runs TPasClawClient.WatchEvents, which blocks. Terminating the thread
    stops the subscription through the callback's Stop flag. }
  TEventWatchThread = class(TThread)
  private
    FForm: TFormMain;
  protected
    procedure Execute; override;
  public
    constructor Create(AForm: TFormMain);
  end;

  { The same pattern for /v1/logs. Only alive while the Log window is open:
    an idle subscription costs the gateway a held connection, and nobody is
    reading it. }
  TLogWatchThread = class(TThread)
  private
    FForm: TFormMain;
  protected
    procedure Execute; override;
  public
    constructor Create(AForm: TFormMain);
  end;

constructor TEventWatchThread.Create(AForm: TFormMain);
begin
  inherited Create(True);
  FForm := AForm;
  FreeOnTerminate := False;
end;

procedure TEventWatchThread.Execute;
var
  Naps: Integer;
begin
  while not Terminated do
  begin
    { WatchEvents returns when the connection drops. Reconnect, because a
      gateway restart should not leave the desktop silently stale. }
    try
      FForm.FClient.WatchEvents(FForm.OnDesktopEvent);
    except
      { a dead gateway is not an error worth a dialog -- retry quietly }
    end;
    if Terminated then Break;
    { Sliced, not one Sleep(3000): a Terminate arriving at the start of the
      pause would otherwise still hold the joiner for three seconds, and
      "closing takes a moment" is how a close button stops being trusted. }
    for Naps := 1 to 30 do
    begin
      if Terminated then Break;
      Sleep(100);
    end;
  end;
end;

constructor TLogWatchThread.Create(AForm: TFormMain);
begin
  inherited Create(True);
  FForm := AForm;
  FreeOnTerminate := False;
end;

procedure TLogWatchThread.Execute;
var
  Naps: Integer;
begin
  while not Terminated do
  begin
    try
      FForm.FClient.WatchLogs(FForm.LogLine);
    except
      { same deal as events: a dead gateway is a retry, not a dialog }
    end;
    if Terminated then Break;
    for Naps := 1 to 30 do
    begin
      if Terminated then Break;
      Sleep(100);
    end;
  end;
end;

(* The Log window.

   /v1/logs is the gateway's own ring buffer replayed and then tailed live,
   which is the same thing `pasclaw gateway` prints to its terminal -- worth
   having on the desktop when the gateway is on another machine, or started
   by something that swallowed its output.

   What it CANNOT do is show more than the gateway recorded. Log level is a
   server-side filter applied before the buffer, so a debug line that was
   never emitted cannot be recovered by asking differently here. The header
   says so, because the alternative is a level control that appears to do
   something and does not. *)
procedure TFormMain.OpenLog;
var
  Head: TLabel;
begin
  if FLogWin <> nil then
  begin
    FLogWin.Restore;
    Exit;
  end;
  FLogWin := TrackWindow(FDesktop.CreateWindow('Log', 620, 380));
  MarkLayoutDirty;

  Head := TLabel.Create(FLogWin);
  Head.Parent := FLogWin.Client;
  Head.Align := TAlignLayout.Top;
  Head.Height := 32;
  Head.WordWrap := True;
  Head.Text := 'Live from the gateway. Debug lines appear here only when ' +
               'the GATEWAY runs at debug -- set gateway.log_level to ' +
               '"debug" in config.json and restart it.';

  FLogMemo := TMemo.Create(FLogWin);
  FLogMemo.Parent := FLogWin.Client;
  FLogMemo.Align := TAlignLayout.Client;
  FLogMemo.ReadOnly := True;
  FLogMemo.WordWrap := False;

  if FLogPending = nil then FLogPending := TStringList.Create;
  if FLogLock = nil then FLogLock := TCriticalSection.Create;
  FLogStop := False;
  if FLogThread = nil then
  begin
    { Same rule as the event stream: arm before the thread exists. The Log
      window is opened and closed repeatedly, so this one really does get
      cancelled and restarted. }
    FClient.BeginLogs;
    FLogThread := TLogWatchThread.Create(Self);
    FLogThread.Start;
  end;
end;

(* Queue one line for the Log window.

   Called from several threads -- the gateway tail has its own, a research
   turn traces from another -- so this only appends. Kind and Origin travel
   with the text rather than being rendered in, because whether a line needs
   a segment header depends on what came immediately before it, and that is
   only knowable once the interleaving is settled. *)
procedure TFormMain.QueueLogEntry(const Kind, Origin, Text_: string);
begin
  if (FLogLock = nil) or (FLogPending = nil) then Exit;
  FLogLock.Acquire;
  try
    FLogPending.Add(Kind + #9 + Origin + #9 + Text_);
    { A busy gateway can outrun the timer; the window is a tail, so dropping
      the oldest queued lines beats growing without bound. }
    while FLogPending.Count > 2000 do FLogPending.Delete(0);
  finally
    FLogLock.Release;
  end;
end;

procedure TFormMain.LogLine(const Level, Text_: string; var Stop: Boolean);
begin
  { Worker thread. Queue and return -- the timer paints. }
  Stop := FLogStop or FClosing;
  if Stop then Exit;
  QueueLogEntry('S', '', '[' + Level + '] ' + Text_);
end;

(* Every request the client makes, as it completes.

   This is the half the gateway's own log cannot give you. Its log is
   filtered server-side before anything is recorded, so a client cannot ask
   it for more; and even at debug it reports what the SERVER did, never
   which window wanted it. Here the origin is known exactly, because the
   caller set it before making the call.

   Runs on whichever thread made the request, so it queues like the rest. *)
procedure TFormMain.ClientTrace(const Origin, Method, Path: string;
  Status, Millis: Integer; const Note: string);
var
  Line: string;
begin
  if FClosing then Exit;
  Line := Format('%-6s %s', [Method, Path]);
  if Status > 0 then
    Line := Line + '  ' + IntToStr(Status)
  else
    Line := Line + '  ---';        { never got an answer }
  Line := Line + Format('  %dms', [Millis]);
  if Trim(Note) <> '' then Line := Line + '  ' + Note;
  QueueLogEntry('C', Origin, Line);
end;

procedure TFormMain.DrainLogLines;
var
  Batch: TStringList;
  I, T1, T2: Integer;
  Entry, Kind, Origin, Text_, Rest, Seg: string;
begin
  if (FLogLock = nil) or (FLogPending = nil) then Exit;
  if FLogMemo = nil then Exit;
  Batch := TStringList.Create;
  try
    FLogLock.Acquire;
    try
      if FLogPending.Count = 0 then Exit;
      Batch.Assign(FLogPending);
      FLogPending.Clear;
    finally
      FLogLock.Release;
    end;
    FLogMemo.Lines.BeginUpdate;
    try
      for I := 0 to Batch.Count - 1 do
      begin
        Entry := Batch[I];
        { kind TAB origin TAB text -- see QueueLogEntry }
        T1 := Pos(#9, Entry);
        if T1 = 0 then Continue;
        Kind := Copy(Entry, 1, T1 - 1);
        Rest := Copy(Entry, T1 + 1, MaxInt);
        T2 := Pos(#9, Rest);
        if T2 = 0 then Continue;
        Origin := Copy(Rest, 1, T2 - 1);
        Text_ := Copy(Rest, T2 + 1, MaxInt);

        (* Segment blocks. Client traffic is grouped under whoever made it
           and gateway lines under the gateway, with a header only when the
           source actually changes -- a header per line would be noise, and
           none at all is the undifferentiated stream this exists to
           replace. *)
        if Kind = 'S' then Seg := 'gateway'
        else if Origin = '' then Seg := 'client'
        else Seg := Origin;
        if Seg <> FLogSegment then
        begin
          FLogSegment := Seg;
          FLogMemo.Lines.Add('');
          if Length(Seg) < 58 then
            FLogMemo.Lines.Add('---- ' + Seg + ' ' +
              StringOfChar('-', 58 - Length(Seg)))
          else
            FLogMemo.Lines.Add('---- ' + Seg + ' ----');
        end;
        FLogMemo.Lines.Add('  ' + Text_);
      end;
      while FLogMemo.Lines.Count > 5000 do FLogMemo.Lines.Delete(0);
    finally
      FLogMemo.Lines.EndUpdate;
    end;
    FLogMemo.GoToTextEnd;
  finally
    Batch.Free;
  end;
end;

procedure TFormMain.StopEventWatch;
begin
  if FEventThread = nil then Exit;
  FEventThread.Terminate;
  { Cut the socket BEFORE joining, exactly as StopLogWatch does. The flag
    set by Terminate cannot reach a thread parked in a read; only closing
    the socket under it can. }
  if FClient <> nil then FClient.CancelEvents;
  FEventThread.WaitFor;
  FreeAndNil(FEventThread);
end;

procedure TFormMain.StopLogWatch;
begin
  FLogStop := True;
  if FLogThread = nil then Exit;
  FLogThread.Terminate;
  (* Cut the socket BEFORE joining.

     The flag above is only consulted when a line arrives, and /v1/logs
     parks silently between log records -- it sends no keepalive, unlike
     the desktop event stream. With no read timeout, which is correct for
     a tail, a quiet gateway leaves the watcher blocked inside Indy with
     nothing to wake it, and joining it here would hang the UI for as long
     as the gateway stayed quiet: closing the Log window, switching
     workspace or quitting would all appear to freeze. Cancelling reaches
     the socket, so the read fails immediately and the thread unwinds. *)
  if FClient <> nil then FClient.CancelLogs;
  FLogThread.WaitFor;
  FreeAndNil(FLogThread);
end;

procedure TFormMain.OnDesktopEvent(const Ev: TDesktopEvent; var Stop: Boolean);
var
  Mine: Boolean;
  Raw: string;
  Q: TThreadProcedure;
  SendAuto: TThreadMethod;
  Resync: TThreadMethod;
begin
  { Worker thread: touch NOTHING but the flag. FMX controls are main-thread
    only, and a repaint from here would be a race at best. }
  Stop := (FEventThread = nil) or FEventThread.CheckTerminated;
  if Ev.EvType = '' then Exit;
  (* Worker-thread rules: these only record. The hello names this reader;
     a command is run on the timer, on the main thread. *)
  if Ev.EvType = 'hello' then
  begin
    FCmdLock.Acquire;
    try
      FMyClient := Ev.Id;
    finally
      FCmdLock.Release;
    end;
    (* A new connection: whatever was said while this desktop was not on
       the feed was missed -- a "waiting" among it would leave Send to
       background missing for that command for good. Start over (the
       numbers may be a restarted gateway's) and read the job list, on the
       main thread's say-so and off it. *)
    FBgWait.Reset;
    Resync := BgWaitResync;
    TThread.Queue(nil, Resync);
    { The gateway holds the screen switch per connection: say it again.
      A typed local, as in Async: Queue is overloaded and a method name
      converts to both. }
    if FScreenAuto then
    begin
      SendAuto := SendScreenAuto;
      TThread.Queue(nil, SendAuto);
    end;
    Exit;
  end;
  (* The agent reads or works this screen (PasClaw.Desktop.Screen). Every
     desktop on the feed sees the request; only the one it names answers.
     Run on the main thread, which owns every control. *)
  if Ev.EvType = 'screen_request' then
  begin
    FCmdLock.Acquire;
    try
      Mine := (FMyClient <> '') and
              (Pos('"client":"' + FMyClient + '"', Ev.Raw) > 0);
    finally
      FCmdLock.Release;
    end;
    if Mine then
    begin
      Raw := Ev.Raw;
      Q :=
        procedure
        begin
          if GUIAlive then HandleScreenRequest(Raw);
        end;
      TThread.Queue(nil, Q);
    end;
    Exit;
  end;
  if Ev.EvType = 'desktop-command' then
  begin
    FCmdLock.Acquire;
    try
      FCommands.Add(Ev.Raw);
    finally
      FCmdLock.Release;
    end;
    Exit;
  end;
  if Ev.EvType = 'joblog' then Exit;
  { An agent started or finished a turn: the roster, its conversation and
    any factory it works in re-read on the timer. }
  if Ev.EvType = 'agent' then
  begin
    FAgentsDirty := True;
    Exit;
  end;
  if Ev.EvType = 'agent-activity' then
  begin
    FCmdLock.Acquire;
    try
      if FAgentActivity.Count > 200 then FAgentActivity.Delete(0);
      FAgentActivity.Add(Ev.Id + #1 + Ev.Line);
    finally
      FCmdLock.Release;
    end;
    Exit;
  end;
  (* The agent changed an app's files, in any conversation: its open window
     reloads (ReloadUpdatedApps, on the timer). Worker-thread rules -- this
     only records when. *)
  { An app says it has unsaved work, or saved it. Only recorded here; the
    timer decides what an update does with it. }
  if (Ev.EvType = 'app-dirty') and (Ev.Project <> '') then
  begin
    FAppUpdateLock.Acquire;
    try
      FAppDirty.AddOrSetValue(Ev.Project, Ev.Status = 'dirty');
    finally
      FAppUpdateLock.Release;
    end;
    Exit;
  end;
  if (Ev.EvType = 'app-updated') and (Ev.Project <> '') then
  begin
    FAppUpdateLock.Acquire;
    try
      FAppUpdates.AddOrSetValue(Ev.Project, MilliSecondsBetween(Now, 0));
    finally
      FAppUpdateLock.Release;
    end;
    FEventDirty := True;
    Exit;
  end;
  (* Research narration. Still worker-thread rules -- this only writes a
     string; the timer paints it. Without this a deep-research run shows a
     dialog that says nothing for minutes, which is indistinguishable from a
     hang. *)
  if Ev.EvType = 'page-progress' then
  begin
    FProgressLine := Ev.Status;
    if Ev.Line <> '' then FProgressLine := FProgressLine + ': ' + Ev.Line;
    Exit;
  end;
  (* What waits on a person changed: re-read it on the timer. *)
  if (Ev.EvType = 'decision') or (Ev.EvType = 'permission_request') or
     (Ev.EvType = 'permission_resolved') then
  begin
    FNeedsDirty := True;
    NoteEvent(Ev);
    Exit;
  end;
  { a task can move into or out of review; another client can switch the
    workspace, whose queue this is }
  if (Ev.EvType = 'task') or (Ev.EvType = 'workspace') then
  begin
    FNeedsDirty := True;
    FFactoryDirty := True;
  end;
  { A chat's turn started or stopped waiting on a job: what Send to
    background goes by. Only recorded here; the timer shows the button. }
  if (Ev.EvType = 'background_wait') and (Ev.Id <> '') then
  begin
    FBgWait.ApplyEvent(Ev.Seq, Ev.Id, Ev.Session, Ev.Status, Ev.Line, False, Ev.Waiting);
    FCmdLock.Acquire;
    try
      FBgWaitDirty := True;
    finally
      FCmdLock.Release;
    end;
    Exit;
  end;
  { A background job finished: if this desktop sent it away from a chat,
    that chat may carry on. Only recorded here; the timer checks. }
  if (Ev.EvType = 'background_done') and (Ev.Id <> '') then
  begin
    FCmdLock.Acquire;
    try
      FBgDone.Add(Ev.Id);
    finally
      FCmdLock.Release;
    end;
  end;
  { Still worker-thread rules: this only builds strings and appends them to
    a locked list. The timer presents them. }
  NoteEvent(Ev);
  FEventDirty := True;
end;

function TFormMain.PrefsPath: string;
begin
  Result := TIOPath.Combine(TIOPath.Combine(TIOPath.GetHomePath, 'PasClaw'),
                            'desktop.ini');
end;

procedure TFormMain.LoadPrefs;
var
  Ini: TIniFile;
  Places: TStringList;
  I: Integer;
  Box: TDeskBox;
begin
  { The default is what FormCreate already worked out from the platform, so
    an absent file -- a first run -- keeps it. A machine with no notification
    centre cannot be talked into having one by a settings file. }
  if not TFile.Exists(PrefsPath) then Exit;
  try
    Ini := TIniFile.Create(PrefsPath);
    try
      FNotifyOn := FNotifyOn and Ini.ReadBool('ui', 'notifications', True);
      FScreenAuto := Ini.ReadBool('ui', 'screen_auto', False);
      FSavedStyle := Ini.ReadString('ui', 'style', '');
      FSavedSkin := Ini.ReadString('ui', 'skin', '');
      FSavedGatewayURL := Ini.ReadString('gateway', 'url', '');
      FSavedGatewayToken := Ini.ReadString('gateway', 'token', '');
      FSummonChord := Ini.ReadString('summon', 'hotkey', FSummonChord);
      FKeepInTray := Ini.ReadBool('summon', 'keep_in_tray', False);
      { 'r2', Droid's older name, reads as Droid }
      FReplyAudio := ReplyAudioMode(Ini.ReadString('voice', 'reply_audio', ReplyAudioOff));
      FLocalSpeak := Ini.ReadBool('voice', 'local_speak', False);
      FCuUse := Ini.ReadBool('computer', 'use', False);
      FCuControl := FCuUse and Ini.ReadBool('computer', 'control', False);
      FCuConfirmed := Ini.ReadBool('computer', 'control_confirmed', False);
      { where each app's window was left }
      Places := TStringList.Create;
      try
        Ini.ReadSectionValues(AppPlacesSection, Places);
        for I := 0 to Places.Count - 1 do
          if (Places.Names[I] <> '') and DeskBoxFromText(Places.ValueFromIndex[I], Box) then
            FAppGeo.AddOrSetValue(Places.Names[I], DeskBoxToText(Box));
      finally
        Places.Free;
      end;
    finally
      Ini.Free;
    end;
  except
    { An unreadable preferences file is not a reason to fail to start. }
  end;
end;

procedure TFormMain.SavePrefs;
var
  Ini: TIniFile;
begin
  try
    TDirectory.CreateDirectory(ExtractFilePath(PrefsPath));
    Ini := TIniFile.Create(PrefsPath);
    try
      Ini.WriteBool('ui', 'notifications', FNotifyOn);
      Ini.WriteBool('ui', 'screen_auto', FScreenAuto);
      Ini.WriteString('ui', 'style', FSavedStyle);
      Ini.WriteString('ui', 'skin', FSavedSkin);
      Ini.WriteString('summon', 'hotkey', FSummonChord);
      Ini.WriteBool('summon', 'keep_in_tray', FKeepInTray);
      Ini.WriteString('voice', 'reply_audio', FReplyAudio);
      Ini.WriteBool('voice', 'local_speak', FLocalSpeak);
      Ini.WriteBool('computer', 'use', FCuUse);
      Ini.WriteBool('computer', 'control', FCuControl);
      Ini.WriteBool('computer', 'control_confirmed', FCuConfirmed);
      Ini.UpdateFile;
    finally
      Ini.Free;
    end;
  except
    { A preference that could not be written is a preference that does not
      persist, not a reason to stop. }
  end;
end;

(* Which events are worth interrupting someone for.

   The test is "did something END", not "did something change". A job going
   from queued to running, a task turning active, the board being refetched
   -- all of those are the tree's business and none of them is news. What is
   news is the three ways long work stops:

     a job landed          an agent turn on a task, minutes later
     a report is ready     deep research, longer still
     an app stopped        a process app that died on its own

   The last one only reaches here because the runner now announces it; until
   it did, the only record of a crashed app was a state field the Run window
   polled for. *)
procedure TFormMain.NoteEvent(const Ev: TDesktopEvent);
var
  Where: string;
begin
  if not FNotifyOn then Exit;

  (* A held tool call waits five minutes and then is refused, so it is the
     one thing here worth a toast while the desktop is in the background. *)
  if Ev.EvType = 'permission_request' then
  begin
    QueueNotification('Needs you', IfThenStr(Ev.Line <> '', Ev.Line,
      'A tool call is waiting for you to allow it'));
    Exit;
  end;
  if (Ev.EvType = 'decision') and (Ev.Status = 'open') then
  begin
    QueueNotification('Needs you', 'A team asked you something (' + Ev.Id + ')');
    Exit;
  end;

  if Ev.EvType = 'job' then
  begin
    if (Ev.Status <> 'done') and (Ev.Status <> 'failed') then Exit;
    Where := Ev.Project;
    if Ev.Task <> '' then Where := Where + ' / ' + Ev.Task;
    if Ev.Status = 'failed' then
      QueueNotification('Job failed', Where + ' -- ' + Ev.Id + ' did not finish')
    else
      QueueNotification('Job done', Where + ' -- ' + Ev.Id);
    Exit;
  end;

  if Ev.EvType = 'page' then
  begin
    { The title, when the event carried one; a page id tells the user
      nothing about which question just came back. }
    if Trim(Ev.Line) <> '' then
      QueueNotification('Report ready', Ev.Line)
    else
      QueueNotification('Report ready', 'A page is waiting in the Library');
    Exit;
  end;

  if Ev.EvType = 'app' then
  begin
    { `stopped` is what you get for pressing Stop, so it is not news. }
    if (Ev.Status <> 'exited') and (Ev.Status <> 'failed') then Exit;
    if Ev.Status = 'failed' then
      QueueNotification('App failed', Ev.Project + ' could not start')
    else
      QueueNotification('App stopped', Ev.Project + ' exited on its own');
  end;
end;

procedure TFormMain.QueueNotification(const Title, Body: string);
begin
  if FNotifyPending = nil then Exit;
  if FNotifyLock = nil then Exit;
  FNotifyLock.Acquire;
  try
    { Bounded, like the log tail. If a burst arrives while the desktop is in
      the foreground -- where they are all going to be discarded anyway --
      the list must not grow without limit waiting for a tick. }
    if FNotifyPending.Count >= 32 then FNotifyPending.Delete(0);
    FNotifyPending.Add(Title + #1 + Body);
  finally
    FNotifyLock.Release;
  end;
end;

(* Present what is queued -- main thread, from the event timer.

   The focus test happens HERE rather than at queue time, because the queue
   is filled from the event thread and "is this window active" is a question
   only the main thread may ask. The cost is up to one tick of lag, which
   nobody can perceive on something that took minutes.

   Anything queued while the desktop was in front of you is DROPPED, not
   held: you were looking at the tree when it happened, and a toast that
   arrives when you finally alt-tab away would be telling you about
   something you already watched. *)
procedure TFormMain.DrainNotifications;
var
  Batch: TStringList;
  I, Sep: Integer;
  Item: string;
  N: TNotification;
begin
  if (FNotifyPending = nil) or (FNotifyLock = nil) then Exit;
  Batch := nil;
  FNotifyLock.Acquire;
  try
    if FNotifyPending.Count = 0 then Exit;
    if Active or not FNotifyOn or (FNotify = nil) then
    begin
      FNotifyPending.Clear;
      Exit;
    end;
    Batch := TStringList.Create;
    Batch.Assign(FNotifyPending);
    FNotifyPending.Clear;
  finally
    FNotifyLock.Release;
  end;

  try
    for I := 0 to Batch.Count - 1 do
    begin
      Item := Batch[I];
      Sep := Pos(#1, Item);
      if Sep = 0 then Continue;
      N := FNotify.CreateNotification;
      try
        (* A name that never repeats. Presenting two notifications under one
           name REPLACES the first on every platform that keys them, so two
           finished jobs would show as one -- and the one you would lose is
           the older, which is the one you were least likely to have seen. *)
        Inc(FNotifySeq);
        N.Name := 'pasclaw-' + IntToStr(FNotifySeq);
        N.Title := Copy(Item, 1, Sep - 1);
        N.AlertBody := Copy(Item, Sep + 1, MaxInt);
        FNotify.PresentNotification(N);
      finally
        N.Free;
      end;
    end;
  finally
    Batch.Free;
  end;
end;

procedure TFormMain.ToggleNotifications;
begin
  if (FNotify = nil) or not FNotify.Supported then
  begin
    Say('This system has no notification centre for PasClaw to use.');
    Exit;
  end;
  FNotifyOn := not FNotifyOn;
  { Queued-but-unshown notifications belong to the setting that was on when
    they arrived; switching off is a request for silence, including about
    the last few seconds. }
  if not FNotifyOn then
  begin
    FNotifyLock.Acquire;
    try
      FNotifyPending.Clear;
    finally
      FNotifyLock.Release;
    end;
  end;
  SavePrefs;
  Say('Notifications ' + IfThenStr(FNotifyOn, 'on', 'off'));
end;

{ ----------------------------------------------------------- the screen -- }

(* The screen tools, the desktop's half. The gateway's ui_tree / ui_click /
   ui_type (PasClaw.Desktop.Screen) arrive as screen_request events naming
   this desktop; each is answered with POST /v1/desktop/screen/<id>.

   The walk turns what is on the glass into PasClaw.Client.Screen's nodes:
   each window, frontmost first, with its title-bar buttons and the
   controls in its client area; then the desktop's icons; then the bar.
   Everything after the walk -- the text, finding a control by name -- is
   in that unit, where FPC compiles and tests it. *)
procedure TFormMain.ScreenWalk(out Nodes: TScreenNodes;
  out Targets: TScreenTargets);
var
  I: Integer;
  Obj: TFmxObject;
  W: TRetroWindow;
  WinTitle: string;
  CurWin: TRetroWindow;

  procedure Add(const N: TScreenNode; Kind: TScreenTargetKind; C: TControl);
  begin
    SetLength(Nodes, Length(Nodes) + 1);
    Nodes[High(Nodes)] := N;
    SetLength(Targets, Length(Targets) + 1);
    Targets[High(Targets)].Kind := Kind;
    Targets[High(Targets)].Ctrl := C;
    Targets[High(Targets)].Win := CurWin;
    { which control this is, so a number can be told to be still on it }
    if Kind = stkControl then Nodes[High(Nodes)].Id := NativeUInt(Pointer(C));
  end;

  function NodeOf(C: TControl; const Role, Name: string): TScreenNode;
  var
    R: TRectF;
  begin
    Result := Default(TScreenNode);
    Result.Window := WinTitle;
    Result.Role := Role;
    Result.Name := ScreenClip(Name, ScreenNameMax);
    R := C.AbsoluteRect;
    Result.X := Round(R.Left);
    Result.Y := Round(R.Top);
    Result.W := Round(R.Width);
    Result.H := Round(R.Height);
    Result.Focused := C.IsFocused;
    Result.Disabled := not C.AbsoluteEnabled;
  end;

  procedure AddCtl(C: TControl; const Role, Name: string);
  begin
    Add(NodeOf(C, Role, Name), stkControl, C);
  end;

  procedure AddValued(C: TControl; const Role, Name, Value: string);
  var
    N: TScreenNode;
  begin
    N := NodeOf(C, Role, Name);
    N.HasValue := True;
    N.Value := Value;
    Add(N, stkControl, C);
  end;

  procedure AddChecked(C: TControl; const Role, Name: string; Checked: Boolean);
  var
    N: TScreenNode;
  begin
    N := NodeOf(C, Role, Name);
    N.HasChecked := True;
    N.Checked := Checked;
    Add(N, stkControl, C);
  end;

  procedure AddSelected(C: TControl; const Role, Name: string; Sel: Boolean);
  var
    N: TScreenNode;
  begin
    N := NodeOf(C, Role, Name);
    N.Selected := Sel;
    Add(N, stkControl, C);
  end;

  { What names a text box that does not name itself: its prompt, its hint,
    or the label just before it in the same parent. }
  function BoxName(C: TControl; const Prompt, LastLabel: string): string;
  begin
    Result := Trim(Prompt);
    if Result = '' then Result := Trim(C.Hint);
    if Result = '' then Result := LastLabel;
  end;

  procedure Walk(P: TFmxObject); forward;

  procedure AddTreeItem(It: TTreeViewItem);
  var
    J: Integer;
  begin
    if not It.Visible then Exit;
    AddSelected(It, 'item', It.Text, It.IsSelected);
    if It.IsExpanded then
      for J := 0 to It.Count - 1 do
        AddTreeItem(It.Items[J]);
  end;

  procedure Visit(C: TControl; var LastLabel: string);
  var
    J: Integer;
    LB: TCustomListBox;
    TV: TCustomTreeView;
    TC: TTabControl;
    CB: TCustomComboBox;
    V: string;
  begin
    if C is TLabel then
    begin
      V := Trim(TLabel(C).Text);
      if V <> '' then
      begin
        AddCtl(C, 'text', V);
        LastLabel := ScreenClip(V, ScreenNameMax);
      end;
      Exit;
    end;
    if C is TText then
    begin
      V := Trim(TText(C).Text);
      if V <> '' then AddCtl(C, 'text', V);
      Exit;
    end;
    if C is TCustomEdit then
    begin
      if TCustomEdit(C).Password then V := StringOfChar('*', Length(TCustomEdit(C).Text))
      else V := TCustomEdit(C).Text;
      AddValued(C, 'edit', BoxName(C, TCustomEdit(C).TextPrompt, LastLabel), V);
      Exit;
    end;
    if C is TCustomMemo then
    begin
      AddValued(C, 'memo', BoxName(C, '', LastLabel), TCustomMemo(C).Text);
      Exit;
    end;
    if C is TCustomComboBox then
    begin
      CB := TCustomComboBox(C);
      if CB.Selected <> nil then V := CB.Selected.Text else V := '';
      AddValued(C, 'combobox', BoxName(C, '', LastLabel), V);
      Exit;
    end;
    if C is TCheckBox then
    begin
      AddChecked(C, 'checkbox', TCheckBox(C).Text, TCheckBox(C).IsChecked);
      Exit;
    end;
    if C is TRadioButton then
    begin
      AddChecked(C, 'radio', TRadioButton(C).Text, TRadioButton(C).IsChecked);
      Exit;
    end;
    if C is TSwitch then
    begin
      AddChecked(C, 'switch', BoxName(C, '', LastLabel), TSwitch(C).IsChecked);
      Exit;
    end;
    if C is TCustomButton then
    begin
      V := Trim(TCustomButton(C).Text);
      if V = '' then V := Trim(C.Hint);
      { a button with neither text nor hint has no name to click it by }
      if V <> '' then AddCtl(C, 'button', V);
      Exit;
    end;
    if C is TRetroDesktopIcon then
    begin
      AddCtl(C, 'icon', TRetroDesktopIcon(C).Caption);
      Exit;
    end;
    if C is TTabControl then
    begin
      TC := TTabControl(C);
      for J := 0 to TC.TabCount - 1 do
        if TC.Tabs[J].Visible then
          AddSelected(TC.Tabs[J], 'tab', TC.Tabs[J].Text, TC.Tabs[J] = TC.ActiveTab);
      if TC.ActiveTab <> nil then Walk(TC.ActiveTab);
      Exit;
    end;
    { Lists and trees before scroll boxes: they are scroll boxes too. }
    if C is TCustomListBox then
    begin
      LB := TCustomListBox(C);
      for J := 0 to LB.Count - 1 do
        if (LB.ListItems[J] <> nil) and LB.ListItems[J].Visible then
          AddSelected(LB.ListItems[J], 'item', LB.ListItems[J].Text,
                      LB.ListItems[J].IsSelected);
      Exit;
    end;
    if C is TCustomTreeView then
    begin
      TV := TCustomTreeView(C);
      for J := 0 to TV.Count - 1 do
        AddTreeItem(TV.Items[J]);
      Exit;
    end;
    if C is TCustomWebBrowser then
    begin
      { an app's page: its insides are not FMX controls }
      AddCtl(C, 'browser', WinTitle);
      Exit;
    end;
    if C is TTrackBar then
    begin
      AddValued(C, 'slider', BoxName(C, '', LastLabel), FloatToStr(TTrackBar(C).Value));
      Exit;
    end;
    if C is TProgressBar then
    begin
      AddValued(C, 'progress', BoxName(C, '', LastLabel), FloatToStr(TProgressBar(C).Value));
      Exit;
    end;
    if C is TCustomScrollBox then
    begin
      if TScreenScrollAccess(C).Content <> nil then
        Walk(TScreenScrollAccess(C).Content);
      Exit;
    end;
    { a layout, a panel, a rectangle: what is in it }
    Walk(C);
  end;

  procedure Walk(P: TFmxObject);
  var
    J: Integer;
    O, Style: TFmxObject;
    LastLabel: string;
  begin
    if (P = nil) or (Length(Nodes) >= 3000) then Exit;
    { a styled control's style is a child of it, not one of its controls }
    Style := nil;
    if P is TStyledControl then Style := TScreenStyledAccess(P).ResourceLink;
    LastLabel := '';
    J := 0;
    while J < P.ChildrenCount do
    begin
      O := P.Children[J];
      Inc(J);
      if (O = Style) or not (O is TControl) then Continue;
      if not TControl(O).Visible then Continue;
      if O is TRetroWindow then Continue;
      Visit(TControl(O), LastLabel);
    end;
  end;

  procedure AddWindow(Win: TRetroWindow);
  var
    N: TScreenNode;
    R: TRectF;
    K: Integer;

    procedure TitleButton(const Name: string; Kind: TScreenTargetKind);
    var
      B: TScreenNode;
    begin
      B := Default(TScreenNode);
      B.Window := WinTitle;
      B.Role := 'titlebutton';
      B.Name := Name;
      B.X := Round(R.Right) - 22 * (K + 1);
      B.Y := Round(R.Top) + 2;
      B.W := 20;
      B.H := 18;
      Add(B, Kind, Win);
      Inc(K);
    end;

  begin
    CurWin := Win;
    WinTitle := ScreenClip(Win.Caption, ScreenNameMax);
    R := Win.AbsoluteRect;
    N := Default(TScreenNode);
    N.IsWindow := True;
    N.Role := 'window';
    N.Name := WinTitle;
    N.X := Round(R.Left);
    N.Y := Round(R.Top);
    N.W := Round(R.Width);
    N.H := Round(R.Height);
    N.Active := Win = FDesktop.ActiveWindow;
    N.Minimized := Win.WindowState = rwsMinimized;
    Add(N, stkWindow, Win);
    if N.Minimized then Exit;
    K := 0;
    if Win.ShowClose then TitleButton('Close', stkWinClose);
    if Win.ShowMax then
    begin
      if Win.WindowState = rwsMaximized then TitleButton('Restore', stkWinMax)
      else TitleButton('Maximize', stkWinMax);
    end;
    if Win.ShowMin then TitleButton('Minimize', stkWinMin);
    if not Win.Collapsed then Walk(Win.Client);
  end;

  { The desktop and the bar: not windows, but listed like them, so their
    icons and buttons have somewhere to be. }
  procedure AddArea(const Title: string; C: TControl);
  var
    N: TScreenNode;
    R: TRectF;
  begin
    CurWin := nil;
    WinTitle := Title;
    R := C.AbsoluteRect;
    N := Default(TScreenNode);
    N.IsWindow := True;
    N.Role := 'area';
    N.Name := Title;
    N.X := Round(R.Left);
    N.Y := Round(R.Top);
    N.W := Round(R.Width);
    N.H := Round(R.Height);
    Add(N, stkNone, C);
  end;

begin
  Nodes := nil;
  Targets := nil;
  CurWin := nil;
  WinTitle := '';
  if FDesktop = nil then Exit;
  { Windows, frontmost first: the desktop paints its children in order, so
    the last one is on top. A minimized window is hidden and still listed. }
  for I := FDesktop.ChildrenCount - 1 downto 0 do
  begin
    Obj := FDesktop.Children[I];
    if not (Obj is TRetroWindow) then Continue;
    W := TRetroWindow(Obj);
    if (not W.Visible) and (W.WindowState <> rwsMinimized) then Continue;
    AddWindow(W);
  end;
  AddArea('Desktop', FDesktop);
  for I := 0 to FDesktop.ChildrenCount - 1 do
  begin
    Obj := FDesktop.Children[I];
    if (Obj is TRetroDesktopIcon) and TControl(Obj).Visible then
      Add(NodeOf(TControl(Obj), 'icon', TRetroDesktopIcon(Obj).Caption), stkControl,
          TControl(Obj));
  end;
  if (FDesktop.Taskbar <> nil) and FDesktop.Taskbar.Visible then
  begin
    AddArea('Taskbar', FDesktop.Taskbar);
    Walk(FDesktop.Taskbar);
  end;
  { What is the person's alone gets no number: see ScreenForbidden. }
  for I := 0 to High(Nodes) do
    if (not Nodes[I].IsWindow) and (ScreenForbidden(Targets[I]) <> '') then
      Nodes[I].PersonOnly := True;
end;

(* The ring and the numbers. Plain rectangles on the form, over the
   desktop and everything on it, that take no clicks; found again by their
   TagString, so nothing has to keep a list of them. Positions are the
   nodes' own -- the form's coordinates, as AbsoluteRect gives them. *)
procedure TFormMain.ScreenDrawMark(const N: TScreenNode; const Caption: string);
var
  Mark: TRectangle;
  Letters: TLabel;
begin
  Mark := TRectangle.Create(Self);
  Mark.Parent := Self;
  Mark.TagString := 'uimark';
  Mark.HitTest := False;
  if Caption = '' then
  begin
    Mark.SetBounds(N.X - 3, N.Y - 3, N.W + 6, N.H + 6);
    Mark.Fill.Kind := TBrushKind.None;
    Mark.Stroke.Thickness := 3;
    Mark.Stroke.Color := $FFFFB000;
    Mark.XRadius := 4;
    Mark.YRadius := 4;
  end
  else
  begin
    Mark.SetBounds(N.X - 7, N.Y - 7, 22, 16);
    Mark.Fill.Color := $FFD21F3C;
    Mark.Stroke.Kind := TBrushKind.None;
    Mark.XRadius := 8;
    Mark.YRadius := 8;
    Letters := TLabel.Create(Self);
    Letters.Parent := Mark;
    Letters.Align := TAlignLayout.Client;
    Letters.StyledSettings := [];
    Letters.TextSettings.Font.Size := 10;
    Letters.TextSettings.Font.Style := [TFontStyle.fsBold];
    Letters.TextSettings.FontColor := TAlphaColors.White;
    Letters.TextSettings.HorzAlign := TTextAlign.Center;
    Letters.TextSettings.WordWrap := False;
    Letters.Text := Caption;
    Letters.HitTest := False;
  end;
  Mark.BringToFront;
end;

procedure TFormMain.ScreenClearMarks(Sender: TObject);
var
  I: Integer;
begin
  if FScreenMarkTimer <> nil then FScreenMarkTimer.Enabled := False;
  for I := ChildrenCount - 1 downto 0 do
    if (Children[I] is TRectangle) and (TRectangle(Children[I]).TagString = 'uimark') then
      Children[I].Free;
end;

procedure TFormMain.ScreenMarksFor(Ms: Integer);
begin
  if FScreenMarkTimer = nil then
  begin
    FScreenMarkTimer := TTimer.Create(Self);
    FScreenMarkTimer.OnTimer := ScreenClearMarks;
  end;
  FScreenMarkTimer.Enabled := False;
  FScreenMarkTimer.Interval := Ms;
  FScreenMarkTimer.Enabled := True;
end;

procedure TFormMain.ScreenDrawNumbers(const Nodes: TScreenNodes; const Filter: string);
var
  Numbers: TScreenNumbers;
  I: Integer;
begin
  ScreenClearMarks(nil);
  Numbers := ScreenNumberNodes(Nodes, Filter);
  for I := 0 to High(Numbers) do
    if Numbers[I] > 0 then ScreenDrawMark(Nodes[I], IntToStr(Numbers[I]));
  ScreenMarksFor(ScreenBadgesMs);
end;

procedure TFormMain.MouseDown(Button: TMouseButton; Shift: TShiftState;
  X, Y: Single);
begin
  if not FScreenActing then TakeoverInput(FTakeover, Int64(TThread.GetTickCount));
  inherited;
end;

procedure TFormMain.KeyDown(var Key: Word; var KeyChar: System.WideChar;
  Shift: TShiftState);
begin
  if not FScreenActing then TakeoverInput(FTakeover, Int64(TThread.GetTickCount));
  (* Esc twice, here in the desktop: stop the turn. The computer strip
     hears Esc Esc only while it shows, and it shows only once a turn has
     asked this computer for something -- so pressed a moment earlier, to
     head off the question that was about to come, it was heard by nobody:
     the turn ran on and the question went up. A key held down repeats its
     key-down; that is one press. *)
  if (Key = vkEscape) and not FScreenActing then
  begin
    if (not FEscHeld) and DeskEscTwice(FEscTick, TThread.GetTickCount) then
      EscEscStop;
    FEscHeld := True;
  end;
  inherited;
end;

procedure TFormMain.KeyUp(var Key: Word; var KeyChar: System.WideChar;
  Shift: TShiftState);
begin
  if Key = vkEscape then FEscHeld := False;
  inherited;
end;

procedure TFormMain.ScreenReply(const Id: string; Ok: Boolean; const Text: string);
var
  Body: string;
begin
  Body := ScreenAnswerJSON(Ok, Text);
  Async('Screen',
    procedure
    begin
      FClient.ScreenAnswer(Id, Body);
    end,
    nil);
end;

function TFormMain.ScreenClick(const R: TScreenRequest; const N: TScreenNode;
  const T: TScreenTarget; out Done, Err: string): Boolean;
var
  C: TControl;
  LB: TCustomListBox;
  TV: TCustomTreeView;
begin
  Result := False;
  Done := '';
  Err := '';
  case T.Kind of
    stkNone:
      begin
        Err := 'The ' + N.Name + ' itself is not something to click; click one of ' +
               'the controls listed under it.';
        Exit;
      end;
    stkWindow:
      begin
        if T.Win.WindowState = rwsMinimized then T.Win.Restore;
        FDesktop.ActivateWindow(T.Win);
        Done := 'Brought window "' + N.Name + '" to the front.';
        Exit(True);
      end;
    stkWinClose:
      begin
        T.Win.Close;
        Done := 'Closed window "' + N.Window + '".';
        Exit(True);
      end;
    stkWinMin:
      begin
        T.Win.Minimize;
        Done := 'Minimized window "' + N.Window + '".';
        Exit(True);
      end;
    stkWinMax:
      begin
        T.Win.ToggleMaximize;
        Done := N.Name + 'd window "' + N.Window + '".';
        Exit(True);
      end;
  end;

  C := T.Ctrl;
  { a click lands on its window first, as one with the mouse does }
  if (T.Win <> nil) and (FDesktop.ActiveWindow <> T.Win) then
    FDesktop.ActivateWindow(T.Win);
  if C is TTabItem then
  begin
    if TTabItem(C).TabControl <> nil then
      TTabItem(C).TabControl.ActiveTab := TTabItem(C);
  end
  else if C is TListBoxItem then
  begin
    LB := TScreenListItemAccess(C).ListBox;
    if LB <> nil then LB.ItemIndex := TListBoxItem(C).Index
    else TListBoxItem(C).IsSelected := True;
    { the list's own double click, which is what opens a row }
    if R.Double and (LB <> nil) then TScreenControlAccess(LB).DblClick;
  end
  else if C is TTreeViewItem then
  begin
    TV := TTreeViewItem(C).TreeView;
    if TV <> nil then
    begin
      TV.Selected := TTreeViewItem(C);
      if R.Double then TScreenControlAccess(TV).DblClick;
    end;
  end
  else if C is TCheckBox then
    TCheckBox(C).IsChecked := not TCheckBox(C).IsChecked
  else if C is TRadioButton then
    TRadioButton(C).IsChecked := True
  else if C is TSwitch then
    TSwitch(C).IsChecked := not TSwitch(C).IsChecked
  else if C is TCustomComboBox then
  begin
    Err := 'To choose in ' + ScreenNodeLabel(N) + ', use ui_type with the ' +
           'choice''s text.';
    Exit;
  end
  else if (C is TCustomEdit) or (C is TCustomMemo) then
    C.SetFocus
  else if R.Double then
    TScreenControlAccess(C).DblClick
  else
    TScreenControlAccess(C).Click;
  if R.Double then Done := 'Double-clicked ' + ScreenNodeLabel(N) + '.'
  else Done := 'Clicked ' + ScreenNodeLabel(N) + '.';
  Result := True;
end;

function TFormMain.ScreenType(const R: TScreenRequest; const N: TScreenNode;
  const T: TScreenTarget; out Done, Err: string): Boolean;
var
  C: TControl;
  CB: TCustomComboBox;
  I, Hit: Integer;
  Key: Word;
  Ch: WideChar;
  Choices: string;
begin
  Result := False;
  Done := '';
  Err := '';
  C := T.Ctrl;
  { ScreenCheckTarget has already refused what takes no text }
  if T.Kind <> stkControl then
  begin
    Err := ScreenNodeLabel(N) + ' does not take text.';
    Exit;
  end;
  if (T.Win <> nil) and (FDesktop.ActiveWindow <> T.Win) then
    FDesktop.ActivateWindow(T.Win);
  if C is TCustomComboBox then
  begin
    CB := TCustomComboBox(C);
    Hit := -1;
    for I := 0 to CB.Count - 1 do
      if SameText(CB.ListItems[I].Text, R.Text) then begin Hit := I; Break; end;
    if Hit < 0 then
      for I := 0 to CB.Count - 1 do
        if ContainsText(CB.ListItems[I].Text, R.Text) then begin Hit := I; Break; end;
    if Hit < 0 then
    begin
      Choices := '';
      for I := 0 to CB.Count - 1 do
      begin
        if I >= 30 then begin Choices := Choices + ', ...'; Break; end;
        if Choices <> '' then Choices := Choices + ', ';
        Choices := Choices + '"' + CB.ListItems[I].Text + '"';
      end;
      Err := ScreenNodeLabel(N) + ' has no choice "' + R.Text + '". Its choices: ' +
             Choices + '.';
      Exit;
    end;
    CB.ItemIndex := Hit;
    Done := 'Chose "' + CB.ListItems[Hit].Text + '" in ' + ScreenNodeLabel(N) + '.';
    Exit(True);
  end;
  C.SetFocus;
  if C is TCustomEdit then TCustomEdit(C).Text := R.Text
  else if C is TCustomMemo then TCustomMemo(C).Text := R.Text;
  Done := 'Typed into ' + ScreenNodeLabel(N) + '.';
  if R.Submit then
  begin
    Key := vkReturn;
    Ch := #0;
    TScreenControlAccess(C).KeyDown(Key, Ch, []);
    Done := Done + ' Pressed Enter.';
  end;
  Result := True;
end;

(* What an agent may not click or type into, asked or not: anything in
   Needs you, where the person answers questions -- an agent would be
   approving its own request, or another one's -- and the switch that
   stops the asking. Refused here, before the person is asked, so they are
   not asked about something that would be refused anyway. The answers
   themselves are guarded where they are sent (SendNeedsAnswer), which is
   what covers a task window's Accept and every other way to them. '' when
   the target is fair game. *)
function TFormMain.ScreenForbidden(const T: TScreenTarget): string;
var
  C: TControl;
begin
  Result := '';
  if (T.Win <> nil) and (T.Win = FNeedsWin) and (T.Kind <> stkWindow) then
    Exit('Needs you is for the person: questions there are answered by them, ' +
         'never through the screen tools.');
  C := T.Ctrl;
  if (T.Kind = stkControl) and (C is TButton) and (FMenuWin <> nil) and
     (T.Win = FMenuWin) and (FMenuActions <> nil) and (C.Tag >= 0) and
     (C.Tag < FMenuActions.Count) and (FMenuActions[C.Tag] = 'screenauto') then
    Exit('Whether agents click and type without asking is the person''s ' +
         'choice: only they can change it.');
end;

procedure TFormMain.HandleScreenRequest(const Raw: string);
var
  R: TScreenRequest;
  Nodes, Before: TScreenNodes;
  Targets: TScreenTargets;
  Found, I: Integer;
  Done, Err, Id: string;
  Ok, ByNumber: Boolean;
  NowMs: Int64;
  Ctl: TControl;
begin
  if not ParseScreenRequest(Raw, R) then Exit;
  Id := R.Id;
  NowMs := Int64(TThread.GetTickCount);
  TakeoverRequest(FTakeover, R.Run, NowMs);
  try
    ScreenWalk(Nodes, Targets);
    if R.Verb = 'tree' then
    begin
      if R.Numbered then
      begin
        { the same numbers in the answer and on the glass }
        ScreenReply(Id, True, ScreenNumberedTreeText(Nodes, FScreenMarks, R.Window));
        ScreenDrawNumbers(Nodes, R.Window);
      end
      else
        ScreenReply(Id, True, ScreenTreeText(Nodes, R.Window));
      Exit;
    end;
    if (R.Verb <> 'find') and (R.Verb <> 'click') and (R.Verb <> 'type') and
       (R.Verb <> 'point') then
    begin
      ScreenReply(Id, False, 'This desktop does not know "' + R.Verb + '".');
      Exit;
    end;
    if not ScreenLocate(Nodes, R, FScreenMarks, Found, Err) or
       not ScreenCheckTarget(Nodes, R, Found, Err) then
    begin
      ScreenReply(Id, False, Err);
      Exit;
    end;
    { point: a ring round the one control, and nothing touched }
    if R.Verb = 'point' then
    begin
      ScreenClearMarks(nil);
      ScreenDrawMark(Nodes[Found], '');
      ScreenMarksFor(ScreenPointMs);
      ScreenReply(Id, True, 'Pointing at ' + ScreenNodeLabel(Nodes[Found]) +
        ': it is highlighted on the desktop for ' +
        IntToStr(ScreenPointMs div 1000) + ' s. Nothing was clicked.');
      Exit;
    end;
    Err := ScreenForbidden(Targets[Found]);
    if Err <> '' then
    begin
      ScreenReply(Id, False, Err);
      Exit;
    end;
    { The person is at the controls: nothing is clicked, and they are not
      asked about a click that would be refused. }
    if not TakeoverAllows(FTakeover, R.Run, NowMs, Err) then
    begin
      ScreenReply(Id, False, Err);
      Exit;
    end;
    { find: which one control the name means, so the question can name it }
    if R.Verb = 'find' then
    begin
      TakeoverAsking(FTakeover, R.Run, NowMs);
      ScreenReply(Id, True, ScreenNodeLabel(Nodes[Found]));
      Exit;
    end;
    (* A click lands on its window first, as one with the mouse does. That
       is not the change the click is asked about, so the "before" is read
       after it. *)
    if (Targets[Found].Kind = stkControl) and (Targets[Found].Win <> nil) and
       (FDesktop.ActiveWindow <> Targets[Found].Win) then
    begin
      Ctl := Targets[Found].Ctrl;
      FDesktop.ActivateWindow(Targets[Found].Win);
      ScreenWalk(Nodes, Targets);
      Found := -1;
      for I := 0 to High(Targets) do
        if (Targets[I].Kind = stkControl) and (Targets[I].Ctrl = Ctl) then
        begin
          Found := I;
          Break;
        end;
      if Found < 0 then
      begin
        ScreenReply(Id, False, 'The control went away as its window came ' +
                               'forward. Read the screen again.');
        Exit;
      end;
    end;
    Before := Nodes;
    ByNumber := R.Number > 0;
    { the numbers were for the screen as it was }
    ScreenClearMarks(nil);
    FScreenActing := True;
    try
      if R.Verb = 'type' then
        Ok := ScreenType(R, Nodes[Found], Targets[Found], Done, Err)
      else
        Ok := ScreenClick(R, Nodes[Found], Targets[Found], Done, Err);
    finally
      FScreenActing := False;
    end;
  except
    on E: EScreenPersonOnly do
    begin
      ScreenReply(Id, False, E.Message);
      Exit;
    end;
    { a click runs the control's own handler, and whatever it raised is
      the answer, not a crash }
    on E: Exception do
    begin
      ScreenReply(Id, False, 'The desktop raised ' + E.ClassName + ': ' + E.Message);
      Exit;
    end;
  end;
  if not Ok then
  begin
    ScreenReply(Id, False, Err);
    Exit;
  end;
  { What the click opened -- a dialog, a window -- is there a moment later,
    and that is the screen the model should read next. }
  Async('Screen',
    procedure
    begin
      Sleep(400);
    end,
    procedure
    var
      After: TScreenNodes;
      AfterT: TScreenTargets;
      Changed: Boolean;
      Note, Tree, Filter: string;
    begin
      ScreenWalk(After, AfterT);
      { did it change anything: the list before against the list now }
      Note := ScreenChangeNote(Before, After, Changed);
      if ByNumber then
      begin
        { a click by number gets the new numbers at once }
        Filter := FScreenMarks.Filter;
        Tree := ScreenNumberedTreeText(After, FScreenMarks, Filter);
        ScreenDrawNumbers(After, Filter);
      end
      else
        Tree := ScreenTreeText(After);
      ScreenReply(Id, True, Done + #10 + Note + #10#10 + Tree);
    end);
end;

procedure TFormMain.SendScreenAuto;
var
  Client: string;
  On_: Boolean;
begin
  FCmdLock.Acquire;
  try
    Client := FMyClient;
  finally
    FCmdLock.Release;
  end;
  On_ := FScreenAuto;
  if Client = '' then Exit;
  Async('Screen',
    procedure
    begin
      FClient.SetScreenAuto(Client, On_);
    end,
    nil);
end;

procedure TFormMain.ToggleScreenAuto;
begin
  FScreenAuto := not FScreenAuto;
  SavePrefs;
  SendScreenAuto;
  if FScreenAuto then
    Say('Agents may now click and type on this screen without asking.')
  else
    Say('Agents will ask before they click or type on this screen.');
end;

procedure TFormMain.MarkLayoutDirty;
begin
  if not FRestoring then FLayoutDirty := True;
end;

function TFormMain.DesktopArea: TDeskBox;
var
  R: TRectF;
begin
  Result := DeskBox(0, 0, 0, 0);
  if FDesktop = nil then Exit;
  R := FDesktop.WindowArea;
  Result := DeskBox(Round(R.Left), Round(R.Top), Round(R.Width), Round(R.Height));
end;

(* An app window was left at this place: remembered for the next time it
   opens, here and in desktop.ini. A window that is minimized or fills the
   desktop is not "left" anywhere -- its place is the one it goes back to. *)
procedure TFormMain.RememberAppPlace(const Project: string; W: TRetroWindow);
var
  Place, Had: string;
  Ini: TIniFile;
begin
  if (W = nil) or (Project = '') or (FAppGeo = nil) then Exit;
  if (W.WindowState <> rwsNormal) or W.Collapsed or not W.Visible then Exit;
  Place := DeskBoxToText(DeskBox(Round(W.Position.X), Round(W.Position.Y),
                                 Round(W.Width), Round(W.Height)));
  if FAppGeo.TryGetValue(Project, Had) and (Had = Place) then Exit;
  FAppGeo.AddOrSetValue(Project, Place);
  { an ini key cannot hold these; such a name is remembered until exit }
  if (Pos('=', Project) > 0) or (Pos('[', Project) = 1) or (Pos(';', Project) = 1) then Exit;
  try
    TDirectory.CreateDirectory(ExtractFilePath(PrefsPath));
    Ini := TIniFile.Create(PrefsPath);
    try
      Ini.WriteString(AppPlacesSection, Project, Place);
      Ini.UpdateFile;
    finally
      Ini.Free;
    end;
  except
    { a place that could not be written is one that is not remembered }
  end;
end;

procedure TFormMain.RememberAppPlaces;
var
  Key: string;
  W: TRetroWindow;
begin
  if FAppWins = nil then Exit;
  for Key in FAppWins.Keys.ToArray do
    if FAppWins.TryGetValue(Key, W) then RememberAppPlace(Key, W);
end;

{ An app window's close button: where it is now is where it was left. }
procedure TFormMain.AppWindowClosing(Sender: TObject);
var
  Key: string;
  W: TRetroWindow;
begin
  if (FAppWins = nil) or FRestoring then Exit;
  for Key in FAppWins.Keys.ToArray do
    if FAppWins.TryGetValue(Key, W) and (W = Sender) then RememberAppPlace(Key, W);
end;

(* A new app window goes where that app's window was last left, at the
   size it was left at, moved onto the desktop there is now when it was
   left on a larger one. An app never opened before stays where the
   desktop put it. *)
procedure TFormMain.PlaceAppWindow(const Project: string; W: TRetroWindow);
var
  Place: string;
  Box: TDeskBox;
begin
  if (W = nil) or (FAppGeo = nil) then Exit;
  if not FAppGeo.TryGetValue(Project, Place) then Exit;
  if not DeskBoxFromText(Place, Box) then Exit;
  Box := DeskClampBox(Box, DesktopArea, WinMinW, WinMinH);
  W.Width := Box.W;
  W.Height := Box.H;
  W.Position.Point := PointF(Box.X, Box.Y);
end;

(* Dragging a window or its edge raises no event the desktop hears, and
   nothing used to notice: a window moved and left there was saved only if
   something else changed the layout afterwards, or at a clean exit. So
   the places are looked at on the event timer. A change that has held
   still for one look is saved -- a drag is not written at every step. *)
procedure TFormMain.WatchWindowPlaces;
var
  Layout: string;
begin
  if FRestoring or (FClient = nil) or (FAppWins = nil) then Exit;
  Layout := CaptureDesktopState;
  if Layout = FPlacesSeen then
  begin
    RememberAppPlaces;
    if DeskLayoutMoved(Layout, FPlacesSeen, FPlacesSaved) then MarkLayoutDirty;
  end;
  FPlacesSeen := Layout;
end;

procedure TFormMain.ApplyPendingEvents;
var
  ResLog: TMemo;
  Cmds, Acts: TStringList;
  I, Sep: Integer;
  Key: string;
  WaitDirty: Boolean;
begin
  if FLayoutDirty then
  begin
    FLayoutDirty := False;
    try
      SaveDesktopState;
    except
      { A desktop that cannot record its layout still works. }
    end;
  end;
  { Main thread: safe to paint. }
  if (FProgressText <> nil) and (FProgressText.Text <> FProgressLine) then
    FProgressText.Text := FProgressLine;

  (* The same narration, into the research conversation. Research runs for
     minutes; a window that said nothing for that long would be
     indistinguishable from a hang, which is the reason the progress feed
     exists at all. *)
  if FResearchRunning and (FProgressLine <> FResearchLastLine) then
  begin
    FResearchLastLine := FProgressLine;
    if FChatLogs.TryGetValue(FResearchKey, ResLog) and (ResLog <> nil) then
    begin
      ResLog.Lines.Add(FProgressLine);
      ResLog.GoToTextEnd;
    end;
  end;
  ReloadUpdatedApps;
  { Desktop commands, in the order they came. }
  Cmds := nil;
  FCmdLock.Acquire;
  try
    if FCommands.Count > 0 then
    begin
      Cmds := TStringList.Create;
      Cmds.Assign(FCommands);
      FCommands.Clear;
    end;
  finally
    FCmdLock.Release;
  end;
  if Cmds <> nil then
  try
    for I := 0 to Cmds.Count - 1 do
      RunDesktopCommand(Cmds[I]);
  finally
    Cmds.Free;
  end;
  { What the chats' turns wait on changed: their Send to background buttons. }
  WaitDirty := False;
  FCmdLock.Acquire;
  try
    WaitDirty := FBgWaitDirty;
    FBgWaitDirty := False;
  finally
    FCmdLock.Release;
  end;
  if WaitDirty then
    for Key in FChatBgBtns.Keys.ToArray do UpdateChatButton(Key);
  { Background jobs that finished: the chats that sent them away check. }
  Cmds := nil;
  FCmdLock.Acquire;
  try
    if FBgDone.Count > 0 then
    begin
      Cmds := TStringList.Create;
      Cmds.Assign(FBgDone);
      FBgDone.Clear;
    end;
  finally
    FCmdLock.Release;
  end;
  if Cmds <> nil then
  try
    for I := 0 to Cmds.Count - 1 do
      if FBgAway.TryGetValue(Cmds[I], Key) then BgAwayCheck(Key);
  finally
    Cmds.Free;
  end;
  if FNeedsDirty then
  begin
    FNeedsDirty := False;
    LoadNeedsYou;
  end;
  { What working agents are doing, in the order it happened. }
  Acts := nil;
  FCmdLock.Acquire;
  try
    if FAgentActivity.Count > 0 then
    begin
      Acts := TStringList.Create;
      Acts.Assign(FAgentActivity);
      FAgentActivity.Clear;
    end;
  finally
    FCmdLock.Release;
  end;
  if Acts <> nil then
  try
    for I := 0 to Acts.Count - 1 do
    begin
      Sep := Pos(#1, Acts[I]);
      if Sep > 0 then
        ShowAgentActivity(Copy(Acts[I], 1, Sep - 1), Copy(Acts[I], Sep + 1, MaxInt));
    end;
  finally
    Acts.Free;
  end;
  if FAgentsDirty then
  begin
    FAgentsDirty := False;
    LoadAgents;
    for Key in FChatWins.Keys.ToArray do
      if Copy(Key, 1, Length(AgentChatPrefix)) = AgentChatPrefix then
        LoadChatHistory(Key, True);
    FFactoryDirty := True;
  end;
  if FFactoryDirty then
  begin
    FFactoryDirty := False;
    for Key in FFactories.Keys.ToArray do LoadFactory(Key);
  end;
  if not FEventDirty then Exit;
  FEventDirty := False;
  { Coarse on purpose: the board is small and re-reading it is cheap, so a
    full refresh beats maintaining an incremental model that can drift. }
  RefreshProjects;
end;

procedure TFormMain.ReloadUpdatedApps;
const
  QUIET_MS = 400;
var
  Due: TStringList;
  Pair: TPair<string, Int64>;
  Now_: Int64;
  Bar: TLayout;
  I: Integer;
  Dirty: Boolean;
begin
  if (FAppUpdates = nil) or (FAppUpdateLock = nil) then Exit;
  { milliseconds since 1899: one clock for both threads, in every Delphi }
  Now_ := MilliSecondsBetween(Now, 0);
  Due := TStringList.Create;
  try
    FAppUpdateLock.Acquire;
    try
      for Pair in FAppUpdates do
        if Now_ - Pair.Value >= QUIET_MS then
          Due.Add(Pair.Key);
      for I := 0 to Due.Count - 1 do
        FAppUpdates.Remove(Due[I]);
    finally
      FAppUpdateLock.Release;
    end;
    for I := 0 to Due.Count - 1 do
    begin
      if not FAppBrowsers.ContainsKey(Due[I]) then Continue;
      FAppUpdateLock.Acquire;
      try
        Dirty := FAppDirty.TryGetValue(Due[I], Dirty) and Dirty;
      finally
        FAppUpdateLock.Release;
      end;
      (* The live preview -- but NOT over unsaved work. A reload throws the
         page away with whatever was typed into it, so the update is
         OFFERED instead: the bar says so, the typing survives, and the
         reload happens when the person says. The web desktop does the
         same with its "Updated -- Reload" button. *)
      if Dirty then
      begin
        if FAppHeldBars.TryGetValue(Due[I], Bar) and (Bar <> nil) then
          Bar.Visible := True;
      end
      else
        ReloadAppWindow(Due[I]);
    end;
  finally
    Due.Free;
  end;
end;

{ A fresh page: the new version, and no unsaved work in it any more. }
procedure TFormMain.ReloadAppWindow(const Project: string);
var
  Browser: TWebBrowser;
  Url: string;
  Bar: TLayout;
begin
  if not (FAppBrowsers.TryGetValue(Project, Browser) and (Browser <> nil) and
          FAppPageUrls.TryGetValue(Project, Url)) then Exit;
  FAppUpdateLock.Acquire;
  try
    FAppDirty.Remove(Project);
  finally
    FAppUpdateLock.Release;
  end;
  if FAppHeldBars.TryGetValue(Project, Bar) and (Bar <> nil) then
    Bar.Visible := False;
  Browser.URL := AppReloadURL(Url, MilliSecondsBetween(Now, 0));
end;

procedure TFormMain.AppReloadClick(Sender: TObject);
begin
  ReloadAppWindow((Sender as TButton).TagString);
end;

(* Repair the snapshot swap if it ever gets stuck.

   The other thing a white square can be. BrowserActiveChanged freezes a
   TWebBrowser into a TImage while its window is inactive, because a native
   control paints above all FMX content -- and MakeScreenshot on a
   composited WebView2 tends to come back blank, so a stuck snapshot IS a
   white square over live content.

   Being event-driven, it only ever fires when a window's Active flag
   changes. A missed or mis-ordered event -- a snapshot taken as the window
   was becoming active -- leaves the picture up with nothing to take it
   down again, because the state it is waiting for has already happened.

   So the invariant is asserted rather than merely maintained: the ACTIVE
   window's browser is live, every tick. Cheap -- a handful of controls --
   and it turns a permanent wedge into at most one frame of staleness. *)
procedure TFormMain.EnsureLiveBrowsers;
var
  I: Integer;
  B: TWebBrowser;
  Snap: TImage;
  W: TRetroWindow;
begin
  if FClosing or (FSnapshots = nil) or (FBrowsers = nil) then Exit;
  { Every entry here is live: TrackBrowser took a free notification, so a
    browser leaves the list as it dies rather than being read after it. }
  for I := 0 to FBrowsers.Count - 1 do
  begin
    B := FBrowsers[I];
    if (B = nil) or (B.Parent = nil) then Continue;
    { Created as TWebBrowser.Create(W), so the owner IS its window. }
    if not (B.Owner is TRetroWindow) then Continue;
    W := TRetroWindow(B.Owner);
    if not W.Active then Continue;
    if FSnapshots.TryGetValue(B, Snap) and (Snap <> nil) and Snap.Visible then
      Snap.Visible := False;
    if not B.Visible then B.Visible := True;
  end;
end;

procedure TFormMain.EventTimerTick(Sender: TObject);
begin
  (* PasClaw follows the system as it changes, as the web UI does: checked
     every ten seconds or so, and only while nothing was picked by hand. *)
  Inc(FThemeTick);
  if FFollowingPasClaw and (FThemeTick mod 15 = 0) and
     (SystemIsDark <> FPasClawDark) then
    UsePasClaw;
  WatchWindowPlaces;
  ApplyPendingEvents;
  EnsureLiveBrowsers;
  { Log lines arrive on their own thread and are painted here, on the main
    one, for the same reason board events are. }
  DrainLogLines;
  { And notifications, which are the same problem again: queued by the event
    thread, presented by this one. }
  DrainNotifications;
end;

procedure TFormMain.StartEventWatch;
begin
  FEventTimer := TTimer.Create(Self);
  FEventTimer.Interval := 700;
  FEventTimer.OnTimer := EventTimerTick;
  FEventTimer.Enabled := True;

  { Armed before the thread exists. Clearing the cancel latch from inside
    the watcher would race a cancel that arrived first -- see BeginEvents. }
  FClient.BeginEvents;
  FEventThread := TEventWatchThread.Create(Self);
  FEventThread.Start;
end;

{ -------------------------------------------------- period-native output -- }

procedure TFormMain.RenderUIBlocks(const Project: string;
  const Blocks: TUIBlocks);
var
  I: Integer;
begin
  for I := 0 to High(Blocks) do
    case Blocks[I].Kind of
      ubWizard:            ShowWizard(Project, Blocks[I]);
      ubMessage, ubAsk:    ShowAsk(Project, Blocks[I]);
    end;
end;

procedure TFormMain.PaintWizard;
var
  Lbl: TLabel;
  I: Integer;
  Side: TRectangle;
begin
  if (FWizPage = nil) or (FWizWin = nil) then Exit;
  while FWizPage.ChildrenCount > 0 do
    FWizPage.Children[0].Free;

  { The blue side panel: every wizard of the era had one, and it is what
    makes this read as a wizard rather than a form. }
  Side := TRectangle.Create(FWizPage);
  Side.Parent := FWizPage;
  Side.Align := TAlignLayout.Left;
  Side.Width := 78;
  Side.Margins.Rect := TRectF.Create(0, 0, 10, 0);
  Side.Stroke.Kind := TBrushKind.None;

  Lbl := TLabel.Create(FWizPage);
  Lbl.Parent := FWizPage;
  Lbl.Align := TAlignLayout.Top;
  Lbl.Height := 22;
  Lbl.StyledSettings := Lbl.StyledSettings - [TStyledSetting.Style];
  Lbl.TextSettings.Font.Style := [TFontStyle.fsBold];
  Lbl.Text := FWizSteps[FWizIndex].Title;

  Lbl := TLabel.Create(FWizPage);
  Lbl.Parent := FWizPage;
  Lbl.Align := TAlignLayout.Top;
  Lbl.Height := 44;
  Lbl.WordWrap := True;
  Lbl.Text := FWizSteps[FWizIndex].Body;

  { The whole plan stays visible while one step is approved. }
  for I := 0 to High(FWizSteps) do
  begin
    Lbl := TLabel.Create(FWizPage);
    Lbl.Parent := FWizPage;
    Lbl.Align := TAlignLayout.Top;
    Lbl.Height := 18;
    Lbl.Text := IntToStr(I + 1) + '. ' + FWizSteps[I].Title;
    if I = FWizIndex then
    begin
      Lbl.StyledSettings := Lbl.StyledSettings - [TStyledSetting.Style];
      Lbl.TextSettings.Font.Style := [TFontStyle.fsBold];
    end;
  end;

  FWizBack.Enabled := FWizIndex > 0;
  if FWizIndex = High(FWizSteps) then
    FWizNext.Text := 'Finish'
  else
    FWizNext.Text := 'Next >';
  FWizWin.Caption := Format('%s -- step %d of %d',
    [FWizTitle, FWizIndex + 1, Length(FWizSteps)]);
end;

procedure TFormMain.WizardBack(Sender: TObject);
begin
  if FWizIndex > 0 then
  begin
    Dec(FWizIndex);
    PaintWizard;
  end;
end;

procedure TFormMain.WizardNext(Sender: TObject);
var
  I, Count: Integer;
  Project: string;
  Titles: TStringList;
begin
  if FWizIndex < High(FWizSteps) then
  begin
    Inc(FWizIndex);
    PaintWizard;
    Exit;
  end;
  { Finish: the approved plan becomes the board. That gesture -- Next, Next,
    Finish -> real tasks -- is the whole point of rendering it as a wizard.

    One round trip PER STEP, so a ten-step plan was ten of them on the
    click. The window closes immediately and the tasks appear as they land. }
  Titles := TStringList.Create;
  for I := 0 to High(FWizSteps) do
    if Trim(FWizSteps[I].Title) <> '' then
      Titles.Add(FWizSteps[I].Title);
  Count := Titles.Count;
  Project := FWizProject;
  if FWizWin <> nil then FWizWin.Close;
  FWizWin := nil;
  Async('Board',
    procedure
    var
      J: Integer;
    begin
      try
        for J := 0 to Titles.Count - 1 do
          FClient.CreateTask(Project, Titles[J]);
      finally
        { Owned by the worker: the UI thread is long past this point, and a
          list freed on the caller's side would be freed mid-loop. }
        Titles.Free;
      end;
    end,
    procedure
    begin
      RefreshProjects;
      Say(Format('%d task(s) added to %s.', [Count, Project]));
    end);
end;

procedure TFormMain.ShowWizard(const Project: string; const Block: TUIBlock);
var
  Wrap, Foot: TLayout;
  B: TButton;
begin
  if Length(Block.Steps) = 0 then Exit;
  if FWizWin <> nil then FWizWin.Close;

  FWizProject := Project;
  FWizSteps := Block.Steps;
  FWizIndex := 0;
  FWizTitle := Block.Title;
  if FWizTitle = '' then FWizTitle := 'Plan';

  FWizWin := TrackWindow(FDesktop.CreateWindow(FWizTitle, 460, 320));
  FWizWin.ShowMax := False;

  Wrap := TLayout.Create(FWizWin);
  Wrap.Parent := FWizWin.Client;
  Wrap.Align := TAlignLayout.Client;

  Foot := TLayout.Create(FWizWin);
  Foot.Parent := FWizWin.Client;
  Foot.Align := TAlignLayout.Bottom;
  Foot.Height := 34;

  B := TButton.Create(FWizWin);
  B.Parent := Foot;
  B.Align := TAlignLayout.Right;
  B.Width := 80;
  B.Margins.Rect := TRectF.Create(4, 4, 8, 4);
  B.Text := 'Cancel';
  B.OnClick := DialogCancel;

  FWizNext := TButton.Create(FWizWin);
  FWizNext.Parent := Foot;
  FWizNext.Align := TAlignLayout.Right;
  FWizNext.Width := 80;
  FWizNext.Margins.Rect := TRectF.Create(4, 4, 0, 4);
  FWizNext.Text := 'Next >';
  FWizNext.Default := True;
  FWizNext.OnClick := WizardNext;

  FWizBack := TButton.Create(FWizWin);
  FWizBack.Parent := Foot;
  FWizBack.Align := TAlignLayout.Right;
  FWizBack.Width := 80;
  FWizBack.Margins.Rect := TRectF.Create(4, 4, 0, 4);
  FWizBack.Text := '< Back';
  FWizBack.OnClick := WizardBack;

  FWizPage := TLayout.Create(FWizWin);
  FWizPage.Parent := Wrap;
  FWizPage.Align := TAlignLayout.Client;
  FWizPage.Padding.Rect := TRectF.Create(8, 8, 8, 4);

  PaintWizard;
end;

procedure TFormMain.AskButtonClick(Sender: TObject);
var
  Answer, Project: string;
  Input: TMemo;
begin
  Answer := (Sender as TButton).TagString;
  Project := FPendingProject;
  if FDialogWin <> nil then FDialogWin.Close;
  FDialogWin := nil;
  if (Project = '') or (Answer = '') then Exit;
  { The chosen label continues the conversation -- the dialog IS the turn. }
  if FChatInputs.TryGetValue(Project, Input) and (Input <> nil) then
  begin
    Input.Text := Answer;
    OpenChat(Project);
  end;
end;

procedure TFormMain.ShowAsk(const Project: string; const Block: TUIBlock);
var
  W: TRetroWindow;
  L: TLabel;
  Row: TLayout;
  B: TButton;
  I: Integer;
begin
  FPendingProject := Project;
  W := TrackWindow(FDesktop.CreateWindow(
    IfThenStr(Block.Title <> '', Block.Title, 'PasClaw'), 380, 170));
  W.ShowMax := False;
  W.ShowMin := False;
  W.Sizeable := False;
  FDialogWin := W;

  Row := TLayout.Create(W);
  Row.Parent := W.Client;
  Row.Align := TAlignLayout.Bottom;
  Row.Height := 34;

  for I := High(Block.Buttons) downto 0 do
  begin
    B := TButton.Create(W);
    B.Parent := Row;
    B.Align := TAlignLayout.Right;
    B.Width := 88;
    B.Margins.Rect := TRectF.Create(4, 4, 4, 4);
    B.Text := Block.Buttons[I].Caption;
    B.TagString := Block.Buttons[I].Value;
    B.OnClick := AskButtonClick;
    if I = 0 then B.Default := True;
  end;

  L := TLabel.Create(W);
  L.Parent := W.Client;
  L.Align := TAlignLayout.Client;
  L.Margins.Rect := TRectF.Create(10, 10, 10, 4);
  L.WordWrap := True;
  L.Text := Block.Text;
end;

{ ------------------------------------------------------------------ chat -- }

procedure TFormMain.OpenChat(const Project: string);
var
  W: TRetroWindow;
  Log, Input: TMemo;
  Bar: TLayout;
  Send, Vers, BgBtn, SpeakBtn, AttachBtn, MicBtn: TButton;
  BgGlyph: TPath;
  Tray: THorzScrollBox;
  Row: TProjectRow;
  Title: string;
  Flow: TVertScrollBox;
  Status: TChatStatusRow;
begin
  if FChatWins.TryGetValue(Project, W) and (W <> nil) then
  begin
    W.Restore;
    Exit;
  end;

  if Project = ResearchChatKey then
    Title := 'Research'
  else if Project = ShellChatKey then
    Title := 'Ask PasClaw'
  else if Copy(Project, 1, Length(AgentChatPrefix)) = AgentChatPrefix then
    Title := 'Agent ' + Copy(Project, Length(AgentChatPrefix) + 1, MaxInt)
  else if Project = PlainChatKey then
    Title := 'PasClaw'
  else if Copy(Project, 1, Length(SessionChatPrefix)) = SessionChatPrefix then
    Title := 'Session ' + Copy(Project, Length(SessionChatPrefix) + 1, MaxInt)
  else
  begin
    Title := Project;
    if ProjectByName(Project, Row) then Title := Row.Title;
  end;
  if Project = ShellChatKey then
    W := TrackWindow(FDesktop.CreateWindow(Title, 640, 480))
  else
    W := TrackWindow(FDesktop.CreateWindow(Title + ' -- Chat', 520, 420));
  FChatWins.AddOrSetValue(Project, W);

  Bar := TLayout.Create(W);
  Bar.Parent := W.Client;
  { MostBottom, with the status row and task list: see where those are made }
  Bar.Align := TAlignLayout.MostBottom;
  Bar.Height := ChatComposerHeight;
  Bar.Padding.Rect := TRectF.Create(2, 2, 2, 2);

  if Project = ShellChatKey then
    BuildShellPicker(W, Bar);
  { Voice, Reply audio and This computer, under the box }
  if ChatHasVoiceRow(Project) then
    BuildVoiceRow(W, Bar, Project);

  Send := TButton.Create(W);
  Send.Parent := Bar;
  Send.Align := TAlignLayout.Right;
  Send.Width := 68;
  Send.Margins.Left := 4;
  Send.Text := 'Send';
  Send.TagString := Project;
  Send.OnClick := SendChat;
  FChatSendBtns.AddOrSetValue(Project, Send);

  { Every turn that touches the app leaves a version behind; this opens the
    most recent earlier one. The transcript names them, so the button is the
    door rather than the record. }
  Vers := TButton.Create(W);
  Vers.Parent := Bar;
  Vers.Align := TAlignLayout.Right;
  Vers.Width := 76;
  Vers.Margins.Left := 4;
  Vers.Text := 'Versions';
  Vers.TagString := Project;
  Vers.OnClick := ViewVersionClick;
  { a project's app has versions; the shell and plain chats have none }
  Vers.Visible := not IsSyntheticChat(Project);

  (* Send to background. Only while the gateway says the turn waits on
     something that can be sent: UpdateChatButton shows it. An icon -- the
     web UI's glyph, from the same generated outline Studio's button uses
     (GLYPH_BGSEND) -- with the hint saying what it does; no caption, so it
     costs the bar 30 px and not 132. *)
  BgBtn := TButton.Create(W);
  BgBtn.Parent := Bar;
  BgBtn.Align := TAlignLayout.Right;
  BgBtn.Width := 30;
  BgBtn.Margins.Left := 4;
  BgBtn.Text := '';
  BgBtn.Hint := BgSendHint;
  BgBtn.ShowHint := True;
  BgGlyph := TPath.Create(BgBtn);
  BgGlyph.Parent := BgBtn;
  BgGlyph.HitTest := False;
  BgGlyph.Align := TAlignLayout.Center;
  BgGlyph.SetBounds(0, 0, 15, 15);
  BgGlyph.WrapMode := TPathWrapMode.Fit;
  BgGlyph.Data.Data := GLYPH_BGSEND;
  BgGlyph.Stroke.Kind := TBrushKind.None;
  BgGlyph.Fill.Kind := TBrushKind.Solid;
  { its colour is the theme's text colour, taken when the button is shown
    (UpdateChatButton) }
  BgBtn.TagString := Project;
  BgBtn.OnClick := ChatBgClick;
  BgBtn.Visible := False;
  FChatBgBtns.AddOrSetValue(Project, BgBtn);
  MarkLayoutDirty;

  SpeakBtn := TButton.Create(W);
  SpeakBtn.Parent := Bar;
  SpeakBtn.Align := TAlignLayout.Right;
  SpeakBtn.Width := 60;
  SpeakBtn.Margins.Left := 4;
  SpeakBtn.Text := 'Speak';
  SpeakBtn.Hint := 'Read the last reply aloud (the voice is chosen in Set up PasClaw)';
  SpeakBtn.ShowHint := True;
  SpeakBtn.TagString := Project;
  SpeakBtn.OnClick := ChatSpeakClick;
  { Research answers are pages, not replies in this window }
  SpeakBtn.Visible := Project <> ResearchChatKey;
  FChatSpeakBtns.AddOrSetValue(Project, SpeakBtn);

  (* Files, as the web chats take them: Attach picks them, or drop them on
     the window. Each shows as a chip in a strip across the top of the
     composer until Send; see TChatAttachItem. Not in Research, whose
     message is a search query. *)
  FChatBars.AddOrSetValue(Project, Bar);
  Tray := THorzScrollBox.Create(W);
  Tray.Parent := Bar;
  { MostTop: across the whole composer, above the buttons and the box }
  Tray.Align := TAlignLayout.MostTop;
  Tray.Height := ChatTrayHeight;
  Tray.Margins.Bottom := 2;
  Tray.ShowScrollBars := True;
  Tray.Visible := False;
  Tray.TagString := Project;
  { the composer's own height, which the strip adds to: the shell's is
    taller, for its picker row }
  Tray.TagFloat := Bar.Height;
  FChatTrays.AddOrSetValue(Project, Tray);
  AttachBtn := TButton.Create(W);
  AttachBtn.Parent := Bar;
  AttachBtn.Align := TAlignLayout.Left;
  AttachBtn.Width := 64;
  AttachBtn.Margins.Right := 4;
  AttachBtn.Text := 'Attach';
  AttachBtn.Hint := 'Attach files -- or drop them on this window. Text files ' +
                    'go into the message; anything else is saved in the ' +
                    'workspace for the agent to open.';
  AttachBtn.ShowHint := True;
  AttachBtn.TagString := Project;
  AttachBtn.OnClick := ChatAttachClick;
  AttachBtn.Visible := Project <> ResearchChatKey;

  MicBtn := TButton.Create(W);
  MicBtn.Parent := Bar;
  MicBtn.Align := TAlignLayout.Left;
  MicBtn.Width := 52;
  MicBtn.Margins.Right := 4;
  MicBtn.Text := 'Mic';
  MicBtn.Hint := 'Dictate: record from the microphone and put the words in ' +
                 'the box. Press again to stop.';
  MicBtn.ShowHint := True;
  MicBtn.TagString := Project;
  MicBtn.OnClick := ChatMicClick;
  FChatMicBtns.AddOrSetValue(Project, MicBtn);

  Input := TMemo.Create(W);
  Input.Parent := Bar;
  Input.Align := TAlignLayout.Client;
  Input.TextSettings.WordWrap := True;
  { the name the screen tools know it by: an agent types into "Message" }
  Input.Hint := 'Message';
  Input.TagString := Project;
  Input.OnChangeTracking := ChatInputChanged;
  Input.OnKeyDown := ChatInputKeyDown;
  FChatInputs.AddOrSetValue(Project, Input);
  if Project <> ResearchChatKey then
  begin
    { the box, the composer and the strip take a drop, and so does the
      transcript below: the window's whole face, as on the web }
    Input.OnDragOver := ChatDragOver;
    Input.OnDragDrop := ChatDragDrop;
    Bar.TagString := Project;
    Bar.HitTest := True;
    Bar.OnDragOver := ChatDragOver;
    Bar.OnDragDrop := ChatDragDrop;
    Tray.OnDragOver := ChatDragOver;
    Tray.OnDragDrop := ChatDragDrop;
  end;

  (* The transcript, in ORDINARY FMX CONTROLS.

     It was a TWebBrowser, and that is what made this window a white square.
     A browser is a native control: it paints above all FMX content, so it
     needs a snapshot-swap dance to coexist with overlapping windows, and
     its engine initialises asynchronously -- hand it a document in the same
     turn you create it and the document is simply dropped. Under the legacy
     IE engine that worked by accident, because that one initialised
     synchronously; the moment WebView2 actually engaged, the chat went
     blank.

     None of that machinery was buying anything. A conversation is a stack
     of paragraphs, and a scroll box of labels renders it with no native
     control, no snapshot, no engine, and no way to be blank. PasClaw Studio
     reached the same conclusion -- its chat has no browser in it either.

     The cost is real and worth naming: an FMX TLabel has no rich text, so
     bold and links are flattened (see FlattenInline) rather than styled.
     Structure survives -- headings, bullets, quotes and code blocks are
     each their own control -- and a readable transcript beats a beautifully
     specified white rectangle. *)
  Flow := TVertScrollBox.Create(W);
  Flow.Parent := W.Client;
  Flow.Align := TAlignLayout.Client;
  FChatFlows.AddOrSetValue(Project, Flow);
  FChatPainted.Remove(Project);   { a new, empty transcript }
  if Project <> ResearchChatKey then
  begin
    Flow.TagString := Project;
    Flow.OnDragOver := ChatDragOver;
    Flow.OnDragDrop := ChatDragDrop;
  end;

  (* What the turn in flight is doing, and for how long, with the turn's
     task list above it -- under the reply as it streams, where the web UI
     has them, and just above the box you type in: transcript, live reply,
     task list, status row, composer.

     Creation order does not get that. FMX stacks bottom-aligned controls
     by where each one currently IS, and a control that starts hidden has
     never been placed: shown mid-turn, these two came out ABOVE the live
     reply, which had been laid out once at creation. So the three of them
     are MostBottom, a group FMX always stacks before the plain Bottom live
     reply, and PaintChatStatus puts each one just above its neighbour as
     it shows it, so the order inside the group is the one meant. Hidden
     until a turn starts. *)
  Status := TChatStatusRow.Create(W);
  Status.Parent := W.Client;
  Status.Composer := Bar;
  Status.Tasks := TChatTasksBox.Create(W);
  Status.Tasks.Parent := W.Client;
  FChatStatus.AddOrSetValue(Project, Status);

  { The live view for a turn in flight. Chunks arrive many times a second
    and rebuilding the stack per chunk would be unusable, so streaming text
    goes to one label at the bottom and joins the transcript when it
    settles. }
  Log := TMemo.Create(W);
  Log.Parent := W.Client;
  Log.Align := TAlignLayout.Bottom;
  Log.Height := 120;
  Log.ReadOnly := True;
  Log.TextSettings.WordWrap := True;
  Log.Visible := False;
  FChatLogs.AddOrSetValue(Project, Log);

  if not FChatHistory.ContainsKey(Project) then
    FChatHistory.AddOrSetValue(Project, '[]');

  if not FChatTurns.ContainsKey(Project) then
  begin
    if Copy(Project, 1, Length(AgentChatPrefix)) = AgentChatPrefix then
      AppendTurn(Project, 'assistant',
        'Messages go to this agent''s mailbox. It answers on its own turn, ' +
        'and what it does shows here as it works.')
    else if Project = ShellChatKey then
      AppendTurn(Project, 'assistant',
        'Ask anything, describe an app, or tell the desktop what to do: ' +
        '"tile the windows", "build me a stopwatch", "make the Notes app ' +
        'dark". Ctrl+K opens this from anywhere.')
    else if IsSyntheticChat(Project) then
      AppendTurn(Project, 'assistant',
        'Ask PasClaw anything. This window is not tied to a project, so ' +
        'nothing here builds an app.')
    else
      AppendTurn(Project, 'assistant',
        'Describe the app you want. PasClaw builds it into this project ' +
        'and it opens as a window.');
  end;
  RenderTranscript(Project);
  ShowStreaming(Project, False);
  PaintChatTray(Project);
  { The Research window reopened while its research still runs picks the
    run up again; any other window opens idle and stays hidden. }
  PaintChatStatuses;
  { What was said here before, from this desktop or the web one. }
  LoadChatHistory(Project);
  { a subagent sent away from it may have finished while it was closed }
  BgAwayCheck(Project);
end;



{ Escape a string for embedding in a JSON literal. Chat text routinely
  carries newlines and quotes, and an unescaped control character would make
  the whole request unparseable at the gateway. }
function JsonStr(const S: string): string;
var
  I: Integer;
  C: Char;
begin
  Result := '';
  for I := 1 to Length(S) do
  begin
    C := S[I];
    case C of
      '"':  Result := Result + '\"';
      '\': Result := Result + '\\';
      #8:   Result := Result + '\b';
      #9:   Result := Result + '\t';
      #10:  Result := Result + '\n';
      #12:  Result := Result + '\f';
      #13:  Result := Result + '\r';
    else
      if C < ' ' then
        Result := Result + '\u' + LowerCase(IntToHex(Ord(C), 4))
      else
        Result := Result + C;
    end;
  end;
end;

{ The builder overlay. Same text the browser client sends, for the same
  reason: the deliverable is software, not an essay. }
(* The system prompt a chat sends.

   Empty for every synthetic key, not just the plain-chat one. A session
   reopened from the Library is filed under ':session:<id>', and sending the
   builder prompt for it told the model to write an app into
   projects/:session:<id>/app/ -- a path that cannot exist -- instead of
   just continuing the conversation. The gateway's own default prompt
   applies to these, which is the point of them. *)
function BuilderPrompt(const Project: string): string;
begin
  if IsSyntheticChat(Project) then Exit('');
  Result :=
    'You are working inside the PasClaw Desktop project "' + Project + '".' + sLineBreak +
    'Deliverables are APPS, not essays. When the user asks for something, ' +
    'build it as software they can open in a window.' + sLineBreak + sLineBreak +
    'Write the app into projects/' + Project + '/app/ inside the workspace, ' +
    'and maintain projects/' + Project + '/app/app.json with name, kind ' +
    '(page|html|python), entry and window size.' + sLineBreak +
    'Choose the lightest kind that works: "page" (a static document, no ' +
    'scripts), then "html" (a self-contained page WITH scripts), then ' +
    '"python".' + sLineBreak +
    'An html app persists data through the desktop SDK -- include ' +
    '<script src="pasclaw.js"> and call pasclaw.getJSON / pasclaw.setJSON. ' +
    'Do not fetch the API directly; the app is sandboxed and it will be ' +
    'blocked.' + sLineBreak +
    'The sandbox blocks EVERY off-origin URL, looks included: CDN ' +
    'scripts, stylesheets, fonts and images all silently fail to load, ' +
    'so an app styled from cdn.tailwindcss.com or Google Fonts renders ' +
    'as bare unstyled HTML. Make the page SELF-CONTAINED: write your own ' +
    'CSS in a <style> block, use system font stacks, and draw icons as ' +
    'inline SVG or unicode. No <script src> or <link href> pointing off ' +
    'the page except pasclaw.js. If a real library or font is genuinely ' +
    'needed, VENDOR it: download the file into the app directory with ' +
    'web_fetch (save_to=projects/' + Project + '/app/vendor/<file>) and ' +
    'reference it relatively (<script src="vendor/chart.js">). ' +
    'Same-origin files are served and the sandbox allows them. Prefer ' +
    'inline over vendored, vendored over nothing at all -- and keep ' +
    'vendored files small and few; never hot-link.' +
    sLineBreak + sLineBreak +
    'Keep the board current with the project and task tools as you work, ' +
    'and be brief in chat -- the app is the answer.';
end;


(* One colour of the current theme, as "#rrggbb".

   The chat pane is an HTML document, so it needs real colour values rather
   than a style lookup -- and a pane that stayed white inside a Windows 3.1
   desktop would be the one thing on screen ignoring the theme.

   Two sources, both already in the tree. With a skin selected, the .skin
   file IS a palette: "face=C0C0C0" and friends. Without one, the style's
   own colours live in the .style, and its .rolemap records the byte offset
   of every colour literal -- which is how the skin engine patches them, and
   just as good for reading one out. Falls back to the caller's value when
   neither is available, so a missing styles directory costs the theme, not
   the window. *)
function TFormMain.StyleColor(const Role, Fallback: string): string;
var
  Lines: TStringList;
  I, Ofs: Integer;
  Key, Val, MapFile, Line: string;
  FS: TFileStream;
  Buf: array[0..8] of Byte;
begin
  Result := Fallback;

  { A skin, if one is chosen: plain name=RRGGBB text. }
  if (FSkinFile <> '') and TFile.Exists(FSkinFile) then
  begin
    Lines := TStringList.Create;
    try
      try
        Lines.LoadFromFile(FSkinFile);
      except
        Exit;
      end;
      for I := 0 to Lines.Count - 1 do
      begin
        Line := Trim(Lines[I]);
        if (Line = '') or (Line[1] = ';') or (Line[1] = '[') then Continue;
        Key := Trim(Copy(Line, 1, Pos('=', Line) - 1));
        if not SameText(Key, Role) then Continue;
        Val := Trim(Copy(Line, Pos('=', Line) + 1, MaxInt));
        if Length(Val) = 6 then Exit('#' + Val);
      end;
    finally
      Lines.Free;
    end;
    Exit;
  end;

  { Otherwise the style itself, at the offset its role map records. }
  if (FStyleFile = '') or not TFile.Exists(FStyleFile) then Exit;
  MapFile := ChangeFileExt(FStyleFile, '.rolemap');
  if not TFile.Exists(MapFile) then Exit;
  Lines := TStringList.Create;
  try
    try
      Lines.LoadFromFile(MapFile);
    except
      Exit;
    end;
    Ofs := -1;
    for I := 0 to Lines.Count - 1 do
    begin
      Line := Trim(Lines[I]);
      if Pos('=', Line) = 0 then Continue;
      Key := Trim(Copy(Line, 1, Pos('=', Line) - 1));
      if not SameText(Key, Role) then Continue;
      Val := Trim(Copy(Line, Pos('=', Line) + 1, MaxInt));
      if Pos(',', Val) > 0 then Val := Copy(Val, 1, Pos(',', Val) - 1);
      Ofs := StrToIntDef(Trim(Val), -1);
      Break;
    end;
    if Ofs < 0 then Exit;
    try
      FS := TFileStream.Create(FStyleFile, fmOpenRead or fmShareDenyWrite);
      try
        if Ofs + 9 > FS.Size then Exit;
        FS.Position := Ofs;
        FS.ReadBuffer(Buf, 9);
      finally
        FS.Free;
      end;
    except
      Exit;
    end;
    { The literal is xAARRGGBB; the alpha byte is not ours to keep. }
    if Chr(Buf[0]) <> 'x' then Exit;
    Result := '#' + Chr(Buf[3]) + Chr(Buf[4]) + Chr(Buf[5]) +
                    Chr(Buf[6]) + Chr(Buf[7]) + Chr(Buf[8]);
  finally
    Lines.Free;
  end;
end;

{ Record a completed turn. Role is 'user', 'assistant' or 'tool'. }
procedure TFormMain.AppendTurn(const Project, Role, Text_: string);
var
  L: TStringList;
begin
  if FChatTurns = nil then Exit;
  if not FChatTurns.TryGetValue(Project, L) then
  begin
    L := TStringList.Create;
    FChatTurns.Add(Project, L);
  end;
  { Tab-separated so a turn containing newlines stays one entry. }
  L.Add(Role + #9 + StringReplace(Text_, #9, '  ', [rfReplaceAll]));
end;

(* Rebuild the whole transcript as an HTML document.

   Whole-document rather than incremental: a conversation is tens of turns,
   the markdown pass is string work, and the alternative is maintaining a
   DOM through a browser control's scripting bridge for no visible gain. *)
(* Put GENERATED html into a browser control.

   Through a temporary file and .URL, not LoadFromStrings, and that swap is
   the whole of this. The evidence is the split in this very file: every
   place that assigns .URL renders -- app windows, answer pages -- and every
   place that called LoadFromStrings came up a white square. Same windows,
   same host layout, same snapshot machinery, same engine.

   The difference is what the engine can defer. WebView2 initialises
   ASYNCHRONOUSLY, and FMX's delegate holds a pending URL until the core is
   ready; a string handed over before then has nothing to be held in and is
   simply dropped. Under the legacy IE engine, which initialised
   synchronously, the same call worked -- which is why this only started when
   the WindowsEngine assignment was moved above Parent and Edge actually
   engaged for the first time.

   The file name carries a counter because navigating to the URL already
   showing is not a navigation: without it the second render of a chat would
   do nothing. The previous file is deleted as the next is written, so a
   conversation leaves one file behind, not one per turn. *)
function TFormMain.ShowHtml(B: TWebBrowser; const Key, Html: string): Boolean;
var
  Dir, Path, Old, Enc: string;
begin
  Result := False;
  if B = nil then Exit;
  if FHtmlFiles = nil then FHtmlFiles := TDictionary<string, string>.Create;

  Inc(FHtmlSeq);
  Dir := TIOPath.GetTempPath;
  Path := TIOPath.Combine(Dir,
    'pasclaw-' + SafeFileKey(Key) + '-' + IntToStr(FHtmlSeq) + '.html');
  try
    TFile.WriteAllText(Path, Html, TEncoding.UTF8);
  except
    { A temp directory we cannot write is not a reason to fault; the window
      stays blank and the Log window will have the trace. }
    Exit;
  end;

  if FHtmlFiles.TryGetValue(Key, Old) and (Old <> '') and (Old <> Path) then
    try
      TFile.Delete(Old);
    except
      { a leftover temp file is not worth an exception }
    end;
  FHtmlFiles.AddOrSetValue(Key, Path);

  { file:/// plus forward slashes, with the characters a path may legally
    contain and a URL may not. Windows temp paths live under a profile
    directory, which routinely has a space in it. }
  Enc := StringReplace(Path, '\', '/', [rfReplaceAll]);
  Enc := StringReplace(Enc, '%', '%25', [rfReplaceAll]);
  Enc := StringReplace(Enc, ' ', '%20', [rfReplaceAll]);
  Enc := StringReplace(Enc, '#', '%23', [rfReplaceAll]);
  Enc := StringReplace(Enc, '?', '%3F', [rfReplaceAll]);
  if (Length(Enc) > 0) and (Enc[1] <> '/') then Enc := '/' + Enc;
  B.URL := 'file://' + Enc;
  Result := True;
end;

{ Take the generated documents with us. They are in the system temp
  directory, so leaving them is not a leak so much as litter -- but litter
  with a conversation in it. }
procedure TFormMain.DiscardHtmlFiles;
var
  Path: string;
begin
  if FHtmlFiles = nil then Exit;
  for Path in FHtmlFiles.Values do
    if Path <> '' then
      try
        TFile.Delete(Path);
      except
      end;
  FreeAndNil(FHtmlFiles);
end;

{ A key that is safe as part of a file name. Project slugs already are, but
  the synthetic chat keys start with a colon. }
function TFormMain.SafeFileKey(const Key: string): string;
var
  I: Integer;
  C: Char;
begin
  Result := '';
  for I := 1 to Length(Key) do
  begin
    C := Key[I];
    if CharInSet(C, ['a'..'z', 'A'..'Z', '0'..'9', '-', '_']) then
      Result := Result + C
    else
      Result := Result + '-';
  end;
  if Result = '' then Result := 'chat';
end;

(* Build the transcript out of controls.

   One control per BLOCK, not per turn: the parsing lives in
   PasClaw.Client.Markdown where FPC compiles it and client_markdown_tests
   asserts it, and everything left here is "make a label, make a memo".
   That division is deliberate -- this file has no compiler in CI, so the
   less judgement it carries the better.

   New turns are added under the ones already painted (FChatPainted); the
   whole transcript is built again only when what is painted is no longer
   the start of the conversation. *)
procedure TFormMain.RenderTranscript(const Project: string);
var
  Again: TThreadProcedure;
  Flow: TVertScrollBox;
  L, Painted: TStringList;
  I, T, From, Kept: Integer;
  Role, Text_, Entry: string;
  Append: Boolean;
  Below: Single;
  C: TControl;
begin
  if not FChatFlows.TryGetValue(Project, Flow) then Exit;
  if Flow = nil then Exit;
  if not FChatTurns.TryGetValue(Project, L) then L := nil;
  if not FChatPainted.TryGetValue(Project, Painted) then
  begin
    Painted := TStringList.Create;
    FChatPainted.Add(Project, Painted);
  end;

  (* Only the new turns, when what is painted is still the start of the
     conversation -- the usual case: a turn was added. A turn renders this
     two or three times, and building every turn's controls each time made
     a long chat stall longer at every turn. Anything else (the history
     loaded again, a different one) is painted from the top, as always. *)
  Append := (L <> nil) and (Painted.Count > 0) and (Painted.Count <= L.Count);
  if Append then
    for I := 0 to Painted.Count - 1 do
      if Painted[I] <> L[I] then
      begin
        Append := False;
        Break;
      end;

  Flow.BeginUpdate;
  try
    if Append then
      From := Painted.Count
    else
    begin
      while Flow.Content.ChildrenCount > 0 do
        Flow.Content.Children[Flow.Content.ChildrenCount - 1].Free;
      Painted.Clear;
      From := 0;
    end;

    Kept := Flow.Content.ChildrenCount;
    Below := 0;
    for I := 0 to Kept - 1 do
      if Flow.Content.Children[I] is TControl then
      begin
        C := TControl(Flow.Content.Children[I]);
        Below := Max(Below, C.Position.Y + C.Height);
      end;

    if L <> nil then
      for I := From to L.Count - 1 do
      begin
        Entry := L[I];
        Painted.Add(Entry);
        T := Pos(#9, Entry);
        if T = 0 then Continue;
        Role  := Copy(Entry, 1, T - 1);
        Text_ := Copy(Entry, T + 1, MaxInt);
        AddTurnControls(Flow, Role, Text_);
      end;

    (* FMX stacks top-aligned controls by where they are, not by when they
       were added. New ones start at the top, so a turn added under turns
       already laid out would be stacked above them. Placed below the
       last, in order, before EndUpdate lays them out. *)
    for I := Kept to Flow.Content.ChildrenCount - 1 do
      if Flow.Content.Children[I] is TControl then
        TControl(Flow.Content.Children[I]).Position.Y := Below + 1 + (I - Kept);
  finally
    Flow.EndUpdate;
  end;
  { The newest turn is the one you want to be looking at. }
  Flow.ViewportPosition := PointF(0, Flow.Content.Height);
  (* And again once layout has settled: a label that wraps takes its real
     height a pass later, and the content then ends below where the scroll
     stopped -- the last lines of a reply, or an action the shell reported,
     out of sight. Through the dictionary, in case the window closed. *)
  Again :=
    procedure
    var
      F: TVertScrollBox;
    begin
      if GUIAlive and (FChatFlows <> nil) and
         FChatFlows.TryGetValue(Project, F) and (F = Flow) then
        F.ViewportPosition := PointF(0, F.Content.Height);
    end;
  TThread.ForceQueue(nil, Again);
end;

(* '#RRGGBB' -> an OPAQUE TAlphaColor.

   Explicit rather than StringToAlphaColor, which reads a six-digit value as
   AARRGGBB -- alpha byte absent, therefore zero, therefore text that is
   perfectly laid out and completely invisible. Which is the same bug as the
   white square this window has just come out of, and would have been a
   miserable one to find twice. *)
function HexColor(const S: string; Fallback: TAlphaColor): TAlphaColor;
var
  V: Integer;
  T: string;
begin
  T := Trim(S);
  if (T <> '') and (T[1] = '#') then Delete(T, 1, 1);
  if Length(T) <> 6 then Exit(Fallback);
  if not TryStrToInt('$' + T, V) then Exit(Fallback);
  Result := TAlphaColor($FF000000 or Cardinal(V));
end;

{ One turn: a speaker line, then a control per markdown block. }
procedure TFormMain.AddTurnControls(Flow: TVertScrollBox;
  const Role, Text_: string);
var
  Blocks: TMdBlocks;
  I: Integer;
  Who, Body, Typed: string;
  Atts: TAttachments;

  { Every control here is Align=Top inside the scroll box's content, so the
    box stacks them and sizes itself. }
  function NewLabel(const S: string; Size: Single; Bold: Boolean;
    Indent: Single; const ColorRole, Fallback: string): TLabel;
  begin
    Result := TLabel.Create(Flow);
    Result.Parent := Flow.Content;
    Result.Align := TAlignLayout.Top;
    Result.Margins.Rect := TRectF.Create(8 + Indent, 2, 8, 2);
    Result.StyledSettings := [];
    Result.AutoSize := True;
    Result.TextSettings.WordWrap := True;
    Result.TextSettings.Font.Size := Size;
    if Bold then
      Result.TextSettings.Font.Style := [TFontStyle.fsBold]
    else
      Result.TextSettings.Font.Style := [];
    Result.TextSettings.FontColor :=
      HexColor(StyleColor(ColorRole, Fallback), TAlphaColors.Black);
    Result.Text := S;
  end;

begin
  if Role = 'user' then Who := 'You'
  else if Role = 'tool' then Who := ''
  else if Role = 'toolerr' then Who := ''
  else Who := 'PasClaw';

  { Tool lines are machinery, not conversation: small, indented, no
    speaker. An error among them is the same shape in the accent colour, so
    it reads as part of the same stream rather than a separate event. }
  if Role = 'tool' then
  begin
    NewLabel(Text_, 11, False, 14, 'text', '#000000').Opacity := 0.65;
    Exit;
  end;
  if Role = 'toolerr' then
  begin
    NewLabel(Text_, 11, False, 14, 'titleA', '#000080');
    Exit;
  end;

  NewLabel(Who, 11, True, 0, 'titleA', '#000080');

  (* A message with files in it -- from this desktop or a web chat -- shows
     them as cards, not as the text the model reads: a file's whole
     contents in the transcript is a wall, and a path line is noise. *)
  Body := Text_;
  if Role = 'user' then
  begin
    Atts := AttachParse(Text_, Typed);
    if Length(Atts) > 0 then
    begin
      AddAttachCards(Flow, Atts);
      Body := Trim(Typed);
      if Body = '' then Exit;
    end;
  end;

  Blocks := MarkdownToBlocks(Body);
  { Prose with no markdown in it still has to appear. }
  if Length(Blocks) = 0 then
  begin
    if Trim(Body) <> '' then
      NewLabel(Trim(Body), 12, False, 0, 'text', '#000000');
    Exit;
  end;

  for I := 0 to High(Blocks) do
    case Blocks[I].Kind of
      mbHeading:
        NewLabel(Blocks[I].Text, 16 - (Blocks[I].Level * 1.5), True, 0,
                 'text', '#000000');
      mbBullet:
        NewLabel('  ' + #$2022 + '  ' + Blocks[I].Text, 12, False, 8,
                 'text', '#000000');
      mbNumber:
        NewLabel('  ' + IntToStr(Blocks[I].Level) + '.  ' + Blocks[I].Text,
                 12, False, 8, 'text', '#000000');
      mbQuote:
        NewLabel('|  ' + Blocks[I].Text, 12, False, 8,
                 'text', '#000000').Opacity := 0.8;
      mbRule:
        AddRule(Flow);
      mbCode:
        AddCodeBlock(Flow, Blocks[I].Text);
      else
        NewLabel(Blocks[I].Text, 12, False, 0, 'text', '#000000');
    end;
end;

{ A code block: monospace, in a panel, and NOT a label -- a fenced block is
  the one place the exact characters and their line breaks are the content,
  so it gets a control that will not reflow them. }
procedure TFormMain.AddCodeBlock(Flow: TVertScrollBox; const Code: string);
var
  M: TMemo;
  Lines: Integer;
  I: Integer;
begin
  Lines := 1;
  for I := 1 to Length(Code) do
    if Code[I] = #10 then Inc(Lines);
  if Lines > 24 then Lines := 24;

  M := TMemo.Create(Flow);
  M.Parent := Flow.Content;
  M.Align := TAlignLayout.Top;
  M.Margins.Rect := TRectF.Create(16, 4, 8, 4);
  M.ReadOnly := True;
  M.TextSettings.WordWrap := False;
  M.TextSettings.Font.Family := 'Courier New';
  M.TextSettings.Font.Size := 11;
  { Sized to its content rather than scrolled: a code block inside a
    scrolling transcript that scrolls on its own is a trap for the wheel. }
  M.Height := 8 + (Lines * 15);
  M.Text := Code;
end;

procedure TFormMain.AddRule(Flow: TVertScrollBox);
var
  Ln: TLine;
begin
  Ln := TLine.Create(Flow);
  Ln.Parent := Flow.Content;
  Ln.Align := TAlignLayout.Top;
  Ln.LineType := TLineType.Top;
  Ln.Height := 6;
  Ln.Margins.Rect := TRectF.Create(8, 4, 8, 4);
end;

procedure TFormMain.ShowStreaming(const Project: string; Streaming: Boolean);
var
  M: TMemo;
begin
  if FChatLogs.TryGetValue(Project, M) and (M <> nil) then
    M.Visible := Streaming;
end;

(* Add S at the end of M, a line at a time.

   Setting Text to Text + S, as the stream did, made every piece cost the
   whole reply so far -- read out, joined, and laid out again -- so a long
   answer slowed down as it grew. Lines are split on LF, with a CR before it
   dropped; the first part continues the last line. *)
procedure MemoAppend(M: TMemo; const S: string);
var
  Start, At: Integer;
  First: Boolean;

  procedure Put(const Part: string);
  var
    P: string;
    Last: Integer;
  begin
    P := Part;
    if P.EndsWith(#13) then P := Copy(P, 1, Length(P) - 1);
    Last := M.Lines.Count - 1;
    if First and (Last >= 0) then
    begin
      if P <> '' then M.Lines[Last] := M.Lines[Last] + P;
    end
    else
      M.Lines.Add(P);
    First := False;
  end;

begin
  if (M = nil) or (S = '') then Exit;
  First := True;
  M.Lines.BeginUpdate;
  try
    { Not Split: it drops a trailing empty part, which is a line break. }
    Start := 1;
    repeat
      At := Pos(#10, S, Start);
      if At = 0 then
      begin
        Put(Copy(S, Start, MaxInt));
        Break;
      end;
      Put(Copy(S, Start, At - Start));
      Start := At + 1;
    until False;
  finally
    M.Lines.EndUpdate;
  end;
end;

(* One chat turn in flight.

   The turn used to run ON the UI thread, painting each chunk and calling
   ProcessMessages to keep the window alive. That only worked while chunks
   kept coming. A tool call held for a permission answer sends none for as
   long as it waits, so the desktop froze -- and the answer could only be
   given from the desktop, in Needs you. Steering had the same problem: the
   moment worth steering, a long tool step, was the moment nothing could be
   clicked.

   So the turn runs on a worker, as the web desktop's fetch does, and these
   callbacks -- called on that worker -- touch no control: they queue the
   text to the main thread. Stop is written by the main thread and read
   here, and cuts the stream at its next piece. *)
type
  { One piece of a streaming turn: reply text, or a tool line. }
  TRunItem = record
    IsTool, IsErr: Boolean;
    Text, Kind, Name, Detail: string;
  end;

  TChatRun = class
  private
    (* What the worker has received and the UI thread has not yet painted,
       in arrival order: runs of text merged, a tool event its own item so
       the two stay in order. ONE paint is queued for however much is
       waiting, rather than one per piece -- a fast model sends hundreds a
       second, and each queued paint was a message for the UI thread to
       turn round while the person tried to use the desktop. *)
    FLock: TCriticalSection;
    FItems: TArray<TRunItem>;
    FDrainQueued: Boolean;
    procedure Push(const Item: TRunItem);
    function TakeItems: TArray<TRunItem>;
  public
    Form: TFormMain;
    Key: string;
    Stop: Boolean;
    { When the turn began, for the status row's clock. }
    Started: TDateTime;
    (* The tool calls with no result yet, oldest first, by name. Main thread
       only: written by the queued tool paint, read by the status row. The
       worker never touches it. *)
    Calls: TStringList;
    { The newest todo_write call's checklist, the markdown as the agent
      wrote it. Main thread only, as Calls is. }
    Checklist: string;
    constructor Create;
    destructor Destroy; override;
    procedure OnChunk(const Chunk: string; var Abort: Boolean);
    procedure OnTool(const Kind, Name, Detail: string; IsErr: Boolean);
    procedure NoteTool(const Kind, Name, Detail: string);
    function Doing: string;
    { UI thread: paint everything waiting. }
    procedure Drain;
  end;

constructor TChatRun.Create;
begin
  inherited Create;
  { A run is made the moment its turn is sent, so its birth is the start. }
  Started := Now;
  Calls := TStringList.Create;
  Calls.CaseSensitive := True;
  FLock := TCriticalSection.Create;
end;

destructor TChatRun.Destroy;
begin
  Calls.Free;
  FLock.Free;
  inherited;
end;

{ Worker thread. }
procedure TChatRun.Push(const Item: TRunItem);
var
  N: Integer;
  NeedPaint: Boolean;
  R: TChatRun;
  Paint: TThreadProcedure;
begin
  FLock.Acquire;
  try
    N := Length(FItems);
    if not Item.IsTool and (N > 0) and not FItems[N - 1].IsTool then
      FItems[N - 1].Text := FItems[N - 1].Text + Item.Text
    else
    begin
      SetLength(FItems, N + 1);
      FItems[N] := Item;
    end;
    NeedPaint := not FDrainQueued;
    FDrainQueued := True;
  finally
    FLock.Release;
  end;
  if not NeedPaint then Exit;
  (* The run itself is safe to reach from the paint: it is freed by the
     turn's completion, which the worker queues only after ChatTurn returns
     -- so behind every paint this queued while it ran, and the last of
     those takes whatever arrived before the end. *)
  R := Self;
  Paint :=
    procedure
    begin
      if GUIAlive then R.Drain;
    end;
  TThread.Queue(nil, Paint);
end;

function TChatRun.TakeItems: TArray<TRunItem>;
begin
  FLock.Acquire;
  try
    Result := FItems;
    FItems := nil;
    FDrainQueued := False;
  finally
    FLock.Release;
  end;
end;

procedure TChatRun.Drain;
var
  Items: TArray<TRunItem>;
  I: Integer;
begin
  Items := TakeItems;
  for I := 0 to High(Items) do
    if Items[I].IsTool then
    begin
      { Noted on THIS run rather than whichever one the key names by now,
        which after a window closed and reopened can be a newer turn. }
      NoteTool(Items[I].Kind, Items[I].Name, Items[I].Detail);
      Form.StreamTool(Key, Items[I].Kind, Items[I].Name, Items[I].Detail,
        Items[I].IsErr);
      Form.PaintChatStatus(Key);
    end
    else
      Form.StreamChunk(Key, Items[I].Text);
end;

(* A call opens; a result closes the EARLIEST open call of its name, or
   failing that the earliest open call -- as the web UI pairs them. Results
   come back in call order within a batch, so first-in-first-out keeps two
   parallel calls of one tool paired right.

   A todo_write call also carries the task list: its Detail is the call's
   arguments as JSON, {"checklist": "<markdown>"}, and each call is the
   whole list, so the newest one replaces whatever came before. Arguments
   the gateway had to cut short do not parse, and leave the list as it
   was rather than empty it. *)
procedure TChatRun.NoteTool(const Kind, Name, Detail: string);
var
  I: Integer;
  Args: TJsonObject;
begin
  if Kind = 'call' then
  begin
    Calls.Add(Name);
    if Name = 'todo_write' then
    begin
      Args := JsonTryParse(Detail);
      if Args <> nil then
      try
        try
          if Args.Has('checklist') then
            Checklist := Args.GetStr('checklist', '');
        except
          { not a string: the list stays as it was }
        end;
      finally
        Args.Free;
      end;
    end;
    Exit;
  end;
  I := Calls.IndexOf(Name);
  if (I < 0) and (Calls.Count > 0) then I := 0;
  if I >= 0 then Calls.Delete(I);
end;

(* The status row's words, the web UI's: the newest call still open, else
   thinking. Stop lands at the stream's next piece, which during a long tool
   call can be a while, so until then the row says that rather than
   carrying on as if nothing had been asked. *)
function TChatRun.Doing: string;
begin
  if Stop then
    Result := 'Stopping' + #$2026
  else if Calls.Count > 0 then
    Result := 'Running ' + Calls[Calls.Count - 1] + #$2026
  else
    Result := 'Thinking' + #$2026;
end;

procedure TChatRun.OnChunk(const Chunk: string; var Abort: Boolean);
var
  Item: TRunItem;
begin
  Abort := Stop;
  if Abort then Exit;
  { an empty chunk is the stream asking whether to stop, at a tool's call
    or result: that is what lets Stop -- and Esc Esc -- end a turn that is
    only running tools }
  if Chunk = '' then Exit;
  Item := Default(TRunItem);
  Item.Text := Chunk;
  Push(Item);
end;

procedure TChatRun.OnTool(const Kind, Name, Detail: string; IsErr: Boolean);
var
  Item: TRunItem;
begin
  Item := Default(TRunItem);
  Item.IsTool := True;
  Item.Kind := Kind;
  Item.Name := Name;
  Item.Detail := Detail;
  Item.IsErr := IsErr;
  Push(Item);
end;

procedure TFormMain.StreamChunk(const Key, Chunk: string);
var
  Log: TMemo;
begin
  if not FChatLogs.TryGetValue(Key, Log) or (Log = nil) then Exit;
  (* The gateway writes one short line into the reply for each tool call
     and one for what came back; here they are drawn as this view draws
     tool lines (DeskLiveText). They are the whole of what a tool shows
     while a turn streams -- see StreamTool. *)
  MemoAppend(Log, DeskLiveText(Chunk));
  Log.GoToTextEnd;
end;

(* A tool call, or its result, as the stream's own event: what the status
   row and the Background button are worked out from. NOT printed. It used
   to be -- the call's name and then Detail, which is the call's arguments
   as JSON, and the result's raw text -- beside the short line the gateway
   had already written into the reply for the same call, and both were
   then kept for the settled transcript. The reply's line is the one that
   is shown (StreamChunk while it streams, FinishChatTurn after). *)
procedure TFormMain.StreamTool(const Key, Kind, Name, Detail: string;
  IsErr: Boolean);
begin
  if not FChatLogs.ContainsKey(Key) then Exit;
  { Whether Send to background shows is the gateway's word (FBgWait), not
    a count of these calls; a call coming or going is only a good moment
    to look again. }
  UpdateChatButton(Key);
end;

(* ---- a turn's status row ----

   Derived, not toggled: whether a window's row shows is read off the same
   state that says a turn is running -- its entry in FChatRuns, or the
   research flag -- every time it is painted. So every way a turn ends
   (an answer, an error, a Stop, the window closing under it) hides the row
   by the same path, with no separate "turn over" call that one of those
   exits could forget. *)
function TFormMain.ChatBusy(const Key: string; out Started: TDateTime;
  out What, Checklist: string): Boolean;
var
  Run: TObject;
begin
  Started := 0;
  What := '';
  Checklist := '';
  if FChatRuns.TryGetValue(Key, Run) and (Run <> nil) then
  begin
    Started := TChatRun(Run).Started;
    What := TChatRun(Run).Doing;
    Checklist := TChatRun(Run).Checklist;
    Exit(True);
  end;
  { Research is not a chat turn -- one long call, no tool stream -- but it
    is the longest wait any of these windows has, minutes of it. }
  if FResearchRunning and (Key = FResearchKey) then
  begin
    Started := FResearchStarted;
    What := 'Researching' + #$2026;
    Exit(True);
  end;
  Result := False;
end;

function TFormMain.PaintChatStatus(const Key: string): Boolean;
var
  Row: TLayout;
  S: TChatStatusRow;
  Started: TDateTime;
  Ms: Int64;
  Secs, I: Integer;
  What, Checklist, Line: string;
  Op: Single;
  ShowTasks: Boolean;
begin
  Result := ChatBusy(Key, Started, What, Checklist);
  if (FChatStatus = nil) or not FChatStatus.TryGetValue(Key, Row) or
     (Row = nil) then Exit;
  S := TChatStatusRow(Row);
  if not Result then
  begin
    if S.Visible then S.Visible := False;
    if (S.Tasks <> nil) and S.Tasks.Visible then S.Tasks.Visible := False;
    Exit;
  end;
  if not S.Visible then
  begin
    (* The theme's text colour, as the transcript takes it, so the row
       wears the style it sits in -- and the dots in the same ink as the
       words. Read when the row appears rather than per tick: StyleColor
       reads the style off disk. *)
    S.Ink := HexColor(StyleColor('text', '#000000'), TAlphaColors.Black);
    S.Words.TextSettings.FontColor := S.Ink;
    for I := 0 to High(S.Dots) do S.Dots[I].Fill.Color := S.Ink;
    { Just above the composer before it shows: FMX stacks by position, so
      this is what puts it there, in the half-pixel between the two (see
      OpenChat). }
    if S.Composer <> nil then
      S.Position.Y := S.Composer.Position.Y - S.Height + 0.5;
    S.Visible := True;
  end;
  Ms := MilliSecondsBetween(Now, Started);
  { set only when it moves, so a dot resting at the bottom of its pulse
    asks for no repaint }
  for I := 0 to High(S.Dots) do
  begin
    Op := ChatPulse(Ms, I);
    if Abs(S.Dots[I].Opacity - Op) > 0.01 then S.Dots[I].Opacity := Op;
  end;
  { The task list: shown while the newest todo_write has an item left to
    do, and never once the turn is over (the Exit above). }
  ShowTasks := False;
  if (S.Tasks <> nil) and (Checklist <> '') then
    ShowTasks := S.Tasks.Rebuild(Checklist, S.Ink);
  if (S.Tasks <> nil) and (S.Tasks.Visible <> ShowTasks) then
  begin
    { and the list just above the row, the same way }
    if ShowTasks then
      S.Tasks.Position.Y := S.Position.Y - S.Tasks.Height + 0.25;
    S.Tasks.Visible := ShowTasks;
  end;
  { The web UI's clock: nothing under three seconds, where it would only
    flicker past; then "12s", then "1m 05s". }
  Secs := Integer(Ms div 1000);
  Line := What;
  if Secs >= 60 then
    Line := Line + '  ' + Format('%dm %.2ds', [Secs div 60, Secs mod 60])
  else if Secs >= 3 then
    Line := Line + '  ' + IntToStr(Secs) + 's';
  if S.Words.Text <> Line then S.Words.Text := Line;
end;

procedure TFormMain.PaintChatStatuses;
var
  Keys: TArray<string>;
  I: Integer;
  Live: Boolean;
begin
  if FClosing or (FChatStatus = nil) then Exit;
  Live := False;
  Keys := FChatStatus.Keys.ToArray;
  for I := 0 to High(Keys) do
    if PaintChatStatus(Keys[I]) then Live := True;
  { A turn whose window has closed has no row to count, and needs no clock. }
  if FChatClock <> nil then FChatClock.Enabled := Live;
end;

procedure TFormMain.ChatClockTick(Sender: TObject);
begin
  PaintChatStatuses;
end;

(* The gateway session a chat window's turns go to.

   A project's is "desktop-<project>", the same name the web desktop uses,
   so both desktops show and continue ONE conversation about the project.
   A reopened session is itself. The plain chat window gets a new one each
   time it opens, so it lands in the Library like any other conversation. *)
function TFormMain.ChatSessionFor(const Key: string; out Title: string): string;
begin
  Title := '';
  if Copy(Key, 1, Length(SessionChatPrefix)) = SessionChatPrefix then
    Exit(Copy(Key, Length(SessionChatPrefix) + 1, MaxInt));
  if Key = ShellChatKey then
  begin
    { the web desktop's shell session: one conversation, either desktop }
    Title := 'Desktop shell';
    Exit('desktop-shell');
  end;
  if Key = PlainChatKey then
  begin
    Title := 'Desktop chat';
    if not FChatSessions.TryGetValue(Key, Result) then
    begin
      Result := 'desktop-chat-' + FormatDateTime('yyyymmdd-hhnnss-zzz', Now);
      FChatSessions.AddOrSetValue(Key, Result);
    end;
    Exit;
  end;
  if Copy(Key, 1, Length(AgentChatPrefix)) = AgentChatPrefix then
    { a standing agent's own session }
    Exit('agent-' + Copy(Key, Length(AgentChatPrefix) + 1, MaxInt));
  if IsSyntheticChat(Key) then Exit('');
  Title := 'Desktop: ' + Key;
  Result := 'desktop-' + Key;
end;

(* The conversation as the gateway has it, into a window that just opened.

   Only into an untouched window: if a turn started while this was on its
   way, the window is already showing the newer state, and replacing it
   with the older one would lose the question just asked. *)
procedure TFormMain.LoadChatHistory(const Key: string; Force: Boolean);
var
  Session, Title, Hist: string;
begin
  Session := ChatSessionFor(Key, Title);
  if (Session = '') or (Key = PlainChatKey) then Exit;
  Hist := '';
  Async('Chat: ' + Key,
    procedure
    begin
      Hist := FClient.SessionHistory(Session);
    end,
    procedure
    var
      Msgs: TChatMessages;
      L: TStringList;
      I, Shown: Integer;
      Parts: TDeskParts;
    begin
      if not FChatWins.ContainsKey(Key) then Exit;
      if FChatRuns.ContainsKey(Key) then Exit;
      if not FChatTurns.TryGetValue(Key, L) then Exit;
      { the window's own intro is all it holds until something is sent }
      { Force: an agent finished a turn, and its session is the record }
      if (L.Count > 1) and not Force then Exit;
      Msgs := ParseChatMessages(Hist);
      Shown := 0;
      for I := 0 to High(Msgs) do
        if ((Msgs[I].Role = 'user') or (Msgs[I].Role = 'assistant')) and
           (Trim(Msgs[I].Content) <> '') then Inc(Shown);
      if Shown = 0 then Exit;
      FChatHistory.AddOrSetValue(Key, Hist);
      L.Clear;
      if Force then ShowStreaming(Key, False);
      (* What was said, and between it the tool calls as the short lines
         the gateway keeps with each message -- the lines the turn showed
         while it ran, so a conversation reads the same reopened as it did
         live. System turns are machinery and are left out. *)
      Parts := DeskHistoryParts(Hist);
      for I := 0 to High(Parts) do
        AppendTurn(Key, Parts[I].Role, Parts[I].Text);
      RenderTranscript(Key);
    end);
end;

{ ----------------------------------------------------------- attachments -- }

procedure TChatAttachItem.UploadProgress(Sent, Total: Int64; var Stop: Boolean);
var
  P: Integer;
  K: string;
  Paint: TThreadProcedure;
begin
  { the upload's thread: no control is touched here }
  if Cancel then
  begin
    Stop := True;
    Exit;
  end;
  if Total <= 0 then Exit;
  P := Integer((Sent * 100) div Total);
  if P = Percent then Exit;     { a repaint per percent, not per packet }
  Percent := P;
  K := Key;
  (* By key, not by item: queued here, run before the upload's own end is
     (one thread, one queue, in order), so the item is still alive -- but
     the chips are drawn from the list, which is the main thread's. *)
  Paint :=
    procedure
    begin
      if GUIAlive and (FormMain <> nil) then FormMain.PaintChatTray(K);
    end;
  TThread.Queue(nil, Paint);
end;

function TFormMain.ChatAttList(const Key: string; Make: Boolean): TList<TChatAttachItem>;
begin
  Result := nil;
  if FChatAtts = nil then Exit;
  if not FChatAtts.TryGetValue(Key, Result) and Make then
  begin
    Result := TList<TChatAttachItem>.Create;
    FChatAtts.Add(Key, Result);
  end;
end;

function TFormMain.ChatAttCount(const Key: string): Integer;
var
  L: TList<TChatAttachItem>;
begin
  L := ChatAttList(Key);
  if L = nil then Result := 0 else Result := L.Count;
end;

function TFormMain.ChatAttachBusy(const Key: string): Boolean;
var
  L: TList<TChatAttachItem>;
  It: TChatAttachItem;
begin
  Result := False;
  L := ChatAttList(Key);
  if L <> nil then
    for It in L do
      if It.State = casUploading then Exit(True);
end;

function TFormMain.ChatAttachFailed(const Key: string): Boolean;
var
  L: TList<TChatAttachItem>;
  It: TChatAttachItem;
begin
  Result := False;
  L := ChatAttList(Key);
  if L <> nil then
    for It in L do
      if It.State = casError then Exit(True);
end;

procedure TFormMain.DropChatAttachment(Item: TChatAttachItem);
begin
  if Item = nil then Exit;
  if Item.State = casUploading then
  begin
    { its upload holds it: stop that, and let it free the item }
    Item.Cancel := True;
    Item.Orphaned := True;
  end
  else
    Item.Free;
end;

procedure TFormMain.DropChatAttachments(const Key: string);
var
  L: TList<TChatAttachItem>;
  It: TChatAttachItem;
begin
  L := ChatAttList(Key);
  if L = nil then Exit;
  for It in L do DropChatAttachment(It);
  L.Clear;
  FChatAtts.Remove(Key);
end;

function TFormMain.TakeChatAttachments(const Key, Typed: string): string;
var
  L: TList<TChatAttachItem>;
  Blocks: TArray<string>;
  It: TChatAttachItem;
  N: Integer;
begin
  L := ChatAttList(Key);
  if (L = nil) or (L.Count = 0) then Exit(Typed);
  SetLength(Blocks, L.Count);
  N := 0;
  for It in L do
    case It.State of
      casText:
        begin
          Blocks[N] := AttachInlineBlock(It.Name, It.Content);
          Inc(N);
        end;
      casReady:
        begin
          Blocks[N] := AttachPathBlock(It.Path, It.Mime, It.Size);
          Inc(N);
        end;
    end;
  SetLength(Blocks, N);
  Result := AttachCompose(Blocks, Typed);
  DropChatAttachments(Key);
  PaintChatTray(Key);
end;

procedure TFormMain.ChatAttachClick(Sender: TObject);
var
  D: TOpenDialog;
  Key: string;
  Files: TArray<string>;
begin
  Key := (Sender as TButton).TagString;
  D := TOpenDialog.Create(nil);
  try
    D.Title := 'Attach files';
    D.Filter := 'All files (*.*)|*.*';
    D.Options := [TOpenOption.ofAllowMultiSelect, TOpenOption.ofFileMustExist,
                  TOpenOption.ofPathMustExist, TOpenOption.ofEnableSizing];
    if not D.Execute then Exit;
    Files := D.Files.ToStringArray;
  finally
    D.Free;
  end;
  { the window may have closed while the dialog was up }
  if FChatInputs.ContainsKey(Key) then AddChatFiles(Key, Files);
end;

(* A file dragged from Explorer over the window. Only a drag carrying
   files is taken; text dragged inside the box is the memo's own. *)
procedure TFormMain.ChatDragOver(Sender: TObject; const Data: TDragObject;
  const Point: TPointF; var Operation: TDragOperation);
begin
  if Length(Data.Files) > 0 then Operation := TDragOperation.Copy;
end;

procedure TFormMain.ChatDragDrop(Sender: TObject; const Data: TDragObject;
  const Point: TPointF);
var
  Key: string;
begin
  if Length(Data.Files) = 0 then Exit;
  Key := (Sender as TFmxObject).TagString;
  if (Key <> '') and FChatInputs.ContainsKey(Key) then AddChatFiles(Key, Data.Files);
end;

procedure TFormMain.AddChatFiles(const Key: string; const Files: array of string);
var
  L: TList<TChatAttachItem>;
  It: TChatAttachItem;
  I: Integer;
  Content, Mime: string;
  Size: Int64;
begin
  L := ChatAttList(Key, True);
  for I := 0 to High(Files) do
  begin
    { a folder dropped is not a file to send }
    if (Files[I] = '') or TDirectory.Exists(Files[I]) then Continue;
    It := TChatAttachItem.Create;
    It.Key := Key;
    It.FileName := Files[I];
    It.Name := ExtractFileName(Files[I]);
    L.Add(It);
    (* Here, not on a worker: a text file is read whole only up to 1 MB,
       anything else only its first 8 KB -- the upload, which can be large,
       is the part that goes off the thread. *)
    case AttachPrepare(It.FileName, Content, Mime, Size) of
      ahInline:
        begin
          It.Size := Size;
          It.Content := Content;
          It.Mime := 'text/plain';
          It.State := casText;
        end;
      ahUpload:
        begin
          It.Size := Size;
          It.Mime := Mime;
          StartChatUpload(It);
        end;
      ahTooLarge:
        begin
          It.Size := Size;
          It.State := casError;
          It.Err := 'Too large (' + AttachFmtSize(Size) + ') -- the limit is ' +
                    AttachFmtSize(AttachUploadMax);
        end;
    else
      It.State := casError;
      It.Err := 'Could not read the file';
    end;
  end;
  PaintChatTray(Key);
end;

procedure TFormMain.StartChatUpload(Item: TChatAttachItem);
var
  It: TChatAttachItem;
  Session, Title, Path, Err: string;
  Ok: Boolean;
begin
  It := Item;
  It.State := casUploading;
  It.Percent := 0;
  { the chat's own folder, uploads/<session>/, as the web composers use;
    a chat with no session shares "chat", as theirs do }
  Session := ChatSessionFor(It.Key, Title);
  if Session = '' then Session := 'chat';
  Ok := False;
  Path := '';
  Err := '';
  Async('Upload',
    procedure
    begin
      Ok := FClient.UploadChatFile(Session, It.Name, It.FileName,
                                   It.UploadProgress, Path, Err);
    end,
    procedure
    begin
      if It.Orphaned then
      begin
        { removed, or its window closed, while it went up }
        It.Free;
        Exit;
      end;
      if Ok then
      begin
        It.Path := Path;
        It.State := casReady;
      end
      else
      begin
        It.State := casError;
        It.Err := 'Upload failed: ' + Err;
      end;
      PaintChatTray(It.Key);
    end);
end;

procedure TFormMain.ChatChipRemoveClick(Sender: TObject);
var
  It: TChatAttachItem;
  L: TList<TChatAttachItem>;
  K: string;
  Again: TThreadProcedure;
begin
  if not ((Sender as TFmxObject).TagObject is TChatAttachItem) then Exit;
  It := TChatAttachItem((Sender as TFmxObject).TagObject);
  K := It.Key;
  L := ChatAttList(K);
  if (L = nil) or (L.IndexOf(It) < 0) then Exit;
  L.Remove(It);
  DropChatAttachment(It);
  { Redrawn after this click returns: the redraw frees the chip, and this
    button with it. }
  Again :=
    procedure
    begin
      if GUIAlive then PaintChatTray(K);
    end;
  TThread.ForceQueue(nil, Again);
end;

{ A badge's colour, by what the file is -- the web chips' tints, darker, so
  white letters read on every style. }
function AttachKindColor(const Kind: string): TAlphaColor;
begin
  if Kind = 'image' then Result := $FF7D3C98
  else if Kind = 'video' then Result := $FFB03A2E
  else if Kind = 'audio' then Result := $FFAF601A
  else if Kind = 'pdf' then Result := $FFA93226
  else if Kind = 'archive' then Result := $FF7E5109
  else if Kind = 'code' then Result := $FF1F618D
  else if Kind = 'data' then Result := $FF117A65
  else if Kind = 'text' then Result := $FF566573
  else Result := $FF5D6D7E;
end;

function TFormMain.AttachChip(AOwner: TComponent; AParent: TFmxObject;
  const Name, Sub, Kind: string; IsError: Boolean): TRectangle;
var
  Ink: TAlphaColor;
  Badge: TRectangle;
  Letters, NameL, SubL: TLabel;
  Words: TLayout;
  Ext: string;
begin
  Ink := HexColor(StyleColor('text', '#000000'), TAlphaColors.Black);
  Result := TRectangle.Create(AOwner);
  Result.Parent := AParent;
  { a card, as the task list: an outline in the ink, faint, no fill, so
    the window's own face shows through under every style }
  Result.Fill.Kind := TBrushKind.None;
  Result.Stroke.Thickness := 1;
  if IsError then
    Result.Stroke.Color := $FFC0392B
  else
    Result.Stroke.Color := (Ink and $00FFFFFF) or $55000000;
  Result.XRadius := 4;
  Result.YRadius := 4;
  Result.Padding.Rect := TRectF.Create(4, 4, 2, 4);
  Result.HitTest := False;

  { the type, in letters: "PNG", "MP4", "JS" -- no glyph font needed }
  Badge := TRectangle.Create(AOwner);
  Badge.Parent := Result;
  Badge.Align := TAlignLayout.Left;
  Badge.Width := 30;
  Badge.Fill.Color := AttachKindColor(Kind);
  Badge.Stroke.Kind := TBrushKind.None;
  Badge.XRadius := 3;
  Badge.YRadius := 3;
  Badge.HitTest := False;
  Ext := UpperCase(AttachExt(Name));
  if (Ext = '') or (Length(Ext) > 4) then Ext := UpperCase(Copy(Kind, 1, 3));
  Letters := TLabel.Create(AOwner);
  Letters.Parent := Badge;
  Letters.Align := TAlignLayout.Client;
  Letters.StyledSettings := [];
  Letters.TextSettings.Font.Size := 8;
  Letters.TextSettings.Font.Style := [TFontStyle.fsBold];
  Letters.TextSettings.FontColor := TAlphaColors.White;
  Letters.TextSettings.HorzAlign := TTextAlign.Center;
  Letters.TextSettings.WordWrap := False;
  Letters.Text := Ext;
  Letters.HitTest := False;

  Words := TLayout.Create(AOwner);
  Words.Parent := Result;
  Words.Align := TAlignLayout.Client;
  Words.Margins.Left := 6;
  Words.HitTest := False;
  NameL := TLabel.Create(AOwner);
  NameL.Parent := Words;
  NameL.Align := TAlignLayout.Top;
  NameL.Height := 17;
  NameL.StyledSettings := [];
  NameL.TextSettings.Font.Size := 11;
  NameL.TextSettings.Font.Style := [TFontStyle.fsBold];
  NameL.TextSettings.FontColor := Ink;
  NameL.TextSettings.WordWrap := False;
  NameL.TextSettings.Trimming := TTextTrimming.Character;
  NameL.Text := Name;
  NameL.HitTest := False;
  SubL := TLabel.Create(AOwner);
  SubL.Parent := Words;
  SubL.Align := TAlignLayout.Top;
  SubL.Height := 15;
  SubL.StyledSettings := [];
  SubL.TextSettings.Font.Size := 10;
  if IsError then
    SubL.TextSettings.FontColor := $FFC0392B
  else
  begin
    SubL.TextSettings.FontColor := Ink;
    SubL.Opacity := 0.7;
  end;
  SubL.TextSettings.WordWrap := False;
  SubL.TextSettings.Trimming := TTextTrimming.Character;
  SubL.Text := Sub;
  SubL.HitTest := False;
end;

{ "6.2 KB · PNG image", "482 lines · 16 KB" -- the web chips' line. }
function AttachLines(const Content: string): string;
var
  N: Integer;
begin
  N := AttachLineCount(Content);
  if N = 1 then Result := '1 line' else Result := IntToStr(N) + ' lines';
end;

procedure TFormMain.PaintChatTray(const Key: string);
var
  Tray: THorzScrollBox;
  Bar: TLayout;
  L: TList<TChatAttachItem>;
  It: TChatAttachItem;
  Chip: TRectangle;
  X: TButton;
  Sub, Kind: string;
  Show: Boolean;
  Base: Single;
begin
  if (FChatTrays <> nil) and FChatTrays.TryGetValue(Key, Tray) and (Tray <> nil) then
  begin
    L := ChatAttList(Key);
    Tray.BeginUpdate;
    try
      while Tray.Content.ChildrenCount > 0 do
        Tray.Content.Children[Tray.Content.ChildrenCount - 1].Free;
      if L <> nil then
        for It in L do
        begin
          case It.State of
            casUploading: Sub := 'Uploading ' + IntToStr(It.Percent) + '%';
            casError:     Sub := It.Err;
            casText:      Sub := AttachLines(It.Content) + ' '#$00B7' ' + AttachFmtSize(It.Size);
          else
            Sub := AttachFmtSize(It.Size) + ' '#$00B7' ' + AttachTypeLabel(It.Name, It.Mime);
          end;
          Kind := AttachKind(It.Name, It.Mime);
          if (It.State = casText) and (Kind = 'file') then Kind := 'text';
          Chip := AttachChip(Tray, Tray.Content, It.Name, Sub, Kind, It.State = casError);
          Chip.Align := TAlignLayout.Left;
          Chip.Width := 196;
          Chip.Margins.Rect := TRectF.Create(0, 1, 4, 1);
          Chip.Hint := It.FileName;
          if It.Path <> '' then Chip.Hint := Chip.Hint + sLineBreak + 'Saved as ' + It.Path;
          if It.Err <> '' then Chip.Hint := Chip.Hint + sLineBreak + It.Err;
          Chip.ShowHint := True;
          Chip.HitTest := True;
          X := TButton.Create(Tray);
          X.Parent := Chip;
          X.Align := TAlignLayout.Right;
          X.Width := 22;
          X.Margins.Rect := TRectF.Create(2, 6, 2, 6);
          X.Text := #$00D7;    { the multiplication sign: in every font }
          X.Hint := 'Remove ' + It.Name;
          X.ShowHint := True;
          X.TagObject := It;
          X.OnClick := ChatChipRemoveClick;
        end;
    finally
      Tray.EndUpdate;
    end;
    Show := (L <> nil) and (L.Count > 0);
    if Tray.Visible <> Show then Tray.Visible := Show;
    Base := Tray.TagFloat;
    if Base <= 0 then Base := ChatComposerHeight;
    if FChatBars.TryGetValue(Key, Bar) and (Bar <> nil) then
      if Show then
        Bar.Height := Base + ChatTrayHeight + 2
      else
        Bar.Height := Base;
  end;
  UpdateChatButton(Key);
end;

procedure TFormMain.AddAttachCards(Flow: TVertScrollBox; const Atts: TAttachments);
var
  I: Integer;
  Row: TLayout;
  Chip: TRectangle;
  Sub, Kind: string;
  View: TButton;
  Data: TAttachViewData;
begin
  for I := 0 to High(Atts) do
  begin
    Row := TLayout.Create(Flow);
    Row.Parent := Flow.Content;
    Row.Align := TAlignLayout.Top;
    Row.Height := 42;
    Row.Margins.Rect := TRectF.Create(8, 2, 8, 2);
    if Atts[I].IsText then
    begin
      Sub := AttachLines(Atts[I].Content) + ' '#$00B7' ' +
             AttachFmtSize(AttachUtf8Size(Atts[I].Content));
      Kind := AttachKind(Atts[I].Name, '');
      if Kind = 'file' then Kind := 'text';
    end
    else
    begin
      Sub := AttachTypeLabel(Atts[I].Name, Atts[I].Mime) + ' '#$00B7' ' +
             Atts[I].Size + ' '#$00B7' in the workspace';
      Kind := AttachKind(Atts[I].Name, Atts[I].Mime);
    end;
    Chip := AttachChip(Flow, Row, Atts[I].Name, Sub, Kind, False);
    Chip.Align := TAlignLayout.Left;
    Chip.Width := 300;
    if not Atts[I].IsText then
    begin
      Chip.HitTest := True;
      Chip.Hint := Atts[I].Path;
      Chip.ShowHint := True;
    end
    else
    begin
      View := TButton.Create(Flow);
      View.Parent := Chip;
      View.Align := TAlignLayout.Right;
      View.Width := 48;
      View.Margins.Rect := TRectF.Create(2, 4, 2, 4);
      View.Text := 'View';
      Data := TAttachViewData.Create(View);
      Data.Title := Atts[I].Name;
      Data.Content := Atts[I].Content;
      View.TagObject := Data;
      View.OnClick := AttachViewClick;
    end;
  end;
end;

procedure TFormMain.AttachViewClick(Sender: TObject);
var
  Data: TAttachViewData;
  W: TRetroWindow;
  M: TMemo;
begin
  if not ((Sender as TFmxObject).TagObject is TAttachViewData) then Exit;
  Data := TAttachViewData((Sender as TFmxObject).TagObject);
  W := TrackWindow(FDesktop.CreateWindow(Data.Title, 560, 420));
  M := TMemo.Create(W);
  M.Parent := W.Client;
  M.Align := TAlignLayout.Client;
  M.ReadOnly := True;
  M.TextSettings.WordWrap := False;
  M.TextSettings.Font.Family := 'Courier New';
  M.TextSettings.Font.Size := 11;
  M.Text := Data.Content;
end;

procedure TFormMain.ChatInputChanged(Sender: TObject);
var
  Sg: TComposerSuggest;
  Fb: string;
begin
  if not (Sender is TMemo) then Exit;
  { typing over the grey guess hides it, as not taken }
  if (FChatSuggest <> nil) and FChatSuggest.TryGetValue(TMemo(Sender).TagString, Sg) and
     Sg.Changed(TMemo(Sender).Text, Fb) then
  begin
    ChatSuggestPaint(TMemo(Sender).TagString);
    if Fb <> '' then ChatSuggestFeedback(Fb, False);
  end;
  UpdateChatButton(TMemo(Sender).TagString);
end;

function TFormMain.ChatSuggestFor(const Key: string): TComposerSuggest;
begin
  Result := nil;
  if FChatSuggest = nil then Exit;
  if not FChatSuggest.TryGetValue(Key, Result) then
  begin
    Result := TComposerSuggest.Create;
    FChatSuggest.Add(Key, Result);
  end;
end;

(* A turn of chat Key answered: ask the gateway for a guess at the next
   message (POST /v1/suggest) off the UI thread, and show it grey in the
   empty composer as its TextPrompt -- a TMemo draws no text over its own,
   and the prompt shows exactly while the box is empty, as the web UI's
   placeholder does. Tab or Right takes it (ChatInputKeyDown). Dropped
   when the window closed, the box has text or a turn runs by the time it
   lands. The gateway answers "disabled" when prompt_suggestions.enabled
   is off, so no model call is made then. *)
procedure TFormMain.ChatSuggestFetch(const Key: string);
var
  Sg: TComposerSuggest;
  Input: TMemo;
  Sid, Title, Guess: string;
  Ticket: Integer;
begin
  Sg := ChatSuggestFor(Key);
  if (Sg = nil) or not FChatInputs.TryGetValue(Key, Input) then Exit;
  ChatSuggestHide(Key, False);
  if (Key = ResearchChatKey) or (Trim(Input.Text) <> '') or FChatRuns.ContainsKey(Key) then Exit;
  Sid := ChatSessionFor(Key, Title);
  if Sid = '' then Exit;
  Ticket := Sg.Start(Sid);
  Guess := '';
  Async('Chat',
    procedure
    var
      Skipped: string;
    begin
      Guess := FClient.Suggest(Sid, 0, Skipped);
    end,
    procedure
    var
      S: TComposerSuggest;
      Box: TMemo;
      CurSid, CurTitle: string;
    begin
      if (FChatSuggest = nil) or not FChatSuggest.TryGetValue(Key, S) then Exit;
      if not FChatInputs.TryGetValue(Key, Box) then Exit;
      { the session the window holds NOW: a window closed and reopened
        meanwhile may be another conversation (Codex review on #827) }
      CurSid := ChatSessionFor(Key, CurTitle);
      if S.Arrive(Ticket, Sid, Guess, CurSid, Trim(Box.Text) = '', FChatRuns.ContainsKey(Key)) then
        ChatSuggestPaint(Key);
    end);
end;

{ Hide chat Key's guess (a new turn); Ignored = typed over. }
procedure TFormMain.ChatSuggestHide(const Key: string; Ignored: Boolean);
var
  Sg: TComposerSuggest;
  Fb: string;
begin
  if (FChatSuggest = nil) or not FChatSuggest.TryGetValue(Key, Sg) then Exit;
  if not Sg.Showing and not Sg.Fetching then Exit;
  Sg.Hide(Ignored, Fb);
  ChatSuggestPaint(Key);
  if Fb <> '' then ChatSuggestFeedback(Fb, False);
end;

{ The composer's TextPrompt: the guess while one is on show, else its own.
  Not its Hint: that is the name the screen tools know the box by. }
procedure TFormMain.ChatSuggestPaint(const Key: string);
var
  Sg: TComposerSuggest;
  Input: TMemo;
  Was: string;
begin
  if (FChatSuggest = nil) or not FChatSuggest.TryGetValue(Key, Sg) then Exit;
  if not FChatInputs.TryGetValue(Key, Input) then Exit;
  if Sg.Showing then
  begin
    if not FChatSuggestPrompt.ContainsKey(Key) then
      FChatSuggestPrompt.Add(Key, Input.TextPrompt);
    Input.TextPrompt := Sg.Text;
  end
  else if FChatSuggestPrompt.TryGetValue(Key, Was) then
  begin
    Input.TextPrompt := Was;
    FChatSuggestPrompt.Remove(Key);
  end;
end;

{ POST /v1/suggest/feedback, off the UI thread: the Stats counts. }
procedure TFormMain.ChatSuggestFeedback(const Session: string; Accepted: Boolean);
var
  Sid: string;
begin
  Sid := Session;
  if Sid = '' then Exit;
  Async('Chat',
    procedure
    begin
      FClient.SuggestFeedback(Sid, Accepted);
    end,
    nil);
end;

(* Up / Down through this chat's messages, as the web UI's composer does
   (PasClaw.Client.InputHistory has the rules): a single-line draft's Up
   recalls the newest, a recalled multi-line entry steps only on its first
   or last line, Down past the newest puts the draft back, any other key
   ends it. The entries are the chat's user turns (FChatTurns), typed text
   only; a steering note's "» " mark is not part of it. *)
procedure TFormMain.ChatInputKeyDown(Sender: TObject; var Key: Word;
  var KeyChar: WideChar; Shift: TShiftState);
var
  Input: TMemo;
  Hist: TComposerHistory;
  Sg: TComposerSuggest;
  Turns, Entries: TStringList;
  I, Tab: Integer;
  Chat, Line, Entry, NewText, Sid: string;
  Act: TComposerHistoryAction;
begin
  if not (Sender is TMemo) or (FChatRecall = nil) then Exit;
  Input := TMemo(Sender);
  Chat := Input.TagString;
  (* The grey guess in the empty box (PasClaw.Client.Suggest has the rules):
     Tab, or Right, takes it into the box; Up hides it and goes on to the
     history below. *)
  if (FChatSuggest <> nil) and FChatSuggest.TryGetValue(Chat, Sg) and Sg.Showing then
    case Sg.Key(Key, Input.Text, Shift * [ssShift, ssCtrl, ssAlt, ssCommand] <> []) of
      skaAccept:
        begin
          NewText := Sg.Take(Sid);
          ChatSuggestPaint(Chat);
          Input.Text := NewText;
          Input.GoToTextEnd;
          UpdateChatButton(Chat);
          ChatSuggestFeedback(Sid, True);
          Key := 0;
          KeyChar := #0;
          Exit;
        end;
      skaHide:
        ChatSuggestPaint(Chat);
    end;
  if not FChatRecall.TryGetValue(Chat, Hist) then
  begin
    Hist := TComposerHistory.Create;
    FChatRecall.Add(Chat, Hist);
  end;
  if ((Key <> vkUp) and (Key <> vkDown)) or
     (Shift * [ssShift, ssCtrl, ssAlt, ssCommand] <> []) then
  begin
    { a modifier on its own does not end it; anything else does }
    if (Key <> vkShift) and (Key <> vkControl) and (Key <> vkMenu) and
       ((Key <> 0) or (KeyChar <> #0)) then
      Hist.Other;
    Exit;
  end;
  Entries := TStringList.Create;
  try
    if (FChatTurns <> nil) and FChatTurns.TryGetValue(Chat, Turns) then
      for I := 0 to Turns.Count - 1 do
      begin
        Line := Turns[I];
        Tab := Pos(#9, Line);
        if (Tab = 0) or not SameText(Copy(Line, 1, Tab - 1), 'user') then Continue;
        Line := Copy(Line, Tab + 1, MaxInt);
        if Copy(Line, 1, 2) = #$00BB' ' then Line := Copy(Line, 3, MaxInt);
        Entry := HistoryEntryOf(Line);
        if Entry <> '' then Entries.Add(Entry);
      end;
    { the box changed by something that was not a key here (Send clicked,
      the composer cleared): start again from the newest }
    Hist.Sync(Input.Text);
    if Key = vkUp then
      Act := Hist.Up(Entries, Input.Text, Input.CaretPosition.Line <= 0, NewText)
    else
      Act := Hist.Down(Entries, Input.CaretPosition.Line >= Input.Lines.Count - 1, NewText);
  finally
    Entries.Free;
  end;
  if Act = chaPass then Exit;
  if Act = chaSet then
  begin
    Input.Text := NewText;
    Input.GoToTextEnd;
  end;
  Key := 0;
  KeyChar := #0;
end;

procedure TFormMain.UpdateChatButton(const Key: string);
var
  B: TButton;
  Input: TMemo;
  Run: TObject;
  Title: string;
  IsCommand, Show: Boolean;
  Running: Boolean;
  I: Integer;
begin
  if FChatBgBtns.TryGetValue(Key, B) then
  begin
    Show := FChatRuns.ContainsKey(Key) and
            BgWaitingFor(ChatSessionFor(Key, Title), IsCommand);
    if Show and not B.Visible then
      { the theme's text colour, read when it appears (StyleColor reads
        the style off disk), as the status row's dots are }
      for I := 0 to B.ChildrenCount - 1 do
        if B.Children[I] is TPath then
          TPath(B.Children[I]).Fill.Color :=
            HexColor(StyleColor('text', '#000000'), TAlphaColors.Black);
    B.Visible := Show;
  end;
  if not FChatSendBtns.TryGetValue(Key, B) then Exit;
  Running := FChatRuns.TryGetValue(Key, Run);
  if Running and TChatRun(Run).Stop then
  begin
    B.Text := 'Stopping';
    B.Enabled := False;
  end
  else if Running and (ChatAttachBusy(Key) or ChatAttachFailed(Key)) then
  begin
    (* A file still going up, or one that failed, cannot go with a steer
       yet -- and the turn must stay stoppable meanwhile: Stop, with the
       files and the text left in the composer for the next message. *)
    B.Text := 'Stop';
    B.Enabled := True;
  end
  else if ChatAttachBusy(Key) then
  begin
    { the message names where an upload landed, so it waits for it }
    B.Text := 'Uploading';
    B.Enabled := False;
  end
  else if not Running then
  begin
    B.Text := 'Send';
    { a file that failed stays, marked, until it is removed: sending
      without it would say less than was meant }
    B.Enabled := not ChatAttachFailed(Key);
  end
  else
  begin
    if (FChatInputs.TryGetValue(Key, Input) and (Trim(Input.Text) <> '')) or
       (ChatAttCount(Key) > 0) then
      B.Text := 'Steer'
    else
      B.Text := 'Stop';
    B.Enabled := not ChatAttachFailed(Key);
  end;
end;

procedure TFormMain.SendChat(Sender: TObject);
var
  Project, Text, Session, Title, Err: string;
  Log, Input: TMemo;
  Pending: Integer;
  Cur: TObject;
  HasFiles, FilesWait: Boolean;
begin
  SetClientContext('Chat');
  Project := (Sender as TButton).TagString;
  if not FChatLogs.TryGetValue(Project, Log) then Exit;
  if not FChatInputs.TryGetValue(Project, Input) then Exit;
  Text := Trim(Input.Text);
  HasFiles := ChatAttCount(Project) > 0;
  FilesWait := HasFiles and (ChatAttachBusy(Project) or ChatAttachFailed(Project));
  { Send is off while a file uploads or after one failed; a click that
    got here anyway waits the same way }
  if FilesWait and not FChatRuns.ContainsKey(Project) then
  begin
    UpdateChatButton(Project);
    Exit;
  end;

  (* A turn is running in this window. Text in the box amends the work in
     flight -- "also make the header blue" -- and an empty box stops it.
     Mapping every click to Stop, or ignoring it, would make the worst
     reading of an addendum the only one. *)
  if FChatRuns.TryGetValue(Project, Cur) then
  begin
    { the button says Stop while a file is not ready (UpdateChatButton);
      what is in the composer stays there }
    if ((Text = '') and not HasFiles) or FilesWait then
    begin
      StopChatRun(Project);
      Exit;
    end;
    Input.Text := '';
    { files go with a steer too, the way the web chats send them }
    Text := TakeChatAttachments(Project, Text);
    Session := ChatSessionFor(Project, Title);
    if FClient.Steer(Session, Text, Pending, Err) then
    begin
      { Marked as said during the turn. The web desktop uses an arrow (U+21B3)
        that many fonts lack and draw as a box; a guillemet every font has.
        One line: the files by name, not their contents. }
      AppendTurn(Project, 'user', #$00BB' ' + AttachSummary(Text));
      MemoAppend(Log, sLineBreak + #$00BB' ' + AttachSummary(Text) + sLineBreak);
      Log.GoToTextEnd;
    end
    else
      AppendTurn(Project, 'toolerr', 'steer failed: ' + Err);
    UpdateChatButton(Project);
    Exit;
  end;

  if (Text = '') and not HasFiles then Exit;
  Input.Text := '';
  { the files' blocks, then what was typed: one message, as the web sends }
  Text := TakeChatAttachments(Project, Text);

  { Talking to an agent is sending it a message: it answers on its own
    turn, not in a chat turn of ours. }
  if Copy(Project, 1, Length(AgentChatPrefix)) = AgentChatPrefix then
  begin
    SendAgentChat(Project, Text);
    Exit;
  end;

  (* In the research window, a follow-up is more research -- and it revises
     the report already on screen, which is what "ask another question here"
     promised. Sending it to the chat endpoint instead would answer in prose
     and quietly abandon the document. *)
  if Project = ResearchChatKey then
  begin
    if FResearchRunning then
    begin
      AppendTurn(Project, 'toolerr', 'still working -- one at a time');
      RenderTranscript(Project);
      Exit;
    end;
    StartResearch(Text, FResearchPage);
    Exit;
  end;
  if Project = ShellChatKey then
  begin
    RunShellIntent(Text);
    Exit;
  end;
  RunChatTurn(Project, Text);
end;

procedure TFormMain.RunChatTurn(const Project, Text: string; const Mode: string);
var
  Reply, Title, Err: string;
  Log: TMemo;
  Turn: TSessionTurn;
  Cur: TObject;
  Run: TChatRun;
begin
  if not FChatLogs.TryGetValue(Project, Log) then Exit;
  { One turn per window at a time; a second waits for the person to send it
    again rather than racing the first on one session. }
  if FChatRuns.ContainsKey(Project) then Exit;

  { a new turn: the guess for the last reply is done with }
  ChatSuggestHide(Project, False);
  { The turn joins the transcript; the memo is only the live view of the
    reply being streamed, so it starts empty each time. }
  AppendTurn(Project, 'user', Text);
  RenderTranscript(Project);
  Log.Text := '';
  ShowStreaming(Project, True);

  (* Only the new message goes up. The gateway keeps the conversation: it
     loads the stored turns, answers, and files the result -- so this
     window, the web desktop and the Library all see one record, and the
     turn has a session a steer can reach. The builder rules go in the
     system FIELD, composed into the gateway's own prompt; as a system
     message they replaced it, and the turn ran without the workspace,
     memory, AGENTS rules or skills. *)
  Turn := Default(TSessionTurn);
  Turn.Session := ChatSessionFor(Project, Title);
  Turn.Title := Title;
  Turn.Text := Text;
  Turn.Mode := Mode;
  { the shell's prompt is the desktop as it is NOW: rebuilt every turn }
  if Project = ShellChatKey then
    Turn.System := ShellPrompt
  else
    Turn.System := BuilderPrompt(Project);

  { a new turn on this conversation: a stop of its last one is over }
  if FComputer <> nil then FComputer.TurnBegun(Turn.Session);

  Run := TChatRun.Create;
  Run.Form := Self;
  Run.Key := Project;
  FChatRuns.AddOrSetValue(Project, Run);
  UpdateChatButton(Project);
  { the row shows from here, and the clock runs }
  PaintChatStatuses;
  Reply := '';
  Err := '';
  Async('Chat',
    procedure
    begin
      Reply := FClient.ChatTurn(Turn, Run.OnChunk, Run.OnTool, Err);
    end,
    procedure
    begin
      try
        { the stream has ended: a stop of this turn holds a moment more,
          for a request the gateway had already sent this computer }
        if Run.Stop and (FComputer <> nil) then FComputer.TurnOver(Turn.Session);
        { Only this turn's entry: the window may have closed and opened again,
          with a turn of its own. }
        if FChatRuns.TryGetValue(Project, Cur) and (Cur = Run) then
        begin
          FChatRuns.Remove(Project);
          { a turn that is over waits on nothing }
          BgWaitForget(Turn.Session);
        end;
        UpdateChatButton(Project);
        { Before FinishChatTurn, which asks the gateway about the app on this
          thread: the row should not sit there pulsing over a turn that has
          already ended. Answer, error or Stop, they all end here. }
        PaintChatStatuses;
        FinishChatTurn(Project, Reply, Err);
        { the reply sound, Read aloud, or the voice conversation's reading }
        ChatTurnAudio(Project, Reply, Err, Run.Stop);
        { It answered and was not stopped: a grey guess at the next message
          in the empty composer, if the window is still open. }
        if (Err = '') and not Run.Stop and (Trim(Reply) <> '') and
           FChatInputs.ContainsKey(Project) then
          ChatSuggestFetch(Project);
      finally
        Run.Free;
      end;
      { a subagent it sent away may be done already }
      BgAwayCheck(Project);
    end);
end;

procedure TFormMain.SpeechBtnText(const Key, Text_: string);
var
  B: TButton;
begin
  if (FChatSpeakBtns <> nil) and FChatSpeakBtns.TryGetValue(Key, B) then B.Text := Text_;
end;

procedure TFormMain.SpeechStop;
begin
  Inc(FSpeechSeq);      { an answer still on its way is no longer wanted }
  if FSpeechTimer <> nil then FSpeechTimer.Enabled := False;
  if FSpeechPlayer <> nil then
  try
    if FSpeechPlayer.State = TMediaState.Playing then FSpeechPlayer.Stop;
    FSpeechPlayer.Clear;        { lets go of the file }
  except
    { a player that will not stop is no reason to fail the click }
  end;
  if FSpeechFile <> '' then
  begin
    try TFile.Delete(FSpeechFile); except end;
    FSpeechFile := '';
  end;
  if FSpeechKey <> '' then SpeechBtnText(FSpeechKey, 'Speak');
  FSpeechKey := '';
  FSpeechVoice := False;
end;

procedure TFormMain.SpeechPlay(const Key: string; Audio: TMemoryStream; const Mime: string);
var
  Ext: string;
begin
  { the player goes by the file's extension }
  if Pos('wav', LowerCase(Mime)) > 0 then Ext := '.wav'
  else if Pos('flac', LowerCase(Mime)) > 0 then Ext := '.flac'
  else Ext := '.mp3';
  FSpeechFile := TIOPath.Combine(TIOPath.GetTempPath,
    Format('pasclaw-speak-%d-%d%s', [Int64(TThread.GetTickCount), FSpeechSeq, Ext]));
  Audio.SaveToFile(FSpeechFile);
  if FSpeechPlayer = nil then FSpeechPlayer := TMediaPlayer.Create(Self);
  if FSpeechTimer = nil then
  begin
    FSpeechTimer := TTimer.Create(Self);
    FSpeechTimer.Interval := 300;
    FSpeechTimer.OnTimer := SpeechTick;
  end;
  FSpeechPlayer.FileName := FSpeechFile;
  FSpeechPlayer.Play;
  FSpeechStarted := Now;
  SpeechBtnText(Key, 'Stop');
  FSpeechTimer.Enabled := True;
end;

(* The player has no "finished" event: this asks it. Some platforms leave
   the state at Playing when the file ends, so the position counts too. *)
procedure TFormMain.SpeechTick(Sender: TObject);
begin
  if (FSpeechPlayer = nil) or (FSpeechKey = '') then
  begin
    FSpeechTimer.Enabled := False;
    Exit;
  end;
  if MilliSecondsBetween(Now, FSpeechStarted) < 600 then Exit;   { still starting }
  if (FSpeechPlayer.State <> TMediaState.Playing) or
     ((FSpeechPlayer.Duration > 0) and (FSpeechPlayer.CurrentTime >= FSpeechPlayer.Duration)) then
    SpeechStop;
end;

procedure TFormMain.DictBtnText(const Key, Text_: string);
var
  B: TButton;
begin
  if (FChatMicBtns <> nil) and FChatMicBtns.TryGetValue(Key, B) then B.Text := Text_;
end;

procedure TFormMain.DictStart(const Key: string);
begin
  FDictMic := TCaptureDeviceManager.Current.DefaultAudioCaptureDevice;
  if FDictMic = nil then
  begin
    AppendTurn(Key, 'toolerr', 'Could not dictate: this computer has no microphone the desktop can use.');
    RenderTranscript(Key);
    Exit;
  end;
  FDictFile := TIOPath.Combine(TIOPath.GetTempPath,
    Format('pasclaw-dictate-%d.wav', [Int64(TThread.GetTickCount)]));
  try
    FDictMic.FileName := FDictFile;
    FDictMic.StartCapture;
  except
    on E: Exception do
    begin
      FDictMic := nil;
      FDictFile := '';
      AppendTurn(Key, 'toolerr', 'Could not dictate: the microphone would not start (' + E.Message + ').');
      RenderTranscript(Key);
      Exit;
    end;
  end;
  FDictKey := Key;
  DictBtnText(Key, 'Stop');
end;

(* End the recording. Transcribe: send it to the gateway and put the words
   in the chat's box; otherwise it is dropped (the window closed). *)
procedure TFormMain.DictStop(Transcribe: Boolean);
var
  Key, FileName, Text_, Err: string;
  Mem: TMemoryStream;
  Ok, Setup: Boolean;
  SttReady, SttBusy: Boolean;
  SttNote, SugName, SugTitle: string;
  SugMB: Integer;
begin
  SugName := ''; SugTitle := ''; SugMB := 0;
  if FDictKey = '' then Exit;
  Key := FDictKey;
  FileName := FDictFile;
  FDictKey := '';
  FDictFile := '';
  try
    if (FDictMic <> nil) and (FDictMic.State = TCaptureDeviceState.Capturing) then
      FDictMic.StopCapture;
  except
    { a microphone that will not stop is no reason to lose the click }
  end;
  FDictMic := nil;
  DictBtnText(Key, 'Mic');
  if (not Transcribe) or FClosing then
  begin
    try if TFile.Exists(FileName) then TFile.Delete(FileName); except end;
    Exit;
  end;
  FDictBusy := True;
  DictBtnText(Key, '...');
  Mem := TMemoryStream.Create;
  Ok := False;
  Setup := False;
  Async('dictate',
    procedure
    begin
      try
        if TFile.Exists(FileName) then Mem.LoadFromFile(FileName);
      except
        on E: Exception do Err := E.Message;
      end;
      try if TFile.Exists(FileName) then TFile.Delete(FileName); except end;
      if Mem.Size = 0 then
      begin
        if Err = '' then Err := 'nothing was recorded';
        Exit;
      end;
      Ok := FClient.Transcribe(Mem, 'audio/wav', '', Text_, Err, Setup);
      { nothing listens: what the gateway would download to change that }
      if (not Ok) and Setup then
        FClient.SpeechListenState(SttReady, SttBusy, SttNote, SugName, SugTitle, SugMB);
    end,
    procedure
    var
      Input: TMemo;
      Was: string;
    begin
      try
        FDictBusy := False;
        DictBtnText(Key, 'Mic');
        if not Ok then
        begin
          AppendTurn(Key, 'toolerr', 'Could not dictate: ' + Err);
          RenderTranscript(Key);
          (* nothing set up to listen with: ask to download the model the
             gateway suggests; with none suggested, open where it is set up *)
          if Setup then
          begin
            if SugName <> '' then OfferSpeechModel(Key, SugName, SugTitle, SugMB)
            else OpenVoiceSetup;
          end;
          Exit;
        end;
        if (Text_ <> '') and FChatInputs.TryGetValue(Key, Input) then
        begin
          Was := Input.Text;
          if (Was <> '') and not CharInSet(Was[Length(Was)], [' ', #10, #13, #9]) then Was := Was + ' ';
          Input.Text := Was + Text_;
          Input.GoToTextEnd;
          if Input.CanFocus then Input.SetFocus;
        end;
      finally
        Mem.Free;
      end;
    end);
end;

procedure TFormMain.OfferSpeechModel(const Key, Name, Title: string; MB: Integer);
begin
  FSttOfferName := Name;
  FSttOfferTitle := Title;
  FSttOfferKey := Key;
  Confirm('Download a speech model?',
    'Dictation has nothing to listen with yet. ' + Title + ' (' + IntToStr(MB) +
    ' MB) runs on the PasClaw machine, so recordings stay there. Download it now? ' +
    '(Setup''s Voice step has the other ways.)', SpeechModelConfirmed);
end;

procedure TFormMain.SpeechModelConfirmed(Sender: TObject);
(* Start the download and watch it from a worker; the chat it was asked in
   is told when the Mic button will work, or why it will not. *)
var
  Key, Name, Title, Err, Note, SN, ST: string;
  Ready, Busy, Started: Boolean;
  MB, Tries: Integer;
begin
  Key := FSttOfferKey;
  Name := FSttOfferName;
  Title := FSttOfferTitle;
  if Name = '' then Exit;
  FSttOfferName := '';
  AppendTurn(Key, 'tool', 'Downloading ' + Title + ' for dictation...');
  RenderTranscript(Key);
  Ready := False;
  Started := False;
  Async('speech model',
    procedure
    begin
      Started := FClient.SpeechModelDownload(Name, Err);
      if not Started then Exit;
      Tries := 0;
      { up to half an hour, asked every two seconds; given up when the app closes }
      while (Tries < 900) and not FClosing do
      begin
        Sleep(2000);
        Inc(Tries);
        if not FClient.SpeechListenState(Ready, Busy, Note, SN, ST, MB) then Continue;
        if Ready or not Busy then Break;
      end;
      if (not Ready) and (Err = '') then Err := Note;
    end,
    procedure
    begin
      if Ready then
        AppendTurn(Key, 'tool', Title + ' is downloaded: the Mic button works now.')
      else
        AppendTurn(Key, 'toolerr', 'The speech model was not downloaded: ' + Err);
      RenderTranscript(Key);
    end);
end;

procedure TFormMain.ChatMicClick(Sender: TObject);
var
  Key: string;
begin
  Key := (Sender as TButton).TagString;
  if FDictBusy then Exit;                    { the last one is still being read }
  { one microphone, one job: dictating ends a voice conversation }
  if FVoice.Active and (FDictKey = '') then VoiceEnd;
  if FDictKey = Key then begin DictStop(True); Exit; end;
  if FDictKey <> '' then DictStop(True);     { another chat was recording: finish it there }
  if FDictBusy then Exit;
  DictStart(Key);
end;

procedure TFormMain.ChatSpeakClick(Sender: TObject);
var
  Key, Say: string;
  L: TStringList;
  I: Integer;
begin
  Key := (Sender as TButton).TagString;
  { the chat being read (or fetched): the button is Stop }
  if FSpeechKey = Key then
  begin
    { the conversation's own reading: stop it and listen again }
    if FSpeechVoice and FVoice.Active then
    begin
      FVoice.StopReading;
      SpeechStop;
      PaintVoiceRows;
      Exit;
    end;
    SpeechStop;
    Exit;
  end;
  SpeechStop;
  if FClosing then Exit;
  Say := '';
  if FChatTurns.TryGetValue(Key, L) then
    for I := L.Count - 1 downto 0 do
      if Copy(L[I], 1, 10) = 'assistant'#9 then
      begin
        Say := Copy(L[I], 11, MaxInt);
        Break;
      end;
  if Trim(Say) = '' then Exit;
  SpeechSay(Key, Say, False);
end;

(* Read Say aloud in chat Key. Three callers, one reading at a time: the
   Speak button (the whole last reply), Read aloud (what a finished reply
   said last) and a voice conversation (ForVoice: the same, after which it
   listens again). Through the gateway's POST /v1/tts, or -- "Read aloud
   with: this computer's voice" in the Menu -- with a voice of this
   computer's own (PasClaw.Client.Voice's LocalSpeak), which sends nothing
   anywhere. *)
procedure TFormMain.SpeechSay(const Key, Say: string; ForVoice: Boolean);
var
  Mime, Err, Plain, LocalErr: string;
  Setup, Local, Here, Ok: Boolean;
  Seq, VSeq: Integer;
  Mem: TMemoryStream;
begin
  SpeechStop;
  if FClosing or (Trim(Say) = '') then Exit;
  FSpeechKey := Key;
  FSpeechVoice := ForVoice;
  Seq := FSpeechSeq;
  VSeq := FVoice.Seq;
  Here := FLocalSpeak and (Length(LocalVoiceEngines) > 0);
  SpeechBtnText(Key, '...');
  Mem := TMemoryStream.Create;
  Ok := False;
  Setup := False;
  Local := False;
  Async('speak',
    procedure
    begin
      if Here then
      begin
        { made here, on this thread; the gateway is not asked }
        Ok := LocalSpeak(LocalEngineWindows, VoiceSpeakable(Say, 4000), '', Mem, LocalErr);
        if Ok then
        begin
          Mime := 'audio/wav';
          Mem.Position := 0;
        end
        else
          Err := 'this computer could not read it aloud: ' + LocalErr;
        Exit;
      end;
      Ok := FClient.Speak(Say, '', Mem, Mime, Err, Plain, Setup);
      (* PasClaw has no voice engine: on Windows this computer has voices
         of its own, so the reply is read with those (the gateway sent it
         back cleaned for speaking). Nothing to set up, nothing sent out. *)
      if (not Ok) and Setup and (Plain <> '') and WindowsVoicesAvailable then
      begin
        Mem.Clear;
        if WindowsSpeak(Plain, '', Mem, LocalErr) then
        begin
          Ok := True;
          Local := True;
          Mime := 'audio/wav';
          Mem.Position := 0;
        end;
      end;
    end,
    procedure
    begin
      try
        if Seq <> FSpeechSeq then Exit;       { stopped, or another chat asked }
        { the conversation ended, or its reading was stopped, meanwhile }
        if ForVoice and ((VSeq <> FVoice.Seq) or not FVoice.Active or
           (FVoice.Phase <> VoicePhaseSpeak)) then
        begin
          SpeechStop;
          Exit;
        end;
        if Ok and Local and not FSpeechLocalNoted then
        begin
          FSpeechLocalNoted := True;
          AppendTurn(Key, 'tool', 'Read with this computer''s Windows voice: PasClaw has no ' +
            'voice engine set up. Menu > Set up PasClaw has the others, under Voice.');
          RenderTranscript(Key);
        end;
        if Ok then
        try
          SpeechPlay(Key, Mem, Mime);
        except
          on E: Exception do
          begin
            Ok := False;
            Err := 'this computer could not play the audio: ' + E.Message;
          end;
        end;
        if not Ok then
        begin
          SpeechStop;
          { never silent without saying why }
          if ForVoice then
          begin
            AppendTurn(Key, 'toolerr', 'The reply was not read aloud: ' + Err);
            FVoice.SetPhase(VoicePhaseListen);
            PaintVoiceRows;
          end
          else
            AppendTurn(Key, 'toolerr', 'Could not read that aloud: ' + Err);
          RenderTranscript(Key);
          { nothing to read with: straight to where a voice is set up }
          if Setup and not ForVoice then OpenVoiceSetup;
        end;
      finally
        Mem.Free;
      end;
    end);
end;

{ ------------------------------------- voice, reply audio, this computer -- }

const
  { the voice row: a lamp, three buttons, and the phase in words }
  VoiceRowHeight = 26;
  VoiceRowGap = 4;
  VoiceLampSlot = 18;
  VoiceNoteMin = 90;
  VoiceBtnWide = 118;   VoiceBtnSlim = 82;
  AudioBtnWide = 168;   AudioBtnSlim = 126;
  CuBtnWide = 152;      CuBtnSlim = 100;
  { the lamp's colours: none, listening or speaking, hearing, busy }
  LampOff = $FF8A8A8A;
  LampAccent = $FF2F6FDE;
  LampOk = $FF2E9E4F;
  LampWarn = $FFE0A020;

(* Which chats get the row: the ones whose Send is a turn with a reply to
   hear. Research answers with a page, an agent answers on its own turn,
   and Ask PasClaw runs what is typed with no model call as often as not
   (its composer has a row of its own already). Reply audio still sounds
   for those that run a turn; its switch is in the Menu too. *)
function TFormMain.ChatHasVoiceRow(const Key: string): Boolean;
begin
  Result := (Key <> ResearchChatKey) and (Key <> ShellChatKey) and
    (Copy(Key, 1, Length(AgentChatPrefix)) <> AgentChatPrefix);
end;

procedure TFormMain.BuildVoiceRow(W: TRetroWindow; Bar: TLayout; const Key: string);
var
  R: TChatVoiceRow;

  function RowButton(X: Single; AOnClick: TNotifyEvent): TButton;
  begin
    Result := TButton.Create(W);
    Result.Parent := R.Row;
    Result.Position.X := X;
    Result.Align := TAlignLayout.Left;
    Result.Margins.Right := VoiceRowGap;
    Result.ShowHint := True;
    Result.TagString := Key;
    Result.OnClick := AOnClick;
  end;

begin
  Bar.Height := Bar.Height + VoiceRowHeight + 4;
  R := TChatVoiceRow.Create(W);
  R.Row := TLayout.Create(W);
  R.Row.Parent := Bar;
  R.Row.Align := TAlignLayout.Bottom;
  R.Row.Height := VoiceRowHeight;
  R.Row.Margins.Top := 4;
  R.Row.TagString := Key;

  (* The phase as a lamp, the way a tape deck shows it is recording: grey
     off, blue while it listens or speaks, green while it hears you, amber
     while it writes that down or waits for the reply. A colour of its own
     rather than a tinted button: the 27 styles each paint their buttons
     their own way, and a tint that reads on one is invisible on another. *)
  R.Lamp := TCircle.Create(W);
  R.Lamp.Parent := R.Row;
  R.Lamp.Position.X := 0;
  R.Lamp.Align := TAlignLayout.Left;
  R.Lamp.Width := VoiceLampSlot - 8;
  R.Lamp.Margins.Rect := TRectF.Create(3, 8, 5, 8);
  R.Lamp.Stroke.Color := $FF303030;
  R.Lamp.Fill.Color := LampOff;
  R.Lamp.HitTest := False;

  R.VoiceBtn := RowButton(20, VoiceBtnClick);
  R.AudioBtn := RowButton(200, ReplyAudioBtnClick);
  R.CuBtn := RowButton(400, CuBtnClick);

  R.Note := TLabel.Create(W);
  R.Note.Parent := R.Row;
  R.Note.Align := TAlignLayout.Client;
  R.Note.Margins.Left := 4;
  R.Note.WordWrap := False;
  R.Note.TextSettings.Trimming := TTextTrimming.Character;

  FChatVoiceRows.AddOrSetValue(Key, R);
  R.Row.OnResize := VoiceRowResized;
  PaintVoiceRow(Key);
end;

procedure TFormMain.VoiceRowResized(Sender: TObject);
begin
  if FClosing or not (Sender is TFmxObject) then Exit;
  PaintVoiceRow(TFmxObject(Sender).TagString);
end;

function FirstWord(const S: string): string;
var
  I: Integer;
begin
  I := Pos(' ', S);
  if I > 0 then Result := Copy(S, 1, I - 1) else Result := S;
end;

(* One chat's row. Everything it says comes from PasClaw.Client.Voice --
   the phase's name and hint, the mode's name and hint, which captions
   give way when the window is narrow -- so Studio's composer and this
   row cannot come to say different things. *)
procedure TFormMain.PaintVoiceRow(const Key: string);
var
  R: TChatVoiceRow;
  Cap, Tip: string;
  Mine: Boolean;
  Fit: TVoiceRowFit;
begin
  if (FChatVoiceRows = nil) or (FVoice = nil) then Exit;
  if not FChatVoiceRows.TryGetValue(Key, R) then Exit;
  Mine := FVoice.Active and (FVoiceKey = Key);
  VoicePhaseText(Mine, FVoice.Phase, Cap, Tip);
  if FVoice.Active and not Mine then
    Tip := 'Voice conversation: one is running in another chat. Press to ' +
      'move it here.';
  { each button carries its gap on the right, the last one too }
  Fit := VoiceRowFit(Round(R.Row.Width) - VoiceLampSlot - VoiceRowGap - 2,
    VoiceRowGap, VoiceNoteMin,
    [VoiceBtnWide, AudioBtnWide, CuBtnWide], [VoiceBtnSlim, AudioBtnSlim, CuBtnSlim]);

  if Fit.Slim[0] then R.VoiceBtn.Text := FirstWord(Cap)
  else R.VoiceBtn.Text := Cap;
  R.VoiceBtn.Width := Fit.Width[0];
  R.AudioBtn.Width := Fit.Width[1];
  R.CuBtn.Width := Fit.Width[2];
  R.VoiceBtn.Hint := Tip;
  case VoicePhaseTint(Mine, FVoice.Phase) of
    vtAccent: R.Lamp.Fill.Color := LampAccent;
    vtOk:     R.Lamp.Fill.Color := LampOk;
    vtWarn:   R.Lamp.Fill.Color := LampWarn;
  else
    R.Lamp.Fill.Color := LampOff;
  end;

  if Fit.Slim[1] then R.AudioBtn.Text := 'Audio: ' + ReplyAudioTitle(FReplyAudio)
  else R.AudioBtn.Text := 'Reply audio: ' + ReplyAudioTitle(FReplyAudio);
  R.AudioBtn.Hint := ReplyAudioHint(FReplyAudio) + ' Press to choose.';

  if Fit.Slim[2] then R.CuBtn.Text := 'Screen: ' + CuWord
  else R.CuBtn.Text := 'This computer: ' + CuWord;
  R.CuBtn.Hint := CuHint;
  R.CuBtn.Enabled := FComputer <> nil;

  { the phase in words, where there is room for them }
  R.Note.Visible := Fit.HintRoom > 0;
  if Mine then R.Note.Text := Tip else R.Note.Text := '';
end;

procedure TFormMain.PaintVoiceRows;
var
  Key: string;
begin
  if FChatVoiceRows = nil then Exit;
  for Key in FChatVoiceRows.Keys.ToArray do PaintVoiceRow(Key);
end;

{ ---- the voice conversation ---- }

procedure TFormMain.VoiceBtnClick(Sender: TObject);
var
  Key: string;
begin
  Key := (Sender as TButton).TagString;
  { one runs in another chat: it moves here }
  if FVoice.Active and (FVoiceKey <> Key) then
  begin
    VoiceEnd;
    VoiceStart(Key);
    Exit;
  end;
  case FVoice.Press of
    vpStart:
      VoiceStart(Key);
    vpStopReading:
      begin
        { while it reads: stop reading and listen }
        FVoice.StopReading;
        SpeechStop;
        PaintVoiceRows;
      end;
  else
    VoiceEnd;
  end;
end;

procedure TFormMain.VoiceStart(const Key: string);
var
  Err: string;
begin
  if FClosing or FVoice.Active then Exit;
  { a dictation still recording is written down into its box first }
  if FDictKey <> '' then DictStop(True);
  (* VoiceTestWav: a WAV played as the microphone, again and again -- how
     a conversation is tried where there is no microphone (under Wine). *)
  if not FVoice.Start(VoiceTestWav, Err) then
  begin
    AppendTurn(Key, 'toolerr', 'The microphone could not be used: ' + Err);
    RenderTranscript(Key);
    Exit;
  end;
  FVoiceKey := Key;
  { nothing else sounds during a conversation: it reads the replies itself,
    and a tone while it listens would be heard by the microphone }
  SoundsCancel;
  if FSpeechKey <> '' then SpeechStop;
  if FVoiceTimer = nil then
  begin
    FVoiceTimer := TTimer.Create(Self);
    FVoiceTimer.Interval := VoiceBlockMs;
    FVoiceTimer.OnTimer := VoiceTick;
  end;
  FVoiceTimer.Enabled := True;
  PaintVoiceRows;
end;

procedure TFormMain.VoiceEnd;
begin
  if FVoice = nil then Exit;
  if FVoiceTimer <> nil then FVoiceTimer.Enabled := False;
  FVoice.Stop;
  { a reply being read for the conversation stops with it }
  if FSpeechVoice and (FSpeechKey <> '') then SpeechStop;
  FVoiceKey := '';
  if not FClosing then PaintVoiceRows;
end;

procedure TFormMain.VoiceTick(Sender: TObject);
var
  Wav: TBytes;
begin
  if FClosing or (FVoice = nil) or not FVoice.Active then Exit;
  case FVoice.Tick(FSpeechVoice and (FSpeechKey <> ''), Wav) of
    vtkPhase: PaintVoiceRows;
    vtkHeard:
      begin
        PaintVoiceRows;
        VoiceHeard(Wav);
      end;
  end;
end;

procedure TFormMain.VoiceHeard(const Wav: TBytes);
{ one message, said: written down, then sent in the chat it was said in }
var
  Key, Words, Err: string;
  Seq: Integer;
  Mem: TMemoryStream;
  Ok, Setup: Boolean;
  SttReady, SttBusy: Boolean;
  SttNote, SugName, SugTitle: string;
  SugMB: Integer;
begin
  Key := FVoiceKey;
  Seq := FVoice.Seq;
  SugName := ''; SugTitle := ''; SugMB := 0;
  Ok := False;
  Setup := False;
  Mem := TMemoryStream.Create;
  if Length(Wav) > 0 then Mem.WriteBuffer(Wav[0], Length(Wav));
  Async('voice',
    procedure
    begin
      Ok := FClient.Transcribe(Mem, 'audio/wav', '', Words, Err, Setup);
      { nothing listens: what the gateway would download to change that }
      if (not Ok) and Setup then
        FClient.SpeechListenState(SttReady, SttBusy, SttNote, SugName, SugTitle, SugMB);
    end,
    procedure
    var
      Input: TMemo;
      Send: TButton;
    begin
      try
        if Seq <> FVoice.Seq then Exit;       { ended or restarted meanwhile }
        case VoiceHeardNext(not Ok, FVoice.Active, Words,
               not FChatWins.ContainsKey(Key), FChatRuns.ContainsKey(Key)) of
          vhEnd:
            begin
              VoiceEnd;
              AppendTurn(Key, 'toolerr', 'Voice conversation ended: ' + Err);
              RenderTranscript(Key);
              if Setup then
              begin
                if SugName <> '' then OfferSpeechModel(Key, SugName, SugTitle, SugMB)
                else OpenVoiceSetup;
              end;
            end;
          vhListen, vhNotSent:
            begin
              FVoice.SetPhase(VoicePhaseListen);
              PaintVoiceRows;
            end;
          vhWait:
            begin
              { said while a reply is still coming: wait for it rather
                than talk over it }
              FVoice.SetPhase(VoicePhaseThink);
              PaintVoiceRows;
            end;
          vhSend:
            if FChatInputs.TryGetValue(Key, Input) and
               FChatSendBtns.TryGetValue(Key, Send) then
            begin
              Input.Text := Words;
              FVoice.SetPhase(VoicePhaseThink);
              SendChat(Send);
              { Send did not start a turn (a file still uploading): there
                is no reply to wait for }
              if not FChatRuns.ContainsKey(Key) then
                FVoice.SetPhase(VoicePhaseListen);
              PaintVoiceRows;
            end;
        end;
      finally
        Mem.Free;
      end;
    end);
end;

procedure TFormMain.VoiceSay(const Key, Said: string);
{ the finished reply, read aloud; then it listens again (VoiceTick) }
begin
  FVoice.SetPhase(VoicePhaseSpeak);
  PaintVoiceRows;
  SpeechSay(Key, Said, True);
end;

{ ---- a finished turn: the conversation, the reply sound, Read aloud ---- }

procedure TFormMain.ChatTurnAudio(const Key, Reply, Err: string; Aborted: Boolean);
var
  Failed: Boolean;
  Text_, Said: string;
  Blocks: TUIBlocks;
begin
  if FClosing or (FVoice = nil) then Exit;
  Failed := (Reply = '') and (Err <> '');
  { what the transcript shows: a ui block became a window, not words }
  ParseUIBlocks(Reply, Text_, Blocks);
  if Trim(Text_) = '' then Text_ := Reply;
  { a voice conversation reads its own replies, and nothing else sounds }
  if FVoice.Active then
  begin
    if (Key = FVoiceKey) and (FVoice.Phase = VoicePhaseThink) then
    begin
      Said := VoiceTalkSays(FVoice.Phase, Text_, Failed, Aborted,
        not FChatWins.ContainsKey(Key));
      if Said <> '' then
        VoiceSay(Key, Said)
      else
      begin
        FVoice.SetPhase(VoicePhaseListen);
        PaintVoiceRows;
      end;
    end;
    Exit;
  end;
  { only a turn of a chat still open }
  if not FChatWins.ContainsKey(Key) then Exit;
  SoundsTurnDone(Text_, Failed, Aborted);
  if not VoiceTurnReads(FReplyAudio, Failed, Aborted, FChatRuns.ContainsKey(Key), False) then
    Exit;
  Said := VoiceLastSaid(Text_);
  if Said <> '' then SpeechSay(Key, Said, False);
end;

procedure TFormMain.SoundsCancel;
begin
  Inc(FSoundsEpoch);
  Inc(FSoundsSeq);
  if FSoundsPlayer <> nil then
  try
    FSoundsPlayer.Stop;
  except
    { a player that will not stop is no reason to fail the click }
  end;
end;

(* The reply sound: which one is the gateway's to say (POST
   /v1/sounds/classify), whether its event is switched on is the gateway's
   setting (GET /v1/sounds, read at most every half minute), and the sound
   itself is GET /v1/sounds/<kind>. All three on one worker; back on this
   thread it plays only if it is still wanted (VoiceSoundMayPlay): the
   mode has not changed, no conversation began, no newer sound was asked
   for, no chat closed. *)
procedure TFormMain.SoundsTurnDone(const Text: string; Failed, Aborted: Boolean);
var
  Kind, Mode, Say, Style, Path: string;
  Epoch, Seq, Volume, Status: Integer;
  OnReply, OnAsk, OnFailed, Loaded, Older, Ok, Fresh: Boolean;
  Mem: TMemoryStream;
begin
  if not VoiceTurnSound(FReplyAudio, Failed, Aborted, False, FVoice.Active, Kind) then
    Exit;
  Mode := FReplyAudio;
  Epoch := FSoundsEpoch;
  Inc(FSoundsSeq);
  Seq := FSoundsSeq;
  Loaded := FSndLoaded and (SecondsBetween(Now, FSndAt) < 30);
  Volume := FSndVolume;
  OnReply := FSndOnReply;
  OnAsk := FSndOnAsk;
  OnFailed := FSndOnFailed;
  Older := FSndOlder;
  Fresh := False;
  Ok := False;
  Say := '';
  Mem := TMemoryStream.Create;
  Async('sound',
    procedure
    var
      K: string;
    begin
      if not Loaded then
        Fresh := FClient.SoundsSettings(Style, Volume, OnReply, OnAsk, OnFailed);
      if FClient.SoundsClassify(Text, Failed, False, K, Say) then Kind := K;
      if not VoiceSoundsEventOn(VoiceSoundsEvent(Kind, Failed, False),
               OnReply, OnAsk, OnFailed) then Exit;
      Path := VoiceSoundsPath(Kind, Mode, Say, Older);
      Ok := FClient.Sound(Path, Mem, Status);
      { a gateway from before Droid was called that: ask by its older name }
      if (not Ok) and VoiceSoundsRetryOlder(Mode, Status, Older) then
      begin
        Older := True;
        Mem.Clear;
        Ok := FClient.Sound(VoiceSoundsPath(Kind, Mode, Say, True), Mem, Status);
      end;
    end,
    procedure
    begin
      try
        if Fresh then
        begin
          FSndLoaded := True;
          FSndAt := Now;
          FSndVolume := Volume;
          FSndOnReply := OnReply;
          FSndOnAsk := OnAsk;
          FSndOnFailed := OnFailed;
        end;
        if Older then FSndOlder := True;
        if not Ok or (Mem.Size <= 44) then Exit;
        if not VoiceSoundMayPlay(IfThenStr(ReplyAudioIsSound(FReplyAudio), FReplyAudio, ''),
             FVoice.Active, Seq, FSoundsSeq, Epoch, FSoundsEpoch) then Exit;
        try
          if FSoundsPlayer = nil then
            FSoundsPlayer := TMediaPlayer.Create(Self)
          else
          begin
            FSoundsPlayer.Stop;
            FSoundsPlayer.Clear;
          end;
          if FSoundsFile <> '' then
            try TFile.Delete(FSoundsFile); except end;
          FSoundsFile := TIOPath.Combine(TIOPath.GetTempPath,
            Format('pasclaw-desktop-sound-%d-%d.wav', [Int64(TThread.GetTickCount), Seq]));
          Mem.SaveToFile(FSoundsFile);
          FSoundsPlayer.FileName := FSoundsFile;
          if Loaded or Fresh then FSoundsPlayer.Volume := Volume / 100;
          FSoundsPlayer.Play;
        except
          { a sound that will not play is not worth a message }
        end;
      finally
        Mem.Free;
      end;
    end);
end;

{ ---- Reply audio: Off, Tones, Droid or Read aloud ---- }

procedure TFormMain.ReplyAudioSet(const Mode: string);
var
  Leave: TReplyAudioLeave;
  Was: string;
begin
  Was := FReplyAudio;
  FReplyAudio := ReplyAudioMode(Mode);
  if FReplyAudio = Was then Exit;
  SavePrefs;
  Leave := ReplyAudioLeaving(Was, FReplyAudio);
  { leaving Read aloud: a reply being read stops (not a conversation's) }
  if Leave.StopReading and (FSpeechKey <> '') and not FSpeechVoice then SpeechStop;
  { leaving a sound mode: one on its way or playing does not sound }
  if Leave.CancelSounds then SoundsCancel;
  PaintReplyAudio;
  PaintVoiceRows;
  Say('Reply audio: ' + ReplyAudioTitle(FReplyAudio) + '.');
end;

procedure TFormMain.ReplyAudioBtnClick(Sender: TObject);
begin
  OpenReplyAudio;
end;

(* The chooser: four rows, the one in force marked, and under them what it
   does. A small window of this desktop rather than a native popup menu,
   for the reason the Menu is one: it is skinned by the style in use. It
   stays open, as a settings panel does, and says the mode's meaning. *)
procedure TFormMain.OpenReplyAudio;
const
  Modes: array[0..3] of string = (ReplyAudioOff, ReplyAudioTones,
    ReplyAudioDroid, ReplyAudioRead);
var
  W: TRetroWindow;
  I: Integer;
  B: TButton;
begin
  if FAudioWin <> nil then
  begin
    FAudioWin.Restore;
    PaintReplyAudio;
    Exit;
  end;
  W := TrackWindow(FDesktop.CreateWindow('Reply audio', 330, 252));
  W.ShowMax := False;
  W.ShowMin := False;
  W.Sizeable := False;
  FAudioWin := W;
  for I := High(Modes) downto 0 do
  begin
    B := TButton.Create(W);
    B.Parent := W.Client;
    B.Align := TAlignLayout.MostTop;
    B.Height := 28;
    B.Margins.Rect := TRectF.Create(8, 4, 8, 0);
    B.StyledSettings := B.StyledSettings - [TStyledSetting.Other];
    B.TextSettings.HorzAlign := TTextAlign.Leading;
    B.TagString := Modes[I];
    B.Hint := ReplyAudioHint(Modes[I]);
    B.ShowHint := True;
    B.OnClick := ReplyAudioPickClick;
    FAudioRows[I] := B;
  end;
  { MostTop stacks by position: put them in order, Off first }
  for I := 0 to High(Modes) do FAudioRows[I].Position.Y := I * 32;
  FAudioNote := TLabel.Create(W);
  FAudioNote.Parent := W.Client;
  FAudioNote.Align := TAlignLayout.Client;
  FAudioNote.Margins.Rect := TRectF.Create(10, 8, 10, 6);
  FAudioNote.WordWrap := True;
  FAudioNote.TextSettings.VertAlign := TTextAlign.Leading;
  PaintReplyAudio;
end;

procedure TFormMain.PaintReplyAudio;
var
  I: Integer;
  Note: string;
begin
  if FAudioWin = nil then Exit;
  for I := 0 to High(FAudioRows) do
    if FAudioRows[I] <> nil then
      FAudioRows[I].Text := IfThenStr(FAudioRows[I].TagString = FReplyAudio, '(*) ', '( ) ') +
        ReplyAudioTitle(FAudioRows[I].TagString);
  if FAudioNote = nil then Exit;
  Note := ReplyAudioHint(FReplyAudio);
  if ReplyAudioIsSound(FReplyAudio) then
    Note := Note + ' Volume and which events sound are PasClaw''s "sounds" setting.';
  Note := Note + ' Nothing sounds during a voice conversation: it reads the ' +
    'replies itself.';
  FAudioNote.Text := Note;
end;

procedure TFormMain.ReplyAudioPickClick(Sender: TObject);
begin
  ReplyAudioSet((Sender as TButton).TagString);
end;

procedure TFormMain.ToggleLocalSpeak;
begin
  FLocalSpeak := not FLocalSpeak;
  SavePrefs;
  if FLocalSpeak then
    Say('Replies are read aloud with this computer''s own voice; nothing is sent to be spoken.')
  else
    Say('Replies are read aloud with the voice set up in PasClaw.');
end;

{ ---- This computer ---- }

function TFormMain.CuWord: string;
begin
  if FCuUse and FCuControl then Result := 'Use'
  else if FCuUse then Result := 'Look'
  else Result := 'Off';
end;

function TFormMain.CuHint: string;
begin
  if FComputer = nil then
    Result := 'Computer use: not supported on this operating system yet (Windows only).'
  else if FCuUse and FCuControl then
    Result := 'Computer use: using mouse and keyboard. The agent can see this ' +
      'computer''s screen and click and type on it, asking before each action.'
  else if FCuUse then
    Result := 'Computer use: looking. The agent can take screenshots of this ' +
      'computer''s screen; they go to the model provider.'
  else
    Result := 'Computer use: off. Let the agent see this computer''s screen, ' +
      'or also use its mouse and keyboard.';
end;

procedure TFormMain.CuBtnClick(Sender: TObject);
begin
  OpenThisComputer;
end;

(* The panel: Off, See the screen, See and use mouse and keyboard -- the
   three Studio has -- and under them the connection's state and what
   keeps it safe. Opened from a chat's row and from the Menu. *)
procedure TFormMain.OpenThisComputer;
const
  Tags: array[0..2] of string = ('off', 'look', 'control');
  Hints: array[0..2] of string = (
    'The agent cannot see or use this computer.',
    'The agent can take screenshots of this computer''s screen and read its windows.',
    'The agent can also move the pointer, click, type and press keys here, asking first.');
var
  W: TRetroWindow;
  I: Integer;
  B: TButton;
begin
  if FComputer = nil then
  begin
    Say(CuHint);
    Exit;
  end;
  if FCuWin <> nil then
  begin
    FCuWin.Restore;
    CuPaint;
    Exit;
  end;
  W := TrackWindow(FDesktop.CreateWindow('This computer', 400, 352));
  W.ShowMax := False;
  W.ShowMin := False;
  W.Sizeable := False;
  FCuWin := W;
  for I := 0 to High(Tags) do
  begin
    B := TButton.Create(W);
    B.Parent := W.Client;
    B.Align := TAlignLayout.MostTop;
    B.Height := 28;
    B.Margins.Rect := TRectF.Create(8, 4, 8, 0);
    B.StyledSettings := B.StyledSettings - [TStyledSetting.Other];
    B.TextSettings.HorzAlign := TTextAlign.Leading;
    B.TagString := Tags[I];
    B.Hint := Hints[I];
    B.ShowHint := True;
    B.OnClick := CuPickClick;
    FCuRows[I] := B;
  end;
  for I := 0 to High(Tags) do FCuRows[I].Position.Y := I * 32;
  (* the three switches under them, as Settings words them: a tick each,
     saved to the gateway's config.json at a click, used from the next
     request (they travel with each one) *)
  for I := 0 to CUOverlayKeyCount - 1 do
  begin
    B := TButton.Create(W);
    B.Parent := W.Client;
    B.Align := TAlignLayout.MostTop;
    B.Height := 26;
    B.Margins.Rect := TRectF.Create(8, IfThen(I = 0, 10, 2), 8, 0);
    B.StyledSettings := B.StyledSettings - [TStyledSetting.Other];
    B.TextSettings.HorzAlign := TTextAlign.Leading;
    B.Tag := I;
    B.Hint := CUOverlayHint(I);
    B.ShowHint := True;
    B.Enabled := False;     { until config.json is read }
    B.OnClick := CuOptClick;
    B.Position.Y := 100 + I * 30;
    FCuOpts[I] := B;
  end;
  FCuNote := TLabel.Create(W);
  FCuNote.Parent := W.Client;
  FCuNote.Align := TAlignLayout.Client;
  FCuNote.Margins.Rect := TRectF.Create(10, 8, 10, 6);
  FCuNote.WordWrap := True;
  FCuNote.TextSettings.VertAlign := TTextAlign.Leading;
  CuPaint;
  CuOptLoad;
end;

{ config.json, read off the UI thread; the switches show what it says }
procedure TFormMain.CuOptLoad;
var
  Text: string;
  Got: Boolean;
begin
  if not FSessionStarted then Exit;
  Got := False;
  Async('This computer',
    procedure
    var
      Err: string;
    begin
      Got := FClient.SavedConfig(Text, Err);
    end,
    procedure
    begin
      FCuOptKnown := Got and CUOverlayRead(Text, FCuOptVal);
      CuPaint;
    end);
end;

(* A switch: the file is read again (another client may have saved since),
   the one key changed, and sent back; then read once more, so the ticks
   show what was saved, not what was meant. *)
procedure TFormMain.CuOptClick(Sender: TObject);
var
  I: Integer;
  Want, Ok: Boolean;
  Fail: string;
begin
  I := (Sender as TButton).Tag;
  if (I < 0) or (I >= CUOverlayKeyCount) or not FCuOptKnown then Exit;
  Want := not FCuOptVal[I];
  Ok := False;
  Fail := '';
  (Sender as TButton).Enabled := False;
  Async('This computer',
    procedure
    var
      Text, Merged, Reply, Err: string;
    begin
      if not FClient.SavedConfig(Text, Err) then Fail := Err
      else if not CUOverlaySet(Text, I, Want, Merged, Err) then Fail := Err
      else if not FClient.SaveConfig(Merged, Reply, Err) then Fail := Err
      else Ok := True;
    end,
    procedure
    begin
      if Ok then
        Say('This computer: ' + CUOverlayCaption(I) + IfThenStr(Want, ': on.', ': off.'))
      else
        Say('This computer: could not save ' + CUOverlayCaption(I) + ': ' + Fail);
      CuOptLoad;
    end);
end;

procedure TFormMain.CuPaint;
const
  Names: array[0..2] of string = ('Off', 'See the screen',
    'See and use mouse and keyboard');
var
  I, Cur: Integer;
  Note: string;
begin
  if FClosing then Exit;
  PaintVoiceRows;
  if FCuWin = nil then Exit;
  if FCuUse and FCuControl then Cur := 2
  else if FCuUse then Cur := 1
  else Cur := 0;
  for I := 0 to High(FCuRows) do
    if FCuRows[I] <> nil then
      FCuRows[I].Text := IfThenStr(I = Cur, '(*) ', '( ) ') + Names[I];
  for I := 0 to High(FCuOpts) do
    if FCuOpts[I] <> nil then
    begin
      FCuOpts[I].Enabled := FCuOptKnown;
      FCuOpts[I].Text := IfThenStr(FCuOptKnown and FCuOptVal[I], '[x] ', '[ ] ') +
        CUOverlayCaption(I);
    end;
  if FCuNote = nil then Exit;
  if not FCuUse then
    Note := 'Off: the agent''s screen tools do not reach this computer.'
  else if not FSessionStarted then
    Note := 'It is offered once PasClaw Desktop is connected.'
  else if FCuState <> '' then
    Note := FCuState
  else
    Note := 'Connecting...';
  Note := Note + sLineBreak + sLineBreak +
    'While the agent works, a red strip at the bottom of the screen says so, ' +
    'and asks before each action: Allow once, Allow for this chat, or Deny. ';
  Note := Note + 'Move the mouse to pause it; press Esc twice, or push the ' +
    'pointer into a corner of the screen, to stop it. Its own blue pointer ' +
    'shows where it acts; PasClaw''s windows are kept out of its screenshots, ' +
    'which go to the model provider.';
  FCuNote.Text := Note;
end;

procedure TFormMain.CuPickClick(Sender: TObject);
var
  Mode: string;
begin
  Mode := (Sender as TButton).TagString;
  CuSet(Mode <> 'off', Mode = 'control');
end;

(* The switch, from the panel. The first time mouse and keyboard is turned
   on here, it asks, naming the risk -- Studio's question -- and nothing
   changes until the answer is Yes. *)
procedure TFormMain.CuSet(Use, Control: Boolean);
begin
  Control := Use and Control;
  if (Use = FCuUse) and (Control = FCuControl) then Exit;
  if Control and not FCuConfirmed then
  begin
    Confirm('This computer',
      'Let the agent click and type on this computer? It can change or ' +
      'send anything you could; it asks before each action.', CuConfirmYes);
    Exit;
  end;
  CuApplySet(Use, Control);
end;

procedure TFormMain.CuConfirmYes(Sender: TObject);
begin
  FCuConfirmed := True;
  CuApplySet(True, True);
end;

procedure TFormMain.CuApplySet(Use, Control: Boolean);
begin
  FCuUse := Use;
  FCuControl := Use and Control;
  SavePrefs;
  { applied at once: the gateway's screen_* tools come and go, and a batch
    or a wait the agent is in the middle of ends before its next step }
  if not FCuUse then FCuState := '';
  ApplyComputer;
  CuPaint;
  if FCuUse and FCuControl then
    Say('This computer: the agent can see it and use its mouse and keyboard, asking first.')
  else if FCuUse then
    Say('This computer: the agent can see its screen.')
  else
    Say('This computer: off.');
end;

procedure TFormMain.ApplyComputer;
begin
  if (FComputer = nil) or FClosing or not FSessionStarted then Exit;
  FComputer.Apply(FClient.BaseURL, FClient.Token, FCuUse, FCuControl);
end;

(* Esc pressed twice while the strip shows. The computer already refuses
   the rest of that turn; the chat it belongs to, if it is one of this
   desktop's, is stopped too, the way its own Stop would.

   Every RUNNING chat is asked which session its turn goes to -- a
   project's chat and a reopened conversation as well as the plain chat
   and Ask PasClaw -- and the rule for which of them stop is
   ComputerStopTargets (PasClaw.Client.Computer): the ones on the stopped
   turn's conversation. A turn another client started, using this
   computer while a chat here does something else, stops none of them. *)
procedure TFormMain.ComputerStopped(const Conv: string);
var
  Keys, Sessions: TArray<string>;
  Key, Title: string;
  Run: TObject;
  I: Integer;
begin
  if FClosing then Exit;
  Keys := FChatRuns.Keys.ToArray;
  SetLength(Sessions, Length(Keys));
  for I := 0 to High(Keys) do
    Sessions[I] := ChatSessionFor(Keys[I], Title);
  for Key in ComputerStopTargets(Keys, Sessions, Conv) do
    if FChatRuns.TryGetValue(Key, Run) then
    begin
      TChatRun(Run).Stop := True;
      UpdateChatButton(Key);
      PaintChatStatus(Key);
    end;
  { Esc Esc, or the pointer pushed into a screen corner (StopReason) }
  Say('Stopped (' + FComputer.StopReason + '): PasClaw will not use this computer for ' +
    'the rest of that turn.');
end;

(* Esc pressed twice in the desktop. The chat in front is stopped if it has
   a turn running, else the only chat that has one -- the way its own Stop
   would, which closes the turn's stream; the gateway then runs no more of
   it and asks about none of it (a question it had up is withdrawn). And
   this computer is told (StopConversation): a request of that turn already
   on its way here is refused when it arrives, and its question is not
   drawn. With several chats running and none of them in front there is no
   telling which was meant, and none is stopped. *)
procedure TFormMain.EscEscStop;
var
  Keys: TArray<string>;
  Key, Target: string;
  W: TRetroWindow;
begin
  if FClosing or (FChatRuns = nil) or (FChatRuns.Count = 0) then Exit;
  Keys := FChatRuns.Keys.ToArray;
  Target := '';
  for Key in Keys do
    if FChatWins.TryGetValue(Key, W) and (W <> nil) and
       (FDesktop.ActiveWindow = W) then
      Target := Key;
  if (Target = '') and (Length(Keys) = 1) then Target := Keys[0];
  if Target = '' then
  begin
    Say('Esc twice stops the chat in front. Click the chat to stop, then press Esc twice.');
    Exit;
  end;
  StopChatRun(Target);
  Say('Stopping.');
end;

(* Stop the turn running in chat Key: its Stop button, the tray's Stop, Esc
   pressed twice. One place, because a stop is two things and the second
   was missing from all of them.

   The stream is told to end, which it does at its next piece (within a
   fifth of a second if nothing comes) -- except that the connection
   itself is only let go when the gateway next sends something, and what
   it sends next is the model's reply: the tool call the person was trying
   to head off. The gateway takes that call's question back, or never
   shows it (AskVia); a call for THIS computer is asked about here, by the
   strip, and so this computer is told too: the conversation's turn is
   stopped, whenever its request arrives (StopConversation). *)
procedure TFormMain.StopChatRun(const Key: string);
var
  Run: TObject;
  Title: string;
begin
  if not FChatRuns.TryGetValue(Key, Run) then Exit;
  TChatRun(Run).Stop := True;
  UpdateChatButton(Key);
  PaintChatStatus(Key);          { "Stopping..." until it does }
  if FComputer <> nil then
    FComputer.StopConversation(ChatSessionFor(Key, Title));
end;

function TFormMain.BgWaitingFor(const Session: string;
  out IsCommand: Boolean): Boolean;
begin
  Result := FBgWait.WaitingFor(Session, IsCommand);
end;

procedure TFormMain.BgWaitForget(const Session: string);
begin
  FBgWait.Forget(Session);
end;

procedure TFormMain.BgWaitResync;
var
  Sync: TBgWaitSync;
  Body: string;
  Got: Boolean;
begin
  if FClosing or (FBgWait = nil) then Exit;
  { before the request: what arrives from here on is newer than the list }
  Sync := FBgWait.BeginSync;
  Body := '';
  Got := False;
  Async('background wait',
    procedure
    begin
      Got := FClient.BackgroundListJSON(Body);
    end,
    procedure
    begin
      if FClosing or (FBgWait = nil) or not Got then Exit;
      if FBgWait.ApplyListJSON(Sync, Body) then
      begin
        FCmdLock.Acquire;
        try
          FBgWaitDirty := True;
        finally
          FCmdLock.Release;
        end;
      end;
    end);
end;

procedure TFormMain.ChatBgClick(Sender: TObject);
var
  B: TButton;
  Key, Session, Title, Err, Reason: string;
  Handles: TClientStrings;
  Ok, IsCommand: Boolean;
begin
  B := Sender as TButton;
  Key := B.TagString;
  Session := ChatSessionFor(Key, Title);
  if Session = '' then Exit;
  BgWaitingFor(Session, IsCommand);
  B.Enabled := False;   { busy: one press at a time }
  Ok := False;
  Err := '';
  Reason := '';
  Async('Background',
    procedure
    begin
      Ok := FClient.DetachBackground(Session, Handles, Reason, Err);
    end,
    procedure
    var
      Btn: TButton;
      Log: TMemo;
      I: Integer;
      Line: string;
    begin
      if FChatBgBtns.TryGetValue(Key, Btn) then Btn.Enabled := True;
      (* The gateway says why nothing was sent, and none of its reasons is a
         fault -- it had finished, it is in the background already, it is
         still starting, the background is full: the screen was a moment
         behind. A line in the status bar that says what is true, nothing in
         the transcript, and (but for a full background) the button goes. *)
      if (Reason <> '') and (Length(Handles) = 0) then
      begin
        if Reason <> 'at_cap' then
        begin
          BgWaitForget(Session);
          UpdateChatButton(Key);
        end;
        Say(BackgroundRefusalText(Reason, Err, IsCommand));
        Exit;
      end;
      if Ok then
      begin
        Line := '';
        for I := 0 to High(Handles) do
        begin
          FBgAway.AddOrSetValue(Handles[I], Key);
          if Line <> '' then Line := Line + ', ';
          Line := Line + Handles[I];
        end;
        Line := 'sent ' + Line + ' to the background -- the chat carries on, ' +
                'and picks up its result when it is done';
        BgWaitForget(Session);
        UpdateChatButton(Key);
      end
      else
        Line := 'It was not sent to the background: ' + Err;
      if not FChatWins.ContainsKey(Key) then Exit;
      { Into the live view while the turn streams, and into the transcript. }
      if FChatLogs.TryGetValue(Key, Log) and (Log <> nil) then
      begin
        Log.Lines.Add('    ' + Line);
        Log.GoToTextEnd;
      end;
      if Ok then AppendTurn(Key, 'tool', Line) else AppendTurn(Key, 'toolerr', Line);
      Say(Line);
    end);
end;

procedure TFormMain.BgAwayCheck(const Key: string);
var
  Handles: TClientStrings;
  Jobs: TArray<TBackgroundJobRow>;
  Found: TArray<Boolean>;
  P: TPair<string, string>;
begin
  { One check per chat at a time; one asked for meanwhile -- a job finishing
    while this one read it as still running -- makes it look again. }
  if FBgChecking.IndexOf(Key) >= 0 then
  begin
    if FBgAgain.IndexOf(Key) < 0 then FBgAgain.Add(Key);
    Exit;
  end;
  { later: when its window is open and idle }
  if not FChatWins.ContainsKey(Key) or FChatRuns.ContainsKey(Key) then Exit;
  SetLength(Handles, 0);
  for P in FBgAway do
    if P.Value = Key then
    begin
      SetLength(Handles, Length(Handles) + 1);
      Handles[High(Handles)] := P.Key;
    end;
  if Length(Handles) = 0 then Exit;
  FBgChecking.Add(Key);
  SetLength(Jobs, Length(Handles));
  SetLength(Found, Length(Handles));
  Async('Background',
    procedure
    var
      I: Integer;
    begin
      for I := 0 to High(Handles) do
        Found[I] := FClient.BackgroundJob(Handles[I], Jobs[I]);
    end,
    procedure
    var
      I, N: Integer;
      Agents, Ready: TClientStrings;
    begin
      N := FBgChecking.IndexOf(Key);
      if N >= 0 then FBgChecking.Delete(N);
      SetLength(Agents, 0);
      SetLength(Ready, 0);
      for I := 0 to High(Handles) do
      begin
        if Found[I] and not Jobs[I].Finished then Continue;   { still at work }
        FBgAway.Remove(Handles[I]);                           { finished, or gone }
        { Already folded into a turn, or stopped: nothing to carry on with. }
        if Found[I] and not Jobs[I].Delivered and (Jobs[I].State <> 'cancelled') then
        begin
          SetLength(Agents, Length(Agents) + 1);
          Agents[High(Agents)] := Jobs[I].Agent;
          SetLength(Ready, Length(Ready) + 1);
          Ready[High(Ready)] := Handles[I];
        end;
      end;
      if Length(Ready) > 0 then
      begin
        if FChatWins.ContainsKey(Key) and not FChatRuns.ContainsKey(Key) then
          RunChatTurn(Key, BackgroundCarryOnText(Agents, Ready))
        else
          for I := 0 to High(Ready) do
            FBgAway.AddOrSetValue(Ready[I], Key);   { not now: kept for the next check }
      end;
      N := FBgAgain.IndexOf(Key);
      if N >= 0 then
      begin
        FBgAgain.Delete(N);
        BgAwayCheck(Key);
      end;
    end);
end;

procedure TFormMain.FinishChatTurn(const Key, Reply, Err: string);
var
  Project, Visible, Body: string;
  App: TAppRow;
  Got: Boolean;
  Blocks: TUIBlocks;
  Parts: TDeskParts;
  I: Integer;
begin
  Project := Key;
  { Closed while the turn ran: its controls went with it. The gateway has
    filed the turn; there is nothing here left to show it in. }
  if not FChatWins.ContainsKey(Project) then Exit;

  if (Reply = '') and (Err <> '') then
    AppendTurn(Project, 'toolerr', Err);

  { Period-native output: a plan renders as a wizard, a question as a dialog,
    and the block itself never appears as text. Same parser the web client
    uses -- see PasClaw.Client.Api.ParseUIBlocks. }
  ParseUIBlocks(Reply, Visible, Blocks);
  { The reply joins the transcript WITHOUT its ui blocks -- those became
    windows, and showing their JSON as well would be showing the machinery
    twice. }
  (* In the order it happened: what PasClaw said, each tool call and what
     came back as the one short line the gateway wrote for it, and what
     PasClaw said next. The tool lines are turns of their own, so they are
     drawn as tool lines and not read out as part of the answer. *)
  if Trim(Visible) <> '' then
    Parts := DeskReplyParts(Visible)
  else if (Reply <> '') and (Length(Blocks) = 0) then
    Parts := DeskReplyParts(Reply)
  else
    Parts := nil;
  for I := 0 to High(Parts) do
    AppendTurn(Project, Parts[I].Role, Parts[I].Text);
  if Length(Blocks) > 0 then
  begin
    AppendTurn(Project, 'tool',
      Format('%d dialog(s) opened', [Length(Blocks)]));
    RenderUIBlocks(Project, Blocks);
  end;

  { Back to the formatted view, now that the turn has settled. }
  RenderTranscript(Project);
  ShowStreaming(Project, False);

  { Did the turn leave a runnable app behind? Ask the gateway rather than
    trusting the transcript -- from a worker: the app and the body pinned as
    this turn's version are two round trips, and the window this paints in
    is the one the person is reading. }
  RefreshProjects;
  Got := False;
  Body := '';
  Async('Turn app: ' + Project,
    procedure
    begin
      Got := FClient.App(Project, App) and App.Exists and App.Ready;
      if Got then Body := FClient.AppEntry(Project);
    end,
    procedure
    begin
      { closed while that was asked: nowhere left to say it }
      if not FChatWins.ContainsKey(Project) then Exit;
      ShowTurnApp(Project, Got, App, Body);
    end);
end;

procedure TFormMain.ShowTurnApp(const Project: string; Got: Boolean;
  const App: TAppRow; const Body: string);
var
  Row: TProjectRow;
begin
  if Got then
  begin
    { Pin what this turn produced to the turn that produced it, so scrolling
      back through the conversation is scrolling back through versions. }
    AddArtifactCard(Project, App, Body);
    { Into the TRANSCRIPT, not the streaming memo. That memo is hidden the
      moment the turn settles, so these notices -- the ones that say what
      just happened to your app -- were written where nobody could read
      them. }
    if App.Servable then
    begin
      AppendTurn(Project, 'tool', '"' + App.Name + '" is ready. Opening it.');
      RenderTranscript(Project);
      OpenApp(Project);
    end
    else
    begin
      { python/fpc/delphi: a program, not a document. It gets the Run window
        rather than a browser view, and nothing starts without consent. }
      AppendTurn(Project, 'tool',
        Format('"%s" is a %s app -- opening its Run window.',
               [App.Name, App.Kind]));
      RenderTranscript(Project);
      OpenRun(Project);
    end;
  end
  else if ProjectByName(Project, Row) and Row.HasApp then
  begin
    AppendTurn(Project, 'tool',
      'The app was written but has no runnable entry yet.');
    RenderTranscript(Project);
  end;
end;

{ ------------------------------------------------------------------- app -- }

procedure TFormMain.BrowserActiveChanged(Sender: TObject);
var
  W: TRetroWindow;
  I: Integer;
  B: TWebBrowser;
  Snap: TImage;
  Bmp: TBitmap;
begin
  { TWebBrowser is a native control that draws above all FMX content, so an
    inactive window would still show its browser on top of whatever covers
    it. Freeze it into a TImage while inactive and swap the live control back
    when the window is focused -- the RetroDesktop demo's technique. }
  if csDestroying in ComponentState then Exit;
  W := Sender as TRetroWindow;
  for I := 0 to FBrowsers.Count - 1 do
  begin
    B := FBrowsers[I];
    if (B = nil) or (B.Parent = nil) then Continue;
    if B.Parent.Parent <> W.Client then Continue;
    if not FSnapshots.TryGetValue(B, Snap) then Continue;
    if W.Active then
    begin
      Snap.Visible := False;
      B.Visible := True;
    end
    else
    begin
      Bmp := B.MakeScreenshot;
      try
        Snap.Bitmap.Assign(Bmp);
      finally
        Bmp.Free;
      end;
      Snap.Visible := True;
      B.Visible := False;
    end;
  end;
end;

(* Reopen a saved conversation from the Library.

   Its history comes back from the gateway so the next message continues it
   rather than starting over; the transcript is replayed into the window so
   there is something to read on arrival. Filed under a key derived from the
   session id, which cannot collide with a project slug (slugs have no
   colon), so a reopened session and a project chat can be open at once. *)
procedure TFormMain.OpenSessionChat(const SessionId: string);
begin
  if Trim(SessionId) = '' then Exit;
  { OpenChat loads the conversation into the transcript (LoadChatHistory),
    and the turns sent from here continue it on the gateway. }
  OpenChat(SessionChatPrefix + SessionId);
end;

(* Open a servable app in a window.

   Two round trips before anything appears -- reading the manifest, then the
   browser fetching the app itself -- and the first of them used to run on
   the click. The window cannot be built before the manifest arrives (its
   size, title and declared permissions all come from it), so this is a
   fetch and then a build rather than a window that fills in. *)
procedure TFormMain.OpenApp(const Project: string);
var
  W: TRetroWindow;
  App: TAppRow;
  Ok: Boolean;
  Err: string;
  Blocked: Boolean;
  NeedOrigin: Boolean;
  Origin: string;
  OriginKnown: Boolean;
begin
  if FAppWins.TryGetValue(Project, W) and (W <> nil) then
  begin
    W.Restore;
    Exit;
  end;
  Ok := False;
  Err := '';
  Blocked := False;
  NeedOrigin := not FAppsOriginKnown;
  Origin := FAppsOrigin;
  OriginKnown := FAppsOriginKnown;
  Async('App: ' + Project,
    procedure
    var
      Isolated: Boolean;
      Cfg: string;
    begin
      Ok := FClient.App(Project, App);
      if not Ok then Err := FClient.LastError;
      { The apps origin, once: a gateway with --apps-port serves apps there,
        where a page needs no token. }
      if NeedOrigin and FClient.DesktopConfig(Isolated, Cfg) then
      begin
        OriginKnown := True;
        if Isolated and AppsOriginOk(Cfg) then
          Origin := Cfg
        else
          Origin := '';
      end;
      (* A page from the gateway itself, which has a token: ask for it
         without one, as the window will. *)
      if Ok and App.Exists and App.Servable and (FClient.Token <> '') and
         (Origin = '') then
        Blocked := FClient.AppPageNeedsToken(
          AppPageURL(FClient.BaseURL, '', Project, App.URL));
    end,
    procedure
    begin
      if OriginKnown then
      begin
        FAppsOriginKnown := True;
        FAppsOrigin := Origin;
      end;
      if not Ok then
      begin
        Say('Could not read the app manifest: ' + Err);
        Exit;
      end;
      if not App.Exists then
      begin
        Say('This project has no app yet -- ask PasClaw to build one.');
        OpenChat(Project);
        Exit;
      end;
      if not App.Servable then
      begin
        Say(Format('"%s" is kind %s, which runs as a process rather than in ' +
                   'a window.', [App.Name, App.Kind]));
        Exit;
      end;
      if Blocked then
      begin
        Inform(App.Name,
          'This gateway wants its token, which an app window can''t send ' +
          '(and the token never goes into an app''s address, where the ' +
          'app''s own code could read it).' + sLineBreak + sLineBreak +
          'Start the gateway with --apps-port to show apps here.');
        Exit;
      end;
      { Declared permissions are shown BEFORE the app opens, not buried in a
        manifest nobody reads. The answer arrives asynchronously, so the rest
        of the open happens in OpenAppConfirmed. }
      if App.Network <> '' then
      begin
        FPendingProject := Project;
        Confirm('Open app',
          Format('"%s" declares network access to:' + sLineBreak + '  %s' +
                 sLineBreak + sLineBreak + 'Open it?', [App.Name, App.Network]),
          OpenAppConfirmed);
        Exit;
      end;
      { Opened a second time while the manifest was in flight. }
      if FAppWins.ContainsKey(Project) then Exit;
      BuildAppWindow(Project, App);
    end);
end;

(* The window itself, given a manifest that has already been read and
   consented to. One copy: the consent path and the ordinary path built the
   same window twice, and the two had already drifted -- only one of them
   registered its browser for the snapshot trick. *)
procedure TFormMain.BuildAppWindow(const Project: string; const App: TAppRow);
var
  W: TRetroWindow;
  Host, Bar: TLayout;
  Browser: TWebBrowser;
  Snap: TImage;
  Url: string;
  B: TButton;
  L: TLabel;
begin
  W := TrackWindow(FDesktop.CreateWindow(App.Name, App.Width, App.Height + 24));
  FAppWins.AddOrSetValue(Project, W);
  { where this app's window was last left -- by the saved layout that is
    being restored, or by the person, earlier }
  PlaceAppWindow(Project, W);
  W.OnClose := AppWindowClosing;
  W.OnActiveChanged := BrowserActiveChanged;

  { "This app was rebuilt" -- shown only while an update is held over
    unsaved work (ReloadUpdatedApps). Outside the browser, which paints
    over anything placed on it. }
  Bar := TLayout.Create(W);
  Bar.Parent := W.Client;
  Bar.Align := TAlignLayout.Bottom;
  Bar.Height := 44;
  Bar.Padding.Rect := TRectF.Create(6, 3, 4, 3);
  Bar.Visible := False;
  B := TButton.Create(W);
  B.Parent := Bar;
  B.Align := TAlignLayout.Right;
  B.Width := 80;
  B.Text := 'Reload';
  B.TagString := Project;
  B.OnClick := AppReloadClick;
  L := TLabel.Create(W);
  L.Parent := Bar;
  L.Align := TAlignLayout.Client;
  { wrapped, not trimmed: an app window can be narrow, and the half that
    would be cut is the half that says what Reload costs }
  L.WordWrap := True;
  L.Margins.Right := 6;
  L.Text := 'Rebuilt while you had unsaved changes. Reload shows the new ' +
            'version and discards them.';
  FAppHeldBars.AddOrSetValue(Project, Bar);

  Host := TLayout.Create(W);
  Host.Parent := W.Client;
  Host.Align := TAlignLayout.Client;

  { TWebBrowser is a native control that draws above all FMX content, so an
    inactive window has to show a picture of itself instead. }
  Snap := TImage.Create(W);
  Snap.Parent := Host;
  Snap.Align := TAlignLayout.Client;
  Snap.WrapMode := TImageWrapMode.Stretch;
  Snap.Visible := False;

  Browser := TWebBrowser.Create(W);
{$IFDEF MSWINDOWS}
  (* WebView2 where it exists: the legacy engine is IE-era and renders a
     modern document -- flexbox, grid, ES6, fetch -- badly enough to
     misrepresent the app the agent just wrote.

     BEFORE Parent, and that is the whole of it. Assigning Parent is what
     creates the native handle, and the engine is chosen when the handle is
     created; setting the property afterwards changes a field nothing reads
     again. It was set after Parent here, so every app window had been
     running on the legacy engine while appearing to ask for Edge. *)
  Browser.WindowsEngine := TWindowsEngine.EdgeIfAvailable;
{$ENDIF}
  Browser.Parent := Host;
  Browser.Align := TAlignLayout.Client;
  { the web desktop's appURL: the apps origin when the gateway has one, the
    manifest's own url (keyed or not) when it is one of ours; a fresh
    address, so an app the agent changed since is not served from cache }
  Url := AppPageURL(FClient.BaseURL, FAppsOrigin, Project, App.URL);
  FAppPageUrls.AddOrSetValue(Project, Url);
  FAppBrowsers.AddOrSetValue(Project, Browser);
  { a new page has nothing unsaved in it, whatever an earlier one said }
  FAppUpdateLock.Acquire;
  try
    FAppDirty.Remove(Project);
  finally
    FAppUpdateLock.Release;
  end;
  Browser.URL := AppReloadURL(Url, MilliSecondsBetween(Now, 0));
  TrackBrowser(Browser, Snap);
  MarkLayoutDirty;
end;

{ Yes on the permission dialog: build the window the manifest described. The
  suppression is one shot -- reopening the app later asks again. }
procedure TFormMain.OpenAppConfirmed(Sender: TObject);
var
  Project: string;
  App: TAppRow;
  Ok: Boolean;
begin
  Project := FPendingProject;
  FPendingProject := '';
  if Project = '' then Exit;
  if FAppWins.ContainsKey(Project) then Exit;
  Ok := False;
  Async('App: ' + Project,
    procedure
    begin
      Ok := FClient.App(Project, App);
    end,
    procedure
    begin
      if not Ok then Exit;
      if not (App.Exists and App.Servable) then Exit;
      if FAppWins.ContainsKey(Project) then Exit;
      BuildAppWindow(Project, App);
    end);
end;

procedure TFormMain.OpenJobLog(const Project, TaskId, JobId: string);
var
  W: TRetroWindow;
  M: TMemo;
  Body: string;
begin
  { The window opens NOW and fills in. Opening it after the fetch would mean
    a double-click that appears to do nothing until the log arrives. }
  W := TrackWindow(FDesktop.CreateWindow(
    Format('%s %s/%s', [Project, TaskId, JobId]), 520, 300));
  M := TMemo.Create(W);
  M.Parent := W.Client;
  M.Align := TAlignLayout.Client;
  M.ReadOnly := True;
  M.Text := '(reading...)';
  Body := '';
  Async('Job: ' + Project,
    procedure
    begin
      Body := FClient.JobLog(Project, TaskId, JobId);
    end,
    procedure
    begin
      { The window can be closed while the log is on its way, taking the
        memo with it. }
      if not WindowAlive(W) then Exit;
      if Trim(Body) = '' then M.Text := '(no output yet)' else M.Text := Body;
    end);
end;

(* The Library: what this workspace has accumulated.

   Two kinds of thing, because they answer different questions. Pages are
   what you looked up; sessions are what you talked about. Listing only the
   first made the window look like a search history and left every past
   conversation unreachable from the UI.

   Rows are inert without somewhere to go, so each one is double-clickable:
   a page opens in the Browser, a session opens as a chat. *)
procedure TFormMain.OpenLibrary;
var
  Bar: TLayout;
  B: TButton;
begin
  SetClientContext('Library');
  if FLibraryWin <> nil then
  begin
    { Refill on the way back up. The window is built once, so a Library
      reopened after an afternoon's work showed the pages and conversations
      it had when it was first opened and none of the ones since. }
    FLibraryWin.Restore;
    FillLibrary;
    Exit;
  end;
  FLibraryWin := TrackWindow(FDesktop.CreateWindow('Library', 460, 380));
  MarkLayoutDirty;

  Bar := TLayout.Create(FLibraryWin);
  Bar.Parent := FLibraryWin.Client;
  Bar.Align := TAlignLayout.Bottom;
  Bar.Height := 30;

  B := TButton.Create(FLibraryWin);
  B.Parent := Bar;
  B.Align := TAlignLayout.Left;
  B.Width := 80;
  B.Margins.Rect := TRectF.Create(4, 2, 0, 2);
  B.Text := 'Refresh';
  B.OnClick := LibraryRefreshClick;

  FLibraryList := TListBox.Create(FLibraryWin);
  FLibraryList.Parent := FLibraryWin.Client;
  FLibraryList.Align := TAlignLayout.Client;
  FLibraryList.OnDblClick := LibraryDblClick;

  FillLibrary;
end;

procedure TFormMain.LibraryRefreshClick(Sender: TObject);
begin
  FillLibrary;
end;

{ The two lists, rebuilt wholesale. FLibraryKinds runs parallel to the
  visible list because the caption is for reading and the id is for acting
  on -- packing an id into the caption and parsing it back out is how you
  end up with a project named "-- 3 source(s)". }
procedure TFormMain.FillLibrary;
var
  Pages: TPageRows;
  Sess: TSessionRows;
begin
  if FLibraryList = nil then Exit;
  { Two round trips, and the window used to wait for both before showing
    anything. }
  SetLength(Pages, 0);
  SetLength(Sess, 0);
  Async('Library',
    procedure
    begin
      try
        Pages := FClient.Pages;
      except
        SetLength(Pages, 0);
      end;
      try
        Sess := FClient.Sessions;
      except
        SetLength(Sess, 0);
      end;
    end,
    procedure
    begin
      { Closed while the two lists were on their way. }
      if not WindowAlive(FLibraryWin) then Exit;
      PaintLibrary(Pages, Sess);
    end);
end;

procedure TFormMain.PaintLibrary(const Pages: TPageRows;
  const SessIn: TSessionRows);
var
  I: Integer;
  Title: string;
  Sess: TSessionRows;
begin
  { Pinned chats first, as the web UI and Studio list them. }
  Sess := PinnedFirst(SessIn);
  if FLibraryList = nil then Exit;
  if FLibraryKinds = nil then FLibraryKinds := TStringList.Create;
  FLibraryKinds.Clear;
  FLibraryList.Items.Clear;

  FLibraryList.Items.Add('-- Pages --');
  FLibraryKinds.Add('');
  if Length(Pages) = 0 then
  begin
    FLibraryList.Items.Add('  (none yet -- ask something in the Browser)');
    FLibraryKinds.Add('');
  end
  else
    for I := 0 to High(Pages) do
    begin
      FLibraryList.Items.Add(Format('  %s -- %d source(s)  %s',
        [Pages[I].Title, Pages[I].SourceCount, Pages[I].Created]));
      FLibraryKinds.Add('page:' + Pages[I].Id);
    end;

  FLibraryList.Items.Add('');
  FLibraryKinds.Add('');
  FLibraryList.Items.Add('-- Sessions --');
  FLibraryKinds.Add('');
  if Length(Sess) = 0 then
  begin
    FLibraryList.Items.Add('  (none yet)');
    FLibraryKinds.Add('');
  end
  else
    for I := 0 to High(Sess) do
    begin
      Title := Sess[I].Title;
      if Trim(Title) = '' then Title := Sess[I].Id;
      FLibraryList.Items.Add('  ' + Title +
        IfThenStr(Sess[I].Model <> '', '  [' + Sess[I].Model + ']', '') +
        IfThenStr(Sess[I].Pinned > 0, '  (pinned)', ''));
      FLibraryKinds.Add('session:' + Sess[I].Id);
    end;
end;

procedure TFormMain.LibraryDblClick(Sender: TObject);
var
  Idx, C: Integer;
  Kind, Id: string;
begin
  if (FLibraryList = nil) or (FLibraryKinds = nil) then Exit;
  Idx := FLibraryList.ItemIndex;
  if (Idx < 0) or (Idx >= FLibraryKinds.Count) then Exit;
  Kind := FLibraryKinds[Idx];
  if Kind = '' then Exit;          { a heading, not a row }
  C := Pos(':', Kind);
  if C = 0 then Exit;
  Id := Copy(Kind, C + 1, MaxInt);
  Kind := Copy(Kind, 1, C - 1);
  if Kind = 'page' then OpenBrowser(Id)
  else if Kind = 'session' then OpenSessionChat(Id);
end;

{ ---------------------------------------------------------- needs you -- }

(* Needs you -- one queue for the operator's calls, as on the web desktop.

   Three things wait on a person: a decision a team asked for, a tool call
   the gateway is holding on a permissions "ask" rule, and a submitted task
   no agent can give the verdict on. The held calls matter most here. The
   gateway holds one only while a desktop is listening on its event feed,
   and this desktop listens -- so before this window, a held call sat out
   its five minutes with nothing on screen that could answer it. *)

procedure TFormMain.NeedsClick(Sender: TObject);
begin
  OpenNeedsYou;
end;

procedure TFormMain.NeedsTimerTick(Sender: TObject);
begin
  LoadNeedsYou;
end;

procedure TFormMain.UpdateNeedsButton;
var
  N: Integer;
begin
  if (FNeedsBtn = nil) or (FDesktop = nil) then Exit;
  N := NeedsYouCount(FNeeds);
  FNeedsBtn.Text := Format('Needs you (%d)', [N]);
  if FNeedsBtn.Visible <> (N > 0) then
  begin
    FNeedsBtn.Visible := N > 0;
    { a corner panel's depth counts it }
    FDesktop.Taskbar.Relayout;
  end;
end;

procedure TFormMain.LoadNeedsYou;
var
  N: TNeedsYou;
begin
  if (FClient = nil) or FClosing then Exit;
  { One read at a time. One asked for meanwhile runs after it, so the last
    event of a burst is never the one that got lost. }
  if FNeedsLoading then
  begin
    FNeedsAgain := True;
    Exit;
  end;
  FNeedsLoading := True;
  FNeedsAgain := False;
  Async('Needs you',
    procedure
    begin
      N := FClient.NeedsYou;
    end,
    procedure
    var
      S: TSignInRow;
      Every: Cardinal;
    begin
      FNeedsLoading := False;
      FNeeds := N;
      { every 3 s while a sign-in waits on the browser, else every 30 }
      Every := 30000;
      for S in FNeeds.SignIns do
        if S.State = 'pending' then Every := 3000;
      if (FNeedsTimer <> nil) and (FNeedsTimer.Interval <> Every) then
        FNeedsTimer.Interval := Every;
      UpdateNeedsButton;
      if WindowAlive(FNeedsWin) then PaintNeedsYou;
      if FNeedsAgain then LoadNeedsYou;
    end);
end;

procedure TFormMain.OpenNeedsYou;
begin
  SetClientContext('Needs you');
  if FNeedsWin <> nil then
  begin
    FNeedsWin.Restore;
    LoadNeedsYou;
    Exit;
  end;
  FNeedsWin := TrackWindow(FDesktop.CreateWindow('Needs you', 520, 380));
  MarkLayoutDirty;
  FNeedsShown := #0;   { paint whatever the last read had }
  PaintNeedsYou;
  LoadNeedsYou;
end;

(* The rows, rebuilt from FNeeds -- but only when the set of things waiting
   changed. The 30-second re-read would otherwise wipe an answer half typed
   into a free-text decision. *)
procedure TFormMain.PaintNeedsYou;
var
  Sig: string;
  I, J: Integer;
  Row: TLayout;
  E: TEdit;
  M: TMemo;
  B: TButton;
  D: TDecisionRow;
  R: TReviewRow;
  A: TAskRow;
  S: TSignInRow;

  { Top-aligned rows lay out by Position.Y, and a new control starts at 0:
    seeding each one below the last keeps them in the order made. }
  procedure Place(C: TControl; Gap: Single);
  begin
    FNeedsY := FNeedsY + 1000;
    C.Position.Y := FNeedsY;
    C.Margins.Rect := TRectF.Create(8, Gap, 8, 0);
    C.Align := TAlignLayout.Top;
    C.Parent := FNeedsBox;
  end;

  function Say_(const Text_: string; Gap: Single; Bold: Boolean = False;
    Muted: Boolean = False): TLabel;
  begin
    Result := TLabel.Create(FNeedsBox);
    Result.WordWrap := True;
    Result.AutoSize := True;
    Result.Text := Text_;
    if Bold then
    begin
      Result.StyledSettings := Result.StyledSettings - [TStyledSetting.Style];
      Result.TextSettings.Font.Style := [TFontStyle.fsBold];
    end;
    { dimmed rather than recoloured, so it reads under every style }
    if Muted then Result.Opacity := 0.7;
    Place(Result, Gap);
  end;

  function Buttons(Gap: Single): TLayout;
  begin
    Result := TLayout.Create(FNeedsBox);
    Result.Height := 26;
    Place(Result, Gap);
  end;

  function Btn(ARow: TLayout; const Caption, Tag: string): TButton;
  begin
    Result := TButton.Create(ARow);
    Result.Position.X := ARow.ControlsCount * 1000 + 1000;
    Result.Align := TAlignLayout.Left;
    Result.Width := Max(64, 24 + Length(Caption) * 7);
    Result.Margins.Rect := TRectF.Create(0, 0, 4, 0);
    Result.Text := Caption;
    Result.TagString := Tag;
    Result.OnClick := NeedsActionClick;
    Result.Parent := ARow;
  end;

begin
  if FNeedsWin = nil then Exit;
  Sig := '';
  for D in FNeeds.Decisions do Sig := Sig + 'd' + D.Id + ';';
  for A in FNeeds.Asks do Sig := Sig + 'a' + A.Id + ';';
  for R in FNeeds.Reviews do Sig := Sig + 'r' + R.Project + '/' + R.Id + ';';
  for S in FNeeds.SignIns do Sig := Sig + 's' + S.Name + '/' + S.State + ';';
  if (Sig = FNeedsShown) and (FNeedsBox <> nil) then Exit;
  FNeedsShown := Sig;

  { A new box, not a cleared one: its rows, edits and buttons go with it. }
  FreeAndNil(FNeedsBox);
  FNeedsBox := TVertScrollBox.Create(FNeedsWin);
  FNeedsBox.Align := TAlignLayout.Client;
  FNeedsBox.Parent := FNeedsWin.Client;
  FNeedsY := 0;

  if NeedsYouCount(FNeeds) = 0 then
  begin
    Say_('Nothing is waiting on you. Decisions a team asks for, permission ' +
         'asks, verdicts only you can give and MCP servers to sign in to ' +
         'show up here.', 10, False, True);
    Exit;
  end;

  (* An MCP server that signs in with OAuth (Pulado, Replicate...): Sign in
     opens its login page in the system browser, as Claude and ChatGPT do,
     and the gateway takes the answer and connects it -- no restart. *)
  if Length(FNeeds.SignIns) > 0 then Say_('Sign in to MCP servers', 8, True);
  for I := 0 to High(FNeeds.SignIns) do
  begin
    S := FNeeds.SignIns[I];
    Say_(S.Name + ' needs you to sign in before its tools load.', 8);
    if S.State = 'pending' then
      Say_('Waiting for you to finish signing in, in your browser.', 2, False, True)
    else if (S.State = 'failed') and (S.Error <> '') then
      Say_('The last sign-in didn''t finish: ' + S.Error, 2, False, True);
    Row := Buttons(4);
    Btn(Row, IfThenStr(S.State = 'pending', 'Open the sign-in page', 'Sign in'),
        'signin'#1 + S.Name + #1);
  end;

  if Length(FNeeds.Decisions) > 0 then Say_('Decisions', 8, True);
  for I := 0 to High(FNeeds.Decisions) do
  begin
    D := FNeeds.Decisions[I];
    Say_(D.Id + ' from ' + D.AskedBy + ': ' + D.Question, 8);
    if D.Task <> '' then
      Say_('holds up ' + D.Task + ' on ' + D.Project, 2, False, True);
    { A proposed rule shows the check itself: approving it holds every
      future submit to this script, so it is read before it is approved. }
    if (D.Kind = 'rule') and (D.Script <> '') then
    begin
      M := TMemo.Create(FNeedsBox);
      M.ReadOnly := True;
      M.WordWrap := True;
      M.Height := 90;
      M.Text := D.Script;
      Place(M, 4);
    end;
    if Length(D.Choices) > 0 then
    begin
      Row := Buttons(4);
      for J := 0 to High(D.Choices) do
        Btn(Row, D.Choices[J], 'decide'#1 + D.Id + #1 + D.Choices[J]);
    end
    else
    begin
      Row := Buttons(4);
      B := Btn(Row, 'Answer', 'decide'#1 + D.Id + #1);
      B.Align := TAlignLayout.Right;
      B.Margins.Rect := TRectF.Create(4, 0, 0, 0);
      E := TEdit.Create(Row);
      E.Align := TAlignLayout.Client;
      E.TextPrompt := 'Your answer';
      E.Parent := Row;
      B.TagObject := E;
    end;
  end;

  if Length(FNeeds.Asks) > 0 then Say_('Permission asks', 12, True);
  for I := 0 to High(FNeeds.Asks) do
  begin
    A := FNeeds.Asks[I];
    Say_(AskSummary(A.Tool, A.Resource, A.Args), 8);
    if A.Reason <> '' then Say_(A.Reason, 2, False, True);
    Row := Buttons(4);
    Btn(Row, 'Allow once', 'ask'#1 + A.Id + #1'allow');
    Btn(Row, 'Allow for this session', 'ask'#1 + A.Id + #1'session');
    Btn(Row, 'Deny', 'ask'#1 + A.Id + #1'deny');
  end;

  if Length(FNeeds.Reviews) > 0 then Say_('Verdicts only you can give', 12, True);
  for I := 0 to High(FNeeds.Reviews) do
  begin
    R := FNeeds.Reviews[I];
    Say_(R.Id + ' on ' + R.Project + ': ' + R.Title, 8);
    Say_('submitted by ' + R.SubmittedBy + ': ' +
         IfThenStr(R.Evidence <> '', R.Evidence, '(no evidence)'), 2, False, True);
    if R.Criteria <> '' then Say_('criteria: ' + R.Criteria, 2, False, True);
    Row := Buttons(4);
    Btn(Row, 'Accept', 'accept'#1 + R.Id + #1 + R.Project);
    Btn(Row, 'Reject...', 'reject'#1 + R.Id + #1 + R.Project);
  end;
end;

{ 'kind'#1'id'#1'value' -- what a Needs-you button carries. }
procedure SplitNeedsTag(const S: string; out Kind, Id, Value: string);
var
  P: Integer;
  Rest: string;
begin
  P := Pos(#1, S);
  Kind := Copy(S, 1, P - 1);
  Rest := Copy(S, P + 1, MaxInt);
  P := Pos(#1, Rest);
  Id := Copy(Rest, 1, P - 1);
  Value := Copy(Rest, P + 1, MaxInt);
end;

procedure TFormMain.NeedsActionClick(Sender: TObject);
var
  B: TButton;
  Kind, Id, Value: string;
begin
  if not (Sender is TButton) then Exit;
  B := TButton(Sender);
  SplitNeedsTag(B.TagString, Kind, Id, Value);
  if Id = '' then Exit;
  if (Kind = 'decide') and (Value = '') then
  begin
    if B.TagObject is TEdit then Value := Trim(TEdit(B.TagObject).Text);
    if Value = '' then
    begin
      Inform('Needs you', 'Type an answer first.');
      Exit;
    end;
  end;
  if Kind = 'reject' then
  begin
    { the dialog's OK handler reads these }
    FRejectTask := Id;
    FRejectProject := Value;
    AskText('Reject ' + Id, 'What is wrong? The builder gets this to act on.',
            '', NeedsRejectAccepted);
    Exit;
  end;
  B.Enabled := False;
  SendNeedsAnswer(Kind, Id, Value, '');
end;

procedure TFormMain.NeedsRejectAccepted(Sender: TObject);
var
  Reason: string;
begin
  Reason := '';
  if FDialogEdit <> nil then Reason := Trim(FDialogEdit.Text);
  if Reason = '' then
  begin
    { the gateway refuses a reject with no reason; say so before asking it }
    Inform('Needs you', 'A reject needs a reason the builder can act on.');
    Exit;
  end;
  SendNeedsAnswer('reject', FRejectTask, FRejectProject, Reason);
end;

(* A page in the person's own browser -- an MCP server's login page, which
   must not open in an embedded view: some sign-ins (Google's) refuse one,
   and the password manager is in the real browser. *)
{ Imported here rather than through Winapi.Windows / Posix.Stdlib, whose
  DeleteFile, abs and friends would shadow the ones this unit means. }
{$IFDEF MSWINDOWS}
function ShellExecuteW(hwnd: NativeUInt;
  lpOperation, lpFile, lpParameters, lpDirectory: PWideChar;
  nShowCmd: Integer): NativeUInt; stdcall;
  external 'shell32.dll' name 'ShellExecuteW';
{$ELSE}
function libc_system(Command: PAnsiChar): Integer; cdecl;
  external {$IFDEF MACOS}'/usr/lib/libSystem.dylib'{$ELSE}'libc.so.6'{$ENDIF} name 'system';
{$ENDIF}

(* Only a web address: the URL comes from the MCP server's OAuth metadata
   (the gateway refuses any other, this checks again), and ShellExecute
   would run a program or open a file just as readily. *)
function IsWebAddress(const URL: string): Boolean;
begin
  Result := StartsText('https://', URL) or StartsText('http://', URL);
end;

procedure OpenInSystemBrowser(const URL: string);
{$IFDEF MSWINDOWS}
const
  SW_SHOWNORMAL_ = 1;
begin
  if not IsWebAddress(URL) then Exit;
  ShellExecuteW(0, 'open', PWideChar(URL), nil, nil, SW_SHOWNORMAL_);
end;
{$ELSE}
var
  Cmd: AnsiString;
begin
  if not IsWebAddress(URL) then Exit;
  { system() goes through /bin/sh: the URL is one single-quoted word, in
    which the shell expands nothing -- not $(...), not backticks }
  {$IFDEF MACOS}
  Cmd := AnsiString('open ' + ShellSingleQuote(URL));
  {$ELSE}
  Cmd := AnsiString('xdg-open ' + ShellSingleQuote(URL) + ' >/dev/null 2>&1 &');
  {$ENDIF}
  libc_system(PAnsiChar(Cmd));
end;
{$ENDIF}

procedure TFormMain.SendNeedsAnswer(const Kind, Id, Value, Reason: string);
var
  Ok: Boolean;
  Err, Url: string;
begin
  (* Every answer that is the person's goes out here: Needs you's buttons,
     a task window's Accept and Reject, their confirmations. A screen tool's
     click that reaches it -- through any window, any dialog -- is refused:
     an agent would be approving its own request, or giving the verdict on
     work, its own included, that is reserved for a person. *)
  if FScreenActing and (Kind <> 'signin') then
    raise EScreenPersonOnly.Create('Answering a decision, a held tool call or a ' +
      'verdict on a task is for the person: an agent cannot give it through ' +
      'the screen. Nothing was sent.');
  Ok := False;
  Err := '';
  Url := '';
  Async('Needs you',
    procedure
    begin
      if Kind = 'signin' then Ok := FClient.StartMCPSignIn(Id, Url, Err)
      else if Kind = 'decide' then Ok := FClient.AnswerDecision(Id, Value, Err)
      else if Kind = 'ask' then Ok := FClient.AnswerAsk(Id, Value, Err)
      else if Kind = 'accept' then Ok := FClient.GiveVerdict(Value, Id, True, '', Err)
      else if Kind = 'reject' then Ok := FClient.GiveVerdict(Value, Id, False, Reason, Err);
    end,
    procedure
    begin
      { Answered elsewhere first, timed out, not one of the choices: the
        gateway's words, then the queue as it is now. }
      if not Ok then Inform('Needs you', Err)
      else if Kind = 'signin' then
      begin
        OpenInSystemBrowser(Url);
        { read often until the sign-in lands and the entry goes (LoadNeedsYou
          slows it down again) }
        if FNeedsTimer <> nil then FNeedsTimer.Interval := 3000;
      end;
      FNeedsShown := #0;   { repaint even if nothing left: the button is off }
      LoadNeedsYou;
    end);
end;

{ ------------------------------------------------ the desktop pager -- }

(* [1] [2] [+] on the taskbar: the desktops of this workspace, the current
   one pressed in. Window arrangements, cheap and invisible to the agent --
   the whole difference from a workspace. Up to nine, as on the web. *)
procedure TFormMain.PaintPager;
var
  N: Integer;
begin
  if FDeskBtns[0] = nil then Exit;
  for N := 1 to 9 do
  begin
    FDeskBtns[N].Visible := (FDeskCount > 0) and (N <= FDeskCount);
    FDeskBtns[N].IsPressed := N = FDeskCur;
  end;
  FDeskBtns[0].Visible := (FDeskCount > 0) and (FDeskCount < 9);
  FDeskBtns[0].IsPressed := False;
  FDesktop.Taskbar.Relayout;
end;

procedure TFormMain.DeskPagerClick(Sender: TObject);
var
  N: Integer;
begin
  N := (Sender as TButton).Tag;
  if N = 0 then N := FDeskCount + 1;     { "+": a new one, and go there }
  SwitchToDesktop(N);
end;

(* Save the arrangement being left -- to that desk BY NUMBER, so an autosave
   the closing windows queue cannot land on the desk being entered -- then
   switch, then put back the arriving one's windows. *)
procedure TFormMain.SwitchToDesktop(N: Integer);
var
  Cur, Cnt: Integer;
  Ok: Boolean;
  State, Err: string;
begin
  if (FDeskCount = 0) or (N < 1) or (N > 9) or (N > FDeskCount + 1) then Exit;
  if FDeskSwitching then
  begin
    FDeskPending := N;              { goes when the one in flight lands }
    Exit;
  end;
  if N = FDeskCur then
  begin
    PaintPager;                     { a click on the pressed one }
    Exit;
  end;
  FDeskSwitching := True;
  SaveDesktopStateTo(FDeskCur);
  Ok := False;
  State := '';
  Err := '';
  Async('Desktops',
    procedure
    begin
      Ok := FClient.SwitchDesktop(N, Cur, Cnt);
      { the arriving desk's layout BY NUMBER, not "current": another client
        may move current between these two calls }
      if Ok then State := FClient.DesktopStateFor(Cur)
      else Err := FClient.LastError;
    end,
    procedure
    var
      Next: Integer;
    begin
      FDeskSwitching := False;
      if not Ok then
        Say('Could not switch desktop: ' + Err)
      else
      begin
        FDeskCur := Cur;
        FDeskCount := Cnt;
        CloseAllWindows;
        RestoreDesktopStateFrom(State);
        Say(Format('Desktop %d of %d', [Cur, Cnt]));
      end;
      PaintPager;
      Next := FDeskPending;
      FDeskPending := 0;
      if (Next > 0) and (Next <> FDeskCur) then SwitchToDesktop(Next);
    end);
end;

{ --------------------------------------------------------- the board -- }

(* Archive: the answer to a finished project, and the reason Delete is not
   the only one. A flag -- the app, the board and the conversation stay
   exactly where they are, the project leaves the list, the desktop and
   the Menu -- so it asks nothing first, and the undo is the same button. *)
procedure TFormMain.TreeArchiveClick(Sender: TObject);
var
  Ref: TNodeRef;
  Row: TProjectRow;
  Project, Err: string;
  ToArchive, Ok: Boolean;
begin
  if not SelectedRef(Ref) then
  begin
    Say('Select a project first.');
    Exit;
  end;
  Project := Ref.Project;
  ToArchive := not (ProjectByName(Project, Row) and Row.Archived);
  Ok := False;
  Err := '';
  Async('Board',
    procedure
    begin
      Ok := FClient.ArchiveProject(Project, ToArchive, Err);
    end,
    procedure
    begin
      if not Ok then
      begin
        Say('Could not ' + IfThenStr(ToArchive, 'archive', 'unarchive') + ' it: ' + Err);
        Exit;
      end;
      if ToArchive then
        Say(Project + ' is archived. "Archived" on the board brings it back.')
      else
        Say(Project + ' is back in the list.');
      RefreshProjects;
    end);
end;

procedure TFormMain.ArchiveToggleClick(Sender: TObject);
begin
  FShowArchived := not FShowArchived;
  RefreshProjects;
end;

(* A task's window: what the work is held to, what was claimed, what was
   decided, then its runs and who did what -- the web board's expanded
   row. And what can be done about it from here: edit it, run it, or give
   the verdict a submission waits for. *)
procedure TFormMain.OpenTaskDetail(const Project, TaskId: string);
var
  Key: string;
  W: TRetroWindow;
  V: TTaskView;
  Bar: TLayout;
  L: TLabel;

  function Btn(const Caption, AHint: string; Code: Integer): TButton;
  begin
    Result := TButton.Create(W);
    Result.Parent := Bar;
    Result.Align := TAlignLayout.Left;
    Result.Width := 74;
    Result.Margins.Rect := TRectF.Create(3, 2, 0, 2);
    Result.Text := Caption;
    Result.Hint := AHint;
    Result.Tag := Code;
    Result.OnClick := TaskDetailAction;
  end;

begin
  Key := Project + '/' + TaskId;
  if FTaskWins.TryGetValue(Key, W) and (W <> nil) then
  begin
    W.Restore;
    FDesktop.ActivateWindow(W);
    LoadTaskDetail(Key);
    Exit;
  end;
  W := TrackWindow(FDesktop.CreateWindow(TaskId + ' -- ' + Project, 520, 460));
  FTaskWins.AddOrSetValue(Key, W);
  V := TTaskView.Create(W);
  V.Project := Project;
  V.TaskId := TaskId;
  W.TagObject := V;

  V.Head := TLabel.Create(W);
  V.Head.Parent := W.Client;
  V.Head.Align := TAlignLayout.Top;
  V.Head.Height := 34;
  V.Head.Margins.Rect := TRectF.Create(8, 4, 8, 0);
  V.Head.WordWrap := True;
  V.Head.Text := 'Loading ' + TaskId + '...';

  Bar := TLayout.Create(W);
  Bar.Parent := W.Client;
  Bar.Align := TAlignLayout.Top;
  Bar.Position.Y := 1000;
  Bar.Height := 30;
  V.BEdit := Btn('Edit', 'Owner, acceptance checks, what it waits on', 1);
  V.BRun := Btn('Run', 'Hand this task to PasClaw; its job shows below', 2);
  V.BAccept := Btn('Accept', 'Accept the submission: the task is done', 3);
  V.BReject := Btn('Reject', 'Send it back to its builder with a reason', 4);
  V.BEdit.Visible := False;
  V.BRun.Visible := False;
  V.BAccept.Visible := False;
  V.BReject.Visible := False;

  V.Jobs := TListBox.Create(W);
  V.Jobs.Parent := W.Client;
  V.Jobs.Align := TAlignLayout.Bottom;
  V.Jobs.Height := 96;
  V.Jobs.Margins.Rect := TRectF.Create(8, 0, 8, 6);
  V.Jobs.OnDblClick := TaskJobDblClick;
  L := TLabel.Create(W);
  L.Parent := W.Client;
  L.Align := TAlignLayout.Bottom;
  L.Height := 20;
  L.Margins.Rect := TRectF.Create(8, 2, 8, 0);
  L.Text := 'Jobs -- double-click one for its log';

  V.Body := TMemo.Create(W);
  V.Body.Parent := W.Client;
  V.Body.Align := TAlignLayout.Client;
  V.Body.Margins.Rect := TRectF.Create(8, 4, 8, 4);
  V.Body.ReadOnly := True;
  V.Body.TextSettings.WordWrap := True;

  MarkLayoutDirty;
  LoadTaskDetail(Key);
end;

procedure TFormMain.LoadTaskDetail(const Key: string);
var
  W: TRetroWindow;
  V: TTaskView;
  Project, TaskId: string;
  Row: TTaskRow;
  Jobs: TJobRows;
  Acts: TActivityRows;
  Ok: Boolean;
begin
  if not (FTaskWins.TryGetValue(Key, W) and (W <> nil) and
          (W.TagObject is TTaskView)) then Exit;
  V := TTaskView(W.TagObject);
  Project := V.Project;
  TaskId := V.TaskId;
  Ok := False;
  Async('Task',
    procedure
    begin
      Ok := FClient.Task(Project, TaskId, Row);
      if not Ok then Exit;
      try
        Jobs := FClient.Jobs(Project, TaskId);
      except
        Jobs := nil;
      end;
      Acts := FClient.TaskActivity(Project, TaskId, 20);
    end,
    procedure
    var
      L: TStringList;
      I: Integer;
      Item: TListBoxItem;
      S: string;
    begin
      { the window may have closed while that was on the wire }
      if not (FTaskWins.TryGetValue(Key, W) and (W <> nil) and
              (W.TagObject = V)) then Exit;
      if not Ok then
      begin
        V.Head.Text := TaskId + ' is not on ' + Project + '''s board any more.';
        V.Body.Text := '';
        Exit;
      end;
      V.Row := Row;
      W.Caption := TaskId + ' -- ' + Row.Title;
      V.Head.Text := TaskLine(Row);
      V.BEdit.Visible := Row.Status <> 'done';
      { already being worked, or waiting on a verdict: running it again
        answers a question nobody asked }
      V.BRun.Visible := (Row.Status <> 'active') and (Row.Status <> 'review');
      V.BAccept.Visible := Row.Status = 'review';
      V.BReject.Visible := Row.Status = 'review';

      L := TStringList.Create;
      try
        L.Add('Owner: ' + IfThenStr(Row.Assignee <> '', Row.Assignee,
              'nobody -- the team''s lead assigns it'));
        if Length(Row.WaitsOn) > 0 then
        begin
          S := '';
          for I := 0 to High(Row.WaitsOn) do
            S := S + IfThenStr(S <> '', ', ', '') + Row.WaitsOn[I];
          L.Add('Waits on: ' + S + IfThenStr(Length(Row.WaitingOn) = 0,
                '  (all done)', ''));
        end;
        if Row.Notes <> '' then
        begin
          L.Add('');
          L.Add('Notes:');
          L.Add(Row.Notes);
        end;
        if Row.Criteria <> '' then
        begin
          L.Add('');
          L.Add('Acceptance checks:');
          L.Add(Row.Criteria);
        end;
        if Row.SubmittedAt <> '' then
        begin
          L.Add('');
          L.Add('Submitted by ' + Row.SubmittedBy + ' ' + Row.SubmittedAt +
                IfThenStr(Row.SubmittedJob <> '', ' (job ' + Row.SubmittedJob + ')', '') +
                IfThenStr(Row.Evidence <> '', ':', ''));
          if Row.Evidence <> '' then L.Add(Row.Evidence);
        end;
        if Row.Verdict <> '' then
        begin
          L.Add('');
          L.Add(IfThenStr(Row.Verdict = 'accept', 'Accepted', 'Rejected') + ' by ' +
                Row.VerdictBy + ' ' + Row.VerdictAt +
                IfThenStr(Row.VerdictNote <> '', ':', ''));
          if Row.VerdictNote <> '' then L.Add(Row.VerdictNote);
        end;
        if Length(Acts) > 0 then
        begin
          L.Add('');
          L.Add('History:');
          for I := 0 to High(Acts) do
            L.Add(Acts[I].At + '  ' + Acts[I].Event + '  ' + Acts[I].By +
                  IfThenStr(Acts[I].Detail <> '', '  ' + Acts[I].Detail, ''));
        end;
        V.Body.Text := L.Text;
      finally
        L.Free;
      end;

      V.Jobs.BeginUpdate;
      try
        V.Jobs.Clear;
        for I := 0 to High(Jobs) do
        begin
          Item := TListBoxItem.Create(V.Jobs);
          Item.Parent := V.Jobs;
          Item.Text := Jobs[I].Id + '  ' + Jobs[I].Status +
                       IfThenStr(Jobs[I].Summary <> '', ' -- ' + Jobs[I].Summary, '');
          Item.TagString := Jobs[I].Id;
        end;
        if Length(Jobs) = 0 then
        begin
          Item := TListBoxItem.Create(V.Jobs);
          Item.Parent := V.Jobs;
          Item.Text := '(no runs yet)';
        end;
      finally
        V.Jobs.EndUpdate;
      end;
    end);
end;

procedure TFormMain.TaskDetailAction(Sender: TObject);
var
  B: TButton;
  V: TTaskView;
  Msg: string;
begin
  B := Sender as TButton;
  if not ((B.Owner is TRetroWindow) and
          (TRetroWindow(B.Owner).TagObject is TTaskView)) then Exit;
  V := TTaskView(TRetroWindow(B.Owner).TagObject);
  case B.Tag of
    1: OpenTaskForm(V.Project, V.TaskId);
    2:
      begin
        { the board's own Run path: anything to add, then a job }
        FTreeProject := V.Project;
        FTreeTask := V.TaskId;
        AskText('Run task', 'Anything to add? Leave it empty to work from the ' +
                'task itself.', '', TreeRunTaskAccepted);
      end;
    3:
      begin
        FVerdictProject := V.Project;
        FVerdictTask := V.TaskId;
        Msg := 'Accept ' + V.TaskId + ' "' + V.Row.Title + '"?';
        if V.Row.Criteria <> '' then
          Msg := Msg + sLineBreak + sLineBreak + 'Checks: ' + V.Row.Criteria;
        if V.Row.Evidence <> '' then
          Msg := Msg + sLineBreak + sLineBreak + 'Evidence: ' + V.Row.Evidence;
        Confirm('Accept ' + V.TaskId, Msg, TaskAcceptConfirmed);
      end;
    4:
      begin
        { the Needs-you window's reject: the reason its builder will read }
        FRejectTask := V.TaskId;
        FRejectProject := V.Project;
        AskText('Reject ' + V.TaskId, 'What is wrong? The builder gets this to act on.',
                '', NeedsRejectAccepted);
      end;
  end;
end;

procedure TFormMain.TaskAcceptConfirmed(Sender: TObject);
begin
  if (FVerdictProject = '') or (FVerdictTask = '') then Exit;
  SendNeedsAnswer('accept', FVerdictTask, FVerdictProject, '');
end;

procedure TFormMain.TaskJobDblClick(Sender: TObject);
var
  LB: TListBox;
  V: TTaskView;
begin
  LB := Sender as TListBox;
  if (LB.Selected = nil) or (LB.Selected.TagString = '') then Exit;
  if not ((LB.Owner is TRetroWindow) and
          (TRetroWindow(LB.Owner).TagObject is TTaskView)) then Exit;
  V := TTaskView(TRetroWindow(LB.Owner).TagObject);
  OpenJobLog(V.Project, V.TaskId, LB.Selected.TagString);
end;

(* New task / edit task: one form. Who owns it, what the verdict checks,
   what it waits on -- a title-only prompt made tasks a team had to be
   told about and could never say who should do them. A lookup that fails
   must not read as "nobody" and "nothing": the task's own values are
   always offered, marked when they could not be checked, and Save sends
   only what changed. *)
procedure TFormMain.OpenTaskForm(const Project, TaskId: string);
var
  Key: string;
  W: TRetroWindow;
  Agents: TAgentRows;
  Tasks: TTaskRows;
  Before: TTaskRow;
  BoardOk, Ok: Boolean;
begin
  Key := 'form:' + Project + '/' + TaskId;
  if FTaskWins.TryGetValue(Key, W) and (W <> nil) then
  begin
    W.Restore;
    FDesktop.ActivateWindow(W);
    Exit;
  end;
  BoardOk := False;
  Ok := TaskId = '';
  Before := Default(TTaskRow);
  Async('Task',
    procedure
    begin
      Agents := FClient.Agents;
      try
        Tasks := FClient.Tasks(Project);
        BoardOk := True;
      except
        Tasks := nil;
      end;
      if TaskId <> '' then Ok := FClient.Task(Project, TaskId, Before);
    end,
    procedure
    begin
      if (TaskId <> '') and not Ok then
      begin
        Inform('Edit task', TaskId + ' is not on ' + Project + '''s board any more.');
        Exit;
      end;
      if FTaskWins.ContainsKey(Key) then Exit;   { opened twice meanwhile }
      BuildTaskForm(Project, TaskId, Before, Agents, Tasks, BoardOk);
    end);
end;

procedure TFormMain.BuildTaskForm(const Project, TaskId: string;
  const Before: TTaskRow; const Agents: TAgentRows; const Tasks: TTaskRows;
  BoardOk: Boolean);
var
  W: TRetroWindow;
  F: TTaskFormView;
  Y: Single;
  I, N: Integer;
  Item: TListBoxItem;
  Row: TLayout;
  Had: TStringList;

  procedure Lbl(const Text: string);
  var
    L: TLabel;
  begin
    L := TLabel.Create(W);
    L.Parent := W.Client;
    L.Align := TAlignLayout.Top;
    L.Position.Y := Y;
    Y := Y + 1000;
    L.Height := 20;
    L.Margins.Rect := TRectF.Create(8, 4, 8, 0);
    L.Text := Text;
  end;

  procedure Place(C: TControl; H: Single);
  begin
    C.Parent := W.Client;
    C.Align := TAlignLayout.Top;
    C.Position.Y := Y;
    Y := Y + 1000;
    C.Height := H;
    C.Margins.Rect := TRectF.Create(8, 2, 8, 0);
  end;

begin
  if TaskId = '' then
    W := TrackWindow(FDesktop.CreateWindow('New task -- ' + Project, 440, 500))
  else
    W := TrackWindow(FDesktop.CreateWindow('Edit ' + TaskId, 440, 500));
  FTaskWins.AddOrSetValue('form:' + Project + '/' + TaskId, W);
  F := TTaskFormView.Create(W);
  F.Project := Project;
  F.TaskId := TaskId;
  F.Before := Before;
  W.TagObject := F;
  Y := 0;

  Lbl('Title');
  F.TitleEdit := TEdit.Create(W);
  Place(F.TitleEdit, 24);
  F.TitleEdit.Text := Before.Title;

  Lbl('Notes -- the brief: what it is, constraints, where it goes');
  F.Notes := TMemo.Create(W);
  Place(F.Notes, 56);
  F.Notes.TextSettings.WordWrap := True;
  F.Notes.Text := Before.Notes;

  Lbl('Owner');
  F.Owner := TComboBox.Create(W);
  Place(F.Owner, 24);
  SetLength(F.OwnerIds, 1);
  F.OwnerIds[0] := '';
  F.Owner.Items.Add('(nobody -- the team''s lead assigns it)');
  for I := 0 to High(Agents) do
  begin
    F.Owner.Items.Add(Agents[I].Name + IfThenStr((Agents[I].Title <> '') and
      (Agents[I].Title <> Agents[I].Name), ' -- ' + Agents[I].Title, ''));
    SetLength(F.OwnerIds, Length(F.OwnerIds) + 1);
    F.OwnerIds[High(F.OwnerIds)] := Agents[I].Name;
  end;
  F.Owner.ItemIndex := 0;
  if Before.Assignee <> '' then
  begin
    N := -1;
    for I := 0 to High(F.OwnerIds) do
      if F.OwnerIds[I] = Before.Assignee then N := I;
    if N < 0 then
    begin
      { kept, and said why it is not in the list }
      F.Owner.Items.Add(Before.Assignee + '  (not on the roster)');
      SetLength(F.OwnerIds, Length(F.OwnerIds) + 1);
      F.OwnerIds[High(F.OwnerIds)] := Before.Assignee;
      N := High(F.OwnerIds);
    end;
    F.Owner.ItemIndex := N;
  end;

  Lbl('Acceptance checks -- one per line; the verdict is given against these');
  F.Checks := TMemo.Create(W);
  Place(F.Checks, 56);
  F.Checks.TextSettings.WordWrap := True;
  F.Checks.Text := Before.Criteria;

  Lbl('Waits on -- it is offered to nobody until these are done');
  F.Waits := TListBox.Create(W);
  Place(F.Waits, 96);
  F.Waits.ShowCheckboxes := True;
  Had := TStringList.Create;
  try
    for I := 0 to High(Before.WaitsOn) do Had.Add(Before.WaitsOn[I]);
    for I := 0 to High(Tasks) do
    begin
      if Tasks[I].Id = TaskId then Continue;
      Item := TListBoxItem.Create(F.Waits);
      Item.Parent := F.Waits;
      Item.Text := Tasks[I].Id + '  ' + Tasks[I].Title +
                   IfThenStr(Tasks[I].Status = 'done', '  (done)', '');
      Item.IsChecked := Had.IndexOf(Tasks[I].Id) >= 0;
      SetLength(F.WaitIds, Length(F.WaitIds) + 1);
      F.WaitIds[High(F.WaitIds)] := Tasks[I].Id;
      N := Had.IndexOf(Tasks[I].Id);
      if N >= 0 then Had.Delete(N);
    end;
    { what it waits on that the board did not show: kept, and said }
    for I := 0 to Had.Count - 1 do
    begin
      Item := TListBoxItem.Create(F.Waits);
      Item.Parent := F.Waits;
      Item.Text := Had[I] + IfThenStr(BoardOk, '  (not on the board)',
                                       '  (board not loaded)');
      Item.IsChecked := True;
      SetLength(F.WaitIds, Length(F.WaitIds) + 1);
      F.WaitIds[High(F.WaitIds)] := Had[I];
    end;
  finally
    Had.Free;
  end;

  Row := TLayout.Create(W);
  Place(Row, 32);
  F.Save := TButton.Create(W);
  F.Save.Parent := Row;
  F.Save.Align := TAlignLayout.Right;
  F.Save.Width := 90;
  F.Save.Margins.Rect := TRectF.Create(4, 4, 0, 2);
  F.Save.Text := IfThenStr(TaskId = '', 'Create', 'Save');
  F.Save.Default := True;
  F.Save.OnClick := TaskFormSave;
  F.Status := TLabel.Create(W);
  F.Status.Parent := Row;
  F.Status.Align := TAlignLayout.Client;
  F.Status.WordWrap := True;
  F.Status.Text := '';
  if not BoardOk then
    F.Status.Text := 'Could not load the board -- what the task has is kept.';
  F.TitleEdit.SetFocus;
  MarkLayoutDirty;
end;

procedure TFormMain.TaskFormSave(Sender: TObject);
var
  W: TRetroWindow;
  F: TTaskFormView;
  Edit: TTaskEdit;
  Waits: TClientStrings;
  Owner, Project, TaskId, Id, Err: string;
  I: Integer;
begin
  if not (((Sender as TComponent).Owner is TRetroWindow) and
          (TRetroWindow(TComponent(Sender).Owner).TagObject is TTaskFormView)) then Exit;
  W := TRetroWindow(TComponent(Sender).Owner);
  F := TTaskFormView(W.TagObject);
  if Trim(F.TitleEdit.Text) = '' then
  begin
    F.Status.Text := 'Give it a title.';
    Exit;
  end;
  SetLength(Waits, 0);
  for I := 0 to F.Waits.Count - 1 do
    if F.Waits.ListItems[I].IsChecked and (I <= High(F.WaitIds)) then
    begin
      SetLength(Waits, Length(Waits) + 1);
      Waits[High(Waits)] := F.WaitIds[I];
    end;
  Owner := '';
  if (F.Owner.ItemIndex > 0) and (F.Owner.ItemIndex <= High(F.OwnerIds)) then
    Owner := F.OwnerIds[F.Owner.ItemIndex];
  Edit := TaskEditFrom(F.Before, F.TaskId = '', F.TitleEdit.Text, F.Notes.Text,
                       Owner, F.Checks.Text, Waits);
  if (F.TaskId <> '') and TaskEditIsEmpty(Edit) then
  begin
    W.Close;                        { nothing changed: nothing to send }
    Exit;
  end;
  Project := F.Project;
  TaskId := F.TaskId;
  F.Save.Enabled := False;
  F.Status.Text := 'Saving...';
  Id := '';
  Err := '';
  Async('Task',
    procedure
    begin
      Id := FClient.SaveTask(Project, TaskId, Edit, Err);
    end,
    procedure
    begin
      { the form may have closed meanwhile; the save went either way }
      if Id = '' then
      begin
        if FTaskWins.TryGetValue('form:' + Project + '/' + TaskId, W) and
           (W <> nil) and (W.TagObject = F) then
        begin
          F.Status.Text := Err;
          F.Save.Enabled := True;
        end
        else
          Say('Could not save the task: ' + Err);
        Exit;
      end;
      if FTaskWins.TryGetValue('form:' + Project + '/' + TaskId, W) and (W <> nil) then
        W.Close;
      Say(IfThenStr(TaskId = '', 'Added ' + Id + ' to ' + Project, 'Saved ' + Id));
      RefreshProjects;
    end);
end;

(* The suite -- Notes, Calendar, Mail and the rest -- as ordinary projects,
   from the Menu. It always existed, but only behind `pasclaw project seed`.
   Says what it skipped as well as what it added: the seeder never
   overwrites, so a project of the same name quietly keeps the suite's app
   out, and nothing used to say so. *)
procedure TFormMain.InstallSuiteClick(Sender: TObject);
var
  Created: Integer;
  Skipped: TClientStrings;
  Note, Err: string;
  Ok: Boolean;
begin
  Ok := False;
  Async('Suite',
    procedure
    begin
      Ok := FClient.InstallSuite(Created, Skipped, Note, Err);
    end,
    procedure
    var
      Msg, List: string;
      I: Integer;
    begin
      if not Ok then
      begin
        Inform('App Suite', 'Could not install it: ' + Err);
        Exit;
      end;
      Msg := Format('%d app(s) added. They are ordinary projects -- open one ' +
                    'and ask PasClaw to change it.', [Created]);
      if Length(Skipped) > 0 then
      begin
        List := '';
        for I := 0 to High(Skipped) do
          List := List + IfThenStr(List <> '', ', ', '') + Skipped[I];
        Msg := Msg + sLineBreak + sLineBreak + 'Skipped (a project already owns ' +
               'the name): ' + List + '. Rename or remove those projects and ' +
               'install again if you want the suite''s versions.';
      end;
      if Note <> '' then Msg := Msg + sLineBreak + sLineBreak + Note;
      Inform('App Suite', Msg);
      RefreshProjects;
    end);
end;

{ -------------------------------------- the console, links -- }

(* The Agent Console: the gateway's own web UI -- the full agent chat and
   every configuration page -- in a window, as the web desktop shows it.
   Reached before only by leaving the desktop for a browser. A token-gated
   gateway asks for its token there, once, as it does in any browser. *)
procedure TFormMain.OpenConsole;
var
  Host: TLayout;
  Browser: TWebBrowser;
  Snap: TImage;
begin
  SetClientContext('Console');
  if FConsoleWin <> nil then
  begin
    FConsoleWin.Restore;
    FDesktop.ActivateWindow(FConsoleWin);
    Exit;
  end;
  FConsoleWin := TrackWindow(FDesktop.CreateWindow('Agent Console', 920, 640));
  FConsoleWin.OnActiveChanged := BrowserActiveChanged;
  Host := TLayout.Create(FConsoleWin);
  Host.Parent := FConsoleWin.Client;
  Host.Align := TAlignLayout.Client;
  { the same picture-of-itself an app window shows while inactive }
  Snap := TImage.Create(FConsoleWin);
  Snap.Parent := Host;
  Snap.Align := TAlignLayout.Client;
  Snap.WrapMode := TImageWrapMode.Stretch;
  Snap.Visible := False;
  Browser := TWebBrowser.Create(FConsoleWin);
{$IFDEF MSWINDOWS}
  { before Parent: the engine is chosen when the handle is made }
  Browser.WindowsEngine := TWindowsEngine.EdgeIfAvailable;
{$ENDIF}
  Browser.Parent := Host;
  Browser.Align := TAlignLayout.Client;
  Browser.URL := FClient.BaseURL + '/';
  TrackBrowser(Browser, Snap);
  MarkLayoutDirty;
end;

(* Setup: the web UI's own wizard -- provider and key, model, profile, MCP
   servers, memory, safety -- in a window, as the web desktop shows it:
   /?setup=fmx-desktop is the page alone, and what it records as done is
   by this client. One setup to keep, not a second one here. Closing it in
   the page, or Start chatting, is a navigation to ...&closed=close|chat
   (a web view has no page around it to tell), which closes the window
   here; Start chatting opens Chat. *)
procedure TFormMain.OpenVoiceSetup;
begin
  { a Setup window already open stays on what it shows }
  FSetupVoiceOnly := FSetupWin = nil;
  OpenSetup;
  FSetupVoiceOnly := False;
end;

procedure TFormMain.OpenSetup;
var
  Host: TLayout;
  Browser: TWebBrowser;
  Snap: TImage;
begin
  SetClientContext('Setup');
  if FSetupWin <> nil then
  begin
    FSetupWin.Restore;
    FDesktop.ActivateWindow(FSetupWin);
    Exit;
  end;
  FSetupWin := TrackWindow(FDesktop.CreateWindow('Set up PasClaw', 660, 680));
  FSetupWin.OnActiveChanged := BrowserActiveChanged;
  Host := TLayout.Create(FSetupWin);
  Host.Parent := FSetupWin.Client;
  Host.Align := TAlignLayout.Client;
  Snap := TImage.Create(FSetupWin);
  Snap.Parent := Host;
  Snap.Align := TAlignLayout.Client;
  Snap.WrapMode := TImageWrapMode.Stretch;
  Snap.Visible := False;
  Browser := TWebBrowser.Create(FSetupWin);
{$IFDEF MSWINDOWS}
  Browser.WindowsEngine := TWindowsEngine.EdgeIfAvailable;
{$ENDIF}
  Browser.Parent := Host;
  Browser.Align := TAlignLayout.Client;
  Browser.OnDidFinishLoad := SetupBrowserLoaded;
  if FSetupVoiceOnly then
    Browser.URL := FClient.BaseURL + '/?setup=fmx-desktop&step=voice'
  else
    Browser.URL := FClient.BaseURL + '/?setup=fmx-desktop';
  FSetupVoiceOnly := False;
  TrackBrowser(Browser, Snap);
  MarkLayoutDirty;
end;

procedure TFormMain.SetupBrowserLoaded(ASender: TObject);
var
  Url: string;
  Chat: Boolean;
begin
  if not (ASender is TWebBrowser) then Exit;
  Url := TWebBrowser(ASender).URL;
  if Pos('closed=', Url) = 0 then Exit;
  Chat := Pos('closed=chat', Url) > 0;
  { off the browser's own event: the window and its browser go with it }
  TThread.ForceQueue(nil,
    procedure
    begin
      if FSetupWin <> nil then FSetupWin.Close;
      if Chat then OpenPlainChat;
    end);
end;

(* On start: setup opens by itself only on a gateway with no provider it
   can use where setup was never done -- by this client, the web UI, the
   web desktop, Studio or `pasclaw onboard` (GET /v1/onboarding). *)
{ ---- where PasClaw is ---- }

{ <home> as the pasclaw on this machine has it: $PASCLAW_HOME, else
  ~/.pasclaw. }
function PasClawHomeDir: string;
begin
  Result := GetEnvironmentVariable('PASCLAW_HOME');
  if Result = '' then Result := JoinPath(HomeDir, '.pasclaw');
end;

{ http://host:port from <home>/run/gateway.json, the file `pasclaw gateway`
  and `pasclaw serve` write with the port they actually bound; '' when there
  is none. A wildcard bind is reached on loopback. A stale file (the gateway
  was killed) is not weeded out here: its address simply does not answer,
  and the next one is tried. }
function RunFileGateway: string;
var
  Path, Bind: string;
  Obj: TJsonObject;
  Port: Integer;
begin
  Result := '';
  Path := JoinPath(JoinPath(PasClawHomeDir, 'run'), 'gateway.json');
  if not FileExists(Path) then Exit;
  try
    Obj := TJsonObject.Parse(TFile.ReadAllText(Path, TEncoding.UTF8));
  except
    Exit;   { being rewritten or removed as we read it }
  end;
  if Obj = nil then Exit;
  try
    Port := Integer(Obj.GetInt('port', 0));
    Bind := Trim(Obj.GetStr('bind', ''));
  finally
    Obj.Free;
  end;
  if Port <= 0 then Exit;
  if (Bind = '') or (Bind = '0.0.0.0') or (Bind = '::') or (Bind = '[::]') then
    Bind := '127.0.0.1';
  if (Pos(':', Bind) > 0) and (Bind[1] <> '[') then Bind := '[' + Bind + ']';
  Result := Format('http://%s:%d', [Bind, Port]);
end;

(* gateway.token from this machine's config.json, for a gateway found on this
   machine; a "${NAME}" marker is the environment variable NAME. '' when there
   is none. *)
function LocalGatewayToken: string;
var
  Path: string;
  Obj, Gw: TJsonObject;
begin
  Result := '';
  Path := JoinPath(PasClawHomeDir, 'config.json');
  if not FileExists(Path) then Exit;
  try
    Obj := TJsonObject.Parse(TFile.ReadAllText(Path, TEncoding.UTF8));
  except
    Exit;
  end;
  if Obj = nil then Exit;
  try
    Gw := Obj.ChildObject('gateway');
    if Gw <> nil then
    try
      Result := Trim(Gw.GetStr('token', ''));
    finally
      Gw.Free;
    end;
  finally
    Obj.Free;
  end;
  if (Length(Result) > 3) and (Copy(Result, 1, 2) = '${') and (Result[Length(Result)] = '}') then
    Result := GetEnvironmentVariable(Copy(Result, 3, Length(Result) - 3));
end;

{ "localhost:8090", "127.0.0.1:8090/" -> http://...:8090 }
function CleanGatewayUrl(const S: string): string;
begin
  Result := Trim(S);
  if Result = '' then Exit;
  if (Pos('://', Result) = 0) then Result := 'http://' + Result;
  while (Result <> '') and (Result[Length(Result)] = '/') do
    SetLength(Result, Length(Result) - 1);
end;

(* The host part of a URL, lower case: what sits between "://" and the
   path, after any user@ and without the port. "[::1]" keeps its brackets. *)
function UrlHost(const Url: string): string;
var
  P, I: Integer;
begin
  Result := LowerCase(Url);
  P := Pos('://', Result);
  if P > 0 then Result := Copy(Result, P + 3, MaxInt);
  for I := 1 to Length(Result) do
    if CharInSet(Result[I], ['/', '?', '#', '\']) then
    begin
      Result := Copy(Result, 1, I - 1);
      Break;
    end;
  P := LastDelimiter('@', Result);
  if P > 0 then Result := Copy(Result, P + 1, MaxInt);
  if (Result <> '') and (Result[1] = '[') then
  begin
    P := Pos(']', Result);
    if P > 0 then Result := Copy(Result, 1, P);
  end
  else
  begin
    P := Pos(':', Result);
    if P > 0 then Result := Copy(Result, 1, P - 1);
  end;
end;

(* A gateway on this machine: the host IS loopback -- localhost, [::1], or
   an IPv4 address in 127/8 -- not merely a name that starts like one
   ("localhost.example.com", "127.example.com" are other machines). Only
   such a gateway is offered this machine's gateway.token. *)
function IsLocalUrl(const Url: string): Boolean;
var
  H: string;
  Parts: TArray<string>;
  I, N: Integer;
begin
  H := UrlHost(Url);
  if (H = 'localhost') or (H = '[::1]') then Exit(True);
  Parts := H.Split(['.']);
  Result := (Length(Parts) = 4) and (Parts[0] = '127');
  if Result then
    for I := 0 to 3 do
      if not TryStrToInt(Parts[I], N) or (N < 0) or (N > 255) or
         (Parts[I] <> IntToStr(N)) then
        Exit(False);
end;

procedure TFormMain.ResolveGateway;
(* Which address to try, in order:
     PASCLAW_GATEWAY      set by hand for this run: that one only
     the saved address    what the Connect window last saved (desktop.ini)
     the run file         a gateway this machine is running now, on
                          whatever port it bound
     127.0.0.1:8088       the default
   StartSession takes the first that answers. The token: PASCLAW_TOKEN, else
   the saved one, else -- for a gateway on this machine -- the one in this
   machine's config.json. *)
var
  Env, Run: string;
  L: TList<string>;

  procedure Add(const U: string);
  var
    C: string;
  begin
    C := CleanGatewayUrl(U);
    if (C <> '') and (L.IndexOf(C) < 0) then L.Add(C);
  end;

begin
  L := TList<string>.Create;
  try
    Env := GetEnvironmentVariable('PASCLAW_GATEWAY');
    if Env <> '' then
      Add(Env)
    else
    begin
      Add(FSavedGatewayURL);
      Run := RunFileGateway;
      Add(Run);
      Add(DefaultGateway);
    end;
    FGatewayCandidates := L.ToArray;
  finally
    L.Free;
  end;
  FClient.BaseURL := FGatewayCandidates[0];
  FClient.Token := GetEnvironmentVariable('PASCLAW_TOKEN');
  if FClient.Token = '' then FClient.Token := FSavedGatewayToken;
end;

procedure TFormMain.SaveGatewayPrefs(const Url, Token: string);
var
  Ini: TIniFile;
begin
  FSavedGatewayURL := Url;
  FSavedGatewayToken := Token;
  try
    TDirectory.CreateDirectory(ExtractFilePath(PrefsPath));
    Ini := TIniFile.Create(PrefsPath);
    try
      Ini.WriteString('gateway', 'url', Url);
      Ini.WriteString('gateway', 'token', Token);
      Ini.UpdateFile;
    finally
      Ini.Free;
    end;
  except
    { not saved: it still works for this run }
  end;
end;

procedure TFormMain.StartSession;
var
  Ver, State, Tried: string;
  Rows: TProjectRows;
  Detail: TBoardDetails;
  NeedToken: Boolean;
  Cands: TArray<string>;
  EnvToken, SavedUrl, SavedToken: string;
begin
  (* Startup, in ONE trip and off the UI thread.

     This used to be four blocking calls in a row before the form was ever
     shown, so a gateway that was slow -- or on another machine, or not
     running -- meant an application that appeared to hang at launch with no
     window to say why. Now the shell comes up immediately and fills in.

     One Async rather than four, because the order matters: the layout can
     only be restored once the board it names is loaded.

     The addresses ResolveGateway lined up are tried in turn, so a saved
     address that went stale falls through to the gateway this machine is
     running now. None answering, or one answering without letting us in,
     opens the Connect window instead of leaving a dead desktop. *)
  Ver := '';
  State := '';
  NeedToken := False;
  Cands := Copy(FGatewayCandidates);
  Tried := String.Join(', ', Cands);
  EnvToken := GetEnvironmentVariable('PASCLAW_TOKEN');
  SavedUrl := CleanGatewayUrl(FSavedGatewayURL);
  SavedToken := FSavedGatewayToken;
  Async('Startup',
    procedure
    var
      C: string;
      Answered: Boolean;
    begin
      Answered := False;
      { Probe with no token: /v1/health needs none, and a candidate the
        saved address fell through to must not be sent credentials meant
        for another gateway. The token for the one that answers is chosen
        below. }
      FClient.Token := '';
      for C in Cands do
      begin
        FClient.BaseURL := C;
        if FClient.Ping(Ver) then
        begin
          Answered := True;
          Break;
        end;
      end;
      if not Answered then
      begin
        Ver := '';
        FClient.BaseURL := Cands[0];
        { what the Connect window offers to try again with }
        if EnvToken <> '' then FClient.Token := EnvToken
        else if SameText(Cands[0], SavedUrl) then FClient.Token := SavedToken;
        Exit;
      end;
      { The token for the address that answered: PASCLAW_TOKEN; else the
        saved one, when this is the saved address (a stale saved address
        falls through to another gateway, which its token is not for); else,
        for a gateway on this machine, the one in this machine's config,
        which is what `pasclaw agent --attach` uses too. }
      if EnvToken <> '' then
        FClient.Token := EnvToken
      else
      begin
        if SameText(FClient.BaseURL, SavedUrl) then
          FClient.Token := SavedToken
        else
          FClient.Token := '';
        if (FClient.Token = '') and IsLocalUrl(FClient.BaseURL) then
          FClient.Token := LocalGatewayToken;
      end;
      try
        FWorkspaces := FClient.Workspaces;
      except
        on E: EPasClawClient do
          if (E.Status = 401) or (E.Status = 403) then
          begin
            NeedToken := True;
            Exit;
          end
          else
            raise;
      end;
      Rows := FClient.Projects(FShowArchived, FArchivedCount);
      { no Projects window yet: the tree reads tasks when it opens }
      Detail := ReadBoardDetail(Rows, False);
      State := FClient.DesktopState;
      if not FClient.Desktops(FDeskCur, FDeskCount) then FDeskCount := 0;
    end,
    procedure
    begin
      if NeedToken then
      begin
        Say('PasClaw at ' + FClient.BaseURL + ' wants a token.');
        OpenConnect('PasClaw answered at ' + FClient.BaseURL +
          ', but it needs its access token (gateway.token in its config.json).');
        Exit;
      end;
      if Ver = '' then
      begin
        Say('No PasClaw at ' + Tried + '. Start one with: pasclaw gateway');
        OpenConnect('No PasClaw answered at ' + Tried + '. Start it with ' +
          '"pasclaw gateway", or say where it runs.');
        Exit;
      end;
      FSessionStarted := True;
      Say('Connected to PasClaw ' + Ver + ' at ' + FClient.BaseURL);
      ApplyWorkspaces;
      TakeBoard(Rows, Detail, False);
      ApplyProjects;
      PaintPager;
      StartEventWatch;
      { this computer, if its switch was left on }
      ApplyComputer;
      { Events say when the queue changes; the timer is the backstop for
        one missed while the feed reconnected. }
      LoadNeedsYou;
      FNeedsTimer := TTimer.Create(Self);
      FNeedsTimer.Interval := 30000;
      FNeedsTimer.OnTimer := NeedsTimerTick;
      FNeedsTimer.Enabled := True;
      { The layout this workspace was left in, from whichever client left it. }
      RestoreDesktopStateFrom(State);
      (* A first run has no saved layout and would otherwise open to bare
         wallpaper with no way in that is not the Menu. Give it the project
         window; anyone who closes it has said what they want and gets an
         empty desktop from then on.

         Asked as "did the restore open anything", not "are there no
         windows": an app window the layout names is still being fetched
         at this point and is not a window yet, and a link's window may
         already be one. *)
      if not FRestoredAnything then
        OpenTree;
      { a link or --open names a project: open it now that the workspace,
        the projects and the saved layout are in }
      if FOpenOnStart <> '' then
      begin
        OpenFromLink(FOpenOnStart);
        FOpenOnStart := '';
      end;
      { last, over the restored layout: setup on a gateway that has none }
      MaybeOpenSetup;
    end);
end;

procedure TFormMain.OpenConnect(const Why: string);
var
  W: TRetroWindow;
  L: TLabel;
  Row: TLayout;
  B: TButton;
begin
  if WindowAlive(FConnectWin) then
  begin
    FConnectWin.BringToFront;
    if Why <> '' then FConnectNote.Text := Why;
    Exit;
  end;
  W := TrackWindow(FDesktop.CreateWindow('Connect to PasClaw', 440, 250));
  W.ShowMax := False;
  W.ShowMin := False;
  W.Sizeable := False;
  FConnectWin := W;

  Row := TLayout.Create(W);
  Row.Parent := W.Client;
  Row.Align := TAlignLayout.Bottom;
  Row.Height := 34;

  B := TButton.Create(W);
  B.Parent := Row;
  B.Align := TAlignLayout.Right;
  B.Width := 80;
  B.Margins.Rect := TRectF.Create(4, 4, 8, 4);
  B.Text := 'Cancel';
  B.OnClick := ConnectCancel;

  B := TButton.Create(W);
  B.Parent := Row;
  B.Align := TAlignLayout.Right;
  B.Width := 80;
  B.Margins.Rect := TRectF.Create(4, 4, 0, 4);
  B.Text := 'Connect';
  B.Default := True;
  B.OnClick := ConnectGo;

  FConnectNote := TLabel.Create(W);
  FConnectNote.Parent := W.Client;
  { Top-aligned controls stack by Position.Y, not by creation order }
  FConnectNote.Position.Y := 0;
  FConnectNote.Align := TAlignLayout.Top;
  FConnectNote.Height := 48;
  FConnectNote.Margins.Rect := TRectF.Create(10, 8, 10, 0);
  FConnectNote.WordWrap := True;
  if Why <> '' then
    FConnectNote.Text := Why
  else
    FConnectNote.Text := 'Connected to ' + FClient.BaseURL + '. Another address ' +
      'is saved and used from the next start.';

  L := TLabel.Create(W);
  L.Parent := W.Client;
  L.Position.Y := 1000;
  L.Align := TAlignLayout.Top;
  L.Height := 18;
  L.Margins.Rect := TRectF.Create(10, 6, 10, 0);
  L.Text := 'Address (for example http://127.0.0.1:8088)';

  FConnectUrlEdit := TEdit.Create(W);
  FConnectUrlEdit.Parent := W.Client;
  FConnectUrlEdit.Position.Y := 2000;
  FConnectUrlEdit.Align := TAlignLayout.Top;
  FConnectUrlEdit.Margins.Rect := TRectF.Create(10, 2, 10, 0);
  FConnectUrlEdit.Text := FClient.BaseURL;

  L := TLabel.Create(W);
  L.Parent := W.Client;
  L.Position.Y := 3000;
  L.Align := TAlignLayout.Top;
  L.Height := 18;
  L.Margins.Rect := TRectF.Create(10, 6, 10, 0);
  L.Text := 'Token (empty when the gateway has none)';

  FConnectTokenEdit := TEdit.Create(W);
  FConnectTokenEdit.Parent := W.Client;
  FConnectTokenEdit.Position.Y := 4000;
  FConnectTokenEdit.Align := TAlignLayout.Top;
  FConnectTokenEdit.Margins.Rect := TRectF.Create(10, 2, 10, 0);
  FConnectTokenEdit.Password := True;
  FConnectTokenEdit.Text := FClient.Token;
end;

procedure TFormMain.ConnectCancel(Sender: TObject);
begin
  if WindowAlive(FConnectWin) then FConnectWin.Close;
  FConnectWin := nil;
end;

procedure TFormMain.ConnectGo(Sender: TObject);
var
  Url, Tok, Err, Ver: string;
  Ok: Boolean;
begin
  if FConnectBusy or not WindowAlive(FConnectWin) then Exit;
  Url := CleanGatewayUrl(FConnectUrlEdit.Text);
  Tok := Trim(FConnectTokenEdit.Text);
  if Url = '' then
  begin
    FConnectNote.Text := 'Type the address PasClaw runs at.';
    Exit;
  end;
  FConnectBusy := True;
  FConnectNote.Text := 'Connecting to ' + Url + '...';
  Ok := False;
  Err := '';
  Ver := '';
  { Tried on a client of its own: the desktop's may be in use. Ping says
    something answered; Workspaces says the token lets us in. }
  Async('Connect',
    procedure
    var
      C: TPasClawClient;
    begin
      C := TPasClawClient.Create(Url);
      try
        C.Token := Tok;
        if not C.Ping(Ver) then
        begin
          Err := 'nothing answered there';
          Exit;
        end;
        try
          C.Workspaces;
          Ok := True;
        except
          on E: EPasClawClient do
            if (E.Status = 401) or (E.Status = 403) then
              Err := 'PasClaw answered, but did not accept the token'
            else
              Err := E.Message;
          on E: Exception do
            Err := E.Message;
        end;
      finally
        C.Free;
      end;
    end,
    procedure
    begin
      FConnectBusy := False;
      if not WindowAlive(FConnectWin) then Exit;
      if not Ok then
      begin
        FConnectNote.Text := 'Could not connect to ' + Url + ': ' + Err + '.';
        Exit;
      end;
      SaveGatewayPrefs(Url, Tok);
      FConnectWin.Close;
      FConnectWin := nil;
      if FSessionStarted then
      begin
        { Windows, boards and chats belong to the gateway this session opened
          with; moving them under another one is a fresh start. }
        Inform('Connect to PasClaw', 'Saved. PasClaw Desktop connects to ' + Url +
          ' (PasClaw ' + Ver + ') the next time it starts.');
        Exit;
      end;
      FGatewayCandidates := [Url];
      FClient.BaseURL := Url;
      FClient.Token := Tok;
      StartSession;
    end);
end;

procedure TFormMain.MaybeOpenSetup;
var
  Known, Done, Usable: Boolean;
begin
  Known := False;
  Done := False;
  Usable := True;
  Async('Setup',
    procedure
    begin
      Known := FClient.Onboarding(Done, Usable);
    end,
    procedure
    begin
      if Known and (not Done) and (not Usable) then
        OpenSetup;
    end);
end;

(* A project named by a link or --open -- the web desktop's
   /desktop?open=<project>. The gateway answers for its active workspace,
   so a project missing here is said to be missing from THIS workspace,
   never skipped in silence; the same for a project with no app yet. *)
procedure TFormMain.OpenFromLink(const Project: string);
var
  Row: TProjectRow;
  App: TAppRow;
  Found, HasApp: Boolean;
begin
  if Trim(Project) = '' then Exit;
  Found := False;
  HasApp := False;
  Async('Open link',
    procedure
    begin
      Found := FClient.Project(Project, Row);
      HasApp := Found and FClient.App(Project, App) and App.Exists;
    end,
    procedure
    var
      I: Integer;
      Ws, Msg: string;
    begin
      if not Found then
      begin
        Ws := '';
        for I := 0 to High(FWorkspaces) do
          if FWorkspaces[I].Active then
            Ws := IfThenStr(FWorkspaces[I].Label_ <> '', FWorkspaces[I].Label_,
                            FWorkspaces[I].Name);
        Msg := 'There is no project "' + Project + '" in this workspace' +
               IfThenStr(Ws <> '', ' (' + Ws + ')', '') + '.';
        if Length(FWorkspaces) > 1 then
          Msg := Msg + sLineBreak + sLineBreak + 'If it is in another workspace, ' +
                 'switch to that one (Menu -> Switch Workspace...) and open it there.';
        Inform('Open App', Msg);
        Exit;
      end;
      if not HasApp then
      begin
        FLinkProject := Project;
        Confirm('Open App', '"' + IfThenStr(Row.Title <> '', Row.Title, Project) +
          '" has no app yet. Its conversation is where it gets built. ' +
          'Open its conversation?', OpenLinkChatConfirmed);
        Exit;
      end;
      { the desktop's own path, as a double-click on the icon takes }
      OpenApp(Project);
    end);
end;

procedure TFormMain.OpenLinkChatConfirmed(Sender: TObject);
begin
  if FLinkProject <> '' then OpenChat(FLinkProject);
end;

{ ------------------------------------------------- agents and teams -- }

(* Standing agents -- the web desktop's Agents window.

   A standing agent is a name, a role and a conversation that outlives the
   process. The roster says what each is doing in the server's own words
   ("working", or what its last run left behind), so a FAILED row is never
   rounded to "idle". Talking to one is sending it a message: it answers on
   its own turn. *)

procedure TFormMain.AgentsSay(const Text_: string);
begin
  if FAgentsStatus <> nil then FAgentsStatus.Text := Text_;
end;

procedure TFormMain.OpenAgents;
var
  Bar: TLayout;

  function Btn(const Caption: string; X: Single; Click: TNotifyEvent): TButton;
  begin
    Result := TButton.Create(FAgentsWin);
    Result.Position.X := X;
    Result.Align := TAlignLayout.Left;
    Result.Width := Max(70, 24 + Length(Caption) * 7);
    Result.Margins.Rect := TRectF.Create(0, 2, 4, 2);
    Result.Text := Caption;
    Result.OnClick := Click;
    Result.Parent := Bar;
  end;

begin
  SetClientContext('Agents');
  if FAgentsWin <> nil then
  begin
    FAgentsWin.Restore;
    FDesktop.ActivateWindow(FAgentsWin);
    LoadAgents;
    Exit;
  end;
  FAgentsWin := TrackWindow(FDesktop.CreateWindow('Agents', 600, 400));
  MarkLayoutDirty;

  Bar := TLayout.Create(FAgentsWin);
  Bar.Position.Y := 0;
  Bar.Align := TAlignLayout.Top;
  Bar.Height := 30;
  Bar.Margins.Rect := TRectF.Create(4, 2, 4, 0);
  Bar.Parent := FAgentsWin.Client;
  Btn('New agent...', 1000, AgentNewClick);
  Btn('Message...', 2000, AgentMessageClick);
  Btn('Wake', 3000, AgentWakeClick);
  Btn('Retire', 4000, AgentRetireClick);
  { The brake: no new turns start, and whoever is working stops at its
    next safe point -- between tool calls, never in the middle of one. }
  FAgentsPauseBtn := Btn('Pause all', 5000, AgentPauseClick);
  Btn('Supervise', 6000, AgentSuperviseClick);

  FAgentsStatus := TLabel.Create(FAgentsWin);
  FAgentsStatus.Position.Y := 1000;
  FAgentsStatus.Align := TAlignLayout.Top;
  FAgentsStatus.Height := 22;
  FAgentsStatus.Margins.Rect := TRectF.Create(8, 2, 8, 0);
  FAgentsStatus.Opacity := 0.75;
  FAgentsStatus.Text := 'Double-click an agent to open its conversation.';
  FAgentsStatus.Parent := FAgentsWin.Client;

  FAgentsList := TListBox.Create(FAgentsWin);
  FAgentsList.Align := TAlignLayout.Client;
  FAgentsList.Margins.Rect := TRectF.Create(4, 2, 4, 4);
  FAgentsList.OnDblClick := AgentsDblClick;
  FAgentsList.Parent := FAgentsWin.Client;
  LoadAgents;
end;

procedure TFormMain.LoadAgents;
var
  Rows: TAgentRows;
  Paused: Boolean;
begin
  if (FAgentsWin = nil) or (FClient = nil) then Exit;
  Paused := False;
  Async('Agents',
    procedure
    begin
      Rows := FClient.Agents;
      FClient.AgentsPaused(Paused);
    end,
    procedure
    var
      I, J: Integer;
      T: TAgentRow;
    begin
      if not WindowAlive(FAgentsWin) then Exit;
      { Parents before their reports, so the list reads as an org chart. }
      for I := 1 to High(Rows) do
      begin
        T := Rows[I];
        J := I - 1;
        while (J >= 0) and ((Rows[J].Parent > T.Parent) or
              ((Rows[J].Parent = T.Parent) and (Rows[J].Name > T.Name))) do
        begin
          Rows[J + 1] := Rows[J];
          Dec(J);
        end;
        Rows[J + 1] := T;
      end;
      FAgentRows := Rows;
      PaintAgents(Paused);
    end);
end;

procedure TFormMain.PaintAgents(Paused: Boolean);
var
  I, Keep: Integer;
  A: TAgentRow;
  State, Line: string;
begin
  if FAgentsList = nil then Exit;
  if FAgentsPauseBtn <> nil then
    FAgentsPauseBtn.Text := IfThenStr(Paused, 'Resume all', 'Pause all');
  Keep := FAgentsList.ItemIndex;
  FAgentsList.BeginUpdate;
  try
    FAgentsList.Clear;
    if Length(FAgentRows) = 0 then
      FAgentsList.Items.Add('(no agents yet -- a standing agent is a name, a ' +
        'role and a conversation that outlives this process)');
    for I := 0 to High(FAgentRows) do
    begin
      A := FAgentRows[I];
      if A.Busy then State := 'working'
      else if A.RunState = 'failed' then State := 'FAILED'
      else State := IfThenStr(A.RunState <> '', A.RunState, 'idle');
      Line := IfThenStr(A.Parent <> '', '      ', '') +
              IfThenStr(A.Title <> '', A.Title, A.Name) + '  --  ' + State;
      if A.Pending > 0 then Line := Line + Format('  [%d waiting]', [A.Pending]);
      { a role is often a whole brief; its opening is enough to tell rows apart }
      if A.Role <> '' then
        Line := Line + '   (' + IfThenStr(Length(A.Role) > 60,
          Trim(Copy(A.Role, 1, 57)) + '...', A.Role) + ')';
      FAgentsList.Items.Add(Line);
    end;
  finally
    FAgentsList.EndUpdate;
  end;
  if (Keep >= 0) and (Keep < FAgentsList.Count) then FAgentsList.ItemIndex := Keep;
  if Paused then AgentsSay('Paused -- no new turns start until Resume all.');
end;

function TFormMain.PickedAgent(out A: TAgentRow): Boolean;
var
  I: Integer;
begin
  A := Default(TAgentRow);
  Result := False;
  if FAgentsList = nil then Exit;
  I := FAgentsList.ItemIndex;
  if (I < 0) or (I > High(FAgentRows)) then
  begin
    AgentsSay('Pick an agent first.');
    Exit;
  end;
  A := FAgentRows[I];
  Result := True;
end;

procedure TFormMain.AgentsDblClick(Sender: TObject);
var
  A: TAgentRow;
begin
  if PickedAgent(A) then OpenAgentChat(A.Name);
end;

procedure TFormMain.AgentNewClick(Sender: TObject);
begin
  AskText('New Agent', 'What is this agent called? (e.g. Payments tech lead)', '',
          AgentNewNameAccepted);
end;

procedure TFormMain.AgentNewNameAccepted(Sender: TObject);
begin
  if (FDialogEdit = nil) or (Trim(FDialogEdit.Text) = '') then Exit;
  FNewAgentName := Trim(FDialogEdit.Text);
  AskText('New Agent', 'What is it for?', '', AgentNewRoleAccepted);
end;

procedure TFormMain.AgentNewRoleAccepted(Sender: TObject);
begin
  FNewAgentRole := '';
  if FDialogEdit <> nil then FNewAgentRole := Trim(FDialogEdit.Text);
  AskText('New Agent', 'Who does it report to? (blank = top level)', '',
          AgentNewParentAccepted);
end;

procedure TFormMain.AgentNewParentAccepted(Sender: TObject);
var
  Name_, Role, Parent, Err: string;
  Ok: Boolean;
begin
  Name_ := FNewAgentName;
  Role := FNewAgentRole;
  Parent := '';
  if FDialogEdit <> nil then Parent := Trim(FDialogEdit.Text);
  Ok := False;
  Err := '';
  Async('Agents',
    procedure
    begin
      Ok := FClient.CreateAgent(Name_, Role, Parent, Err);
    end,
    procedure
    begin
      AgentsSay(IfThenStr(Ok, 'made ' + Name_, Err));
      LoadAgents;
    end);
end;

procedure TFormMain.AgentMessageClick(Sender: TObject);
var
  A: TAgentRow;
begin
  if not PickedAgent(A) then Exit;
  FAgentPicked := A.Name;
  AskText('Message', 'Message to ' + IfThenStr(A.Title <> '', A.Title, A.Name) + ':',
          '', AgentMessageAccepted);
end;

procedure TFormMain.AgentMessageAccepted(Sender: TObject);
var
  Name_, Text_, Delivered, Err: string;
  Ok: Boolean;
begin
  if (FDialogEdit = nil) or (Trim(FDialogEdit.Text) = '') then Exit;
  Name_ := FAgentPicked;
  Text_ := Trim(FDialogEdit.Text);
  Ok := False;
  Async('Agents',
    procedure
    begin
      Ok := FClient.SendToAgent(Name_, Text_, Delivered, Err);
    end,
    procedure
    begin
      { WHICH delivery happened: "mid-turn" and "queued" say different
        things about when the agent will act. }
      if not Ok then AgentsSay(Err)
      else if Delivered = 'mid-turn' then
        AgentsSay(Name_ + ' is working and saw it mid-turn')
      else
        AgentsSay(Name_ + ' is idle; it will see that next turn');
      LoadAgents;
    end);
end;

procedure TFormMain.AgentWakeClick(Sender: TObject);
var
  A: TAgentRow;
  Name_, Err: string;
  Ok: Boolean;
begin
  if not PickedAgent(A) then Exit;
  Name_ := A.Name;
  Ok := False;
  Async('Agents',
    procedure
    begin
      Ok := FClient.WakeAgent(Name_, Err);
    end,
    procedure
    begin
      AgentsSay(IfThenStr(Ok, Name_ + ' is working', Err));
      LoadAgents;
    end);
end;

procedure TFormMain.AgentRetireClick(Sender: TObject);
var
  A: TAgentRow;
begin
  if not PickedAgent(A) then Exit;
  if A.Busy then
  begin
    AgentsSay(A.Name + ' is working -- pause first, or wait for it to finish');
    Exit;
  end;
  FAgentPicked := A.Name;
  { says what is KEPT: "retire" reads as though the conversation goes too }
  Confirm('Retire ' + IfThenStr(A.Title <> '', A.Title, A.Name),
    'Its manifest and message record go. Its conversation is kept, and ' +
    'stays readable in the Library.', AgentRetireConfirmed);
end;

procedure TFormMain.AgentRetireConfirmed(Sender: TObject);
var
  Name_, Err: string;
  Ok: Boolean;
begin
  Name_ := FAgentPicked;
  Ok := False;
  Async('Agents',
    procedure
    begin
      Ok := FClient.RetireAgent(Name_, Err);
    end,
    procedure
    begin
      AgentsSay(IfThenStr(Ok, 'retired ' + Name_, Err));
      LoadAgents;
    end);
end;

procedure TFormMain.AgentPauseClick(Sender: TObject);
var
  Now_, Ok: Boolean;
  Stopping, Err: string;
begin
  Now_ := False;
  Ok := False;
  Async('Agents',
    procedure
    begin
      FClient.AgentsPaused(Now_);
      Ok := FClient.PauseAgents(not Now_, Stopping, Err);
    end,
    procedure
    begin
      if not Ok then AgentsSay(Err)
      else if Now_ then AgentsSay('resumed')
      else if Stopping <> '' then AgentsSay('paused -- stopping: ' + Stopping)
      else AgentsSay('paused -- nothing was working');
      LoadAgents;
    end);
end;

procedure TFormMain.AgentSuperviseClick(Sender: TObject);
var
  Paused, Ok: Boolean;
  Acted, Err: string;
  N: Integer;
begin
  AgentsSay('Checking...');
  Paused := False;
  Ok := False;
  Async('Agents',
    procedure
    begin
      { Paused means nothing is restarted, so it is asked as a dry pass:
        still worth saying what it WOULD do. }
      FClient.AgentsPaused(Paused);
      Ok := FClient.SuperviseAgents(Paused, Acted, N, Err);
    end,
    procedure
    begin
      if not Ok then AgentsSay(Err)
      else if Acted = '' then AgentsSay('all agents healthy')
      else if Paused then AgentsSay('paused -- would restart: ' + Acted)
      else AgentsSay(Format('%d restarted: %s', [N, Acted]));
      LoadAgents;
    end);
end;

procedure TFormMain.OpenAgentChat(const Name: string);
begin
  if Trim(Name) = '' then Exit;
  OpenChat(AgentChatPrefix + Name);
end;

procedure TFormMain.SendAgentChat(const Key, Text: string);
var
  Name_, Delivered, Err: string;
  Ok: Boolean;
begin
  Name_ := Copy(Key, Length(AgentChatPrefix) + 1, MaxInt);
  AppendTurn(Key, 'user', Text);
  RenderTranscript(Key);
  Ok := False;
  Async('Agent: ' + Name_,
    procedure
    begin
      Ok := FClient.SendToAgent(Name_, Text, Delivered, Err);
    end,
    procedure
    begin
      if not FChatWins.ContainsKey(Key) then Exit;
      if not Ok then AppendTurn(Key, 'toolerr', Err)
      else if Delivered = 'mid-turn' then
        AppendTurn(Key, 'tool', Name_ + ' is working and saw it mid-turn')
      else
        AppendTurn(Key, 'tool', Name_ + ' is idle; it will see that next turn');
      RenderTranscript(Key);
    end);
end;

(* What a working agent is doing, as it does it. The session is written only
   when a turn ENDS, so without this an agent's window reads an unchanged
   record and looks frozen for the whole run. Ephemeral: the agent event at
   the end of the run re-reads the record, which replaces these lines. *)
procedure TFormMain.ShowAgentActivity(const Name, Line: string);
var
  Log: TMemo;
  V: TFactoryView;
  O: TObject;
begin
  AgentsSay(Name + ': ' + Line);
  if FChatLogs.TryGetValue(AgentChatPrefix + Name, Log) and (Log <> nil) then
  begin
    ShowStreaming(AgentChatPrefix + Name, True);
    Log.Lines.Add('  * ' + Line);
    Log.GoToTextEnd;
  end;
  for O in FFactories.Values do
  begin
    V := TFactoryView(O);
    { a member of this team: Head.TagString holds " name name ..." }
    if (V.Feed <> nil) and (V.Head <> nil) and
       (Pos(' ' + Name + ' ', V.Head.TagString + ' ') > 0) then
    begin
      V.Feed.Lines.Add('  * ' + Name + ': ' + Line);
      V.Feed.GoToTextEnd;
    end;
  end;
end;

(* The Software Factory -- a team, not one agent: the lead plans a goal into
   tasks with checks, the developers build, a reviewer gives each a verdict.
   The window is the conversation with the lead beside its live board, the
   way the web desktop shows it. *)

procedure TFormMain.StartTeam(const Template, Goal, Project: string);
var
  Team, NewProject, Err: string;
  Ok: Boolean;
begin
  Ok := False;
  Async('Factory',
    procedure
    begin
      Ok := FClient.TeamUp(Template, Goal, Project, Team, NewProject, Err);
    end,
    procedure
    begin
      if not Ok then
      begin
        ShellSay('(team_up failed: ' + Err + ')');
        if FLaunchStatus <> nil then FLaunchStatus.Text := Err;
        Exit;
      end;
      ShellSay('team ' + Team + ' is up on ' + NewProject);
      if FLauncherWin <> nil then FLauncherWin.Close;
      RefreshProjects;
      OpenFactory(Team);
    end);
end;

procedure TFormMain.OpenFactoryLauncher;
var
  Row: TLayout;
  L: TLabel;
  B: TButton;
begin
  if FLauncherWin <> nil then
  begin
    FLauncherWin.Restore;
    FDesktop.ActivateWindow(FLauncherWin);
    LoadLauncher;
    Exit;
  end;
  FLauncherWin := TrackWindow(FDesktop.CreateWindow('Software Factory', 500, 400));
  MarkLayoutDirty;

  L := TLabel.Create(FLauncherWin);
  L.Position.Y := 0;
  L.Align := TAlignLayout.Top;
  L.WordWrap := True;
  L.Height := 40;
  L.Margins.Rect := TRectF.Create(8, 6, 8, 0);
  L.Text := 'Say what to build. A team plans it into tasks with checks, builds ' +
            'them, and reviews each one; you watch and steer it in one window.';
  L.Parent := FLauncherWin.Client;

  FLaunchGoal := TMemo.Create(FLauncherWin);
  FLaunchGoal.Position.Y := 1000;
  FLaunchGoal.Align := TAlignLayout.Top;
  FLaunchGoal.Height := 80;
  FLaunchGoal.Margins.Rect := TRectF.Create(8, 4, 8, 0);
  FLaunchGoal.TextSettings.WordWrap := True;
  FLaunchGoal.Parent := FLauncherWin.Client;

  Row := TLayout.Create(FLauncherWin);
  Row.Position.Y := 2000;
  Row.Align := TAlignLayout.Top;
  Row.Height := 30;
  Row.Margins.Rect := TRectF.Create(8, 4, 8, 0);
  Row.Parent := FLauncherWin.Client;
  B := TButton.Create(FLauncherWin);
  B.Align := TAlignLayout.Right;
  B.Width := 80;
  B.Margins.Rect := TRectF.Create(4, 0, 0, 0);
  B.Text := 'Build it';
  B.OnClick := LaunchClick;
  B.Parent := Row;
  FLaunchTemplate := TComboBox.Create(FLauncherWin);
  FLaunchTemplate.Align := TAlignLayout.Right;
  FLaunchTemplate.Width := 200;
  FLaunchTemplate.Parent := Row;
  FLaunchStatus := TLabel.Create(FLauncherWin);
  FLaunchStatus.Align := TAlignLayout.Client;
  FLaunchStatus.Opacity := 0.75;
  FLaunchStatus.Parent := Row;

  L := TLabel.Create(FLauncherWin);
  L.Position.Y := 3000;
  L.Align := TAlignLayout.Top;
  L.Height := 22;
  L.Margins.Rect := TRectF.Create(8, 8, 8, 0);
  L.Text := 'Working now (double-click to open):';
  L.Parent := FLauncherWin.Client;

  FLaunchList := TListBox.Create(FLauncherWin);
  FLaunchList.Align := TAlignLayout.Client;
  FLaunchList.Margins.Rect := TRectF.Create(8, 2, 8, 8);
  FLaunchList.OnDblClick := LaunchListDblClick;
  FLaunchList.Parent := FLauncherWin.Client;
  LoadLauncher;
end;

procedure TFormMain.LoadLauncher;
var
  Tmpls: TTeamTemplateRows;
  Teams: TTeamStatusRows;
begin
  if FLauncherWin = nil then Exit;
  Async('Factory',
    procedure
    begin
      Tmpls := FClient.TeamTemplates;
      Teams := FClient.TeamStatus;
    end,
    procedure
    var
      I: Integer;
    begin
      if not WindowAlive(FLauncherWin) then Exit;
      FLaunchTemplates.Clear;
      FLaunchTemplate.Items.Clear;
      for I := 0 to High(Tmpls) do
      begin
        FLaunchTemplates.Add(Tmpls[I].Name);
        FLaunchTemplate.Items.Add(Format('%s (%d)', [Tmpls[I].Title, Tmpls[I].Agents]));
        if Tmpls[I].Name = 'software-team' then FLaunchTemplate.ItemIndex := I;
      end;
      if (FLaunchTemplate.ItemIndex < 0) and (FLaunchTemplate.Items.Count > 0) then
        FLaunchTemplate.ItemIndex := 0;
      FLaunchTeams.Clear;
      FLaunchList.Clear;
      { a team is worth offering while it is on, or still has open work }
      for I := 0 to High(Teams) do
        if Teams[I].Enabled or (Teams[I].OpenTasks > 0) then
        begin
          FLaunchTeams.Add(Teams[I].Name);
          FLaunchList.Items.Add(Format('%s -- %s  (%d open)',
            [IfThenStr(Teams[I].Title <> '', Teams[I].Title, Teams[I].Name),
             Teams[I].Project, Teams[I].OpenTasks]));
        end;
      if FLaunchTeams.Count = 0 then FLaunchList.Items.Add('(no team is working)');
    end);
end;

procedure TFormMain.LaunchClick(Sender: TObject);
var
  Tmpl: string;
begin
  if (FLaunchGoal = nil) or (Trim(FLaunchGoal.Text) = '') then
  begin
    if FLaunchStatus <> nil then FLaunchStatus.Text := 'say what to build';
    Exit;
  end;
  Tmpl := 'software-team';
  if (FLaunchTemplate.ItemIndex >= 0) and
     (FLaunchTemplate.ItemIndex < FLaunchTemplates.Count) then
    Tmpl := FLaunchTemplates[FLaunchTemplate.ItemIndex];
  FLaunchStatus.Text := 'starting the team...';
  StartTeam(Tmpl, Trim(FLaunchGoal.Text), '');
end;

procedure TFormMain.LaunchListDblClick(Sender: TObject);
var
  I: Integer;
begin
  if FLaunchList = nil then Exit;
  I := FLaunchList.ItemIndex;
  if (I >= 0) and (I < FLaunchTeams.Count) then OpenFactory(FLaunchTeams[I]);
end;

procedure TFormMain.OpenFactory(const Team: string);
var
  V: TFactoryView;
  W: TRetroWindow;
  Area: TRectF;
  Top_, Bottom_, Body, Right_: TLayout;
  B: TButton;
begin
  if Trim(Team) = '' then
  begin
    OpenFactoryLauncher;
    Exit;
  end;
  if FFactories.ContainsKey(Team) then
  begin
    V := TFactoryView(FFactories[Team]);
    V.Win.Restore;
    FDesktop.ActivateWindow(V.Win);
    LoadFactory(Team);
    Exit;
  end;
  Area := FDesktop.WindowArea;
  W := TrackWindow(FDesktop.CreateWindow('Factory -- ' + Team,
         Max(560.0, Area.Width * 0.85), Max(400.0, Area.Height * 0.85)));
  MarkLayoutDirty;
  V := TFactoryView.Create;
  V.Team := Team;
  V.Win := W;
  FFactories.Add(Team, V);

  Top_ := TLayout.Create(W);
  Top_.Position.Y := 0;
  Top_.Align := TAlignLayout.Top;
  Top_.Height := 28;
  Top_.Margins.Rect := TRectF.Create(6, 4, 6, 0);
  Top_.Parent := W.Client;
  B := TButton.Create(W);
  B.Align := TAlignLayout.Right;
  B.Width := 80;
  B.Margins.Rect := TRectF.Create(4, 0, 0, 0);
  B.Text := 'Open app';
  B.TagString := Team;
  B.OnClick := FactoryAppClick;
  B.Parent := Top_;
  V.ParkBtn := TButton.Create(W);
  V.ParkBtn.Align := TAlignLayout.Right;
  V.ParkBtn.Width := 70;
  V.ParkBtn.Margins.Rect := TRectF.Create(4, 0, 0, 0);
  V.ParkBtn.Text := 'Park';
  V.ParkBtn.TagString := Team;
  V.ParkBtn.OnClick := FactoryParkClick;
  V.ParkBtn.Parent := Top_;
  V.Head := TLabel.Create(W);
  V.Head.Align := TAlignLayout.Client;
  V.Head.Text := 'Reading the team...';
  V.Head.Parent := Top_;

  { what waits on the operator from this team: its open questions }
  V.AsksRow := TLayout.Create(W);
  V.AsksRow.Position.Y := 1000;
  V.AsksRow.Align := TAlignLayout.Top;
  V.AsksRow.Height := 26;
  V.AsksRow.Margins.Rect := TRectF.Create(6, 2, 6, 0);
  V.AsksRow.Visible := False;
  V.AsksRow.Parent := W.Client;
  B := TButton.Create(W);
  B.Align := TAlignLayout.Right;
  B.Width := 70;
  B.Text := 'Answer';
  B.OnClick := FactoryAnswerClick;
  B.Parent := V.AsksRow;
  V.AsksLabel := TLabel.Create(W);
  V.AsksLabel.Align := TAlignLayout.Client;
  V.AsksLabel.Parent := V.AsksRow;

  Bottom_ := TLayout.Create(W);
  Bottom_.Align := TAlignLayout.Bottom;
  Bottom_.Height := 56;
  Bottom_.Margins.Rect := TRectF.Create(6, 4, 6, 6);
  Bottom_.Parent := W.Client;
  B := TButton.Create(W);
  B.Align := TAlignLayout.Right;
  B.Width := 68;
  B.Margins.Rect := TRectF.Create(4, 0, 0, 0);
  B.Text := 'Send';
  B.TagString := Team;
  B.OnClick := FactorySendClick;
  B.Parent := Bottom_;
  V.Input := TMemo.Create(W);
  V.Input.Align := TAlignLayout.Client;
  V.Input.TextSettings.WordWrap := True;
  V.Input.Parent := Bottom_;

  Body := TLayout.Create(W);
  Body.Align := TAlignLayout.Client;
  Body.Margins.Rect := TRectF.Create(6, 4, 6, 0);
  Body.Parent := W.Client;
  { the board, beside the conversation }
  Right_ := TLayout.Create(W);
  Right_.Align := TAlignLayout.Right;
  Right_.Width := W.Width * 0.4;
  Right_.Margins.Rect := TRectF.Create(6, 0, 0, 0);
  Right_.Parent := Body;
  V.BoardHead := TLabel.Create(W);
  V.BoardHead.Align := TAlignLayout.Top;
  V.BoardHead.Height := 20;
  V.BoardHead.Text := 'Board';
  V.BoardHead.Parent := Right_;
  V.Board := TListBox.Create(W);
  V.Board.Align := TAlignLayout.Client;
  V.Board.Parent := Right_;
  V.Feed := TMemo.Create(W);
  V.Feed.Align := TAlignLayout.Client;
  V.Feed.ReadOnly := True;
  V.Feed.TextSettings.WordWrap := True;
  V.Feed.Parent := Body;
  LoadFactory(Team);
end;

procedure TFormMain.LoadFactory(const Team: string);
var
  V: TFactoryView;
  Feed: TTeamFeed;
  Tasks: TTaskRows;
  Ok: Boolean;
  Err: string;
begin
  if not FFactories.ContainsKey(Team) then Exit;
  V := TFactoryView(FFactories[Team]);
  { one read at a time; a burst of events is one repaint }
  if V.Loading then
  begin
    V.Again := True;
    Exit;
  end;
  V.Loading := True;
  V.Again := False;
  Ok := False;
  Async('Factory',
    procedure
    begin
      Ok := FClient.TeamFeed(Team, 300, Feed, Err);
      if Ok and (Feed.Project <> '') then Tasks := FClient.Tasks(Feed.Project);
    end,
    procedure
    var
      Cur: TObject;
      I, J, Done_, Review: Integer;
      Status, Members, Asks, Line: string;
      Busy: Boolean;
      Groups: array[0..4] of string;
      Labels: array[0..4] of string;
    begin
      { the window may have closed, and another opened on the same team }
      if not FFactories.TryGetValue(Team, Cur) or (Cur <> V) then Exit;
      V.Loading := False;
      if not Ok then
      begin
        V.Head.Text := Err;
        Exit;
      end;
      V.Project := Feed.Project;
      V.Enabled := Feed.Enabled;
      V.Lead := '';
      if Length(Feed.Leads) > 0 then V.Lead := Feed.Leads[0];
      V.Win.Caption := 'Factory -- ' + IfThenStr(Feed.Title <> '', Feed.Title, Team);
      Busy := False;
      Members := '';
      for I := 0 to High(Feed.Members) do
      begin
        if Feed.Members[I].Busy then Busy := True;
        Members := Members + '  ' + Feed.Members[I].Name +
          IfThenStr(Feed.Members[I].Busy, ' (working)', '') +
          IfThenStr(Feed.Members[I].Pending > 0,
                    Format(' [%d waiting]', [Feed.Members[I].Pending]), '');
      end;
      { member names, for matching activity lines to this window }
      V.Head.TagString := '';
      for I := 0 to High(Feed.Members) do
        V.Head.TagString := V.Head.TagString + ' ' + Feed.Members[I].Name;
      if Feed.Paused then Status := 'paused -- nothing runs until resumed'
      else if (not Feed.Enabled) and Feed.AutoParked then
        Status := 'finished -- parked until there is new work'
      else if not Feed.Enabled then Status := 'parked'
      else if Busy then Status := 'working'
      else Status := 'waiting';
      V.Head.Text := Feed.Project + '  |  ' + Status + '  |' + Members;
      V.ParkBtn.Text := IfThenStr(Feed.Enabled, 'Park', 'Resume');
      V.Input.TextPrompt := 'Tell ' + IfThenStr(V.Lead <> '', V.Lead, 'the lead') +
        ' what you want -- it plans the work and hands it out';

      Asks := '';
      for I := 0 to High(Feed.Asks) do
      begin
        if Asks <> '' then Asks := Asks + '   ';
        Asks := Asks + '? ' + Feed.Asks[I].AskedBy + ' asks: ' + Feed.Asks[I].Question;
      end;
      V.AsksLabel.Text := Asks;
      V.AsksRow.Visible := Asks <> '';

      V.Feed.Lines.BeginUpdate;
      try
        V.Feed.Lines.Clear;
        if Length(Feed.Feed) = 0 then
          V.Feed.Lines.Add('Nothing yet -- the lead is reading the goal.');
        for I := 0 to High(Feed.Feed) do
        begin
          { "2026-12-03T04:06:52Z" -> "12-03 04:06" }
          Line := StringReplace(Copy(Feed.Feed[I].At, 6, 11), 'T', ' ', []);
          if Feed.Feed[I].Kind = 'board' then
            V.Feed.Lines.Add('    ' + Line + '  ' + Feed.Feed[I].Text)
          else
          begin
            if Feed.Feed[I].Kind = 'you' then
              V.Feed.Lines.Add(Line + '  you -> ' + Feed.Feed[I].Who + ':')
            else
              V.Feed.Lines.Add(Line + '  ' + Feed.Feed[I].Who +
                IfThenStr(Feed.Feed[I].Event = 'failed', ' (failed)', '') + ':');
            V.Feed.Lines.Add(Feed.Feed[I].Text);
            V.Feed.Lines.Add('');
          end;
        end;
      finally
        V.Feed.Lines.EndUpdate;
      end;
      V.Feed.GoToTextEnd;

      Groups[0] := 'review'; Labels[0] := 'In review';
      Groups[1] := 'active'; Labels[1] := 'Working';
      Groups[2] := 'todo';   Labels[2] := 'To do';
      Groups[3] := 'blocked'; Labels[3] := 'Blocked';
      Groups[4] := 'done';   Labels[4] := 'Done';
      Done_ := 0;
      Review := 0;
      for I := 0 to High(Tasks) do
      begin
        if Tasks[I].Status = 'done' then Inc(Done_);
        if Tasks[I].Status = 'review' then Inc(Review);
      end;
      if Length(Tasks) = 0 then V.BoardHead.Text := 'Board: no tasks yet'
      else V.BoardHead.Text := Format('Board: %d/%d done', [Done_, Length(Tasks)]) +
        IfThenStr(Review > 0, Format(', %d in review', [Review]), '');
      V.Board.BeginUpdate;
      try
        V.Board.Clear;
        for J := 0 to High(Groups) do
        begin
          Line := '';
          for I := 0 to High(Tasks) do
            if Tasks[I].Status = Groups[J] then
            begin
              if Line = '' then
              begin
                V.Board.Items.Add(Labels[J]);
                Line := 'x';
              end;
              V.Board.Items.Add('    ' + Tasks[I].Id + '  ' + Tasks[I].Title);
            end;
        end;
      finally
        V.Board.EndUpdate;
      end;
      if V.Again then LoadFactory(Team);
    end);
end;

procedure TFormMain.FactorySendClick(Sender: TObject);
var
  Team, Lead, Text_, Delivered, Err: string;
  V: TFactoryView;
  Ok: Boolean;
begin
  Team := (Sender as TButton).TagString;
  if not FFactories.ContainsKey(Team) then Exit;
  V := TFactoryView(FFactories[Team]);
  Text_ := Trim(V.Input.Text);
  if Text_ = '' then Exit;
  Lead := V.Lead;
  if Lead = '' then
  begin
    Inform('Factory', 'This team has no lead to talk to.');
    Exit;
  end;
  V.Input.Text := '';
  Ok := False;
  Async('Factory',
    procedure
    begin
      Ok := FClient.SendToAgent(Lead, Text_, Delivered, Err);
    end,
    procedure
    begin
      if not Ok then Inform('Factory', Err);
      LoadFactory(Team);
    end);
end;

procedure TFormMain.FactoryParkClick(Sender: TObject);
var
  Team, Project, T2, P2, Err: string;
  V: TFactoryView;
  Ok, Park: Boolean;
begin
  Team := (Sender as TButton).TagString;
  if not FFactories.ContainsKey(Team) then Exit;
  V := TFactoryView(FFactories[Team]);
  Park := V.Enabled;
  Project := V.Project;
  Ok := False;
  Async('Factory',
    procedure
    begin
      { park: stop waking the team; agents, board and conversation stay.
        resume: the same team back on the same board. }
      if Park then Ok := FClient.TeamDown(Team, Err)
      else Ok := FClient.TeamUp(Team, '', Project, T2, P2, Err);
    end,
    procedure
    begin
      if not Ok then Inform('Factory', Err);
      LoadFactory(Team);
    end);
end;

procedure TFormMain.FactoryAppClick(Sender: TObject);
var
  Team: string;
begin
  Team := (Sender as TButton).TagString;
  if FFactories.ContainsKey(Team) and (TFactoryView(FFactories[Team]).Project <> '') then
    OpenApp(TFactoryView(FFactories[Team]).Project);
end;

procedure TFormMain.FactoryAnswerClick(Sender: TObject);
begin
  OpenNeedsYou;
end;

{ ------------------------------------------------- the shell, commands -- }

(* The shell -- "Ask PasClaw", as on the web desktop.

   One conversation that operates the desktop: a question, a change to an
   app, a new app or a request to rearrange the screen all go in the same
   box, and the model decides which it was. It routes screen work through
   the `desktop` tool, which the gateway sends to every desktop on the
   event feed -- including this one, which runs it below.

   The session is the web desktop's, desktop-shell: either desktop shows
   and continues the same conversation. *)

const
  { What this desktop carries out, told to the model. One table for the
    prompt and the runner, so the model is never told of an action that
    silently does nothing -- the web desktop's rule. Agents and teams are
    step 5. }
  ShellActionHelp: array[0..15] of string = (
    'tile -- lay every open window out side by side',
    'cascade -- stack the windows stepped from the top left',
    'minimize_all -- clear the stage, leaving the taskbar',
    'close_all -- close every open window',
    'open_app {"project":"<slug>"} -- open a project''s app',
    'open_chat {"project":"<slug>"} -- open a project''s conversation',
    'build_app {"title":"<name>","brief":"<what to build>"} -- start a NEW ' +
      'project and set it building. One per app when asked for several.',
    'focus {"key":"<window key>"} -- raise a window to the front',
    'close {"key":"<window key>"} -- close one window',
    'place {"key":"<window key>","at":"<left|right|top|bottom|top-left|' +
      'top-right|bottom-left|bottom-right|center>","size":"<full|half|third|' +
      'quarter>"} -- put a window somewhere. Accepts x/y/w/h instead when ' +
      'exact pixels are wanted.',
    'edit_app {"project":"<slug>","brief":"<the change>"} -- change an app ' +
      'that already exists, in its own conversation',
    'open_page {"query":"<question>","kind":"search|research"} -- answer a ' +
      'question as a page in the Browser (research digs deeper)',
    'theme {"id":"<style name>"} -- change the desktop style',
    'refresh -- re-read the board and repaint',
    'open_agent {"agent":"<slug>"} -- open a standing agent''s conversation',
    'team_up {"template":"<name>","brief":"<goal>"} or {"template":"<name>",' +
      '"project":"<slug>"} -- fire up a ready-made agent team on a goal or an ' +
      'existing task board. template defaults to software-team.');

procedure TFormMain.ShellClick(Sender: TObject);
begin
  OpenShell;
end;

procedure TFormMain.OpenShell;
var
  W: TRetroWindow;
  Area: TRectF;
  Input: TMemo;
begin
  SetClientContext('Shell');
  if not FChatWins.TryGetValue(ShellChatKey, W) then
  begin
    OpenChat(ShellChatKey);
    if not FChatWins.TryGetValue(ShellChatKey, W) then Exit;
    { most of the stage: the surface you came to type into -- unless the
      saved layout is putting it back where it was }
    if not FRestoring then
    begin
      Area := FDesktop.WindowArea;
      W.SetBounds(Area.Left + Area.Width * 0.05, Area.Top + Area.Height * 0.05,
                  Area.Width * 0.9, Area.Height * 0.85);
    end;
  end
  else
    W.Restore;
  FDesktop.ActivateWindow(W);
  if FChatInputs.TryGetValue(ShellChatKey, Input) and (Input <> nil) then
    Input.SetFocus;
end;

procedure TFormMain.ListWindowKeys(L: TStringList);
var
  Pair: TPair<string, TRetroWindow>;
  Key: string;

  procedure Add(const Key: string; W: TRetroWindow);
  begin
    if W <> nil then L.AddObject(Key, W);
  end;

begin
  L.Clear;
  Add('projects', FTreeWin);
  Add('library', FLibraryWin);
  Add('files', FFilesWin);
  Add('browser', FBrowserWin);
  Add('log', FLogWin);
  Add('needs', FNeedsWin);
  if (FStylePicker <> nil) and FStylePicker.Visible then Add('display', FStylePicker);
  for Pair in FChatWins do
    if Pair.Key = ShellChatKey then Add('shell', Pair.Value)
    else if Pair.Key = PlainChatKey then Add('chat', Pair.Value)
    else if Pair.Key = ResearchChatKey then Add('research', Pair.Value)
    else if Copy(Pair.Key, 1, Length(AgentChatPrefix)) = AgentChatPrefix then
      Add('agentchat:' + Copy(Pair.Key, Length(AgentChatPrefix) + 1, MaxInt), Pair.Value)
    else if Copy(Pair.Key, 1, Length(SessionChatPrefix)) = SessionChatPrefix then
      Add('session:' + Copy(Pair.Key, Length(SessionChatPrefix) + 1, MaxInt), Pair.Value)
    else
      Add('chat:' + Pair.Key, Pair.Value);
  for Pair in FAppWins do Add('app:' + Pair.Key, Pair.Value);
  Add('agents', FAgentsWin);
  Add('console', FConsoleWin);
  Add('setup', FSetupWin);
  Add('factory', FLauncherWin);
  for Key in FFactories.Keys.ToArray do
    Add('factory:' + Key, TFactoryView(FFactories[Key]).Win);
  for Pair in FRunWins do Add('proc:' + Pair.Key, Pair.Value);
end;

function TFormMain.WindowByKey(const Key: string): TRetroWindow;
var
  L: TStringList;
  I: Integer;
begin
  Result := nil;
  L := TStringList.Create;
  try
    ListWindowKeys(L);
    I := L.IndexOf(Key);
    if I >= 0 then Result := TRetroWindow(L.Objects[I]);
  finally
    L.Free;
  end;
end;

(* The desktop's state, written into the prompt -- the web desktop's
   shellPrompt. Without it the model reaches for list_dir and fs_read to
   rediscover what the window manager already knows. *)
function TFormMain.ShellPrompt: string;
var
  L, Lines: TStringList;
  I: Integer;
  W: TRetroWindow;
  Area: TRectF;
  Projects, Ws, Line: string;
begin
  Area := FDesktop.WindowArea;
  Lines := TStringList.Create;
  L := TStringList.Create;
  try
    Lines.Add('You are the shell of PasClaw Desktop -- the window manager and the');
    Lines.Add('assistant at once. Whatever the user types arrives here, and YOU');
    Lines.Add('decide what it was: a question, a change to an app, a new app, or');
    Lines.Add('the screen needing rearranging. They should never have to say which.');
    Lines.Add('');
    Lines.Add('Route it by calling the `desktop` tool with an actions array, e.g.');
    Lines.Add('{"actions":[{"do":"tile"}]}. Several actions in one call when the');
    Lines.Add('user asks for several things.');
    Lines.Add('');
    Lines.Add('Actions:');
    for I := 0 to High(ShellActionHelp) do Lines.Add('  - ' + ShellActionHelp[I]);
    Lines.Add('');
    Lines.Add('Reading the request:');
    Lines.Add('  - about the SCREEN ("tile these", "close that", "open Notes")');
    Lines.Add('    -> tile / cascade / place / focus / close / open_app');
    Lines.Add('  - changing an app that EXISTS -> edit_app with its slug, NOT');
    Lines.Add('    build_app, which would make a second copy');
    Lines.Add('  - a NEW app ("build me a stopwatch") -> build_app');
    Lines.Add('  - a TEAM ("put a team on this", "have a team build X") -> team_up.');
    Lines.Add('    A team is standing agents that keep working; an app is a thing.');
    Lines.Add('  - a question -> open_page, kind research when it wants depth');
    Lines.Add('  - anything conversational -> just answer, no tool at all');
    Lines.Add('');
    Lines.Add('EVERYTHING you need about the desktop is below, current as of this');
    Lines.Add('message -- do not go looking for it on disk.');
    Lines.Add('');
    Lines.Add(Format('Stage: %dx%d (0,0 is its top left)',
      [Round(Area.Width), Round(Area.Height)]));
    Ws := '?';
    for I := 0 to High(FWorkspaces) do
      if FWorkspaces[I].Active then
        Ws := IfThenStr(FWorkspaces[I].Label_ <> '', FWorkspaces[I].Label_, FWorkspaces[I].Name);
    Lines.Add('Style: ' + IfThenStr(FStyleFile <> '',
      TIOPath.GetFileNameWithoutExtension(FStyleFile), '?') + '   Workspace: ' + Ws);
    ListWindowKeys(L);
    Lines.Add(Format('Open windows (%d):', [L.Count]));
    if L.Count = 0 then Lines.Add('  (none)');
    for I := 0 to L.Count - 1 do
    begin
      W := TRetroWindow(L.Objects[I]);
      Line := Format('  - %s "%s" %dx%d', [L[I], W.Caption, Round(W.Width), Round(W.Height)]);
      if W.WindowState = rwsMinimized then Line := Line + ' (minimized)';
      Lines.Add(Line);
    end;
    Projects := '';
    for I := 0 to High(FProjects) do
    begin
      if Projects <> '' then Projects := Projects + ', ';
      Projects := Projects + FProjects[I].Name;
      if FProjects[I].HasApp then Projects := Projects + ' [app]';
      if FProjects[I].Tasks > 0 then
        Projects := Projects + Format(' %d/%d tasks open',
          [FProjects[I].OpenTasks, FProjects[I].Tasks]);
    end;
    Lines.Add('Projects: ' + IfThenStr(Projects <> '', Projects, '(none)'));
    Result := Trim(Lines.Text);
  finally
    L.Free;
    Lines.Free;
  end;
end;

(* Reported, never silent: a window manager that rearranges the screen
   without saying what it did is indistinguishable from one that is broken.
   Into the shell's conversation when it is open; else the status line and
   the Log, since a command can come from the web desktop or the Agent
   Console with no conversation here to narrate into. *)
procedure TFormMain.ShellSay(const Text_: string);
begin
  if FChatWins.ContainsKey(ShellChatKey) then
  begin
    AppendTurn(ShellChatKey, 'tool', Text_);
    if not FChatRuns.ContainsKey(ShellChatKey) then RenderTranscript(ShellChatKey);
  end;
  Say(Text_);
  QueueLogEntry('C', 'Desktop', Text_);
end;

procedure TFormMain.RunDesktopCommand(const Raw: string);
var
  Ev: TDesktopEvent;
  Acts: TDesktopActions;
  Target, Mine_, Out_: string;
  Mine: Boolean;
  I: Integer;
begin
  Acts := ParseDesktopActions(Raw);
  if Length(Acts) = 0 then Exit;
  Target := '';
  if ParseDesktopEvent(Raw, Ev) then Target := Ev.Id;
  FCmdLock.Acquire;
  try
    Mine_ := FMyClient;
  finally
    FCmdLock.Release;
  end;
  { No target -- an older gateway -- means run them: one desktop doing the
    work is what happened before targets existed. }
  Mine := (Target = '') or (Target = Mine_);
  for I := 0 to High(Acts) do
  begin
    if (not Mine) and DesktopActionHasEffects(Acts[I].Do_) then
      { silent: the screen that IS doing it narrates }
      Continue;
    try
      Out_ := RunDesktopAction(Acts[I], Mine);
    except
      on E: Exception do Out_ := '(' + Acts[I].Do_ + ' failed: ' + E.Message + ')';
    end;
    if Out_ <> '' then ShellSay(Out_);
  end;
  MarkLayoutDirty;
end;

function TFormMain.RunDesktopAction(const A: TDesktopAction; Mine: Boolean): string;
var
  L: TStringList;
  W: TRetroWindow;
  Area: TRectF;
  Rects: TDeskRects;
  R, CurR: TDeskRect;
  I: Integer;
  Row: TProjectRow;
  Q: string;
begin
  Area := FDesktop.WindowArea;
  if (A.Do_ = 'tile') or (A.Do_ = 'cascade') then
  begin
    L := TStringList.Create;
    try
      { what is on the stage: every window not minimized }
      for I := 0 to FDesktop.WindowCount - 1 do
      begin
        W := FDesktop.Windows[I];
        if W.Visible and (W.WindowState <> rwsMinimized) then L.AddObject('', W);
      end;
      if A.Do_ = 'tile' then
        Rects := TileRects(L.Count, Area.Width, Area.Height)
      else
        Rects := CascadeRects(L.Count, Area.Width, Area.Height);
      for I := 0 to L.Count - 1 do
      begin
        W := TRetroWindow(L.Objects[I]);
        if W.WindowState = rwsMaximized then W.ToggleMaximize;
        W.SetBounds(Area.Left + Rects[I].X, Area.Top + Rects[I].Y,
                    Rects[I].W, Rects[I].H);
        if A.Do_ = 'cascade' then FDesktop.ActivateWindow(W);
      end;
      Result := Format('%s %d window(s)', [IfThenStr(A.Do_ = 'tile', 'tiled', 'cascaded'), L.Count]);
    finally
      L.Free;
    end;
    Exit;
  end;
  if A.Do_ = 'minimize_all' then
  begin
    L := TStringList.Create;
    try
      for I := 0 to FDesktop.WindowCount - 1 do
        if FDesktop.Windows[I].Visible and
           (FDesktop.Windows[I].WindowState <> rwsMinimized) then
          L.AddObject('', FDesktop.Windows[I]);
      for I := 0 to L.Count - 1 do TRetroWindow(L.Objects[I]).Minimize;
      Result := Format('minimized %d', [L.Count]);
    finally
      L.Free;
    end;
    Exit;
  end;
  if A.Do_ = 'close_all' then
  begin
    I := FDesktop.WindowCount;
    CloseAllWindows;
    Exit(Format('closed %d', [I - FDesktop.WindowCount]));
  end;
  if A.Do_ = 'open_app' then
  begin
    if not ProjectByName(A.Project, Row) then Exit('(open_app: no project ' + A.Project + ')');
    OpenApp(A.Project);
    Exit('opening ' + A.Project);
  end;
  if A.Do_ = 'open_chat' then
  begin
    if not ProjectByName(A.Project, Row) then Exit('(open_chat: no project ' + A.Project + ')');
    OpenChat(A.Project);
    Exit('opened chat for ' + A.Project);
  end;
  if (A.Do_ = 'focus') or (A.Do_ = 'close') or (A.Do_ = 'place') then
  begin
    W := WindowByKey(A.Key);
    if W = nil then Exit('(' + A.Do_ + ': no window ' + A.Key + ')');
    if A.Do_ = 'focus' then
    begin
      W.Restore;
      FDesktop.ActivateWindow(W);
      Exit('focused ' + A.Key);
    end;
    if A.Do_ = 'close' then
    begin
      W.Close;
      Exit('closed ' + A.Key);
    end;
    if W.WindowState = rwsMaximized then W.ToggleMaximize;
    if W.WindowState = rwsMinimized then W.Restore;
    CurR.X := W.Position.X - Area.Left;
    CurR.Y := W.Position.Y - Area.Top;
    CurR.W := W.Width;
    CurR.H := W.Height;
    R := PlaceRect(CurR, Area.Width, Area.Height, A);
    W.SetBounds(Area.Left + R.X, Area.Top + R.Y, R.W, R.H);
    FDesktop.ActivateWindow(W);
    Exit(Format('placed %s at %d,%d %dx%d',
      [A.Key, Round(R.X), Round(R.Y), Round(R.W), Round(R.H)]));
  end;
  if A.Do_ = 'build_app' then
  begin
    if Trim(A.Brief + A.Title) = '' then Exit('(build_app: nothing to build)');
    CreateAppFrom(A.Title, IfThenStr(A.Brief <> '', A.Brief, A.Title), False);
    Exit('building ' + IfThenStr(A.Title <> '', A.Title, A.Brief));
  end;
  if A.Do_ = 'edit_app' then
  begin
    if not ProjectByName(A.Project, Row) then Exit('(edit_app: no project ' + A.Project + ')');
    Q := IfThenStr(A.Brief <> '', A.Brief, A.Title);
    if Q = '' then Exit('(edit_app: no change given)');
    OpenChat(A.Project);
    if FChatRuns.ContainsKey(A.Project) then
      Exit('(edit_app: ' + A.Project + ' is busy with a turn; ask again when it ends)');
    RunChatTurn(A.Project, Q);
    Exit('editing ' + A.Project);
  end;
  if A.Do_ = 'open_page' then
  begin
    Q := IfThenStr(A.Query <> '', A.Query, IfThenStr(A.Brief <> '', A.Brief, A.Title));
    if Q = '' then Exit('(open_page: no question)');
    AskInBrowser(Q, A.Kind = 'research');
    if A.Kind = 'research' then Exit('researching ' + Q);
    Exit('answering ' + Q);
  end;
  if A.Do_ = 'theme' then
  begin
    if ApplyThemeId(A.Id) then Exit('style ' + A.Id);
    Exit('(theme: no style called ' + A.Id + ' here)');
  end;
  if A.Do_ = 'refresh' then
  begin
    RefreshProjects;
    Exit('refreshed');
  end;
  { open_agent and team_up are the web desktop's; agents and teams come to
    this desktop next. Said, not dropped. }
  if A.Do_ = 'open_agent' then
  begin
    if Trim(A.Agent) = '' then Exit('(open_agent: no agent named)');
    OpenAgentChat(A.Agent);
    Exit('opened ' + A.Agent);
  end;
  if A.Do_ = 'team_up' then
  begin
    if (A.Project = '') and (Trim(A.Brief + A.Title) = '') then
      Exit('(team_up: no goal and no project)');
    StartTeam(A.Template, IfThenStr(A.Brief <> '', A.Brief, A.Title), A.Project);
    Exit('starting ' + IfThenStr(A.Template <> '', A.Template, 'software-team'));
  end;
  { The two a typed command adds (PasClaw.Client.LocalCommands): a built-in
    window by the Menu's name for it, and another desktop. }
  if A.Do_ = LocalActOpenWindow then
  begin
    if A.Key = 'files' then OpenFiles
    else if A.Key = 'browser' then OpenBrowser('')
    else if A.Key = 'library' then OpenLibrary
    else if A.Key = 'log' then OpenLog
    else if A.Key = 'tree' then OpenTree
    else if A.Key = 'agents' then OpenAgents
    else if A.Key = 'needs' then OpenNeedsYou
    else if A.Key = 'display' then OpenDisplayProperties
    else if A.Key = 'console' then OpenConsole
    else if A.Key = 'setup' then OpenSetup
    else if A.Key = 'connect' then OpenConnect('')
    else if A.Key = 'chat' then OpenPlainChat
    else if A.Key = 'factory' then OpenFactory('')
    else Exit('(open_window: no window called ' + A.Key + ')');
    Exit('opened ' + A.Key);
  end;
  if A.Do_ = LocalActDesk then
  begin
    if FDeskCount <= 0 then Exit('(desk: this gateway has no desktops)');
    if A.Id = 'next' then I := FDeskCur mod FDeskCount + 1
    else if A.Id = 'prev' then I := (FDeskCur + FDeskCount - 2) mod FDeskCount + 1
    else if A.Id = 'new' then I := FDeskCount + 1
    else I := StrToIntDef(A.Id, 0);
    if (I < 1) or (I > 9) or (I > FDeskCount + 1) then Exit('(desk: no desktop ' + A.Id + ')');
    if I = FDeskCur then Exit(Format('already on desktop %d', [I]));
    SwitchToDesktop(I);
    Exit(Format('desktop %d', [I]));
  end;
  Result := '(' + A.Do_ + ': not on this desktop)';
end;

{ ------------------------------------------- the shell's intents -- }

(* The row under the shell's input: what the sentence is for, and where
   its answer will land. The web desktop's shell has the same row; the
   difference between "where did my text go" and not is saying it. *)
procedure TFormMain.BuildShellPicker(W: TRetroWindow; Bar: TLayout);
var
  Row: TLayout;
  K: TShellKind;
begin
  Bar.Height := Bar.Height + 30;
  Row := TLayout.Create(W);
  Row.Parent := Bar;
  Row.Align := TAlignLayout.Bottom;
  Row.Height := 26;
  Row.Margins.Top := 4;

  FShellKind := TComboBox.Create(W);
  FShellKind.Parent := Row;
  FShellKind.Position.X := 0;
  FShellKind.Align := TAlignLayout.Left;
  FShellKind.Width := 190;
  for K in ShellKinds do FShellKind.Items.Add(K.Caption);
  FShellKind.ItemIndex := 0;
  FShellKind.OnChange := ShellKindChange;

  { which team "Build with a team" starts -- shown for that one only }
  FShellTmpl := TComboBox.Create(W);
  FShellTmpl.Parent := Row;
  FShellTmpl.Position.X := 200;
  FShellTmpl.Align := TAlignLayout.Left;
  FShellTmpl.Width := 170;
  FShellTmpl.Margins.Left := 4;
  FShellTmpl.Visible := False;

  FShellWhere := TLabel.Create(W);
  FShellWhere.Parent := Row;
  FShellWhere.Align := TAlignLayout.Client;
  FShellWhere.Margins.Left := 8;
  FShellWhere.WordWrap := False;
  FShellWhere.TextSettings.Trimming := TTextTrimming.Character;

  SetLength(FShellTeams, 0);
  SetLength(FShellTmplIds, 0);
  PaintShellWhere;
  LoadShellPicker('');
end;

(* The templates and the live teams, read off-thread. SelectTeam, when
   given, is the team the picker should land on -- the one just started,
   so what is typed next goes to its lead. *)
procedure TFormMain.LoadShellPicker(const SelectTeam: string);
var
  Tmpls: TTeamTemplateRows;
  Rows: TTeamStatusRows;
begin
  Async('Shell',
    procedure
    begin
      Tmpls := FClient.TeamTemplates;
      Rows := FClient.TeamStatus;
    end,
    procedure
    var
      I, Pick: Integer;
    begin
      if FShellTmpl = nil then Exit;     { the shell closed meanwhile }
      if FShellTmpl.Count = 0 then
      begin
        Pick := 0;
        SetLength(FShellTmplIds, Length(Tmpls));
        for I := 0 to High(Tmpls) do
        begin
          FShellTmpl.Items.Add(IfThenStr(Tmpls[I].Title <> '', Tmpls[I].Title,
                                         Tmpls[I].Name));
          FShellTmplIds[I] := Tmpls[I].Name;
          if Tmpls[I].Name = 'software-team' then Pick := I;
        end;
        if FShellTmpl.Count > 0 then FShellTmpl.ItemIndex := Pick;
      end;
      FillShellTeams(Rows, SelectTeam);
    end);
end;

(* "Tell the ... team": one entry per team at work -- enabled, or with
   work still open, as the web desktop counts them. *)
procedure TFormMain.FillShellTeams(const Rows: TTeamStatusRows; const Select: string);
var
  Want: string;
  I, N, Pick: Integer;
  Handler: TNotifyEvent;
begin
  if FShellKind = nil then Exit;
  if Select <> '' then Want := 'tell:' + Select else Want := ShellKindId;
  { rebuilding the list moves the selection under us: no change events }
  Handler := FShellKind.OnChange;
  FShellKind.OnChange := nil;
  try
    while FShellKind.Count > Length(ShellKinds) do
      FShellKind.Items.Delete(FShellKind.Count - 1);
    SetLength(FShellTeams, 0);
    for I := 0 to High(Rows) do
      if Rows[I].Enabled or (Rows[I].OpenTasks > 0) then
      begin
        N := Length(FShellTeams);
        SetLength(FShellTeams, N + 1);
        FShellTeams[N] := Rows[I];
        FShellKind.Items.Add(TellTeamLabel(Rows[I].Title, Rows[I].Name));
      end;
    { the entry it was on, or the team asked for; Auto if that one is gone }
    Pick := 0;
    for I := 0 to High(ShellKinds) do
      if ShellKinds[I].Id = Want then Pick := I;
    for I := 0 to High(FShellTeams) do
      if 'tell:' + FShellTeams[I].Name = Want then Pick := Length(ShellKinds) + I;
    FShellKind.ItemIndex := Pick;
  finally
    FShellKind.OnChange := Handler;
  end;
  PaintShellWhere;
end;

function TFormMain.ShellKindId: string;
var
  I: Integer;
begin
  Result := 'auto';
  if FShellKind = nil then Exit;
  I := FShellKind.ItemIndex;
  if (I >= 0) and (I <= High(ShellKinds)) then
    Result := ShellKinds[I].Id
  else if (I > High(ShellKinds)) and (I - Length(ShellKinds) <= High(FShellTeams)) then
    Result := 'tell:' + FShellTeams[I - Length(ShellKinds)].Name;
end;

procedure TFormMain.PaintShellWhere;
var
  Id, Lead: string;
  I: Integer;
begin
  if (FShellKind = nil) or (FShellWhere = nil) then Exit;
  Id := ShellKindId;
  FShellTmpl.Visible := (Id = 'team') and (FShellTmpl.Count > 0);
  FShellWhere.Text := '';
  if Copy(Id, 1, 5) = 'tell:' then
  begin
    for I := 0 to High(FShellTeams) do
      if FShellTeams[I].Name = Copy(Id, 6, MaxInt) then
      begin
        Lead := 'the lead';
        if Length(FShellTeams[I].Leads) > 0 then Lead := FShellTeams[I].Leads[0];
        FShellWhere.Text := 'Goes to ' + Lead + ', who runs ' +
                            FShellTeams[I].Project + '.';
      end;
    Exit;
  end;
  for I := 0 to High(ShellKinds) do
    if ShellKinds[I].Id = Id then FShellWhere.Text := ShellKinds[I].Where;
end;

procedure TFormMain.ShellKindChange(Sender: TObject);
begin
  PaintShellWhere;
end;

(* Where a sentence typed into the shell goes. Auto and Control are the
   same journey -- a shell turn, with the desktop's state and the tools --
   and the model decides; the others force one. *)
procedure TFormMain.RunShellIntent(const Text: string);
var
  Id: string;
begin
  Id := ShellKindId;
  if (Id = 'auto') or (Id = 'control') then
  begin
    { a sentence that is wholly a command the desktop knows runs here, now;
      everything else is the model's, as before }
    if TryLocalCommand(Text) then Exit;
    RunChatTurn(ShellChatKey, Text);
    Exit;
  end;
  AppendTurn(ShellChatKey, 'user', Text);
  RenderTranscript(ShellChatKey);
  if Copy(Id, 1, 5) = 'tell:' then
    TellShellTeam(Copy(Id, 6, MaxInt), Text)
  else if Id = 'ask' then
  begin
    ShellSay('Asking -- the answer opens in the Browser.');
    AskInBrowser(Text, False);
  end
  else if Id = 'research' then
  begin
    if FResearchRunning then
    begin
      ShellSay('Research is still working on the last question -- one at a time.');
      Exit;
    end;
    ShellSay('Researching -- the report opens in the Browser.');
    AskInBrowser(Text, True);
  end
  else if (Id = 'plan') or (Id = 'build') then
  begin
    if Id = 'plan' then ShellSay('Planning a new project...')
                   else ShellSay('Starting a new project...');
    CreateAppFrom('', Text, Id = 'plan');
  end
  else if Id = 'team' then
    StartShellTeam(Text);
end;

(* "tile the windows", "open files", "put notes on the left": run at once,
   with no model call (PasClaw.Client.LocalCommands). True when Text was
   one -- it has been run and said; False sends it to the model.

   The turn is shown in the shell like any other, marked as done here, but
   is not sent to the gateway's session: the next model turn reads the
   desktop's state from its prompt, which is current whatever changed it. *)
function TFormMain.TryLocalCommand(const Text: string): Boolean;
var
  Ctx: TLocalContext;
  Acts: TDesktopActions;
  L: TStringList;
  Files: TArray<string>;
  I: Integer;
  Out_: string;
begin
  Result := False;
  Ctx := Default(TLocalContext);
  L := TStringList.Create;
  try
    ListWindowKeys(L);
    SetLength(Ctx.Windows, L.Count);
    for I := 0 to L.Count - 1 do
    begin
      Ctx.Windows[I].Key := L[I];
      Ctx.Windows[I].Caption := TRetroWindow(L.Objects[I]).Caption;
    end;
  finally
    L.Free;
  end;
  Ctx.Projects := FProjects;
  if FStyleDir <> '' then
  try
    Files := TDirectory.GetFiles(FStyleDir, '*.style');
    SetLength(Ctx.Styles, Length(Files));
    for I := 0 to High(Files) do
      Ctx.Styles[I] := TIOPath.GetFileNameWithoutExtension(Files[I]);
  except
    SetLength(Ctx.Styles, 0);
  end;
  Ctx.DeskCur := FDeskCur;
  Ctx.DeskCount := FDeskCount;

  case MatchLocalCommand(Text, Ctx, Acts) of
    lmNone: Exit;
    lmHelp:
      begin
        AppendTurn(ShellChatKey, 'user', Text);
        ShellSay(LocalCommandHelp);
        Exit(True);
      end;
  end;
  AppendTurn(ShellChatKey, 'user', Text);
  for I := 0 to High(Acts) do
  begin
    try
      Out_ := RunDesktopAction(Acts[I], True);
    except
      on E: Exception do Out_ := '(' + Acts[I].Do_ + ' failed: ' + E.Message + ')';
    end;
    { said as done on this desktop, so it is plain no model was asked }
    ShellSay(IfThenStr(Out_ <> '', Out_, Acts[I].Do_) + '  (done here, no model call)');
  end;
  MarkLayoutDirty;
  Result := True;
end;

procedure TFormMain.AskInBrowser(const Q: string; Research: Boolean);
begin
  OpenBrowser('');
  if Research then
    StartResearch(Q, '')
  else if FBrowserQuery <> nil then
  begin
    FBrowserQuery.Text := Q;
    RunPageQuery(pkeSearch);
  end;
end;

(* "Build with a team": the team plans the sentence into tasks on a new
   project, and the picker moves to that team -- so what is typed next
   goes to its lead rather than starting something else. *)
procedure TFormMain.StartShellTeam(const Goal: string);
var
  Tmpl, Err: string;
  Up: TTeamUpResult;
  Rows: TTeamStatusRows;
  Ok: Boolean;
begin
  Tmpl := 'software-team';
  if (FShellTmpl <> nil) and (FShellTmpl.ItemIndex >= 0) and
     (FShellTmpl.ItemIndex <= High(FShellTmplIds)) then
    Tmpl := FShellTmplIds[FShellTmpl.ItemIndex];
  ShellSay('Starting a team...');
  Ok := False;
  Async('Factory',
    procedure
    begin
      Ok := FClient.TeamUp(Tmpl, Goal, '', Up, Err);
      if Ok then Rows := FClient.TeamStatus;
    end,
    procedure
    var
      Lead: string;
      I, N: Integer;
      Seen: Boolean;
    begin
      if not Ok then
      begin
        ShellSay('Could not start the team: ' + Err);
        Exit;
      end;
      Lead := 'the lead';
      if Length(Up.Leads) > 0 then Lead := Up.Leads[0];
      ShellSay(IfThenStr(Up.Title <> '', Up.Title, Up.Team) + ' is on ' + Up.Project +
        ': ' + Lead + ' is planning it into tasks. What you type next goes to ' +
        Lead + ' -- or talk to the team in the factory window.');
      { the team just started is live whatever the status read said }
      Seen := False;
      for I := 0 to High(Rows) do
        if Rows[I].Name = Up.Team then
        begin
          Rows[I].Enabled := True;
          Seen := True;
        end;
      if not Seen then
      begin
        N := Length(Rows);
        SetLength(Rows, N + 1);
        Rows[N] := Default(TTeamStatusRow);
        Rows[N].Name := Up.Team;
        Rows[N].Title := Up.Title;
        Rows[N].Project := Up.Project;
        Rows[N].Leads := Up.Leads;
        Rows[N].Enabled := True;
      end;
      FillShellTeams(Rows, Up.Team);
      RefreshProjects;
      OpenFactory(Up.Team);
    end);
end;

procedure TFormMain.TellShellTeam(const Team, Text: string);
var
  Lead, Delivered, Err: string;
  I: Integer;
  Ok: Boolean;
begin
  Lead := '';
  for I := 0 to High(FShellTeams) do
    if (FShellTeams[I].Name = Team) and (Length(FShellTeams[I].Leads) > 0) then
      Lead := FShellTeams[I].Leads[0];
  if Lead = '' then
  begin
    ShellSay('That team has no lead to talk to.');
    Exit;
  end;
  Ok := False;
  Async('Factory',
    procedure
    begin
      Ok := FClient.SendToAgent(Lead, Text, Delivered, Err);
    end,
    procedure
    begin
      if Ok then ShellSay('Sent to ' + Lead + '. The factory window shows the work.')
      else ShellSay('Not sent: ' + Err);
    end);
end;

(* A NEW project from a sentence -- build_app, and the shell's Plan and
   Build. The create is idempotent BY DESIGN (a title that maps to an
   existing slug hands back that project), so a free name is picked first:
   without it "build me a calendar" sent its brief into the suite's
   Calendar and rewrote an app the person relies on. *)
procedure TFormMain.CreateAppFrom(const Title, Text: string; Plan: Boolean);
var
  Want, Body: string;
  Taken: TClientStrings;
begin
  Body := Trim(Text);
  if Body = '' then Exit;
  Want := Trim(Title);
  if Want = '' then Want := DeriveProjectTitle(Body);
  SetLength(Taken, 0);
  Async('Build',
    procedure
    var
      Rows: TProjectRows;
      I: Integer;
    begin
      Rows := FClient.Projects;
      SetLength(Taken, Length(Rows));
      for I := 0 to High(Rows) do Taken[I] := Rows[I].Name;
    end,
    procedure
    var
      Name_, Free_, List: string;
      Sibs: TClientStrings;
      I, N: Integer;
      W: TRetroWindow;
      P: TPendingApp;
      L: TLabel;
      Row: TLayout;
      B: TButton;
    begin
      { reserved by a create still in flight counts as taken }
      N := Length(Taken);
      SetLength(Taken, N + FPendingSlugs.Count);
      for I := 0 to FPendingSlugs.Count - 1 do Taken[N + I] := FPendingSlugs[I];
      Free_ := FreeProjectName(Want, Taken, Name_, Sibs);
      if Length(Sibs) = 0 then
      begin
        MakeAppProject(Free_, Name_, Body, Plan);
        Exit;
      end;

      (* Near-duplicates named out loud, once, before another one exists:
         after the create the damage is done and nobody deletes the extra.
         Its own window rather than Confirm -- two build_app in one turn can
         each ask, and Confirm holds one answer for the whole desktop. *)
      List := '';
      for I := 0 to High(Sibs) do
        if I < 8 then List := List + IfThenStr(List <> '', ', ', '') + Sibs[I];
      if Length(Sibs) > 8 then List := List + ', ...';
      W := TrackWindow(FDesktop.CreateWindow('Create App', 460, 210));
      W.ShowMax := False;
      W.ShowMin := False;
      W.Sizeable := False;
      P := TPendingApp.Create(W);
      P.Title := Free_;
      P.Slug := Name_;
      P.Text := Body;
      P.Plan := Plan;
      P.Keep := Sibs[High(Sibs)];
      W.TagObject := P;

      Row := TLayout.Create(W);
      Row.Parent := W.Client;
      Row.Align := TAlignLayout.Bottom;
      Row.Height := 34;
      B := TButton.Create(W);
      B.Parent := Row;
      B.Align := TAlignLayout.Right;
      B.Width := 150;
      B.Margins.Rect := TRectF.Create(4, 4, 8, 4);
      B.Text := 'Continue there';
      B.Tag := 0;
      B.OnClick := SiblingChoiceClick;
      B := TButton.Create(W);
      B.Parent := Row;
      B.Align := TAlignLayout.Right;
      B.Width := 130;
      B.Margins.Rect := TRectF.Create(4, 4, 0, 4);
      B.Text := 'Make another';
      B.Tag := 1;
      B.Default := True;
      B.OnClick := SiblingChoiceClick;

      L := TLabel.Create(W);
      L.Parent := W.Client;
      L.Align := TAlignLayout.Client;
      L.Margins.Rect := TRectF.Create(10, 10, 10, 4);
      L.WordWrap := True;
      L.Text := 'You already have ' + IntToStr(Length(Sibs)) + ' project' +
        IfThenStr(Length(Sibs) = 1, '', 's') + ' like this: ' + List + '.' +
        sLineBreak + sLineBreak +
        'Make another one, "' + Free_ + '" -- or continue in ' + P.Keep +
        ', with your request in its box, unsent?';
      FDesktop.ActivateWindow(W);
    end);
end;

procedure TFormMain.SiblingChoiceClick(Sender: TObject);
var
  B: TButton;
  W: TRetroWindow;
  P: TPendingApp;
  Title, Name_, Text, Keep: string;
  Plan, Make: Boolean;
  Input: TMemo;
begin
  B := Sender as TButton;
  if not (B.Owner is TRetroWindow) then Exit;
  W := TRetroWindow(B.Owner);
  if not (W.TagObject is TPendingApp) then Exit;
  P := TPendingApp(W.TagObject);
  { copies: closing the window frees P }
  Title := P.Title;
  Name_ := P.Slug;
  Text := P.Text;
  Keep := P.Keep;
  Plan := P.Plan;
  Make := B.Tag = 1;
  W.Close;                 { and the button with it }
  if Make then
  begin
    MakeAppProject(Title, Name_, Text, Plan);
    Exit;
  end;
  (* Continuing in an existing project is a different act from starting
     one, and it is the person's to confirm: the request goes in that
     chat's box, unsent. *)
  OpenChat(Keep);
  if FChatInputs.TryGetValue(Keep, Input) and (Input <> nil) then
  begin
    Input.Text := Text;
    Input.SetFocus;
  end;
  ShellSay('Project: ' + Keep + ' -- your request is in its box, unsent.');
end;

procedure TFormMain.MakeAppProject(const Title, Slug_, Text: string; Plan: Boolean);
var
  Slug, Err: string;
begin
  FPendingSlugs.Add(Slug_);
  Slug := '';
  Err := '';
  Async('Build',
    procedure
    begin
      Slug := FClient.CreateProject(Title, Slug_);
      if Slug = '' then Err := FClient.LastError;
    end,
    procedure
    var
      I: Integer;
    begin
      I := FPendingSlugs.IndexOf(Slug_);
      if I >= 0 then FPendingSlugs.Delete(I);
      if Slug = '' then
      begin
        ShellSay('(no project made: ' + Err + ')');
        Exit;
      end;
      RefreshProjects;
      OpenChat(Slug);
      if Plan then RunChatTurn(Slug, Text + PlanFirstText, 'plan')
              else RunChatTurn(Slug, Text, 'build');
      ShellSay('Project: ' + Slug);
    end);
end;

{ A style by name: the .style files beside the exe, matched ignoring case,
  spaces and dashes, so "synth wave" finds SynthWave. }
function TFormMain.ApplyThemeId(const Id: string): Boolean;
var
  Files: TArray<string>;
  F, Want: string;

  function Norm(const S: string): string;
  begin
    Result := LowerCase(StringReplace(StringReplace(StringReplace(S, ' ', '', [rfReplaceAll]),
      '-', '', [rfReplaceAll]), '_', '', [rfReplaceAll]));
  end;

begin
  Result := False;
  if (FStyleDir = '') or (Trim(Id) = '') then Exit;
  Want := Norm(Id);
  if Want = 'pasclaw' then
  begin
    UsePasClaw;
    RememberStyle;
    Exit(FFollowingPasClaw);
  end;
  Files := TDirectory.GetFiles(FStyleDir, '*.style');
  for F in Files do
    if Norm(TIOPath.GetFileNameWithoutExtension(F)) = Want then
    begin
      FStyleFile := F;
      FSkinFile := '';
      FFollowingPasClaw := False;
      SelectStyleInList;
      FillSkinList;
      ApplyCurrentStyle;
      RememberStyle;
      Exit(True);
    end;
end;

{ ----------------------------------------------------- process apps -- }


(*
  The Run window.

  A `python`/`fpc`/`delphi` app is a program the agent wrote, and starting it
  is arbitrary code execution -- the same deal shell_exec already makes. So
  the window shows the exact command BEFORE asking, names which of the three
  places it will run in, and keeps a live tail of its output.
*)
procedure TFormMain.OpenRun(const Project: string);
var
  W: TRetroWindow;
  RunApp_: TAppRow;
begin
  (* An app the runner would refuse does not get a Run window.

     This window is for process apps -- python, fpc, delphi -- which are
     programs to start and stop. Asking it to run a document produced
     "app.json has no run command", a 400 the user can do nothing with, in
     a window whose only control was the button that caused it.

     Asked as "would the runner start something", not "is this a page":
     a manifest whose kind the model wrote as "web" or left out entirely is
     neither, and the previous test -- servable -- let exactly that case
     through to the dead button. If there is nothing to run, the thing to
     do with an app is open it. *)
  if FRunWins.TryGetValue(Project, W) and (W <> nil) then
  begin
    W.Restore;
    RefreshRun(Project);
    Exit;
  end;

  { The manifest decides whether this window should exist at all, so it has
    to be read before anything is built -- off this thread, and the window
    follows in BuildRunWindow. }
  Async('Run: ' + Project,
    procedure
    begin
      FClient.App(Project, RunApp_);
    end,
    procedure
    begin
      if RunApp_.Exists and (not RunApp_.Runnable) then
      begin
        if RunApp_.Servable then
          OpenApp(Project)
        else
          { Neither servable nor runnable: say what is wrong with the
            manifest rather than opening an empty window about it. }
          Say(Format('%s has an app PasClaw cannot open or run: kind="%s", ' +
                     'entry="%s", no run command.',
                     [Project, RunApp_.Kind, RunApp_.Entry]));
        Exit;
      end;
      if FRunWins.ContainsKey(Project) then Exit;
      BuildRunWindow(Project);
    end);
end;

procedure TFormMain.BuildRunWindow(const Project: string);
var
  W: TRetroWindow;
  Bar: TLayout;
  B: TButton;
  Head: TLabel;
  M: TMemo;
begin
  W := TrackWindow(FDesktop.CreateWindow(Project + ' -- Run', 520, 360));
  FRunWins.AddOrSetValue(Project, W);

  Head := TLabel.Create(W);
  Head.Parent := W.Client;
  Head.Align := TAlignLayout.Top;
  Head.Height := 56;
  Head.Margins.Rect := TRectF.Create(8, 6, 8, 0);
  Head.WordWrap := True;
  FRunHeads.AddOrSetValue(Project, Head);

  Bar := TLayout.Create(W);
  Bar.Parent := W.Client;
  Bar.Align := TAlignLayout.Top;
  Bar.Height := 30;

  B := TButton.Create(W);
  B.Parent := Bar;
  B.Align := TAlignLayout.Left;
  B.Width := 60;
  B.Margins.Rect := TRectF.Create(6, 3, 0, 3);
  B.Text := 'Run';
  B.TagString := Project;
  B.OnClick := RunStartClick;

  B := TButton.Create(W);
  B.Parent := Bar;
  B.Align := TAlignLayout.Left;
  B.Width := 60;
  B.Margins.Rect := TRectF.Create(6, 3, 0, 3);
  B.Text := 'Stop';
  B.TagString := Project;
  B.OnClick := RunStopClick;

  M := TMemo.Create(W);
  M.Parent := W.Client;
  M.Align := TAlignLayout.Client;
  M.ReadOnly := True;
  FRunLogs.AddOrSetValue(Project, M);

  RefreshRun(Project);
end;

{ Where an app runs, in the words a person would use. Three genuinely
  different places, and a remote daemon is the one that surprises people:
  the app's files and ports are on a machine that is neither this one nor
  necessarily the gateway's. }
function BackendPhrase(const Backend: string): string;
begin
  if Backend = 'docker-remote' then
    Result := 'in a container on a REMOTE Docker host'
  else if Backend = 'docker' then
    Result := 'in a container on the PasClaw host'
  else
    Result := 'as a process on the PasClaw host';
end;

(* Three round trips, and they used to be three round trips ON THE UI THREAD
   every 1.2 seconds for as long as any Run window was open. That is not a
   pause you notice once; it is a permanent stutter in the whole desktop,
   and it is why dragging a window while an app ran felt like dragging it
   through treacle.

   FRunBusy keeps the poll from stacking: on a slow gateway a round of this
   can outlast the timer interval, and starting a second round on top of an
   unfinished one would queue requests faster than they complete. *)
procedure TFormMain.RefreshRun(const Project: string);
var
  Run: TRunRow;
  Log, Kind: string;
  Ok: Boolean;
begin
  if FRunBusy.Contains(Project) then Exit;
  FRunBusy.Add(Project);
  Ok := False;
  Log := '';
  Kind := '';
  Async('Run: ' + Project,
    procedure
    var
      AppRow: TAppRow;
    begin
      Ok := FClient.RunState(Project, Run);
      if not Ok then Exit;
      { Name the kind. A Run button that does nothing is a puzzle; "this app
        declares kind=python" is a fact you can act on -- usually by fixing a
        manifest the model wrote wrong. }
      if FClient.App(Project, AppRow) and AppRow.Exists then Kind := AppRow.Kind;
      Log := FClient.RunLog(Project);
    end,
    procedure
    var
      Head: TLabel;
      M: TMemo;
    begin
      FRunBusy.Remove(Project);
      if not Ok then Exit;
      if FRunHeads.TryGetValue(Project, Head) and (Head <> nil) then
        Head.Text := Format('%s -- runs %s%s%s%s',
          [Run.State, BackendPhrase(Run.Backend),
           IfThenStr(Kind <> '', '   [kind=' + Kind + ']', ''),
           IfThenStr(Run.URL <> '', sLineBreak + Run.URL, ''),
           IfThenStr(Run.Error <> '', sLineBreak + Run.Error, '')]);
      if FRunLogs.TryGetValue(Project, M) and (M <> nil) then
        { Only touch the memo when it changed: reassigning Text every second
          would fight the user's scroll position for no reason. }
        if M.Text <> Log then M.Text := Log;
    end);
end;

(* Three round trips before the dialog can even be phrased, and they ran on
   the click. The button stayed down and the window stopped painting for as
   long as the gateway took to answer all three -- on the one gesture whose
   entire purpose is to show the user something before they consent. *)
procedure TFormMain.RunStartClick(Sender: TObject);
var
  Project, Cmd, Network, Backend: string;
begin
  if not (Sender is TButton) then Exit;
  Project := TButton(Sender).TagString;
  if Project = '' then Exit;
  TButton(Sender).Enabled := False;

  Cmd := '';
  Network := '';
  Backend := '';
  Async('Run: ' + Project,
    procedure
    var
      Run: TRunRow;
      App: TAppRow;
    begin
      { Ask WITHOUT consent first, purely to get the command back. A
        confirmation that hides what it is confirming is theatre. }
      if not FClient.PlannedCommand(Project, Cmd) then
        Cmd := '(the gateway did not say)';
      if FClient.App(Project, App) then Network := App.Network;
      { The run record carries the backend even when nothing is running, so
        the consent dialog can name where it WILL run rather than where it
        did. }
      FClient.RunState(Project, Run);
      Backend := Run.Backend;
    end,
    procedure
    begin
      { Sender is only safe to touch while its window is still open -- the
        button belongs to that window and dies with it, and the answer can
        arrive after the user has closed it. FRunWins is emptied by
        Notification as the window goes, so it is the test. }
      if FRunWins.ContainsKey(Project) and (Sender is TButton) then
        TButton(Sender).Enabled := True;
      FPendingProject := Project;
      Confirm('Run app',
        Format('This runs a program PasClaw wrote:' + sLineBreak + sLineBreak +
               '  %s' + sLineBreak + sLineBreak +
               'It runs %s.%s' + sLineBreak + sLineBreak + 'Run it?',
          [Cmd, BackendPhrase(Backend),
           IfThenStr(Network <> '',
                     sLineBreak + 'It declares network access to: ' + Network,
                     '')]),
        RunConfirmed);
    end);
end;

procedure TFormMain.RunConfirmed(Sender: TObject);
var
  Project, Err: string;
  Ok: Boolean;
begin
  Project := FPendingProject;
  FPendingProject := '';
  if Project = '' then Exit;
  Ok := False;
  Err := '';
  Async('Run: ' + Project,
    procedure
    var
      Run: TRunRow;
    begin
      { A build step runs before the process starts, so this is the one call
        here that can legitimately take a while. }
      Ok := FClient.RunApp(Project, Run, Err);
    end,
    procedure
    begin
      if not Ok then
      begin
        Say('Could not start it: ' + Err);
        Exit;
      end;
      RefreshRun(Project);
      if FRunTimer <> nil then FRunTimer.Enabled := True;
    end);
end;

procedure TFormMain.RunStopClick(Sender: TObject);
var
  Project: string;
begin
  if not (Sender is TButton) then Exit;
  Project := TButton(Sender).TagString;
  if Project = '' then Exit;
  TButton(Sender).Enabled := False;
  Async('Run: ' + Project,
    procedure
    begin
      FClient.StopApp(Project);
    end,
    procedure
    begin
      if FRunWins.ContainsKey(Project) and (Sender is TButton) then
        TButton(Sender).Enabled := True;
      RefreshRun(Project);
    end);
end;

{ One timer for every Run window: a child's output arrives whenever it
  arrives, and N timers would be N of the same poll. }
procedure TFormMain.RunTimerTick(Sender: TObject);
var
  Key: string;
  Keys: TArray<string>;
  W: TRetroWindow;
begin
  if FRunWins.Count = 0 then
  begin
    if FRunTimer <> nil then FRunTimer.Enabled := False;
    Exit;
  end;
  Keys := FRunWins.Keys.ToArray;
  for Key in Keys do
    if FRunWins.TryGetValue(Key, W) and (W <> nil) then
      RefreshRun(Key);
end;

{ ------------------------------------------------ artifact versions -- }

(*
  Every turn that leaves a runnable app behind adds a card to the chat, and
  the card holds the body THAT turn produced. Scrolling back through a
  conversation is then scrolling back through versions.

  The capture has to happen at the time, because there is nowhere to get it
  from later: the app directory holds one file and each turn overwrites it.
*)
procedure TFormMain.CaptureVersion(const Project, Body: string);
var
  L: TStringList;
begin
  { UI thread: FVersions is the windows' list. The body is read by the
    caller, off this thread. }
  if Body = '' then Exit;
  if not FVersions.TryGetValue(Project, L) or (L = nil) then
  begin
    L := TStringList.Create;
    FVersions.AddOrSetValue(Project, L);
  end;
  { Identical bodies are not a new version -- a turn that talked without
    touching the app should not look like one that rewrote it. }
  if (L.Count > 0) and (L[L.Count - 1] = Body) then Exit;
  L.Add(Body);
end;

procedure TFormMain.AddArtifactCard(const Project: string;
  const App: TAppRow; const Body: string);
var
  Log: TMemo;
  L: TStringList;
  N: Integer;
begin
  if not (App.Exists and App.Ready) then Exit;
  CaptureVersion(Project, Body);
  if not FChatLogs.TryGetValue(Project, Log) or (Log = nil) then Exit;

  N := 0;
  if FVersions.TryGetValue(Project, L) and (L <> nil) then N := L.Count;

  (* The transcript is a TMemo, so a "card" is a line, not a widget. It says
     which version it is, and the Versions button on the chat window opens
     the one you pick. Poorer than the web client's card, honestly -- but a
     line that tells the truth beats a widget that cannot exist in a memo. *)
  Log.Lines.Add('');
  Log.Lines.Add(Format('[%s] %s -- version %d. Use "Versions" to open it.',
                       [App.Kind, App.Name, N]));
end;

procedure TFormMain.ViewVersionClick(Sender: TObject);
var
  Project: string;
  L: TStringList;
  W: TRetroWindow;
  M: TMemo;
  Row: TLayout;
  B: TButton;
  Idx: Integer;
begin
  if not (Sender is TButton) then Exit;
  Project := TButton(Sender).TagString;
  if not FVersions.TryGetValue(Project, L) or (L = nil) or (L.Count = 0) then
  begin
    Say('No earlier versions captured in this conversation yet.');
    Exit;
  end;
  { The most recent EARLIER one -- the current app is already open. }
  Idx := L.Count - 2;
  if Idx < 0 then Idx := 0;
  FVersionBody := L[Idx];
  FVersionProject := Project;

  W := TrackWindow(FDesktop.CreateWindow('Earlier version', 560, 420));
  FVersionWin := W;

  Row := TLayout.Create(W);
  Row.Parent := W.Client;
  Row.Align := TAlignLayout.Bottom;
  Row.Height := 32;

  B := TButton.Create(W);
  B.Parent := Row;
  B.Align := TAlignLayout.Right;
  B.Width := 150;
  B.Margins.Rect := TRectF.Create(4, 3, 6, 3);
  B.Text := 'Restore this version';
  B.TagString := Project;
  B.OnClick := RestoreVersionClick;

  { Source rather than a rendered view. A TWebBrowser can only load a URL,
    and this body is not at one -- writing it to a temp file to render it
    would put model output on disk outside the app directory, which is
    exactly what the containment rules exist to prevent. }
  M := TMemo.Create(W);
  M.Parent := W.Client;
  M.Align := TAlignLayout.Client;
  M.ReadOnly := True;
  M.Text := FVersionBody;
end;

procedure TFormMain.RestoreVersionClick(Sender: TObject);
begin
  if FVersionBody = '' then Exit;
  Confirm('Restore version',
    'Put this version back as the current app?' + sLineBreak +
    'The version on disk now will be replaced.', RestoreConfirmed);
end;

procedure TFormMain.RestoreConfirmed(Sender: TObject);
var
  Project, Body, Err: string;
  Ok: Boolean;
begin
  Project := FVersionProject;
  Body := FVersionBody;
  if (Project = '') or (Body = '') then Exit;
  Ok := False;
  Err := '';
  Async('Versions',
    procedure
    begin
      Ok := FClient.PutAppEntry(Project, Body);
      if not Ok then Err := FClient.LastError;
    end,
    procedure
    begin
      if not Ok then
      begin
        Say('Could not restore it: ' + Err);
        Exit;
      end;
      if FVersionWin <> nil then FVersionWin.Close;
      FVersionWin := nil;
      OpenApp(Project);
    end);
end;

{ -------------------------------------------------- desktop state -- }

(*
  The window layout belongs to the WORKSPACE, and both desktops read the
  same document on the gateway -- so a layout arranged in the web client is
  the layout this one opens with, and switching workspaces really does feel
  like walking into a different room.

  Only windows that can be reconstructed are saved. A progress dialog or a
  confirmation is tied to work that is over; reopening one would be a lie
  about state.
*)
procedure TFormMain.SaveDesktopState;
begin
  { Unnumbered means "wherever we are", which is right for an autosave
    during ordinary work. Switching desks must not use this -- see
    SaveDesktopStateTo. }
  SaveDesktopStateTo(0);
end;

{ The one that must not be deferred: called from FormDestroy, with the
  client's last moments. }
procedure TFormMain.SaveDesktopStateNow;
begin
  SaveDesktopStateTo(0, True);
end;

(* Write the layout to a NAMED desktop.

   Paging desks is save-here-then-switch-there, and "here" stops being
   current the moment the switch lands. Saving to "current" therefore races
   the switch: an autosave queued by the closing windows fires afterwards
   and writes an empty layout over the desk the user just left, which is
   exactly how an arrangement disappears. Naming the number retires the
   question instead of trying to order around it.

   Geometry travels with each window now. Reopening the right windows in
   the wrong places is still losing your desktop, just less obviously. *)
function TFormMain.CaptureDesktopState: string;
var
  Body, Key: string;
  Keys: TArray<string>;
  W: TRetroWindow;
  First: Boolean;

  procedure Add(const Fn, Arg: string; Win: TRetroWindow);
  begin
    if not First then Body := Body + ',';
    First := False;
    Body := Body + '{"fn":"' + Fn + '","arg":"' + JsonStr(Arg) + '"';
    if Win <> nil then
      Body := Body + Format(',"x":%d,"y":%d,"w":%d,"h":%d',
        [Round(Win.Position.X), Round(Win.Position.Y),
         Round(Win.Width), Round(Win.Height)]);
    Body := Body + '}';
  end;

begin
  Result := '';
  if FClient = nil then Exit;
  Body := '';
  First := True;
  if FTreeWin    <> nil then Add('projects', '', FTreeWin);
  if FLibraryWin <> nil then Add('library', '', FLibraryWin);
  if FFilesWin   <> nil then Add('files', FFilesDir.Path, FFilesWin);
  if FBrowserWin <> nil then Add('browser', FCurrentPage, FBrowserWin);
  if FLogWin     <> nil then Add('log', '', FLogWin);
  if FNeedsWin   <> nil then Add('needs', '', FNeedsWin);
  if FAgentsWin  <> nil then Add('agents', '', FAgentsWin);
  if FConsoleWin <> nil then Add('console', '', FConsoleWin);
  for Key in FFactories.Keys.ToArray do
    Add('factory', Key, TFactoryView(FFactories[Key]).Win);
  Keys := FChatWins.Keys.ToArray;
  for Key in Keys do
    if FChatWins.TryGetValue(Key, W) and (W <> nil) then
    begin
      if Key = ShellChatKey then Add('shell', '', W)
      else Add('chat', Key, W);
    end;
  Keys := FAppWins.Keys.ToArray;
  for Key in Keys do
    if FAppWins.TryGetValue(Key, W) and (W <> nil) then Add('app', Key, W);
  Keys := FRunWins.Keys.ToArray;
  for Key in Keys do
    if FRunWins.TryGetValue(Key, W) and (W <> nil) then Add('run', Key, W);
  { A task's window, by "project/task" -- it reads everything again when it
    opens. Not its form: an unsaved edit is not something a layout can hold. }
  Keys := FTaskWins.Keys.ToArray;
  for Key in Keys do
    if (Copy(Key, 1, 5) <> 'form:') and FTaskWins.TryGetValue(Key, W) and
       (W <> nil) then
      Add('task', Key, W);
  Result := '{"v":1,"client":"fmx","windows":[' + Body + ']}';
end;

(* Send a captured layout.

   Walking the windows has to happen on the UI thread; sending the result
   does not, and this fires from the event timer every time the layout is
   dirty -- a blocking PUT on a beat, which is a stutter you feel while
   dragging a window, exactly when you are least willing to.

   SERIALISED, not merely asynchronous. Consecutive dirty ticks against a
   slow gateway would otherwise put several writes on the wire at once, and
   the route has no ordering token -- so an older PUT finishing last would
   persist window positions the user had already moved away from, and the
   next launch would restore them. One in flight; a save requested meanwhile
   replaces the pending body rather than joining a queue, because only the
   most recent layout is worth writing.

   Teardown is the exception: the client is about to be freed and there is
   no "later" left, so that one call waits. *)
procedure TFormMain.SaveDesktopStateTo(Desk: Integer; Sync: Boolean = False);
var
  Body: string;
begin
  Body := CaptureDesktopState;
  if (Body = '') or (FClient = nil) then Exit;
  { what a later move is measured against }
  FPlacesSaved := Body;

  if Sync then
  begin
    FClient.SetDesktopStateFor(Desk, Body);
    Exit;
  end;

  if FStateBusy then
  begin
    { Supersede whatever was waiting: an intermediate arrangement nobody
      ever saw again is not worth a round trip. }
    FStatePendingBody := Body;
    FStatePendingDesk := Desk;
    FStatePending := True;
    Exit;
  end;
  FStateBusy := True;
  Async('Desktop state',
    procedure
    begin
      FClient.SetDesktopStateFor(Desk, Body);
    end,
    procedure
    begin
      FStateBusy := False;
      if not FStatePending then Exit;
      FStatePending := False;
      { Whatever arrived while that one was on the wire, sent now -- and
        through this same path, so a third change during THIS write
        supersedes again rather than stacking. }
      SendDesktopState(FStatePendingDesk, FStatePendingBody);
    end);
end;

{ The send half on its own, for the deferred write above. }
procedure TFormMain.SendDesktopState(Desk: Integer; const Body: string);
begin
  if (FClient = nil) or (Body = '') then Exit;
  if FStateBusy then
  begin
    FStatePendingBody := Body;
    FStatePendingDesk := Desk;
    FStatePending := True;
    Exit;
  end;
  FStateBusy := True;
  Async('Desktop state',
    procedure
    begin
      FClient.SetDesktopStateFor(Desk, Body);
    end,
    procedure
    begin
      FStateBusy := False;
      if not FStatePending then Exit;
      FStatePending := False;
      SendDesktopState(FStatePendingDesk, FStatePendingBody);
    end);
end;

procedure TFormMain.RestoreDesktopState;
var
  State: string;
begin
  if FClient = nil then Exit;
  State := '';
  Async('Desktop state',
    procedure
    begin
      State := FClient.DesktopState;
    end,
    procedure
    begin
      RestoreDesktopStateFrom(State);
    end);
end;

procedure TFormMain.RestoreDesktopStateFrom(const State: string);
var
  Fn, Arg, Geo: string;
  P, Q, R, Brace: Integer;
  Opened: TRetroWindow;

  { One integer field out of the record we are standing in. Absent means
    "wherever the window manager wants it", which is what a layout saved
    before geometry existed gets. }
  function GeoInt(const Name: string; Def: Integer): Integer;
  var
    A, B: Integer;
  begin
    Result := Def;
    A := Pos('"' + Name + '":', Geo);
    if A = 0 then Exit;
    Inc(A, Length(Name) + 3);
    B := A;
    while (B <= Length(Geo)) and
          (CharInSet(Geo[B], ['0'..'9', '-'])) do Inc(B);
    if B > A then Result := StrToIntDef(Copy(Geo, A, B - A), Def);
  end;

  (* Onto the desktop there is now: a layout saved with a larger window,
     or on a larger screen, is not a reason to open a window where its
     title bar cannot be reached. *)
  procedure PlaceIt(W: TRetroWindow);
  var
    X, Y, Wd, Ht: Integer;
    Box: TDeskBox;
  begin
    if W = nil then Exit;
    X  := GeoInt('x', -1);
    Y  := GeoInt('y', -1);
    Wd := GeoInt('w', -1);
    Ht := GeoInt('h', -1);
    if (Wd > 40) and (Ht > 40) and (X >= 0) and (Y >= 0) then
    begin
      Box := DeskClampBox(DeskBox(X, Y, Wd, Ht), DesktopArea, WinMinW, WinMinH);
      W.Width  := Box.W;
      W.Height := Box.H;
      W.Position.Point := PointF(Box.X, Box.Y);
      Exit;
    end;
    if (Wd > 40) and (Ht > 40) then
    begin
      W.Width  := Wd;
      W.Height := Ht;
    end;
    if (X >= 0) and (Y >= 0) then
      W.Position.Point := PointF(X, Y);
  end;

  (* An app's window does not exist yet when OpenApp returns -- its
     manifest is fetched first -- so there was nothing to place, the
     record's numbers were dropped, and the window then opened wherever
     the cascade had got to and saved THAT over the layout. The place is
     handed to the window's builder instead (PlaceAppWindow). *)
  procedure KeepAppPlace(const Project: string);
  var
    X, Y, Wd, Ht: Integer;
  begin
    X  := GeoInt('x', -1);
    Y  := GeoInt('y', -1);
    Wd := GeoInt('w', -1);
    Ht := GeoInt('h', -1);
    if (Wd > 40) and (Ht > 40) and (X >= 0) and (Y >= 0) then
      FAppGeo.AddOrSetValue(Project, DeskBoxToText(DeskBox(X, Y, Wd, Ht)));
  end;

begin
  if (State = '') or (Pos('"windows"', State) = 0) then Exit;

  (* Hand-scan rather than parse. The client library has a JSON parser and
     this could use it -- but the shape here is fixed and flat, and one
     malformed layout must not be able to stop the desktop from opening. *)
  FRestoring := True;
  try
    P := 1;
    repeat
      P := PosEx('{"fn":"', State, P);
      if P = 0 then Break;
      Inc(P, 7);
      Q := PosEx('"', State, P);
      if Q = 0 then Break;
      Fn := Copy(State, P, Q - P);

      Arg := '';
      P := PosEx('"arg":"', State, Q);
      if P > 0 then
      begin
        Inc(P, 7);
        Q := PosEx('"', State, P);
        if Q > 0 then
        begin
          Arg := Copy(State, P, Q - P);
          P := Q;
        end;
      end
      else
        P := Q;

      { The rest of this record is where the window goes. Bounded to the
        record we are in so the next window's numbers cannot be read as
        this one's. }
      Brace := PosEx('}', State, P);
      R := PosEx('{"fn":"', State, P);
      if (R > 0) and ((Brace = 0) or (R < Brace)) then Brace := R;
      if Brace > P then Geo := Copy(State, P, Brace - P) else Geo := '';

      Opened := nil;
      if Fn = 'library' then begin OpenLibrary; Opened := FLibraryWin; end
      else if Fn = 'projects' then begin OpenTree; Opened := FTreeWin; end
      else if Fn = 'files' then
      begin
        { The saved directory, not the default one. }
        if Arg <> '' then FFilesDir.Path := Arg;
        OpenFiles;
        Opened := FFilesWin;
      end
      else if Fn = 'log' then begin OpenLog; Opened := FLogWin; end
      else if Fn = 'needs' then begin OpenNeedsYou; Opened := FNeedsWin; end
      else if Fn = 'agents' then begin OpenAgents; Opened := FAgentsWin; end
      else if Fn = 'console' then begin OpenConsole; Opened := FConsoleWin; end
      else if (Fn = 'factory') and (Arg <> '') then
      begin
        OpenFactory(Arg);
        if FFactories.ContainsKey(Arg) then
          Opened := TFactoryView(FFactories[Arg]).Win
        else
          Opened := nil;
      end
      else if Fn = 'shell' then
      begin
        OpenShell;
        if not FChatWins.TryGetValue(ShellChatKey, Opened) then Opened := nil;
      end
      else if Fn = 'browser' then begin OpenBrowser(Arg); Opened := FBrowserWin; end
      else if (Fn = 'chat') and (Arg <> '') then
      begin
        OpenChat(Arg);
        if not FChatWins.TryGetValue(Arg, Opened) then Opened := nil;
      end
      else if (Fn = 'app') and (Arg <> '') then
      begin
        KeepAppPlace(Arg);
        OpenApp(Arg);
        if not FAppWins.TryGetValue(Arg, Opened) then Opened := nil;
      end
      else if (Fn = 'run') and (Arg <> '') then
      begin
        OpenRun(Arg);
        if not FRunWins.TryGetValue(Arg, Opened) then Opened := nil;
      end
      else if (Fn = 'task') and (Pos('/', Arg) > 1) then
      begin
        OpenTaskDetail(Copy(Arg, 1, Pos('/', Arg) - 1),
                       Copy(Arg, Pos('/', Arg) + 1, MaxInt));
        if not FTaskWins.TryGetValue(Arg, Opened) then Opened := nil;
      end;
      if Opened <> nil then FRestoredAnything := True;
      PlaceIt(Opened);
    until P = 0;
  finally
    FRestoring := False;
  end;
  { what a later move is measured against: the layout as it was restored }
  FPlacesSaved := CaptureDesktopState;
  FPlacesSeen := FPlacesSaved;
end;

{ ---------------------------------------------------------- browser -- }

(*
  Browser -- a question in, a page out.

  Two buttons because they are two different acts. Search is one pass and
  comes back quickly. Research is the named three-phase mode -- plan the
  sub-questions, read several independent sources, synthesise -- which runs
  for minutes and therefore narrates.
*)
procedure TFormMain.OpenBrowser(const PageId: string);
var
  Bar: TLayout;
  Host: TLayout;
  Snap: TImage;
begin
  if FBrowserWin <> nil then
  begin
    FBrowserWin.Restore;
    if PageId <> '' then ShowPage(PageId);
    Exit;
  end;
  FBrowserWin := TrackWindow(FDesktop.CreateWindow('Browser', 620, 460));
  FBrowserWin.OnActiveChanged := BrowserActiveChanged;

  Bar := TLayout.Create(FBrowserWin);
  Bar.Parent := FBrowserWin.Client;
  Bar.Align := TAlignLayout.Top;
  Bar.Height := 30;

  FBrowserSearch := TButton.Create(FBrowserWin);
  FBrowserSearch.Parent := Bar;
  FBrowserSearch.Align := TAlignLayout.Right;
  FBrowserSearch.Width := 70;
  FBrowserSearch.Margins.Rect := TRectF.Create(0, 3, 3, 3);
  FBrowserSearch.Text := 'Search';
  FBrowserSearch.OnClick := BrowserSearchClick;

  FBrowserDeep := TButton.Create(FBrowserWin);
  FBrowserDeep.Parent := Bar;
  FBrowserDeep.Align := TAlignLayout.Right;
  FBrowserDeep.Width := 80;
  FBrowserDeep.Margins.Rect := TRectF.Create(0, 3, 3, 3);
  FBrowserDeep.Text := 'Research';
  FBrowserDeep.Hint := 'Plan, read several sources, and write a longer sourced report';
  FBrowserDeep.OnClick := BrowserDeepClick;

  FBrowserPromote := TButton.Create(FBrowserWin);
  FBrowserPromote.Parent := Bar;
  FBrowserPromote.Align := TAlignLayout.Right;
  FBrowserPromote.Width := 110;
  FBrowserPromote.Margins.Rect := TRectF.Create(0, 3, 3, 3);
  FBrowserPromote.Text := 'Make interactive';
  FBrowserPromote.Enabled := False;
  FBrowserPromote.OnClick := BrowserPromoteClick;

  FBrowserNew := TButton.Create(FBrowserWin);
  FBrowserNew.Parent := Bar;
  FBrowserNew.Align := TAlignLayout.Right;
  FBrowserNew.Width := 44;
  FBrowserNew.Margins.Rect := TRectF.Create(0, 3, 3, 3);
  FBrowserNew.Text := 'New';
  FBrowserNew.Hint := 'Open an empty tab -- the next question starts a new page';
  FBrowserNew.OnClick := BrowserNewTabClick;

  FBrowserQuery := TEdit.Create(FBrowserWin);
  FBrowserQuery.Parent := Bar;
  FBrowserQuery.Align := TAlignLayout.Client;
  FBrowserQuery.Margins.Rect := TRectF.Create(3, 3, 3, 3);
  FBrowserQuery.TextPrompt := 'Ask anything -- the answer comes back as a page';

  if FBrowserTabPages = nil then FBrowserTabPages := TStringList.Create;
  FBrowserTabPages.Clear;
  FBrowserTabs := TTabControl.Create(FBrowserWin);
  FBrowserTabs.Parent := FBrowserWin.Client;
  FBrowserTabs.Align := TAlignLayout.Top;
  FBrowserTabs.Height := 26;
  FBrowserTabs.TabPosition := TTabPosition.Top;
  FBrowserTabs.OnChange := BrowserTabChange;

  FBrowserStatus := TLabel.Create(FBrowserWin);
  FBrowserStatus.Parent := FBrowserWin.Client;
  FBrowserStatus.Align := TAlignLayout.Bottom;
  FBrowserStatus.Height := 20;
  FBrowserStatus.Margins.Rect := TRectF.Create(6, 0, 6, 2);
  FBrowserStatus.Text := '';

  Host := TLayout.Create(FBrowserWin);
  Host.Parent := FBrowserWin.Client;
  Host.Align := TAlignLayout.Client;

  { Same snapshot trick the app windows use: TWebBrowser is a native control
    that draws above all FMX content, so an inactive window has to show a
    picture of itself instead. }
  Snap := TImage.Create(FBrowserWin);
  Snap.Parent := Host;
  Snap.Align := TAlignLayout.Client;
  Snap.WrapMode := TImageWrapMode.Stretch;
  Snap.Visible := False;

  FBrowserView := TWebBrowser.Create(FBrowserWin);
{$IFDEF MSWINDOWS}
  FBrowserView.WindowsEngine := TWindowsEngine.EdgeIfAvailable;  { before Parent }
{$ENDIF}
  FBrowserView.Parent := Host;
  FBrowserView.Align := TAlignLayout.Client;
  TrackBrowser(FBrowserView, Snap);
  MarkLayoutDirty;

  NewBrowserTab('New tab');
  if PageId <> '' then ShowPage(PageId);
end;

(* Add a tab and select it. The tab items hold no content -- the single
   browser below them does -- so this is bookkeeping plus a caption. *)
function TFormMain.NewBrowserTab(const Caption: string): Integer;
var
  Item: TTabItem;
begin
  Result := -1;
  if (FBrowserTabs = nil) or (FBrowserTabPages = nil) then Exit;
  FBrowserSwitching := True;
  try
    Item := FBrowserTabs.Add;
    Item.Text := Caption;
    FBrowserTabPages.Add('');
    FBrowserTabs.ActiveTab := Item;
    Result := FBrowserTabs.TabCount - 1;
  finally
    FBrowserSwitching := False;
  end;
end;

{ True when this tab is holding nothing, so something new may take it over
  rather than pushing another tab onto the strip. }
function TFormMain.TabIsEmpty(Index: Integer): Boolean;
begin
  Result := (FBrowserTabPages <> nil) and (Index >= 0) and
            (Index < FBrowserTabPages.Count) and (FBrowserTabPages[Index] = '');
end;

{ What an empty tab looks like. Shared by New and by selecting one, which
  is what stopped the two from drifting apart. }
procedure TFormMain.ShowBlankTab;
begin
  FCurrentPage := '';
  if FBrowserView <> nil then
    ShowHtml(FBrowserView, 'browser',
      ChatDocumentHTML('<p>Ask a question. The answer comes back as a page.</p>',
        StyleColor('face', '#c0c0c0'), StyleColor('text', '#000000'),
        StyleColor('titleA', '#000080'), StyleColor('light', '#e8e8e8')));
  if FBrowserPromote <> nil then FBrowserPromote.Enabled := False;
  if FBrowserStatus <> nil then FBrowserStatus.Text := '';
  if FBrowserWin <> nil then FBrowserWin.Caption := 'Browser';
end;

procedure TFormMain.BrowserNewTabClick(Sender: TObject);
begin
  NewBrowserTab('New tab');
  ShowBlankTab;
  if FBrowserQuery <> nil then FBrowserQuery.SetFocus;
end;

procedure TFormMain.BrowserTabChange(Sender: TObject);
var
  I: Integer;
  Target, Path: string;
begin
  { Ignore the change we caused ourselves while building a tab. }
  if FBrowserSwitching then Exit;
  if (FBrowserTabs = nil) or (FBrowserTabPages = nil) then Exit;
  I := FBrowserTabs.TabIndex;
  if (I < 0) or (I >= FBrowserTabPages.Count) then Exit;
  Target := FBrowserTabPages[I];
  if Target = '' then
  begin
    { Clear the VIEW too, not just the bookkeeping. Leaving the last page
      on screen under an empty tab meant the user could ask a follow-up
      while apparently looking at that page, and get a new topic instead --
      the one thing tabs exist to make unambiguous. }
    ShowBlankTab;
    Exit;
  end;
  if Copy(Target, 1, 5) = 'file:' then
  begin
    { A file tab re-reads on selection rather than caching the markup: it is
      one small read through the gateway, and a file that changed on disk
      should show what it says now. }
    Path := Copy(Target, 6, MaxInt);
    ShowFileInBrowser(Path, ExtractFileName(Path));
    Exit;
  end;
  if Copy(Target, 1, 5) = 'page:' then Target := Copy(Target, 6, MaxInt);
  ShowPage(Target);
end;

(* Put a finished page in the tab that asked for it.

   Selecting that tab as well, deliberately: the answer is what the user
   asked for and hiding it in a background tab to avoid disturbing them
   would be its own surprise. What must NOT happen is the result landing in
   a tab that asked something else. When the tab is gone -- closed while the
   turn ran -- the page still opens, in whatever is current, rather than
   being thrown away. *)
procedure TFormMain.ShowPageInTab(const PageId: string; TabIndex: Integer);
begin
  if (FBrowserTabs <> nil) and (TabIndex >= 0) and
     (TabIndex < FBrowserTabs.TabCount) and
     (FBrowserTabs.TabIndex <> TabIndex) then
  begin
    FBrowserSwitching := True;      { this is not a user tab change }
    try
      FBrowserTabs.TabIndex := TabIndex;
    finally
      FBrowserSwitching := False;
    end;
  end;
  ShowPage(PageId);
end;

(* Show a local .html in the CURRENT tab.

   Read THROUGH the gateway and handed to the browser as markup. Path is a
   path on the gateway's filesystem, which is only also this machine's when
   the gateway happens to be local -- point PASCLAW_GATEWAY at another box
   and a file:// URL asks the local browser for a file that is not there.
   Going through /v1/fs keeps remote gateways working, carries the bearer
   token the browser control cannot set, and sidesteps escaping every space
   and hash in the path into a URL.

   The tab REMEMBERS the path, not the markup, so coming back to this tab
   re-reads the file. FCurrentPage is cleared because this is not a page:
   "Make interactive" and follow-up revision both act on a page id, and a
   file must not inherit whichever one was last shown. *)
procedure TFormMain.ShowFileInBrowser(const Path, Name: string);
var
  Body, Err: string;
  Binary, Truncated, Ok: Boolean;
begin
  if FBrowserView = nil then Exit;

  (* Clear the page state FIRST, and unconditionally.

     A file that has been deleted, renamed or made unreadable since its tab
     was opened used to return early -- so selecting the tab left the
     PREVIOUS tab's document on screen, with FCurrentPage still naming it.
     Asking a follow-up then revised a page the user was not looking at,
     from a tab that was showing a file. That is precisely the ambiguity
     tabs exist to remove.

     Cleared before the read rather than after it, and for the same reason:
     the read is a round trip now, and a page that stayed revisable for the
     length of it would be the same bug with a shorter window. *)
  FCurrentPage := '';
  if FBrowserPromote <> nil then FBrowserPromote.Enabled := False;
  if FBrowserWin <> nil then FBrowserWin.Caption := Name;
  { The tab owns this path from here, whatever the read says. }
  SetFileTab(Path, Name);

  Body := '';
  Err := '';
  Ok := False;
  Binary := False;
  Truncated := False;
  Async('Files',
    procedure
    begin
      Ok := FClient.ReadFile_(Path, Body, Binary, Truncated);
      if not Ok then Err := FClient.LastError;
    end,
    procedure
    begin
      if not WindowAlive(FBrowserWin) then Exit;
      if FBrowserView = nil then Exit;
      { The user may have changed tabs while this was in flight; an answer
        about a file nobody is looking at must not paint over the one they
        are. }
      if not TabHoldsFile(Path) then Exit;

      if not Ok then
      begin
        Say('Could not read ' + Name + ': ' + Err);
        { Say what happened IN the tab, rather than leaving the last document
          standing as if it were this one. The tab keeps its path, so
          reselecting it -- or fixing the file -- tries again. }
        ShowHtml(FBrowserView, 'browser',
          ChatDocumentHTML('<p><b>' + HtmlEscape(Name) +
            '</b> could not be read.</p><p>' + HtmlEscape(Err) + '</p><p>' +
            HtmlEscape(Path) + '</p>',
            StyleColor('face', '#c0c0c0'), StyleColor('text', '#000000'),
            StyleColor('titleA', '#000080'), StyleColor('light', '#e8e8e8')));
        if FBrowserStatus <> nil then
          FBrowserStatus.Text := Path + '  [unreadable]';
        Exit;
      end;

      { The base URL LoadFromStrings took is gone, and was already inert:
        WebView2 loads a string into an opaque origin, so a document's
        relative images and stylesheets never resolved under Edge anyway. }
      ShowHtml(FBrowserView, 'browser', Body);
      if FBrowserStatus <> nil then
      begin
        if Truncated then FBrowserStatus.Text := Path + '  [truncated]'
        else FBrowserStatus.Text := Path;
      end;
    end);
end;

{ True when the tab in front is the one that asked for this file. }
function TFormMain.TabHoldsFile(const Path: string): Boolean;
var
  I: Integer;
begin
  Result := False;
  if (FBrowserTabs = nil) or (FBrowserTabPages = nil) then Exit;
  I := FBrowserTabs.TabIndex;
  if (I < 0) or (I >= FBrowserTabPages.Count) then Exit;
  Result := FBrowserTabPages[I] = 'file:' + Path;
end;

procedure TFormMain.SetFileTab(const Path, Name: string);
var
  I: Integer;
begin
  if (FBrowserTabs = nil) or (FBrowserTabPages = nil) then Exit;
  I := FBrowserTabs.TabIndex;
  if (I < 0) or (I >= FBrowserTabPages.Count) then Exit;
  FBrowserTabPages[I] := 'file:' + Path;
  if I < FBrowserTabs.TabCount then
    FBrowserTabs.Tabs[I].Text := Copy(Name, 1, 22);
end;

procedure TFormMain.ShowPage(const PageId: string);
var
  Pages: TPageRows;
  I, Tab: Integer;
begin
  FCurrentPage := PageId;
  if FBrowserView <> nil then
    FBrowserView.URL := FClient.PageURL(PageId);
  if FBrowserPromote <> nil then FBrowserPromote.Enabled := PageId <> '';

  { The active tab now holds this page, so switching away and back returns
    to it and a follow-up question knows what it is revising. }
  if (FBrowserTabs <> nil) and (FBrowserTabPages <> nil) then
  begin
    I := FBrowserTabs.TabIndex;
    if (I >= 0) and (I < FBrowserTabPages.Count) then
    begin
      if PageId = '' then FBrowserTabPages[I] := ''
      else FBrowserTabPages[I] := 'page:' + PageId;
    end;
  end;

  (* The sources strip, echoed into the status bar. A page that could not be
     grounded says so on its face; saying it here too means the user sees it
     without scrolling to the footer.

     This is a whole page listing fetched to read one row out of it, and it
     ran on every page view. Off-thread now, and the browser is already
     loading the document while it goes -- which is the right order anyway:
     the page appears first, its provenance a moment later. *)
  Tab := -1;
  if FBrowserTabs <> nil then Tab := FBrowserTabs.TabIndex;
  SetLength(Pages, 0);
  Async('Browser',
    procedure
    begin
      Pages := FClient.Pages;
    end,
    procedure
    var
      J, N: Integer;
    begin
      if not WindowAlive(FBrowserWin) then Exit;
      { The user may have moved on while the listing was in flight; a strip
        about a page nobody is looking at is worse than none. }
      if FCurrentPage <> PageId then Exit;
      N := -1;
      for J := 0 to High(Pages) do
        if Pages[J].Id = PageId then
        begin
          N := Pages[J].SourceCount;
          FBrowserWin.Caption := Pages[J].Title;
          { Name the tab after the page, trimmed -- a tab strip of full
            titles is a tab strip you cannot read. }
          if (FBrowserTabs <> nil) and (Tab >= 0) and
             (Tab < FBrowserTabs.TabCount) then
            FBrowserTabs.Tabs[Tab].Text := Copy(Pages[J].Title, 1, 22);
          Break;
        end;
      if FBrowserStatus = nil then Exit;
      if N < 0 then FBrowserStatus.Text := ''
      else if N = 0 then FBrowserStatus.Text := 'UNGROUNDED -- no sources'
      else FBrowserStatus.Text := Format('GROUNDED -- %d source(s)', [N]);
    end);
end;

(*
  Ask for a page, off the UI thread.

  This HAS to be threaded. The gateway holds the request open for the whole
  turn -- minutes, for research -- and Indy's client blocks. Doing it inline
  would freeze the form, which means the progress dialog this mode exists to
  show could never repaint: the user would get a frozen window with a stale
  label, which is worse than no dialog at all.

  So: the request runs on its own thread, the event timer keeps painting
  progress on the main one, and the result is marshalled back with
  TThread.Queue.
*)
procedure TFormMain.RunPageQuery(Kind: TPageKindSel);
var
  Query, Revise, Id, Err: string;
  Deep, Ok: Boolean;
  FromTab: Integer;
begin
  if FBrowserQuery = nil then Exit;
  Query := Trim(FBrowserQuery.Text);
  if Query = '' then Exit;
  Deep := Kind = pkeResearch;

  (* A question asked with a page open is a follow-up to THAT page, and the
     answer belongs to the TAB it was asked from.

     Both captured here, on the UI thread. A research turn runs for minutes
     and the user is free to switch tabs or open a new one meanwhile;
     capturing only the page meant the result landed in whatever tab
     happened to be in front when it arrived, replacing an unrelated page
     and leaving the next follow-up revising the wrong one. *)
  Revise := FCurrentPage;
  FromTab := -1;
  if FBrowserTabs <> nil then FromTab := FBrowserTabs.TabIndex;

  FBrowserSearch.Enabled := False;
  FBrowserDeep.Enabled := False;
  if Deep then
  begin
    FProgressLine := 'Planning...';
    ShowProgress('Deep research', Query);
  end
  else if FBrowserStatus <> nil then
  begin
    if Revise <> '' then
      FBrowserStatus.Text := 'Revising this page...'
    else
      FBrowserStatus.Text := 'Searching...';
  end;

  Id := '';
  Err := '';
  Ok := False;
  Async(IfThenStr(Kind = pkeResearch, 'Browser (research)', 'Browser'),
    procedure
    begin
      { Revise is the page in the tab this question was asked from. An empty
        tab means a new page, which is what New is for. }
      Ok := FClient.CreatePageOfKind(Query, Kind, Revise, Id);
      if not Ok then Err := FClient.LastError;
    end,
    procedure
    begin
      CloseProgress;
      if FBrowserSearch <> nil then FBrowserSearch.Enabled := True;
      if FBrowserDeep <> nil then FBrowserDeep.Enabled := True;
      if Ok then
        ShowPageInTab(Id, FromTab)
      else if FBrowserStatus <> nil then
        FBrowserStatus.Text := 'Could not produce a page: ' + Err;
    end);
end;

procedure TFormMain.BrowserSearchClick(Sender: TObject);
begin
  RunPageQuery(pkeSearch);
end;

(* Research opens a CONVERSATION, not a progress box.

   Search is "question in, page out" -- seconds, one shot, and the little
   dialog suits it. Research is the other thing entirely: it plans, reads
   several sources and synthesises, running for minutes and narrating as it
   goes. That is a conversation with a long first turn, and a modal box that
   disappears when it finishes throws away the narration along with any
   ability to ask a follow-up.

   So the report lands in a chat window: the plan and each step arrive as
   they happen, the finished page arrives as a line you can click, and the
   next question continues from there rather than starting over. *)
procedure TFormMain.BrowserDeepClick(Sender: TObject);
var
  Query: string;
begin
  if FBrowserQuery = nil then Exit;
  Query := Trim(FBrowserQuery.Text);
  if Query = '' then Exit;
  FBrowserQuery.Text := '';
  StartResearch(Query, FCurrentPage);
end;

procedure TFormMain.StartResearch(const Query, RevisePageId: string);
var
  Log: TMemo;
  Id, Err: string;
  Ok: Boolean;
begin
  FResearchKey := ResearchChatKey;
  OpenChat(FResearchKey);
  AppendTurn(FResearchKey, 'user', Query);
  if RevisePageId <> '' then
    AppendTurn(FResearchKey, 'tool',
      'revising the open page rather than starting a new one')
  else
    AppendTurn(FResearchKey, 'tool', 'planning');
  RenderTranscript(FResearchKey);

  { The live view carries the narration while the turn runs. }
  if FChatLogs.TryGetValue(FResearchKey, Log) and (Log <> nil) then
  begin
    Log.Text := '';
    Log.Lines.Add('> ' + Query);
    Log.Lines.Add('');
  end;
  ShowStreaming(FResearchKey, True);
  FResearchRunning := True;
  FResearchStarted := Now;
  { the window's status row: "Researching..." and the minutes it takes }
  PaintChatStatuses;
  FProgressLine := 'Planning...';

  Id := '';
  Err := '';
  Ok := False;
  { Through the shared helper rather than a hand-rolled thread. Research is
    the LONGEST call the desktop makes -- minutes -- so it is the one that
    most needs to be counted at teardown: closing the window mid-turn used
    to free the client out from under it. }
  Async('Research',
    procedure
    begin
      Ok := FClient.CreatePageOfKind(Query, pkeResearch, RevisePageId, Id);
      if not Ok then Err := FClient.LastError;
    end,
    procedure
    begin
      FResearchRunning := False;
      PaintChatStatuses;
      if Ok then
      begin
        AppendTurn(FResearchKey, 'assistant',
          'The report is ready: **' + Query + '**' + sLineBreak +
          sLineBreak + 'It is open in the Browser. Ask another ' +
          'question here and it revises that report.');
        FResearchPage := Id;
        OpenBrowser(Id);
      end
      else
        AppendTurn(FResearchKey, 'toolerr',
          'the research turn failed: ' + Err);
      RenderTranscript(FResearchKey);
      ShowStreaming(FResearchKey, False);
    end);
end;

(* "Make interactive" -- the page becomes an app you own.

   A copy, deliberately: a page is the record of an answer at a time, so
   editing it in place would falsify the history. The page stays in the
   Library; the app is the part that changes. *)
procedure TFormMain.BrowserPromoteClick(Sender: TObject);
var
  Project, PageId, Err: string;
  Ok: Boolean;
begin
  if FCurrentPage = '' then Exit;
  PageId := FCurrentPage;
  Project := '';
  Err := '';
  Ok := False;
  if FBrowserPromote <> nil then FBrowserPromote.Enabled := False;
  if FBrowserStatus <> nil then FBrowserStatus.Text := 'Making it a project...';
  { Copying a page into a new project writes files and seeds a manifest --
    server-side work, not a lookup. }
  Async('Browser',
    procedure
    begin
      Ok := FClient.PromotePage(PageId, Project);
      if not Ok then Err := FClient.LastError;
    end,
    procedure
    begin
      if not WindowAlive(FBrowserWin) then Exit;
      if FBrowserPromote <> nil then FBrowserPromote.Enabled := True;
      if not Ok then
      begin
        if FBrowserStatus <> nil then
          FBrowserStatus.Text := 'Could not promote it: ' + Err;
        Exit;
      end;
      RefreshProjects;
      OpenApp(Project);
      if FBrowserStatus <> nil then
        FBrowserStatus.Text := 'Now a project: ' + Project +
                               ' -- ask PasClaw to change it';
    end);
end;

procedure TFormMain.ShowProgress(const Caption, Text_: string);
var
  L: TLabel;
begin
  CloseProgress;
  FProgressWin := TrackWindow(FDesktop.CreateWindow(Caption, 360, 150));
  FProgressWin.ShowMax := False;
  FProgressWin.ShowMin := False;
  FProgressWin.Sizeable := False;

  L := TLabel.Create(FProgressWin);
  L.Parent := FProgressWin.Client;
  L.Align := TAlignLayout.Top;
  L.Height := 44;
  L.Margins.Rect := TRectF.Create(10, 10, 10, 0);
  L.Text := Text_;
  L.WordWrap := True;

  FProgressText := TLabel.Create(FProgressWin);
  FProgressText.Parent := FProgressWin.Client;
  FProgressText.Align := TAlignLayout.Client;
  FProgressText.Margins.Rect := TRectF.Create(10, 4, 10, 10);
  FProgressText.Text := FProgressLine;
  FProgressText.WordWrap := True;
end;

procedure TFormMain.CloseProgress;
begin
  { Close, not Free: the desktop owns its windows and RemoveWindow is what
    unhooks one properly. Notification clears the fields when it goes. }
  if FProgressWin <> nil then
    FProgressWin.Close;
  FProgressWin := nil;
  FProgressText := nil;
end;

procedure TFormMain.BrowserClick(Sender: TObject);
begin
  OpenBrowser('');
end;

{ ------------------------------------------------------------ files -- }

(*
  File Manager -- the workspace directory, as a directory.

  The plan's "files are alive": the agent's own working files sit on the
  desktop rather than behind a tool call. Read-only on purpose. /v1/fs is
  sandbox-checked and filters secret-bearing files (config.json, .env, TLS
  keys) server-side, so this window shows exactly what the operator surface
  is willing to show -- and a browse window is not the place to invent a
  delete button.
*)
procedure TFormMain.OpenFiles;
var
  Bar: TLayout;
  B: TButton;
begin
  SetClientContext('Files');
  if FFilesWin <> nil then
  begin
    FFilesWin.Restore;
    Exit;
  end;
  FFilesWin := TrackWindow(FDesktop.CreateWindow('File Manager', 560, 400));

  Bar := TLayout.Create(FFilesWin);
  Bar.Parent := FFilesWin.Client;
  Bar.Align := TAlignLayout.Top;
  Bar.Height := 30;

  B := TButton.Create(FFilesWin);
  B.Parent := Bar;
  B.Align := TAlignLayout.Left;
  B.Width := 50;
  B.Margins.Rect := TRectF.Create(3, 3, 0, 3);
  B.Text := 'Up';
  B.OnClick := FilesUpClick;

  B := TButton.Create(FFilesWin);
  B.Parent := Bar;
  B.Align := TAlignLayout.Left;
  B.Width := 84;
  B.Margins.Rect := TRectF.Create(3, 3, 0, 3);
  B.Text := 'Workspace';
  B.OnClick := FilesHomeClick;

  FFilesPath := TEdit.Create(FFilesWin);
  FFilesPath.Parent := Bar;
  FFilesPath.Align := TAlignLayout.Client;
  FFilesPath.Margins.Rect := TRectF.Create(3, 3, 3, 3);
  FFilesPath.OnKeyDown := FilesPathKey;

  FFilesList := TListBox.Create(FFilesWin);
  FFilesList.Parent := FFilesWin.Client;
  FFilesList.Align := TAlignLayout.Client;
  FFilesList.OnDblClick := FilesOpenSel;
  MarkLayoutDirty;

  { Empty path = "wherever you think I should start". The gateway answers
    with the workspace when it can read it, which is the useful default on a
    fresh install where nothing else exists yet. }
  FilesShow('');
end;

procedure TFormMain.FilesShow(const Path: string);
var
  Listing: TDirListing;
  Ok: Boolean;
  Err: string;
  Gen: Integer;
begin
  if FFilesList = nil then Exit;
  Listing := FFilesDir;
  Listing.Path := Path;
  Ok := False;
  Err := '';
  (* A directory on a remote gateway -- or a big one anywhere -- is not
     instant, and typing a path used to lock the window until it answered.

     Generation-stamped, because double-clicking down a tree starts several
     of these and they do not have to finish in order. An older listing
     applied last would replace the newer one and walk the user back to a
     directory they had already left -- so each request carries the number
     it was issued with, and only the newest is allowed to paint. *)
  Inc(FFilesGen);
  Gen := FFilesGen;
  Async('Files',
    procedure
    begin
      Ok := FClient.ListDir(Path, Listing);
      if not Ok then Err := FClient.LastError;
    end,
    procedure
    begin
      if not WindowAlive(FFilesWin) then Exit;
      if Gen <> FFilesGen then Exit;      { overtaken by a later navigation }
      if not Ok then
      begin
        Say('Could not read that directory: ' + Err);
        Exit;
      end;
      FFilesDir := Listing;
      PaintFiles;
    end);
end;

procedure TFormMain.PaintFiles;
var
  I: Integer;
  Row: TFileRow;
  Line: string;
begin
  if FFilesList = nil then Exit;
  if FFilesPath <> nil then FFilesPath.Text := FFilesDir.Path;
  FFilesList.Items.Clear;
  if Length(FFilesDir.Rows) = 0 then
  begin
    FFilesList.Items.Add('(empty)');
    Exit;
  end;
  { Directories first, then files -- the order every one of these managers
    used, and the order that makes double-clicking predictable. }
  for I := 0 to High(FFilesDir.Rows) do
  begin
    Row := FFilesDir.Rows[I];
    if not Row.IsDir then Continue;
    FFilesList.Items.Add('[' + Row.Name + ']');
  end;
  for I := 0 to High(FFilesDir.Rows) do
  begin
    Row := FFilesDir.Rows[I];
    if Row.IsDir then Continue;
    Line := Row.Name;
    while Length(Line) < 40 do Line := Line + ' ';
    FFilesList.Items.Add(Line + IntToStr(Row.Size));
  end;
end;

{ The selected row's name, or '' -- undoing the display formatting above. }
function SelectedFileName(LB: TListBox; out IsDir: Boolean): string;
var
  S: string;
  P: Integer;
begin
  Result := '';
  IsDir := False;
  if (LB = nil) or (LB.ItemIndex < 0) then Exit;
  S := LB.Items[LB.ItemIndex];
  if S = '(empty)' then Exit;
  if (Length(S) > 1) and (S[1] = '[') and (S[Length(S)] = ']') then
  begin
    IsDir := True;
    Result := Copy(S, 2, Length(S) - 2);
    Exit;
  end;
  { A file row is "<name padded to 40><size>"; the name ends at the run of
    spaces we added. A name containing a double space would confuse this, so
    take everything up to the LAST double space rather than the first. }
  P := Pos('  ', S);
  if P > 0 then Result := TrimRight(Copy(S, 1, P - 1)) else Result := TrimRight(S);
end;

procedure TFormMain.FilesOpenSel(Sender: TObject);
var
  Name_: string;
  IsDir: Boolean;
  Base: string;
begin
  Name_ := SelectedFileName(FFilesList, IsDir);
  if Name_ = '' then Exit;
  Base := FFilesDir.Path;
  if (Base <> '') and (Base[Length(Base)] <> '/') and
     (Base[Length(Base)] <> '\') then
    Base := Base + '/';
  if IsDir then FilesShow(Base + Name_)
  else OpenFileView(Base + Name_, Name_);
end;

procedure TFormMain.FilesUpClick(Sender: TObject);
var
  S: string;
  I, Cut: Integer;
begin
  S := FFilesDir.Path;
  if S = '' then Exit;
  { Walk back to the last separator, without assuming which one the server
    used -- this client talks to Windows gateways too. }
  Cut := 0;
  for I := 1 to Length(S) - 1 do
    if (S[I] = '/') or (S[I] = '\') then Cut := I;
  if Cut > 1 then FilesShow(Copy(S, 1, Cut - 1));
end;

procedure TFormMain.FilesHomeClick(Sender: TObject);
begin
  if FFilesDir.WorkspaceRoot <> '' then FilesShow(FFilesDir.WorkspaceRoot);
end;

procedure TFormMain.FilesPathKey(Sender: TObject; var Key: Word;
  var KeyChar: WideChar; Shift: TShiftState);
begin
  if (Key = vkReturn) and (FFilesPath <> nil) then
    FilesShow(Trim(FFilesPath.Text));
end;

(* A file, in a document window. Binary files say so rather than rendering as
   mojibake, and a truncated read admits it -- a viewer that quietly shows
   the first slice of a log is worse than one that says it did. *)
(* Open a file the way its contents deserve.

   Three viewers, chosen by what the thing is rather than by one fallback
   for everything:

     .html / .htm -> the Browser, rendered. The desktop already has a
       browser window and a page IS a document; showing its source in a
       memo was the client refusing to do the obvious thing.
     binary       -> the hex view. "(binary file)" is a diagnosis, not a
       viewer, and the gateway already serves byte windows for exactly
       this (the classic web UI has had a hex dump over the same route
       all along).
     anything else-> text, as before. *)
procedure TFormMain.OpenFileView(const Path, Name: string);
var
  Body, Ext, Err: string;
  Binary, Truncated, Ok: Boolean;
  IsDoc: Boolean;
begin
  Ext := LowerCase(ExtractFileExt(Name));

  (* A NEW tab, not the one you were reading.

     Opening a file used to load it over whatever the Browser was already
     showing -- so looking up one file cost you the page or file in front of
     you, with no way back. Tabs exist precisely so two documents can be open
     at once, and a file is a document like any other.

     The exception is a browser that was not open a moment ago: it starts
     with one empty tab, and adding a second so the first can stay blank
     would be pedantry. Reuse it when nothing is in it.

     No read here: ShowFileInBrowser does it, off-thread, and is also what a
     tab calls when it is selected again. Reading in both places would mean
     two round trips for one double-click. *)
  if (Ext = '.html') or (Ext = '.htm') then
  begin
    OpenBrowser('');
    if (FBrowserTabs <> nil) and (FBrowserTabPages <> nil) and
       not TabIsEmpty(FBrowserTabs.TabIndex) then
      NewBrowserTab(Copy(Name, 1, 22));
    ShowFileInBrowser(Path, Name);
    Exit;
  end;

  IsDoc := False;
  Body := '';
  Err := '';
  Ok := False;
  Binary := False;
  Truncated := False;

  (* Everything else, read off this thread. Path is a path on the GATEWAY's
     filesystem, so this is a network round trip -- which is why
     double-clicking a large file used to stop the desktop dead. *)
  Async('Files',
    procedure
    begin
      Ok := FClient.ReadFile_(Path, Body, Binary, Truncated);
      if not Ok then Err := FClient.LastError;
    end,
    procedure
    var
      W: TRetroWindow;
      M: TMemo;
    begin

      { Binary reads back as binary rather than mojibake, and gets the pager
        instead of a text window. }
      if Ok and Binary then
      begin
        OpenHex(Path);
        Exit;
      end;

      W := TrackWindow(FDesktop.CreateWindow(Name, 560, 420));
      M := TMemo.Create(W);
      M.Parent := W.Client;
      M.Align := TAlignLayout.Client;
      M.ReadOnly := True;
      if not Ok then
        M.Text := 'Could not read it: ' + Err
      else if Truncated then
        M.Text := Body + sLineBreak + sLineBreak + '[truncated]'
      else
        M.Text := Body;
    end);
end;

(* The hex view.

   Paged over /v1/fs/peek: one window of bytes at a time, so opening a
   500 MB file costs a window rather than a download. The gateway caps a
   window at 64 KB; this asks for a screenful. *)
procedure TFormMain.OpenHex(const Path: string);
var
  Bar: TLayout;
  B: TButton;
begin
  FHexPath := Path;
  FHexOffset := 0;
  if FHexWin = nil then
  begin
    FHexWin := TrackWindow(FDesktop.CreateWindow('Hex', 620, 400));

    Bar := TLayout.Create(FHexWin);
    Bar.Parent := FHexWin.Client;
    Bar.Align := TAlignLayout.Bottom;
    Bar.Height := 30;

    B := TButton.Create(FHexWin);
    B.Parent := Bar;
    B.Align := TAlignLayout.Left;
    B.Width := 70;
    B.Text := '< Prev';
    B.OnClick := HexPrevClick;

    B := TButton.Create(FHexWin);
    B.Parent := Bar;
    B.Align := TAlignLayout.Left;
    B.Margins.Left := 4;
    B.Width := 70;
    B.Text := 'Next >';
    B.OnClick := HexNextClick;

    FHexPos := TLabel.Create(FHexWin);
    FHexPos.Parent := Bar;
    FHexPos.Align := TAlignLayout.Client;
    FHexPos.Margins.Left := 8;

    FHexMemo := TMemo.Create(FHexWin);
    FHexMemo.Parent := FHexWin.Client;
    FHexMemo.Align := TAlignLayout.Client;
    FHexMemo.ReadOnly := True;
    FHexMemo.WordWrap := False;
  end;
  FHexWin.Caption := 'Hex -- ' + ExtractFileName(Path);
  FHexWin.Restore;
  HexRender;
end;

procedure TFormMain.HexRender;
const
  Window_ = 1024;      { 64 rows of 16 -- a screenful, not a download }
  Row = 16;
var
  Data: TBytes;
  Total: Int64;
  I, J, N: Integer;
  Hex, Asc, Line: string;
  Lines: TStringList;
  B: Byte;
  Ok: Boolean;
  Err: string;
  Offset: Int64;
begin
  if (FHexMemo = nil) or (FClient = nil) then Exit;
  Offset := FHexOffset;
  Ok := False;
  Err := '';
  SetLength(Data, 0);
  Total := 0;
  { Paging a 500 MB file is a round trip per screenful; on the UI thread that
    was a stall per press of Next. }
  Async('Hex',
    procedure
    begin
      Ok := FClient.PeekFile(FHexPath, Offset, Window_, Data, Total);
      if not Ok then Err := FClient.LastError;
    end,
    procedure
    begin
      if not WindowAlive(FHexWin) then Exit;
      if not Ok then
      begin
        FHexMemo.Text := 'Could not read it: ' + Err;
        Exit;
      end;
      { The user may have paged on again while this was in flight; the
        answer to an older question must not overwrite the newer view. }
      if Offset <> FHexOffset then Exit;
      HexPaint(Data, Total, Offset);
    end);
end;

procedure TFormMain.HexPaint(const Data: TBytes; Total, Offset: Int64);
const
  Row = 16;
var
  I, J, N: Integer;
  Hex, Asc, Line: string;
  Lines: TStringList;
  B: Byte;
begin
  if FHexMemo = nil then Exit;
  FHexTotal := Total;
  N := Length(Data);
  Lines := TStringList.Create;
  try
    I := 0;
    while I < N do
    begin
      Hex := '';
      Asc := '';
      for J := 0 to Row - 1 do
      begin
        if I + J < N then
        begin
          B := Data[I + J];
          Hex := Hex + IntToHex(B, 2) + ' ';
          { Printable ASCII only -- a control byte rendered as itself would
            reflow the column it is supposed to sit in. }
          if (B >= 32) and (B < 127) then
            Asc := Asc + Chr(B)
          else
            Asc := Asc + '.';
        end
        else
          Hex := Hex + '   ';
        if J = 7 then Hex := Hex + ' ';
      end;
      Line := IntToHex(Offset + I, 8) + '  ' + Hex + ' |' + Asc + '|';
      Lines.Add(Line);
      Inc(I, Row);
    end;
    if Lines.Count = 0 then Lines.Add('(empty)');
    FHexMemo.Text := Lines.Text;
  finally
    Lines.Free;
  end;
  if FHexPos <> nil then
    FHexPos.Text := Format('%d - %d of %d bytes',
      [Offset, Offset + N, FHexTotal]);
end;

procedure TFormMain.HexPrevClick(Sender: TObject);
begin
  FHexOffset := FHexOffset - 1024;
  if FHexOffset < 0 then FHexOffset := 0;
  HexRender;
end;

procedure TFormMain.HexNextClick(Sender: TObject);
begin
  if FHexOffset + 1024 >= FHexTotal then Exit;
  FHexOffset := FHexOffset + 1024;
  HexRender;
end;

procedure TFormMain.FilesClick(Sender: TObject);
begin
  OpenFiles;
end;

{ ---------------------------------------------------------- style picker -- }

function TFormMain.PasClawFiles(out StyleFile, SkinFile: string): Boolean;
begin
  StyleFile := TIOPath.Combine(FStyleDir, PasClawBase + '.style');
  SkinFile := TIOPath.Combine(FStyleDir, 'Skins' + PathDelim + 'synth' + PathDelim +
    IfThenStr(SystemIsDark, 'pasclaw-dark', 'pasclaw-light') + '.skin');
  Result := (FStyleDir <> '') and TFile.Exists(StyleFile) and TFile.Exists(SkinFile);
  if not Result then
  begin
    StyleFile := '';
    SkinFile := '';
  end;
end;

{ PasClaw, dark or light as the system is now -- and from here on. }
procedure TFormMain.UsePasClaw;
var
  StyleFile, SkinFile: string;
begin
  if not PasClawFiles(StyleFile, SkinFile) then Exit;
  FStyleFile := StyleFile;
  FSkinFile := SkinFile;
  FFollowingPasClaw := True;
  FPasClawDark := SystemIsDark;
  SelectStyleInList;
  FillSkinList;
  ApplyCurrentStyle;
end;

procedure TFormMain.SelectStyleInList;
var
  Name_: string;
begin
  if (FStyleList = nil) or (FStyleFile = '') then Exit;
  if FFollowingPasClaw then Name_ := PasClawEntry
  else Name_ := TIOPath.GetFileNameWithoutExtension(FStyleFile) + ' Vibes';
  FFillingLists := True;
  try
    FStyleList.ItemIndex := FStyleList.Items.IndexOf(Name_);
  finally
    FFillingLists := False;
  end;
end;

{ What is worn now, into prefs -- or nothing, while it follows the system. }
procedure TFormMain.RememberStyle;
begin
  if FFollowingPasClaw then
  begin
    FSavedStyle := '';
    FSavedSkin := '';
  end
  else
  begin
    FSavedStyle := TIOPath.GetFileNameWithoutExtension(FStyleFile);
    FSavedSkin := ExtractFileName(FSkinFile);
  end;
  SavePrefs;
end;

procedure TFormMain.ApplyCurrentStyle;
var
  StyleFile, SkinFile: string;
  Deferred: TThreadProcedure;
begin
  StyleFile := FStyleFile;
  SkinFile := FSkinFile;
  if StyleFile = '' then Exit;
  { A transcript's labels take their colours from the style as they are
    made: the next render of each paints it whole, in the new one. }
  FChatPainted.Clear;
  { Defer the switch until the current event has unwound: applying a style
    mid-event frees the style objects under the mouse and FMX's hover refresh
    then walks freed memory. Typed local for the same overload reason as
    TThread.Queue in RunPageQuery. }
  Deferred :=
    procedure
    begin
      TRetroSkins.Apply(StyleFile, SkinFile);
    end;
  TThread.ForceQueue(nil, Deferred);
end;

procedure TFormMain.FillSkinList;
var
  SkinFile: string;
  I: Integer;
begin
  if FSkinList = nil then Exit;
  FSkinFiles := TRetroSkins.SkinsFor(FStyleFile);
  FFillingLists := True;
  try
    FSkinList.Clear;
    FSkinList.Items.Add(NoSkin);
    for SkinFile in FSkinFiles do
      FSkinList.Items.Add(TRetroSkins.SkinName(SkinFile));
    FSkinList.ItemIndex := 0;
    for I := 0 to High(FSkinFiles) do
      if SameText(FSkinFiles[I], FSkinFile) then
      begin
        FSkinList.ItemIndex := I + 1;
        Break;
      end;
  finally
    FFillingLists := False;
  end;
end;

procedure TFormMain.StyleChange(Sender: TObject);
var
  StyleFile: string;
begin
  if FFillingLists or (FStyleList = nil) or (FStyleList.ItemIndex < 0) or
     (FStyleDir = '') then Exit;
  { The list shows "<file> Vibes" (see BuildStylePicker); the file on disk
    does not carry the suffix. }
  StyleFile := FStyleList.Items[FStyleList.ItemIndex];
  if StyleFile = PasClawEntry then
  begin
    { "match the system": nothing picked, so nothing remembered }
    UsePasClaw;
    RememberStyle;
    Exit;
  end;
  if StyleFile.EndsWith(' Vibes') then
    SetLength(StyleFile, Length(StyleFile) - Length(' Vibes'));
  StyleFile := TIOPath.Combine(FStyleDir, StyleFile + '.style');
  if not TFile.Exists(StyleFile) then Exit;
  FStyleFile := StyleFile;
  FSkinFile := '';
  FFollowingPasClaw := False;
  FillSkinList;
  ApplyCurrentStyle;
  RememberStyle;
end;

procedure TFormMain.SkinChange(Sender: TObject);
var
  Index: Integer;
begin
  if FFillingLists or (FSkinList = nil) then Exit;
  Index := FSkinList.ItemIndex;
  if (Index <= 0) or (Index > Length(FSkinFiles)) then
    FSkinFile := ''
  else
    FSkinFile := FSkinFiles[Index - 1];
  { a scheme picked by hand -- PasClaw's included -- is kept, not followed }
  FFollowingPasClaw := False;
  ApplyCurrentStyle;
  RememberStyle;
end;

procedure TFormMain.BuildStylePicker;
var
  LB: TListBox;
  Pane: TLayout;
  Lbl: TLabel;
  FileName, Item: string;
begin
  FStylePicker := TrackWindow(
    FDesktop.CreateWindow('Display Properties', 260, 420));
  FStylePicker.ShowMax := False;

  Pane := TLayout.Create(FStylePicker);
  Pane.Align := TAlignLayout.Bottom;
  Pane.Height := 190;
  Pane.Parent := FStylePicker.Client;

  { No stray Library button here any more -- Display Properties is where
    you pick a look, and the Library has its own Menu item. }
  Lbl := TLabel.Create(FStylePicker);
  Lbl.Align := TAlignLayout.Top;
  Lbl.Height := 18;
  Lbl.Text := 'Color scheme';
  Lbl.Parent := Pane;

  FSkinList := TListBox.Create(FStylePicker);
  FSkinList.Align := TAlignLayout.Client;
  FSkinList.Parent := Pane;
  FSkinList.OnChange := SkinChange;

  LB := TListBox.Create(FStylePicker);
  LB.Align := TAlignLayout.Client;
  LB.Parent := FStylePicker.Client;
  { PasClaw first: the default, and the way back to following the system }
  if (FStyleDir <> '') and TFile.Exists(TIOPath.Combine(FStyleDir, PasClawBase + '.style')) then
    LB.Items.Add(PasClawEntry);
  if FStyleDir <> '' then
    for FileName in TDirectory.GetFiles(FStyleDir, '*.style') do
    begin
      { Every theme is a homage, and the names say so. StyleChange strips
        the suffix again to find the file. }
      Item := TIOPath.GetFileNameWithoutExtension(FileName);
      LB.Items.Add(Item + ' Vibes');
    end
  else
    LB.Items.Add('(FMXStyles/Retro not found -- see desktop/README.md)');
  LB.OnChange := StyleChange;
  FStyleList := LB;

  { built when it is asked for, so it shows what is worn now -- PasClaw's
    own entry when the desktop is following the system }
  SelectStyleInList;
  FillSkinList;
end;

{ ------------------------------------- the global hotkey and the tray -- }

(* The Ask bar from anywhere, and the icon in the notification area
   (PasClaw.Client.Summon, which holds every line of Win32). Everything the
   two can do lands here, on the main thread, and goes through what the
   desktop already does: a sentence from the bar is what the Ask PasClaw
   window's Send would have done with it, Stop is the chat windows' Stop.

   Off Windows the unit says it is not supported, the Menu says so, and
   nothing else changes. Closing the window keeps the app in the tray only
   when "Keep running in the tray when closed" is on (off by default). *)
procedure TFormMain.StartSummon;
var
  Err: string;
begin
  OnCloseQuery := SummonCloseQuery;
  if not SummonSupported then Exit;
  FSummon := TSummon.Create('PasClaw Desktop');
  FSummon.OnAsk := SummonAsk;
  FSummon.OnMenu := SummonMenu;
  FSummon.OnRunning := SummonRunning;
  if not FSummon.ShowTrayIcon(Err) then FSummonNote := Err;
  ApplySummonHotkey;
  { What could not be had is said in the status line -- once the start-up
    connection has said its piece, which would write over it at once. }
  if FSummonNote <> '' then
  begin
    FSummonNoteTimer := TTimer.Create(Self);
    FSummonNoteTimer.OnTimer := SummonNoteTick;
    FSummonNoteTimer.Interval := 2500;
    FSummonNoteTimer.Enabled := True;
  end;
end;

procedure TFormMain.SummonNoteTick(Sender: TObject);
begin
  FSummonNoteTimer.Enabled := False;
  if (FSummonNote <> '') and not FClosing then Say(FSummonNote);
  FSummonNote := '';
end;

procedure TFormMain.ApplySummonHotkey;
var
  Err: string;
begin
  if FSummon = nil then Exit;
  { a chord another app holds: said, and kept for the start-up note }
  if not FSummon.SetHotkey(FSummonChord, Err) then
  begin
    FSummonNote := Err;
    Say(Err);
  end
  else if FSummon.HotkeyText <> '' then
    Say(FSummon.HotkeyText + ' opens the Ask bar from anywhere.');
end;

procedure TFormMain.SummonShowWindow;
begin
  if FClosing then Exit;
  if WindowState = TWindowState.wsMinimized then
    WindowState := TWindowState.wsNormal;
  Show;
  BringToFront;
  {$IFDEF MSWINDOWS}
  BringWindowForward(NativeUInt(FormToHWND(Self)));
  {$ENDIF}
end;

(* A sentence from the bar. The same journey as typing it into Ask PasClaw
   and pressing Send: while a turn runs there it steers it; otherwise a
   desktop command runs at once (TryLocalCommand) and the rest is a turn. *)
procedure TFormMain.SummonAsk(const Text: string);
var
  Session, Title, Err: string;
  Pending: Integer;
  Log: TMemo;
begin
  if FClosing or (Trim(Text) = '') then Exit;
  SummonShowWindow;
  OpenShell;
  SetClientContext('Chat');
  if FChatRuns.ContainsKey(ShellChatKey) then
  begin
    Session := ChatSessionFor(ShellChatKey, Title);
    if FClient.Steer(Session, Text, Pending, Err) then
    begin
      AppendTurn(ShellChatKey, 'user', #$00BB' ' + Text);
      if FChatLogs.TryGetValue(ShellChatKey, Log) then
      begin
        MemoAppend(Log, sLineBreak + #$00BB' ' + Text + sLineBreak);
        Log.GoToTextEnd;
      end;
    end
    else
      AppendTurn(ShellChatKey, 'toolerr', 'steer failed: ' + Err);
    UpdateChatButton(ShellChatKey);
    Exit;
  end;
  RunShellIntent(Text);
end;

function TFormMain.SummonRunning: Boolean;
begin
  Result := (FChatRuns <> nil) and (FChatRuns.Count > 0);
end;

{ What a chat window's Stop does, for every turn running. }
procedure TFormMain.SummonStop;
var
  Keys: TArray<string>;
  Key: string;
begin
  if not SummonRunning then
  begin
    Say('Nothing is running.');
    Exit;
  end;
  Keys := FChatRuns.Keys.ToArray;
  for Key in Keys do StopChatRun(Key);
  Say('Stopping.');
end;

procedure TFormMain.SummonMenu(Item: TSummonMenuItem);
begin
  if FClosing then Exit;
  case Item of
    smShow: SummonShowWindow;
    smAsk:  ;   { the unit opens the bar itself }
    smStop: SummonStop;
    smStartAtLogin:
      if FSummon.LastError <> '' then
        Say('Start at login: ' + FSummon.LastError)
      else if StartAtLoginOn('PasClaw Desktop') then
        Say('PasClaw Desktop will start when you log in.')
      else
        Say('PasClaw Desktop will not start when you log in.');
    smQuit:
      begin
        FSummonQuit := True;
        Close;
      end;
  end;
end;

procedure TFormMain.SummonCloseQuery(Sender: TObject; var CanClose: Boolean);
begin
  { kept in the tray only when that was chosen, and never on Quit }
  if FKeepInTray and (FSummon <> nil) and not FSummonQuit then
  begin
    CanClose := False;
    Hide;
  end;
end;

procedure TFormMain.SummonHotkeyClick;
begin
  AskText('Ask hotkey',
    'Keys that open the Ask bar from any app, like ' + DefaultSummonChord +
    ' -- or off:', IfThenStr(SummonChordOff(FSummonChord), 'off', FSummonChord),
    SummonHotkeyAccepted);
end;

procedure TFormMain.SummonHotkeyAccepted(Sender: TObject);
var
  Chord: string;
  C: TSummonChord;
  Err: string;
begin
  if FDialogEdit = nil then Exit;
  Chord := Trim(FDialogEdit.Text);
  DialogCancel(Sender);
  if SummonChordOff(Chord) then
    Chord := 'off'
  else if not ParseSummonChord(Chord, C, Err) then
  begin
    Say(Err);
    Exit;
  end
  else
    Chord := C.Text;
  FSummonChord := Chord;
  SavePrefs;
  ApplySummonHotkey;
  if Chord = 'off' then Say('The Ask hotkey is off.');
end;

procedure TFormMain.ToggleKeepInTray;
begin
  FKeepInTray := not FKeepInTray;
  SavePrefs;
  if FKeepInTray then
    Say('Closing the window now keeps PasClaw running in the tray.')
  else
    Say('Closing the window now quits PasClaw.');
end;

end.
